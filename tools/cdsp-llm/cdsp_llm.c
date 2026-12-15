/* cdsp-llm: the CPU side. Runs a Qwen (Qwen2.5 / Qwen3 dense) model with every matrix
 * multiplication on the SM8250 compute DSP (cdsp_llm_skel.c) and the rest on the CPU:
 * RMSNorm, RoPE, attention with an fp16 KV cache, SwiGLU.
 * The weight format is described in cdsp_llm_skel.c; cdsp-qwen writes the model file and
 * drives this library through ctypes (tokenizer, chat template, sampling).
 *
 * CDSP_LLM_CPU=1 runs the same integer matrix math on the CPU instead (for checks). */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <linux/dma-heap.h>
#include <arm_neon.h>
#include "remote.h"
#include "rpcmem.h"

#define VEC_PER_PAIR 17
#define PAIR_BYTES (VEC_PER_PAIR * 128)
#define MAX_M 32                 /* tokens per DSP call */
#define CHUNK_MAX (512u << 20)   /* rpcmem buffers (one DSP mapping each) */
#define PROC_BYTES (2750ull << 20) /* more weights than this for the DSP: two DSP processes */
#define ACC_TO_FLOAT (65536.0 / (65535.0 * 8191.0))

static int fail(char *err, int errlen, const char *fmt, ...);
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

/* ---------------- DSP session ---------------- */

struct mm_args { uint32_t wva, nblk, m, t0, t1, seg, mg, pad; };   /* seg, tb: see the DSP kernel */

static remote_handle64 dsp_h;
static int use_cpu;

static int dsp_open(char *err, int errlen)
{
	const char *e = getenv("CDSP_LLM_CPU");
	use_cpu = e && *e && *e != '0';
	if (use_cpu || dsp_h) return 0;
	struct remote_rpc_control_unsigned_module u = { .domain = 3 /* CDSP */, .enable = 1 };
	remote_session_control(DSPRPC_CONTROL_UNSIGNED_MODULE, &u, sizeof u);
	int r = remote_handle64_open("file:///libcdsp_llm_skel.so?cdsp_llm_skel_handle_invoke&_modver=1.0&_dom=cdsp", &dsp_h);
	if (r) {
		snprintf(err, errlen, "cannot open the DSP module (0x%x): is the cDSP running "
		         "(systemctl status s20fe-cdsp) and DSP_LIBRARY_PATH set?", r);
		dsp_h = 0;
		return -1;
	}
	rpcmem_init();
	return 0;
}

/* ---------------- quantized matrices ---------------- */

struct qmat {
	uint32_t n, k, ntiles, nblk;
	uint32_t va;           /* DSP address of the stream */
	uint32_t split, va2;   /* tiles split.. are in the helper process, at its DSP address va2 */
	const uint8_t *cpu;    /* the same stream, CPU address */
	float *rs;             /* row scales, n */
};

struct stats { double dsp_wall, dsp_busy, cpu_mm; long calls; double lane_busy[8]; long lane_calls[8]; };

/* activations of M tokens: xq int8[M][K], aux = x8 int32[M][nblk] then tau int32[M][nblk] */
static void quant_act(int M, int K, const float *x, int8_t *xq, int32_t *aux, float *T)
{
	const int nblk = K / 64;
	int32_t *x8 = aux, *tau = aux + M * nblk;
	for (int m = 0; m < M; m++) {
		const float *xm = x + (size_t)m * K;
		float amax[nblk], tmax = 0;
		for (int b = 0; b < nblk; b++) {
			float a = 0;
			for (int i = 0; i < 64; i++) a = fmaxf(a, fabsf(xm[b * 64 + i]));
			amax[b] = a / 127;
			tmax = fmaxf(tmax, amax[b]);
		}
		T[m] = tmax;
		for (int b = 0; b < nblk; b++) {
			int t = tmax > 0 ? (int)lrintf(amax[b] / tmax * 8191) : 0;
			float tq = tmax * t / 8191, inv = tq > 0 ? 1 / tq : 0;
			int s = 0;
			for (int i = 0; i < 64; i++) {
				int q = (int)lrintf(xm[b * 64 + i] * inv);
				q = q > 127 ? 127 : q < -127 ? -127 : q;
				xq[(size_t)m * K + b * 64 + i] = (int8_t)q;
				s += q;
			}
			x8[m * nblk + b] = 8 * s;
			tau[m * nblk + b] = t;
		}
	}
}

/* The DSP kernel's integer math on the CPU (same results, bit for bit). */
static void cpu_matmul(const struct qmat *w, const struct mm_args *a, const int8_t *xq, const int32_t *aux, int32_t *y)
{
	const uint32_t nbp = a->nblk / 2, K = a->nblk * 64;
	const int32_t *x8 = aux, *tau = aux + a->m * a->nblk;
	for (uint32_t t = a->t0; t < a->t1; t++)
		for (uint32_t m = 0; m < a->m; m++)
			for (int i = 0; i < 32; i++) {
				int32_t acc = 0;
				for (uint32_t bp = 0; bp < nbp; bp++) {
					const uint8_t *pp = w->cpu + ((size_t)t * nbp + bp) * PAIR_BYTES;
					uint32_t sw; memcpy(&sw, pp + 16 * 128 + 4 * i, 4);
					for (int h = 0; h < 2; h++) {
						uint32_t b = 2 * bp + h;
						int32_t p = 0;
						for (int j = 0; j < 8; j++)
							for (int k = 0; k < 4; k++) {
								uint8_t v = pp[(h * 8 + j) * 128 + 4 * i + k];
								const int8_t *xb = xq + (size_t)m * K + b * 64 + 8 * j;
								p += (v & 15) * xb[k] + (v >> 4) * xb[4 + k];
							}
						int64_t tt = (int64_t)(int32_t)((p - x8[m * a->nblk + b]) * tau[m * a->nblk + b]);
						int64_t v = (tt * (h ? sw >> 16 : sw & 0xffff)) >> 16;
						int64_t s = (int64_t)acc + v;
						acc = s > INT32_MAX ? INT32_MAX : s < INT32_MIN ? INT32_MIN : (int32_t)s;
					}
				}
				y[((size_t)(t - a->t0) * a->m + m) * 32 + i] = acc;
			}
}

/* Poll mode (default): each lane is a DSP thread that waits on a mailbox in shared memory,
 * kept running by a CPU thread with one long FastRPC call (it returns after IDLE_MS without
 * work and starts again on demand). RPC mode (CDSP_LLM_RPC=1): one FastRPC call per product. */
struct mbox {
	volatile uint32_t seq; uint32_t cmd;
	struct mm_args a;
	uint32_t xq, aux, y, pad0[19];
	volatile uint32_t done; int32_t ret;
	uint64_t ticks; uint32_t ncmd, pad1[27];
};
_Static_assert(sizeof(struct mbox) == 256, "mailbox layout");
enum { CMD_QUIT = 0, CMD_MATMUL = 1, CMD_PING = 2 };
#define IDLE_MS 200

/* Two DSP processes: one FastRPC session addresses about 3 GB of the DSP, so bigger models are
 * split in two. A forked helper process holds the second half of every matrix's rows in its own
 * DSP session (a second session inside one process crashes this firmware; two processes are
 * fine). The mailboxes and activations are one dma-buf mapped into both DSP sessions; the CPU
 * threads that keep each session's DSP threads running are woken through condition
 * variables in memory shared by both processes. */
struct ctl {
	pthread_mutex_t mu[8]; pthread_cond_t cv[8];
	volatile int quit[8], rpc_err[8];
	volatile int child_state;      /* helper: 0 loading, 1 ready, -1 failed */
	char child_err[256];
	uint64_t child_shm_va;         /* the shared buffer in the helper's DSP session */
	uint32_t va2[1024];            /* per tensor: the helper's DSP address of its part */
};

static struct ctl *ctl_new(void)
{
	struct ctl *k = mmap(0, sizeof *k, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (k == MAP_FAILED) return 0;
	pthread_mutexattr_t ma; pthread_condattr_t ca;
	pthread_mutexattr_init(&ma); pthread_mutexattr_setpshared(&ma, PTHREAD_PROCESS_SHARED);
	pthread_condattr_init(&ca); pthread_condattr_setpshared(&ca, PTHREAD_PROCESS_SHARED);
	for (int i = 0; i < 8; i++) { pthread_mutex_init(&k->mu[i], &ma); pthread_cond_init(&k->cv[i], &ca); }
	return k;
}

struct engine;
struct lane {
	struct engine *E;
	struct mbox *mb; uint32_t mb_va, base_va;   /* base_va: the shared buffer in this lane's DSP session */
	pthread_t th; int idx, started, own;        /* own: its server thread runs in this process */
};

enum { MODE_CPU, MODE_RPC, MODE_POLL };
struct engine {
	int mode, nl, nla, nproc;                   /* lanes; the first nla run in this process */
	struct lane lanes[8];
	struct stats st;
	struct ctl *ctl;
	void *shm; size_t shm_len; uint64_t shm_va; int shm_fd;   /* shm_fd >= 0: our own dma-buf */
	int8_t *xq; int32_t *aux, *y; float *T;
	uint32_t xq_off, aux_off, y_off;
	pid_t child;
};

static void *lane_server(void *arg)
{
	struct lane *ln = arg;
	struct ctl *k = ln->E->ctl;
	const int i = ln->idx;
	for (;;) {
		pthread_mutex_lock(&k->mu[i]);
		while (!k->quit[i] && ln->mb->seq == ln->mb->done) pthread_cond_wait(&k->cv[i], &k->mu[i]);
		int q = k->quit[i] && ln->mb->seq == ln->mb->done;
		pthread_mutex_unlock(&k->mu[i]);
		if (q) break;
		uint32_t in[2] = { ln->mb_va, IDLE_MS };
		remote_arg ra[1] = { { .buf = { in, sizeof in } } };
		int r = remote_handle64_invoke(dsp_h, REMOTE_SCALARS_MAKE(3, 1, 0), ra);
		if (r) {                    /* unblock the waiter with the error */
			k->rpc_err[i] = r;
			ln->mb->ret = r;
			__atomic_store_n(&ln->mb->done, ln->mb->seq, __ATOMIC_RELEASE);
			usleep(1000);
		}
	}
	return 0;
}

static void lane_post(struct lane *ln, uint32_t cmd, const struct mm_args *a)
{
	struct engine *E = ln->E;
	ln->mb->cmd = cmd;
	if (a) ln->mb->a = *a;
	ln->mb->xq = ln->base_va + E->xq_off; ln->mb->aux = ln->base_va + E->aux_off;
	ln->mb->y = a ? ln->base_va + E->y_off + (uint32_t)((size_t)a->t0 * a->m * 128) : 0;
	__atomic_store_n(&ln->mb->seq, ln->mb->seq + 1, __ATOMIC_RELEASE);
	pthread_mutex_lock(&E->ctl->mu[ln->idx]); pthread_cond_signal(&E->ctl->cv[ln->idx]); pthread_mutex_unlock(&E->ctl->mu[ln->idx]);
}

static int child_gone(struct engine *E)
{
	if (E->child <= 0) return 1;
	if (waitpid(E->child, 0, WNOHANG) == E->child) { E->child = 0; return 1; }
	return 0;
}

static int lane_wait(struct lane *ln, double *busy)
{
	const uint32_t s = ln->mb->seq;
	/* Spin: sleeping here lets the governor lower the clock of this core, which then makes
	 * the CPU work between products (attention, norms) several times slower. Only waits
	 * longer than 5 ms (very long prompts) sleep. */
	long spins = 0;
	double t0 = 0;
	while (__atomic_load_n(&ln->mb->done, __ATOMIC_ACQUIRE) != s) {
		__asm__ volatile("yield");
		if (++spins % 4096 == 0) {
			if (!t0) t0 = now();
			else if (now() - t0 > 0.005) {
				usleep(100);
				if (!ln->own && spins % (4096 * 64) == 0 && child_gone(ln->E)) return -1;
			}
		}
	}
	if (busy) *busy = ln->mb->ticks / 19.2e6;
	return ln->mb->ret;
}

/* shared memory: [mailboxes 4 KiB][xq][aux][y], mapped into each DSP session once */
static void engine_layout(struct engine *E, size_t kmax, size_t ymax)
{
	size_t xq_len = (MAX_M * kmax + 4095) & ~4095ul, aux_len = (8 * MAX_M * (kmax / 64) + 4095) & ~4095ul;
	size_t y_len = (4 * ymax + 4095) & ~4095ul;
	E->shm_len = 4096 + xq_len + aux_len + y_len;
	E->xq_off = 4096; E->aux_off = 4096 + xq_len; E->y_off = E->aux_off + aux_len;
}

static int dmabuf_alloc(size_t len, int *fd, void **p)
{
	int h = open("/dev/dma_heap/system", O_RDWR | O_CLOEXEC);
	if (h < 0) return -1;
	struct dma_heap_allocation_data d = { .len = len, .fd_flags = O_RDWR | O_CLOEXEC };
	int r = ioctl(h, DMA_HEAP_IOCTL_ALLOC, &d);
	close(h);
	if (r) return -1;
	*p = mmap(0, len, PROT_READ | PROT_WRITE, MAP_SHARED, d.fd, 0);
	if (*p == MAP_FAILED) { close(d.fd); return -1; }
	*fd = d.fd;
	return 0;
}

static void lane_setup(struct engine *E, int i, uint64_t base, int own)
{
	struct lane *ln = &E->lanes[i];
	ln->E = E; ln->idx = i; ln->own = own;
	ln->mb = (struct mbox *)E->shm + i;
	ln->base_va = (uint32_t)base; ln->mb_va = (uint32_t)base + i * 256;
}

/* E->shm_len, ctl, nproc (and with two processes nla, shm) are set already */
static int engine_init(struct engine *E, int lanes, char *err, int errlen)
{
	const char *e = getenv("CDSP_LLM_RPC");
	E->mode = use_cpu ? MODE_CPU : (e && *e && *e != '0') ? MODE_RPC : MODE_POLL;
	if (!E->shm) {
		E->shm = use_cpu ? aligned_alloc(4096, E->shm_len) : rpcmem_alloc(RPCMEM_HEAP_ID_SYSTEM, RPCMEM_DEFAULT_FLAGS, (int)E->shm_len);
		if (!E->shm) return fail(err, errlen, "cannot allocate the shared buffers");
		memset(E->shm, 0, E->shm_len);
	}
	if (!use_cpu && remote_mmap64(E->shm_fd >= 0 ? E->shm_fd : rpcmem_to_fd(E->shm), 0, (uintptr_t)E->shm, E->shm_len, &E->shm_va))
		return fail(err, errlen, "cannot map the shared buffers into the DSP");
	E->xq = (int8_t *)E->shm + E->xq_off; E->aux = (int32_t *)((uint8_t *)E->shm + E->aux_off);
	E->y = (int32_t *)((uint8_t *)E->shm + E->y_off);
	E->T = malloc(sizeof(float) * MAX_M);
	if (E->mode != MODE_POLL) return 0;
	if (E->nproc != 2) E->nla = lanes < 1 ? 1 : lanes > 8 ? 8 : lanes;
	for (int i = 0; i < E->nla; i++) {     /* one at a time: concurrent first calls are not reliable */
		struct lane *ln = &E->lanes[i];
		lane_setup(E, i, E->shm_va, 1);
		pthread_create(&ln->th, 0, lane_server, ln); ln->started = 1;
		E->nl = i + 1;
		lane_post(ln, CMD_PING, 0);
		if (lane_wait(ln, 0)) return fail(err, errlen, "the DSP does not answer (lane %d: 0x%x)", i, E->ctl->rpc_err[i]);
	}
	return 0;
}

/* the helper's lanes nla..nla+nlb-1, once it has loaded its part */
static int engine_attach_child(struct engine *E, int nlb, char *err, int errlen)
{
	struct ctl *k = E->ctl;
	double t0 = now();
	while (__atomic_load_n(&k->child_state, __ATOMIC_ACQUIRE) == 0) {
		if (child_gone(E)) return fail(err, errlen, "the helper process ended");
		if (now() - t0 > 900) return fail(err, errlen, "the helper process does not answer");
		usleep(10000);
	}
	if (k->child_state < 0) return fail(err, errlen, "helper: %s", k->child_err);
	for (int j = 0; j < nlb; j++) {
		const int i = E->nla + j;
		lane_setup(E, i, k->child_shm_va, 0);
		E->lanes[i].started = 1;
		E->nl = i + 1;
		lane_post(&E->lanes[i], CMD_PING, 0);
		if (lane_wait(&E->lanes[i], 0)) return fail(err, errlen, "the helper's DSP does not answer (lane %d: 0x%x)", i, k->rpc_err[i]);
	}
	return 0;
}

static void engine_free(struct engine *E)
{
	struct ctl *k = E->ctl;
	for (int i = 0; i < E->nl && k; i++) {
		struct lane *ln = &E->lanes[i];
		if (!ln->started) continue;
		pthread_mutex_lock(&k->mu[i]); k->quit[i] = 1; pthread_mutex_unlock(&k->mu[i]);
		lane_post(ln, CMD_QUIT, 0);
		lane_wait(ln, 0);
		if (ln->own) pthread_join(ln->th, 0);
	}
	for (int i = 0; i < 8 && k; i++) {      /* helper lanes that were never attached */
		pthread_mutex_lock(&k->mu[i]); k->quit[i] = 1; pthread_cond_broadcast(&k->cv[i]); pthread_mutex_unlock(&k->mu[i]);
	}
	if (E->child > 0) {
		for (int t = 0; t < 500 && !child_gone(E); t++) usleep(10000);
		if (E->child > 0) { kill(E->child, SIGKILL); waitpid(E->child, 0, 0); }
	}
	if (E->shm_va) remote_munmap64(E->shm_va, E->shm_len);
	if (E->shm) {
		if (E->shm_fd >= 0) { munmap(E->shm, E->shm_len); close(E->shm_fd); }
		else if (use_cpu) free(E->shm);
		else rpcmem_free(E->shm);
	}
	free(E->T);
	if (k) munmap(k, sizeof *k);
	memset(E, 0, sizeof *E);
	E->shm_fd = -1;
}

static int rpc_matmul(struct engine *E, const struct mm_args *a, double *busy)
{
	uint64_t ticks = 0;
	size_t K = a->nblk * 64;
	remote_arg ra[5] = {
		{ .buf = { (void *)a, sizeof *a } },
		{ .buf = { E->xq, a->m * K } },
		{ .buf = { E->aux, (size_t)a->m * a->nblk * 8 } },
		{ .buf = { E->y + (size_t)a->t0 * a->m * 32, (size_t)(a->t1 - a->t0) * a->m * 128 } },
		{ .buf = { &ticks, sizeof ticks } },
	};
	int r = remote_handle64_invoke(dsp_h, REMOTE_SCALARS_MAKE(2, 3, 2), ra);
	*busy = ticks / 19.2e6;
	return r;
}

/* y[M][N] (row stride ldy) = x[M][K] * W^T; M <= MAX_M */
static int qmat_mul(struct engine *E, const struct qmat *w, int M, const float *x, float *y, size_t ldy)
{
	double t0 = now(), busy = 0;
	int r = 0;
	quant_act(M, w->k, x, E->xq, E->aux, E->T);
	if (E->mode == MODE_CPU) {
		struct mm_args a = { 0, w->nblk, (uint32_t)M, 0, w->ntiles, 0, 0, 0 };
		cpu_matmul(w, &a, E->xq, E->aux, E->y);
		E->st.calls++;
	} else if (E->mode == MODE_RPC) {
		struct mm_args a = { w->va, w->nblk, (uint32_t)M, 0, w->ntiles, 0, 0, 0 };
		r = rpc_matmul(E, &a, &busy);
		E->st.calls++;
	} else {
		struct mm_args jobs[8]; int lane[8], nj = 0;
		/* activations that do not fit the DSP's L1 cache: K in pieces (DSP kernel) */
		static int seg_env = -1, mg_env = 0;
		if (seg_env < 0) {
			const char *e1 = getenv("CDSP_LLM_SEG"), *e2 = getenv("CDSP_LLM_MG");
			seg_env = e1 && *e1 ? atoi(e1) : 8; mg_env = e2 && *e2 ? atoi(e2) : 4;
		}
		const uint32_t seg = M > 1 && (size_t)(M < 4 ? M : 4) * w->k > 8192 && seg_env > 0 && (uint32_t)seg_env < w->nblk / 2 ? seg_env : 0;
		const uint32_t mgk = seg ? mg_env : 0;
		const uint32_t tb = (w->nblk / 2) * PAIR_BYTES;
		/* spread tiles t0..t1 (at DSP address wva for tile 0) over lanes l0..l0+n-1 */
		#define SPREAD(l0, n, t0_, t1_, wva) do { \
			uint32_t per_ = ((t1_) - (t0_) + (n) - 1) / (n); \
			for (int i_ = 0; i_ < (n); i_++) { \
				uint32_t a0_ = (t0_) + i_ * per_, a1_ = a0_ + per_ > (t1_) ? (t1_) : a0_ + per_; \
				if (a0_ >= a1_) continue; \
				jobs[nj] = (struct mm_args){ (wva), w->nblk, (uint32_t)M, a0_, a1_, seg, mgk, 0 }; lane[nj++] = (l0) + i_; \
			} } while (0)
		if (w->split < w->ntiles && E->nl > E->nla) {
			/* two DSP processes: each computes its own rows (the helper's address for tile 0 may wrap) */
			/* one token: one lane each (memory bandwidth); batches: all */
			SPREAD(0, M <= 2 ? 1 : E->nla, 0u, w->split, w->va);
			SPREAD(E->nla, M <= 2 ? 1 : E->nl - E->nla, w->split, w->ntiles, w->va2 - w->split * tb);
		} else {
			/* one token is limited by memory bandwidth: 2 lanes are best; batches by compute: all */
			int nl = M <= 2 && E->nla > 2 ? 2 : E->nla;
			while (nl > 1 && (int)w->ntiles < nl * 8) nl--;     /* small matrices: fewer lanes */
			SPREAD(0, nl, 0u, w->ntiles, w->va);
		}
		#undef SPREAD
		for (int j = 0; j < nj; j++) lane_post(&E->lanes[lane[j]], CMD_MATMUL, &jobs[j]);
		for (int j = 0; j < nj; j++) {
			double b = 0;
			int ri = lane_wait(&E->lanes[lane[j]], &b);
			if (ri) r = ri;
			if (b > busy) busy = b;
			E->st.lane_busy[lane[j]] += b; E->st.lane_calls[lane[j]]++;
		}
		E->st.calls += nj;
	}
	double t1 = now();
	E->st.dsp_wall += t1 - t0; E->st.dsp_busy += busy;
	if (r) return r;
	for (uint32_t t = 0; t < w->ntiles; t++)
		for (int m = 0; m < M; m++) {
			const int32_t *yt = E->y + ((size_t)t * M + m) * 32;
			const float s = E->T[m] * (float)ACC_TO_FLOAT;
			float *o = y + (size_t)m * ldy + t * 32;
			const float *rs = w->rs + t * 32;
			const uint32_t nr = w->n - t * 32 < 32 ? w->n - t * 32 : 32;
			for (uint32_t i = 0; i < nr; i++) o[i] = yt[i] * rs[i] * s;
		}
	E->st.cpu_mm += now() - t1;
	return 0;
}

/* one row of a quantized matrix as floats (the embedding lookup) */
static void qmat_row(const struct qmat *w, uint32_t r, float *out)
{
	const uint32_t t = r / 32, i = r % 32, nbp = w->nblk / 2;
	for (uint32_t bp = 0; bp < nbp; bp++) {
		const uint8_t *pp = w->cpu + ((size_t)t * nbp + bp) * PAIR_BYTES;
		uint32_t sw; memcpy(&sw, pp + 16 * 128 + 4 * i, 4);
		for (int h = 0; h < 2; h++) {
			float s = w->rs[r] * (h ? sw >> 16 : sw & 0xffff) / 65535.0f;
			for (int j = 0; j < 8; j++)
				for (int k = 0; k < 4; k++) {
					uint8_t v = pp[(h * 8 + j) * 128 + 4 * i + k];
					float *o = out + bp * 128 + h * 64 + 8 * j;
					o[k] = s * ((v & 15) - 8);
					o[4 + k] = s * ((v >> 4) - 8);
				}
		}
	}
}

/* ---------------- the model ---------------- */

struct cl_config {
	int32_t hidden, layers, heads, kv_heads, head_dim, inter, vocab, ctx;
	int32_t qk_norm, qkv_bias, tied, lanes, threads, pad;
	float eps, theta;
	/* hybrid models (Qwen3.5): 0 in the others */
	int32_t rot_dim;          /* RoPE on the first rot_dim of each head (0: all) */
	int32_t attn_gate;        /* full attention: q_proj also gives a sigmoid gate for the output */
	int32_t lin_kh, lin_vh, lin_kd, lin_vd, conv_k, pad2;   /* Gated DeltaNet layers */
};

enum { T_EMBED, T_LMHEAD, T_FINAL_NORM, T_ATTN_NORM, T_FFN_NORM, T_QKV, T_QKV_BIAS, T_Q_NORM, T_K_NORM,
       T_O, T_GU, T_DOWN,
       T_LIN_IN,     /* q4: in_proj_qkv then in_proj_z */
       T_LIN_AB,     /* f32 [2 * lin_vh][hidden]: in_proj_b then in_proj_a */
       T_CONV,       /* f32 [conv_dim][conv_k] */
       T_LIN_PAR,    /* f32 [lin_vh]: -exp(A_log), then [lin_vh]: dt_bias */
       T_LIN_NORM,   /* f32 [lin_vd]: the gated RMSNorm (plain weight) */
       T_COUNT };

struct cl_tensor {
	int32_t kind, layer;
	uint64_t offset, size;    /* q4: the weight stream; f32: the data */
	uint64_t offset2;         /* q4: row scales (n floats) */
	int32_t n, k;
};

struct layer {
	float *attn_norm, *ffn_norm, *qkv_bias, *q_norm, *k_norm;
	struct qmat qkv, o, gu, down;
	int kv;                                   /* full attention: its slot in the KV cache */
	struct qmat lin;                          /* Gated DeltaNet */
	float *lin_ab, *conv_w, *lin_par, *lin_norm;
	float *S, *cst;                           /* its state: [vh][kd][vd] and [conv_k - 1][conv_dim] */
};

struct chunk { void *p; size_t len; uint64_t va; };

struct model {
	struct cl_config c;
	struct layer *L;
	struct qmat embed, lmhead;
	float *final_norm;
	struct chunk chunks[64]; int nchunks;
	void *emap; size_t emap_len;              /* an untied embedding, read from the file (not on the DSP) */
	__fp16 *kc, *vc;          /* [kv slot][kv_head][ctx][head_dim]: each head's positions are contiguous */
	float *rope_cos, *rope_sin; /* [ctx][rot_dim / 2] */
	float *x, *xn, *qkv, *att, *gu, *act, *tmp, *scores, *ab;
	int nkv, nlin, rd, fstride, lstride;      /* KV slots, DeltaNet layers, RoPE dims, row widths */
	float *state, *snap; size_t state_len;    /* every DeltaNet state, and one saved copy */
	int state_pos, snap_pos;                  /* the position the state (copy) belongs to; -1: none */
	struct engine E;
	double t_attn, t_other, t_prep;
};

static int fail(char *err, int errlen, const char *fmt, ...)
{
	va_list ap; va_start(ap, fmt); vsnprintf(err, errlen, fmt, ap); va_end(ap);
	return -1;
}

static int read_at(int fd, void *dst, size_t len, uint64_t off)
{
	uint8_t *p = dst;
	while (len) {
		ssize_t r = pread(fd, p, len > (1u << 30) ? (1u << 30) : len, off);
		if (r <= 0) return -1;
		p += r; len -= r; off += r;
	}
	return 0;
}

static float *load_f32(int fd, const struct cl_tensor *t)
{
	float *p = malloc(t->size);
	if (p && read_at(fd, p, t->size, t->offset)) { free(p); p = 0; }
	return p;
}

void cl_free(void *mp);

static struct qmat *qslot(struct model *m, const struct cl_tensor *t)
{
	struct layer *ly = (t->layer >= 0 && t->layer < m->c.layers) ? &m->L[t->layer] : 0;
	if (t->kind == T_EMBED) return &m->embed;
	if (t->kind == T_LMHEAD) return &m->lmhead;
	if (!ly) return 0;
	switch (t->kind) {
	case T_QKV: return &ly->qkv;
	case T_O: return &ly->o;
	case T_GU: return &ly->gu;
	case T_DOWN: return &ly->down;
	case T_LIN_IN: return &ly->lin;
	}
	return 0;
}

/* the parts of the q4 streams this process holds */
struct part { size_t size; uint64_t off; };

/* read parts into DSP-shared chunks (up to CHUNK_MAX each) and map them into this process's DSP
 * session: va[i] (and cpu[i], if given) for each part */
static int load_parts(int fd, int nt, const struct part *pt, struct chunk *ch, int *nch, uint32_t *va,
                      const uint8_t **cpu, char *err, int errlen)
{
	size_t need[64] = {0}, used = CHUNK_MAX + 1;
	int ci = -1, *where = calloc(nt, sizeof *where), r = -1;
	for (int i = 0; i < nt; i++) {
		where[i] = -1;
		if (!pt[i].size) continue;
		size_t sz = (pt[i].size + 4095) & ~(size_t)4095;
		if (used + sz > CHUNK_MAX) { if (++ci >= 64) { fail(err, errlen, "model too large"); goto out; } used = 0; }
		where[i] = ci; need[ci] += sz; used += sz;
	}
	*nch = ci + 1;
	for (int i = 0; i < *nch; i++) {
		ch[i].len = need[i];
		ch[i].p = use_cpu ? aligned_alloc(4096, ch[i].len) : rpcmem_alloc(RPCMEM_HEAP_ID_SYSTEM, RPCMEM_DEFAULT_FLAGS, (int)ch[i].len);
		if (!ch[i].p) { fail(err, errlen, "cannot allocate %zu MB of DSP-shared memory", ch[i].len >> 20); goto out; }
		need[i] = 0;   /* now: fill offset */
	}
	for (int i = 0; i < nt; i++) {
		if (where[i] < 0) continue;
		const size_t off = need[where[i]];
		need[where[i]] += (pt[i].size + 4095) & ~(size_t)4095;
		uint8_t *dst = (uint8_t *)ch[where[i]].p + off;
		if (read_at(fd, dst, pt[i].size, pt[i].off)) { fail(err, errlen, "cannot read tensor %d", i); goto out; }
		if (cpu) cpu[i] = dst;
		va[i] = (uint32_t)off;   /* relative until mapped */
	}
	for (int i = 0; i < *nch && !use_cpu; i++) {
		int rr = remote_mmap64(rpcmem_to_fd(ch[i].p), 0 /* FASTRPC_MAP_STATIC */, (uintptr_t)ch[i].p, ch[i].len, &ch[i].va);
		if (rr) { ch[i].va = 0; fail(err, errlen, "cannot map %zu MB into the DSP (0x%x): the model is too large, or killed "
		          "programs left mappings behind (restart the DSP, see README)", ch[i].len >> 20, rr); goto out; }
	}
	for (int i = 0; i < nt; i++)
		if (where[i] >= 0) va[i] += (uint32_t)ch[where[i]].va;
	r = 0;
out:
	free(where);
	return r;
}

static void free_chunks(struct chunk *ch, int n)
{
	for (int i = 0; i < n; i++) {
		if (ch[i].va) remote_munmap64(ch[i].va, ch[i].len);
		if (ch[i].p) { if (use_cpu) free(ch[i].p); else rpcmem_free(ch[i].p); }
		ch[i].va = 0; ch[i].p = 0;
	}
}

/* the helper process (two DSP processes): its own DSP session, the second part of every split
 * matrix, and nlb lanes; it never returns */
static void helper_main(struct model *m, int fd, int nt, const struct part *pb, int nlb)
{
	struct engine *E = &m->E;
	struct ctl *k = E->ctl;
	char err[200] = "";
	struct chunk ch[64] = {{0}}; int nch = 0;
	uint32_t *va = calloc(nt, sizeof *va);
	prctl(PR_SET_PDEATHSIG, SIGKILL);
	if (getppid() == 1) _exit(1);
	if (dsp_open(err, sizeof err)) goto bad;
	if (remote_mmap64(E->shm_fd, 0, (uintptr_t)E->shm, E->shm_len, &E->shm_va)) { snprintf(err, sizeof err, "cannot map the shared buffers"); goto bad; }
	k->child_shm_va = E->shm_va;
	if (load_parts(fd, nt, pb, ch, &nch, va, 0, err, sizeof err)) goto bad;
	for (int i = 0; i < nt; i++) k->va2[i] = va[i];
	for (int j = 0; j < nlb; j++) {
		struct lane *ln = &E->lanes[E->nla + j];
		lane_setup(E, E->nla + j, E->shm_va, 1);
		pthread_create(&ln->th, 0, lane_server, ln); ln->started = 1;
	}
	__atomic_store_n(&k->child_state, 1, __ATOMIC_RELEASE);
	for (int j = 0; j < nlb; j++) pthread_join(E->lanes[E->nla + j].th, 0);
	free_chunks(ch, nch);
	remote_munmap64(E->shm_va, E->shm_len);
	_exit(0);
bad:
	snprintf(k->child_err, sizeof k->child_err, "%s", err[0] ? err : "failed");
	__atomic_store_n(&k->child_state, -1, __ATOMIC_RELEASE);
	free_chunks(ch, nch);
	_exit(1);
}

/* row widths and buffer sizes, from the configuration alone */
static void model_dims(struct model *m, size_t *kmax_out, size_t *ymax_out)
{
	const struct cl_config *c = &m->c;
	const int hd = c->head_dim, kvd = c->kv_heads * hd, qd = c->heads * hd, H = c->hidden;
	const int lkd = c->lin_kh * c->lin_kd, lvd = c->lin_vh * c->lin_vd, cd = 2 * lkd + lvd;
	m->rd = c->rot_dim > 0 && c->rot_dim <= hd ? c->rot_dim : hd;
	m->fstride = qd + 2 * kvd + (c->attn_gate ? qd : 0);
	m->lstride = cd + lvd;
	size_t kmax = H > c->inter ? H : c->inter;
	if ((size_t)qd > kmax) kmax = qd;
	if ((size_t)lvd > kmax) kmax = lvd;
	const size_t rowmax = m->fstride > m->lstride ? m->fstride : m->lstride;
	size_t nmax = 2 * (size_t)c->inter;           /* widest product for MAX_M tokens (rounded to tiles) */
	if (rowmax > nmax) nmax = rowmax;
	if ((size_t)H > nmax) nmax = H;
	size_t ymax = ((nmax + 31) & ~31ul) * MAX_M, yhead = ((size_t)c->vocab + 31) & ~31ul;   /* lm head: 1 token */
	if (yhead > ymax) ymax = yhead;
	*kmax_out = kmax; *ymax_out = ymax;
}

void *cl_load(const char *path, const struct cl_config *cfg, const struct cl_tensor *tens, int nt, char *err, int errlen)
{
	const char *ecpu = getenv("CDSP_LLM_CPU");
	use_cpu = ecpu && *ecpu && *ecpu != '0';
	int fd = open(path, O_RDONLY);
	if (fd < 0) { fail(err, errlen, "%s: %s", path, strerror(errno)); return 0; }
	struct model *m = calloc(1, sizeof *m);
	m->c = *cfg;
	struct cl_config *c = &m->c;
	m->L = calloc(c->layers, sizeof *m->L);
	m->E.shm_fd = -1;
	struct part *pa = calloc(nt, sizeof *pa), *pb = calloc(nt, sizeof *pb);
	uint32_t *va = calloc(nt, sizeof *va);
	const uint8_t **cpu = calloc(nt, sizeof *cpu);
	int lanes = c->lanes < 1 ? 1 : c->lanes > 8 ? 8 : c->lanes, nlb = 0, nproc = 1;
	if (nt > 1024) { fail(err, errlen, "too many tensors"); goto bad; }

	/* which q4 streams the DSP needs (an untied embedding stays on the CPU: one row per token) */
	size_t dsp_bytes = 0;
	for (int i = 0; i < nt; i++) {
		const struct cl_tensor *t = &tens[i];
		if (!t->offset2) continue;
		struct qmat *q = qslot(m, t);
		if (!q || t->k % 128 || t->n <= 0) { fail(err, errlen, "bad q4 tensor %d (kind %d)", i, t->kind); goto bad; }
		if ((uint64_t)((t->n + 31) / 32) * (t->k / 128) * PAIR_BYTES != t->size) { fail(err, errlen, "tensor %d: size mismatch", i); goto bad; }
		if (!(t->kind == T_EMBED && !c->tied)) dsp_bytes += t->size;
	}
	const char *ep = getenv("CDSP_LLM_PROCS"), *er = getenv("CDSP_LLM_RPC");
	nproc = ep && *ep ? atoi(ep) : dsp_bytes > PROC_BYTES ? 2 : 1;
	if (nproc != 2 || use_cpu || (er && *er && *er != '0')) nproc = 1;
	const char *es = getenv("CDSP_LLM_SPLIT");     /* percent of each matrix's rows in this process */
	const int split_pct = es && atoi(es) > 0 && atoi(es) <= 100 ? atoi(es) : 50;
	if (nproc == 2 && dsp_h) { fail(err, errlen, "two DSP processes need a program that has not used the DSP yet"); goto bad; }
	/* split: the first half of each matrix's tiles here, the rest in the helper (a tied embedding,
	 * which the CPU also reads row by row, stays here whole; the helper has a copy of its second half) */
	for (int i = 0; i < nt; i++) {
		const struct cl_tensor *t = &tens[i];
		if (!t->offset2 || (t->kind == T_EMBED && !c->tied)) continue;
		const uint32_t ntl = (t->n + 31) / 32, tb = (t->k / 128) * PAIR_BYTES;
		uint32_t sp = nproc == 2 && ntl >= 2 ? (uint32_t)((uint64_t)ntl * split_pct / 100) : ntl;
		if (sp < 1) sp = 1;
		qslot(m, t)->split = sp;
		pa[i] = (struct part){ (size_t)(t->kind == T_EMBED ? ntl : sp) * tb, t->offset };
		pb[i] = (struct part){ (size_t)(ntl - sp) * tb, t->offset + (uint64_t)sp * tb };
	}
	size_t kmax, ymax;
	model_dims(m, &kmax, &ymax);
	engine_layout(&m->E, kmax, ymax);
	m->E.nproc = nproc;
	if (!(m->E.ctl = ctl_new())) { fail(err, errlen, "out of memory"); goto bad; }
	if (nproc == 2) {
		if (lanes < 2) lanes = 2;
		m->E.nla = lanes / 2; nlb = lanes - m->E.nla;
		if (dmabuf_alloc(m->E.shm_len, &m->E.shm_fd, &m->E.shm)) { fail(err, errlen, "cannot allocate the shared buffers"); goto bad; }
		memset(m->E.shm, 0, m->E.shm_len);
		pid_t pid = fork();
		if (pid < 0) { fail(err, errlen, "fork: %s", strerror(errno)); goto bad; }
		if (pid == 0) helper_main(m, fd, nt, pb, nlb);
		m->E.child = pid;
	}
	if (dsp_open(err, errlen)) goto bad;
	if (load_parts(fd, nt, pa, m->chunks, &m->nchunks, va, cpu, err, errlen)) goto bad;
	for (int i = 0; i < nt; i++) {
		const struct cl_tensor *t = &tens[i];
		struct layer *ly = (t->layer >= 0 && t->layer < c->layers) ? &m->L[t->layer] : 0;
		if (t->offset2 == 0) {
			float *p = load_f32(fd, t);
			if (!p) { fail(err, errlen, "cannot read tensor %d", i); goto bad; }
			if (!ly && t->kind != T_FINAL_NORM) { free(p); continue; }
			switch (t->kind) {
			case T_FINAL_NORM: m->final_norm = p; break;
			case T_ATTN_NORM: ly->attn_norm = p; break;
			case T_FFN_NORM: ly->ffn_norm = p; break;
			case T_QKV_BIAS: ly->qkv_bias = p; break;
			case T_Q_NORM: ly->q_norm = p; break;
			case T_K_NORM: ly->k_norm = p; break;
			case T_LIN_AB: ly->lin_ab = p; break;
			case T_CONV: ly->conv_w = p; break;
			case T_LIN_PAR: ly->lin_par = p; break;
			case T_LIN_NORM: ly->lin_norm = p; break;
			default: free(p);
			}
			continue;
		}
		struct qmat *q = qslot(m, t);
		q->n = t->n; q->k = t->k; q->ntiles = (t->n + 31) / 32; q->nblk = t->k / 64;
		if (t->kind == T_EMBED && !c->tied) {        /* from the file: the page cache, not locked memory */
			q->split = q->ntiles;
			if (t->offset % 4096 == 0) {
				m->emap = mmap(0, t->size, PROT_READ, MAP_SHARED, fd, t->offset);
				if (m->emap == MAP_FAILED) m->emap = 0;
				else { m->emap_len = t->size; madvise(m->emap, t->size, MADV_RANDOM); }
			}
			if (!m->emap) {
				m->emap = malloc(t->size);
				if (!m->emap || read_at(fd, m->emap, t->size, t->offset)) { fail(err, errlen, "cannot read the embedding"); goto bad; }
			}
			q->cpu = m->emap;
		} else {
			q->cpu = cpu[i]; q->va = va[i];
		}
		q->rs = malloc(sizeof(float) * t->n);
		if (read_at(fd, q->rs, sizeof(float) * t->n, t->offset2)) { fail(err, errlen, "cannot read scales %d", i); goto bad; }
	}
	close(fd); fd = -1;
	if (c->tied) m->lmhead = m->embed;
	const int hd = c->head_dim, kvd = c->kv_heads * hd, qd = c->heads * hd, H = c->hidden;
	const int lkd = c->lin_kh * c->lin_kd, lvd = c->lin_vh * c->lin_vd, cd = 2 * lkd + lvd;
	for (int l = 0; l < c->layers; l++) {
		struct layer *ly = &m->L[l];
		int full = ly->qkv.cpu && (!c->qk_norm || (ly->q_norm && ly->k_norm));
		int lin = ly->lin.cpu && ly->lin_ab && ly->conv_w && ly->lin_par && ly->lin_norm && c->lin_vh > 0 && c->conv_k > 1 &&
		          c->lin_kh > 0 && c->lin_vh % c->lin_kh == 0 && c->lin_vd % 4 == 0 && c->lin_vd <= 256 && H % 4 == 0;
		if (!ly->attn_norm || !ly->ffn_norm || !ly->o.cpu || !ly->gu.cpu || !ly->down.cpu || full == lin) {
			fail(err, errlen, "layer %d is incomplete", l); goto bad;
		}
		if (full) ly->kv = m->nkv++;
		else m->nlin++;
	}
	if (!m->embed.cpu || !m->lmhead.cpu || !m->final_norm) { fail(err, errlen, "model is incomplete"); goto bad; }

	/* KV cache (full-attention layers), DeltaNet state, RoPE tables, scratch */
	m->kc = calloc((size_t)(m->nkv ? m->nkv : 1) * c->ctx * kvd, sizeof(__fp16));
	m->vc = calloc((size_t)(m->nkv ? m->nkv : 1) * c->ctx * kvd, sizeof(__fp16));
	m->rope_cos = malloc(sizeof(float) * c->ctx * m->rd / 2);
	m->rope_sin = malloc(sizeof(float) * c->ctx * m->rd / 2);
	if (!m->kc || !m->vc || !m->rope_cos || !m->rope_sin) { fail(err, errlen, "out of memory for a context of %d", c->ctx); goto bad; }
	for (int p = 0; p < c->ctx; p++)
		for (int i = 0; i < m->rd / 2; i++) {
			double a = p * pow(c->theta, -2.0 * i / m->rd);
			m->rope_cos[p * m->rd / 2 + i] = cos(a); m->rope_sin[p * m->rd / 2 + i] = sin(a);
		}
	m->state_pos = 0; m->snap_pos = -1;
	if (m->nlin) {
		const size_t per = (size_t)c->lin_vh * c->lin_kd * c->lin_vd + (size_t)(c->conv_k - 1) * cd;
		m->state_len = per * m->nlin;
		m->state = calloc(m->state_len, sizeof(float));
		m->snap = malloc(m->state_len * sizeof(float));
		if (!m->state || !m->snap) { fail(err, errlen, "out of memory for the DeltaNet state"); goto bad; }
		for (int l = 0, i = 0; l < c->layers; l++)
			if (m->L[l].lin.cpu) {
				m->L[l].S = m->state + per * i++;
				m->L[l].cst = m->L[l].S + (size_t)c->lin_vh * c->lin_kd * c->lin_vd;
			}
	}
	const size_t rowmax = m->fstride > m->lstride ? m->fstride : m->lstride;
	m->x = malloc(sizeof(float) * MAX_M * H);
	m->xn = malloc(sizeof(float) * MAX_M * kmax);
	m->qkv = malloc(sizeof(float) * MAX_M * rowmax);
	m->att = malloc(sizeof(float) * MAX_M * (qd > lvd ? qd : lvd));
	m->gu = malloc(sizeof(float) * MAX_M * 2 * c->inter);
	m->act = malloc(sizeof(float) * MAX_M * c->inter);
	m->tmp = malloc(sizeof(float) * MAX_M * H);
	m->ab = malloc(sizeof(float) * MAX_M * (2 * c->lin_vh + 1));
	m->scores = malloc(sizeof(float) * (c->threads > 0 ? c->threads : 1) * 4 * c->ctx);
	if (engine_init(&m->E, lanes, err, errlen)) goto bad;
	if (nproc == 2) {
		if (engine_attach_child(&m->E, nlb, err, errlen)) goto bad;
		for (int i = 0; i < nt; i++) {
			struct qmat *q = tens[i].offset2 ? qslot(m, &tens[i]) : 0;
			if (q && q->split < q->ntiles) q->va2 = m->E.ctl->va2[i];
		}
		if (c->tied) m->lmhead = m->embed;
	}
	free(pa); free(pb); free(va); free(cpu);
	return m;
bad:
	if (fd >= 0) close(fd);
	free(pa); free(pb); free(va); free(cpu);
	cl_free(m);
	return 0;
}

void cl_free(void *mp)
{
	struct model *m = mp;
	if (!m) return;
	const char *ev = getenv("CDSP_LLM_STATS");
	if (ev && *ev && *ev != '0')
		for (int i = 0; i < m->E.nl; i++)
			fprintf(stderr, "lane %d (%s): %ld calls, DSP busy %.1f ms\n", i, i < m->E.nla ? "main" : "helper",
			        m->E.st.lane_calls[i], m->E.st.lane_busy[i] * 1e3);
	engine_free(&m->E);
	free_chunks(m->chunks, m->nchunks);
	if (m->emap) { if (m->emap_len) munmap(m->emap, m->emap_len); else free(m->emap); }
	if (m->L)
		for (int l = 0; l < m->c.layers; l++) {
			struct layer *ly = &m->L[l];
			free(ly->attn_norm); free(ly->ffn_norm); free(ly->qkv_bias); free(ly->q_norm); free(ly->k_norm);
			free(ly->lin_ab); free(ly->conv_w); free(ly->lin_par); free(ly->lin_norm);
			free(ly->o.rs); free(ly->qkv.rs); free(ly->gu.rs); free(ly->down.rs); free(ly->lin.rs);
		}
	free(m->final_norm); free(m->embed.rs); if (!m->c.tied) free(m->lmhead.rs);
	free(m->state); free(m->snap); free(m->ab);
	free(m->L); free(m->kc); free(m->vc); free(m->rope_cos); free(m->rope_sin);
	free(m->x); free(m->xn); free(m->qkv); free(m->att); free(m->gu); free(m->act); free(m->tmp); free(m->scores);
	free(m);
}

static void rmsnorm(float *o, const float *x, const float *w, int n, float eps)
{
	float s = 0;
	for (int i = 0; i < n; i++) s += x[i] * x[i];
	s = 1.0f / sqrtf(s / n + eps);
	for (int i = 0; i < n; i++) o[i] = x[i] * s * w[i];
}

/* rotate the first rd values of a head: pairs (i, i + rd/2) */
static void rope(float *v, const float *cs, const float *sn, int rd)
{
	const int h = rd / 2;
	for (int i = 0; i < h; i++) {
		float a = v[i], b = v[i + h];
		v[i] = a * cs[i] - b * sn[i];
		v[i + h] = b * cs[i] + a * sn[i];
	}
}

/* NEON: q (fp32) . k (fp16), and o += w * v (fp16); n is a multiple of 8 */
static inline float dot_f16(const float *q, const __fp16 *k, int n)
{
	float32x4_t a0 = vdupq_n_f32(0), a1 = vdupq_n_f32(0);
	for (int i = 0; i < n; i += 8) {
		float16x8_t kh = vld1q_f16(k + i);
		a0 = vfmaq_f32(a0, vld1q_f32(q + i), vcvt_f32_f16(vget_low_f16(kh)));
		a1 = vfmaq_f32(a1, vld1q_f32(q + i + 4), vcvt_high_f32_f16(kh));
	}
	return vaddvq_f32(vaddq_f32(a0, a1));
}

static inline void axpy_f16(float *o, float w, const __fp16 *v, int n)
{
	const float32x4_t wv = vdupq_n_f32(w);
	for (int i = 0; i < n; i += 8) {
		float16x8_t vh = vld1q_f16(v + i);
		vst1q_f32(o + i, vfmaq_f32(vld1q_f32(o + i), wv, vcvt_f32_f16(vget_low_f16(vh))));
		vst1q_f32(o + i + 4, vfmaq_f32(vld1q_f32(o + i + 4), wv, vcvt_high_f32_f16(vh)));
	}
}

struct att_job { struct model *m; int l, n, pos, h0, h1; float *sc; };

static void *attend(void *arg)
{
	struct att_job *j = arg;
	struct model *m = j->m; const struct cl_config *c = &m->c;
	const int hd = c->head_dim, kvd = c->kv_heads * hd, qd = c->heads * hd, grp = c->heads / c->kv_heads;
	const float scale = 1.0f / sqrtf(hd);
	const size_t slot = (size_t)m->L[j->l].kv * c->ctx * kvd;
	const __fp16 *kc = m->kc + slot, *vc = m->vc + slot;
	for (int t = 0; t < j->n; t++) {
		const int len = j->pos + t + 1;
		for (int h = j->h0; h < j->h1; h++) {
			const float *q = m->qkv + (size_t)t * m->fstride + h * hd;
			const int kh = h / grp;
			float mx = -INFINITY;
			for (int p = 0; p < len; p++) {
				const float s = dot_f16(q, kc + ((size_t)kh * c->ctx + p) * hd, hd) * scale;
				j->sc[p] = s; if (s > mx) mx = s;
			}
			float sum = 0;
			for (int p = 0; p < len; p++) { j->sc[p] = expf(j->sc[p] - mx); sum += j->sc[p]; }
			float *o = m->att + (size_t)t * qd + h * hd;
			for (int i = 0; i < hd; i++) o[i] = 0;
			const float inv = 1.0f / sum;
			for (int p = 0; p < len; p++) axpy_f16(o, j->sc[p] * inv, vc + ((size_t)kh * c->ctx + p) * hd, hd);
		}
	}
	return 0;
}

/* ---------------- Gated DeltaNet (Qwen3.5 linear attention) ----------------
 * Per value head, a state S[kd][vd]; per token, with q and k L2-normalized (q also / sqrt(kd)):
 *   S = decay * S;  delta = beta * (v - S^T k);  S += k delta^T;  o = S^T q
 * computed as one read pass (S^T k, S^T q of the old state) and one update pass:
 *   o = decay * S^T q + delta * (k . q) */
static void delta_head(float *S, const float *q, const float *k, const float *v, float decay, float beta,
                       float *o, int kd, int vd)
{
	float sk[256], sq[256], delta[256];
	for (int i = 0; i < vd; i++) sk[i] = sq[i] = 0;
	for (int a = 0; a < kd; a++) {
		const float *row = S + (size_t)a * vd;
		const float32x4_t ka = vdupq_n_f32(k[a]), qa = vdupq_n_f32(q[a]);
		for (int i = 0; i < vd; i += 4) {
			float32x4_t r = vld1q_f32(row + i);
			vst1q_f32(sk + i, vfmaq_f32(vld1q_f32(sk + i), r, ka));
			vst1q_f32(sq + i, vfmaq_f32(vld1q_f32(sq + i), r, qa));
		}
	}
	float kq = 0;
	for (int a = 0; a < kd; a++) kq += k[a] * q[a];
	for (int i = 0; i < vd; i++) {
		delta[i] = beta * (v[i] - decay * sk[i]);
		o[i] = decay * sq[i] + delta[i] * kq;
	}
	const float32x4_t dv = vdupq_n_f32(decay);
	for (int a = 0; a < kd; a++) {
		float *row = S + (size_t)a * vd;
		const float32x4_t ka = vdupq_n_f32(k[a]);
		for (int i = 0; i < vd; i += 4)
			vst1q_f32(row + i, vfmaq_f32(vmulq_f32(vld1q_f32(row + i), dv), vld1q_f32(delta + i), ka));
	}
}

struct lin_job { struct model *m; struct layer *ly; int n, h0, h1; };

/* the recurrence for heads h0..h1-1 over all n tokens (the heads are independent) */
static void *lin_heads(void *arg)
{
	struct lin_job *j = arg;
	struct model *m = j->m; const struct cl_config *c = &m->c;
	const int kd = c->lin_kd, vd = c->lin_vd, lkd = c->lin_kh * kd, rep = c->lin_vh / c->lin_kh;
	for (int t = 0; t < j->n; t++) {
		const float *row = m->qkv + (size_t)t * m->lstride, *ab = m->ab + (size_t)t * 2 * c->lin_vh;
		for (int h = j->h0; h < j->h1; h++) {
			const int kh = h / rep;
			const float b = ab[h], a = ab[c->lin_vh + h] + j->ly->lin_par[c->lin_vh + h];
			const float sp = a > 20 ? a : log1pf(expf(a));                 /* softplus */
			const float decay = expf(j->ly->lin_par[h] * sp), beta = 1.0f / (1.0f + expf(-b));
			delta_head(j->ly->S + (size_t)h * kd * vd, row + kh * kd, row + lkd + kh * kd, row + 2 * lkd + h * vd,
			           decay, beta, m->att + (size_t)t * c->lin_vh * vd + h * vd, kd, vd);
		}
	}
	return 0;
}

static void l2norm(float *v, int n, float scale)
{
	float s = 0;
	for (int i = 0; i < n; i++) s += v[i] * v[i];
	s = scale / sqrtf(s + 1e-6f);
	for (int i = 0; i < n; i++) v[i] *= s;
}

/* the token mixer of a DeltaNet layer: m->xn (normalized input) -> m->att (lin_vh * lin_vd per token) */
static int linear_attention(struct model *m, struct layer *ly, int n)
{
	const struct cl_config *c = &m->c;
	const int H = c->hidden, kd = c->lin_kd, vd = c->lin_vd, lkd = c->lin_kh * kd, lvd = c->lin_vh * vd;
	const int cd = 2 * lkd + lvd, ck = c->conv_k, nab = 2 * c->lin_vh;
	int r;
	if ((r = qmat_mul(&m->E, &ly->lin, n, m->xn, m->qkv, m->lstride))) return r;
	double ta = now();
	for (int t = 0; t < n; t++) {
		const float *x = m->xn + (size_t)t * H;
		float *ab = m->ab + (size_t)t * nab;
		for (int i = 0; i < nab; i++) {               /* b and a: small, kept in floats */
			const float *w = ly->lin_ab + (size_t)i * H;
			float32x4_t acc = vdupq_n_f32(0);
			for (int e = 0; e < H; e += 4) acc = vfmaq_f32(acc, vld1q_f32(w + e), vld1q_f32(x + e));
			ab[i] = vaddvq_f32(acc);
		}
		float *row = m->qkv + (size_t)t * m->lstride;
		for (int ch = 0; ch < cd; ch++) {            /* causal depthwise conv over the last ck inputs, then SiLU */
			const float *w = ly->conv_w + (size_t)ch * ck;
			float y = w[ck - 1] * row[ch];
			for (int i = 0; i < ck - 1; i++) y += w[i] * ly->cst[(size_t)i * cd + ch];
			for (int i = 0; i < ck - 2; i++) ly->cst[(size_t)i * cd + ch] = ly->cst[(size_t)(i + 1) * cd + ch];
			ly->cst[(size_t)(ck - 2) * cd + ch] = row[ch];
			row[ch] = y / (1.0f + expf(-y));
		}
		for (int h = 0; h < c->lin_kh; h++) {
			l2norm(row + h * kd, kd, 1.0f / sqrtf(kd));
			l2norm(row + lkd + h * kd, kd, 1.0f);
		}
	}
	int nth = c->threads > 0 ? c->threads : 1;
	if (nth > c->lin_vh) nth = c->lin_vh;
	pthread_t th[16]; struct lin_job jobs[16];
	for (int i = 0; i < nth; i++) {
		jobs[i] = (struct lin_job){ m, ly, n, c->lin_vh * i / nth, c->lin_vh * (i + 1) / nth };
		if (i) pthread_create(&th[i], 0, lin_heads, &jobs[i]);
	}
	lin_heads(&jobs[0]);
	for (int i = 1; i < nth; i++) pthread_join(th[i], 0);
	for (int t = 0; t < n; t++)                       /* gated RMSNorm per head: norm(o) * w * silu(z) */
		for (int h = 0; h < c->lin_vh; h++) {
			float *o = m->att + (size_t)t * lvd + h * vd;
			const float *z = m->qkv + (size_t)t * m->lstride + cd + h * vd;
			rmsnorm(o, o, ly->lin_norm, vd, c->eps);
			for (int i = 0; i < vd; i++) o[i] *= z[i] / (1.0f + expf(-z[i]));
		}
	m->t_attn += now() - ta;
	return 0;
}

/* n tokens at positions pos..pos+n-1 (n <= MAX_M); logits of the last one (if logits) */
static int forward_chunk(struct model *m, const int32_t *tok, int n, int pos, float *logits)
{
	const struct cl_config *c = &m->c;
	const int H = c->hidden, hd = c->head_dim, kvd = c->kv_heads * hd, qd = c->heads * hd, I = c->inter;
	const int qkvd = m->fstride, rd = m->rd;
	int r;
	double t0 = now();
	for (int t = 0; t < n; t++) qmat_row(&m->embed, tok[t], m->x + (size_t)t * H);
	for (int l = 0; l < c->layers; l++) {
		struct layer *ly = &m->L[l];
		for (int t = 0; t < n; t++) rmsnorm(m->xn + (size_t)t * H, m->x + (size_t)t * H, ly->attn_norm, H, c->eps);
		if (ly->lin.cpu) {
			if ((r = linear_attention(m, ly, n))) return r;
			if ((r = qmat_mul(&m->E, &ly->o, n, m->att, m->tmp, H))) return r;
			goto ffn;
		}
		if ((r = qmat_mul(&m->E, &ly->qkv, n, m->xn, m->qkv, qkvd))) return r;
		double ta = now();
		for (int t = 0; t < n; t++) {
			float *v = m->qkv + (size_t)t * qkvd;
			const int p = pos + t;
			if (ly->qkv_bias) for (int i = 0; i < qkvd; i++) v[i] += ly->qkv_bias[i];
			for (int h = 0; h < c->heads + c->kv_heads; h++) {
				float *hv = v + h * hd;
				if (c->qk_norm) rmsnorm(hv, hv, h < c->heads ? ly->q_norm : ly->k_norm, hd, c->eps);
				rope(hv, m->rope_cos + (size_t)p * rd / 2, m->rope_sin + (size_t)p * rd / 2, rd);
			}
			for (int kh = 0; kh < c->kv_heads; kh++) {
				size_t o = (((size_t)ly->kv * c->kv_heads + kh) * c->ctx + p) * hd;
				for (int i = 0; i < hd; i++) { m->kc[o + i] = v[qd + kh * hd + i]; m->vc[o + i] = v[qd + kvd + kh * hd + i]; }
			}
		}
		double tb = now(); m->t_prep += tb - ta;
		int nth = c->threads > 0 ? c->threads : 1;
		if (nth > c->heads) nth = c->heads;
		if ((long)n * (pos + n) * c->heads < 16384) nth = 1;    /* short contexts: threads cost more than they save */
		pthread_t th[16]; struct att_job jobs[16];
		for (int i = 0; i < nth; i++) {
			jobs[i] = (struct att_job){ m, l, n, pos, c->heads * i / nth, c->heads * (i + 1) / nth, m->scores + (size_t)i * 4 * c->ctx };
			if (i) pthread_create(&th[i], 0, attend, &jobs[i]);
		}
		attend(&jobs[0]);
		for (int i = 1; i < nth; i++) pthread_join(th[i], 0);
		if (c->attn_gate)                                /* output gate: att *= sigmoid(gate) */
			for (int t = 0; t < n; t++) {
				float *o = m->att + (size_t)t * qd;
				const float *g = m->qkv + (size_t)t * qkvd + qd + 2 * kvd;
				for (int i = 0; i < qd; i++) o[i] /= 1.0f + expf(-g[i]);
			}
		m->t_attn += now() - ta;
		if ((r = qmat_mul(&m->E, &ly->o, n, m->att, m->tmp, H))) return r;
	ffn:
		for (size_t i = 0; i < (size_t)n * H; i++) m->x[i] += m->tmp[i];
		for (int t = 0; t < n; t++) rmsnorm(m->xn + (size_t)t * H, m->x + (size_t)t * H, ly->ffn_norm, H, c->eps);
		if ((r = qmat_mul(&m->E, &ly->gu, n, m->xn, m->gu, 2 * I))) return r;
		for (int t = 0; t < n; t++) {
			const float *g = m->gu + (size_t)t * 2 * I, *u = g + I;
			float *a = m->act + (size_t)t * I;
			for (int i = 0; i < I; i++) a[i] = g[i] / (1.0f + expf(-g[i])) * u[i];
		}
		if ((r = qmat_mul(&m->E, &ly->down, n, m->act, m->tmp, H))) return r;
		for (size_t i = 0; i < (size_t)n * H; i++) m->x[i] += m->tmp[i];
	}
	if (logits) {
		rmsnorm(m->xn, m->x + (size_t)(n - 1) * H, m->final_norm, H, c->eps);
		if ((r = qmat_mul(&m->E, &m->lmhead, 1, m->xn, logits, c->vocab))) return r;
	}
	m->t_other += now() - t0;
	return 0;
}

/* Feed n tokens starting at position pos; writes the last token's logits (vocab floats). */
int cl_forward(void *mp, const int32_t *tok, int n, int pos, float *logits)
{
	struct model *m = mp;
	if (pos < 0 || n < 1 || pos + n > m->c.ctx) return -2;
	if (m->nlin && pos != m->state_pos) {            /* a recurrent state cannot rewind: start over, or the saved copy */
		if (pos == 0) memset(m->state, 0, m->state_len * sizeof(float));
		else if (pos == m->snap_pos) memcpy(m->state, m->snap, m->state_len * sizeof(float));
		else return -3;
		m->state_pos = pos;
	}
	for (int i = 0; i < n; i += MAX_M) {
		int k = n - i < MAX_M ? n - i : MAX_M;
		m->state_pos = -1;                            /* invalid if this fails half way */
		int r = forward_chunk(m, tok + i, k, pos + i, i + k == n ? logits : 0);
		if (r) return r;
		m->state_pos = pos + i + k;
	}
	return 0;
}

/* Recurrent models (Qwen3.5): save the state at the current position, so that a later
 * cl_forward can start from here again (e.g. the next chat turn after the last prompt).
 * Returns the saved position, or -1 for models without a recurrent state. */
int cl_snapshot(void *mp)
{
	struct model *m = mp;
	if (!m->nlin || m->state_pos < 0) return -1;
	memcpy(m->snap, m->state, m->state_len * sizeof(float));
	return m->snap_pos = m->state_pos;
}

/* timing: [0] DSP call wall time, [1] DSP busy time, [2] calls, [3] attention (with [6]), [4] total,
 * [5] result scaling, [6] attention preparation (bias, qk-norm, RoPE, KV cache) */
void cl_stats(void *mp, double *out)
{
	struct model *m = mp;
	out[0] = m->E.st.dsp_wall; out[1] = m->E.st.dsp_busy; out[2] = m->E.st.calls;
	out[3] = m->t_attn; out[4] = m->t_other; out[5] = m->E.st.cpu_mm; out[6] = m->t_prep;
}

int cl_uses_cpu(void) { return use_cpu; }

#ifdef CL_TEST
/* Self-test: a random matrix, quantized like cdsp-qwen does, against the CPU integer path and floats. */
int main(int argc, char **argv)
{
	int N = argc > 1 ? atoi(argv[1]) : 6144, K = argc > 2 ? atoi(argv[2]) : 2048, M = argc > 3 ? atoi(argv[3]) : 1;
	int lanes = argc > 4 ? atoi(argv[4]) : 1, reps = argc > 5 ? atoi(argv[5]) : 20;
	char err[256];
	if (dsp_open(err, sizeof err)) { fprintf(stderr, "%s\n", err); return 1; }
	struct qmat w = { N, K, (N + 31) / 32, K / 64, 0, 0, 0 };
	size_t sz = (size_t)w.ntiles * (w.nblk / 2) * PAIR_BYTES;
	uint8_t *buf = use_cpu ? aligned_alloc(4096, (sz + 4095) & ~4095ul) : rpcmem_alloc(RPCMEM_HEAP_ID_SYSTEM, RPCMEM_DEFAULT_FLAGS, (int)sz);
	float *W = malloc(sizeof(float) * N * K), *X = malloc(sizeof(float) * M * K), *Y = malloc(sizeof(float) * M * N);
	w.rs = malloc(sizeof(float) * N);
	srand(7);
	for (size_t i = 0; i < (size_t)N * K; i++) W[i] = ((rand() / (float)RAND_MAX) - 0.5f) * (1 + (i % 613) / 200.0f);
	for (size_t i = 0; i < (size_t)M * K; i++) X[i] = ((rand() / (float)RAND_MAX) - 0.5f) * ((i % 97) == 3 ? 20 : 1);
	uint8_t *Q = malloc((size_t)N * K); uint16_t *sig = malloc(sizeof(uint16_t) * N * w.nblk);
	for (int r = 0; r < N; r++) {
		float sb[1024], S = 0;
		for (uint32_t b = 0; b < w.nblk; b++) {
			float a = 0; for (int i = 0; i < 64; i++) a = fmaxf(a, fabsf(W[(size_t)r * K + b * 64 + i]));
			sb[b] = a / 7.5f; S = fmaxf(S, sb[b]);
		}
		w.rs[r] = S;
		for (uint32_t b = 0; b < w.nblk; b++) {
			sig[r * w.nblk + b] = S > 0 ? (uint16_t)lrintf(sb[b] / S * 65535) : 0;
			float s = S * sig[r * w.nblk + b] / 65535;
			for (int i = 0; i < 64; i++) {
				int q = s > 0 ? (int)lrintf(W[(size_t)r * K + b * 64 + i] / s) : 0;
				Q[(size_t)r * K + b * 64 + i] = (q < -8 ? -8 : q > 7 ? 7 : q) + 8;
			}
		}
	}
	uint8_t *p = buf;
	for (uint32_t t = 0; t < w.ntiles; t++)
		for (uint32_t bp = 0; bp < w.nblk / 2; bp++) {
			for (int j = 0; j < 16; j++, p += 128)
				for (int i = 0; i < 32; i++)
					for (int k = 0; k < 4; k++) {
						const uint8_t *q = Q + (size_t)(t * 32 + i) * K + bp * 128 + (j / 8) * 64 + 8 * (j % 8);
						p[4 * i + k] = q[k] | q[4 + k] << 4;
					}
			for (int i = 0; i < 32; i++) {
				uint32_t v = sig[(t * 32 + i) * w.nblk + 2 * bp] | (uint32_t)sig[(t * 32 + i) * w.nblk + 2 * bp + 1] << 16;
				memcpy(p + 4 * i, &v, 4);
			}
			memset(p + 128, 0, 0);
			p += 128;
		}
	w.cpu = buf;
	uint64_t va = 0;
	if (!use_cpu && remote_mmap64(rpcmem_to_fd(buf), 0, (uintptr_t)buf, sz, &va)) { fprintf(stderr, "mmap failed\n"); return 1; }
	w.va = va;
	static struct engine E;
	w.split = w.ntiles;
	E.shm_fd = -1;
	if (M <= MAX_M) { engine_layout(&E, K, (size_t)M * w.ntiles * 32); E.ctl = ctl_new(); }
	if (M > MAX_M || !E.ctl || engine_init(&E, lanes, err, sizeof err)) { fprintf(stderr, "engine: %s\n", err); return 1; }
	int r = qmat_mul(&E, &w, M, X, Y, N);
	if (r) { fprintf(stderr, "matmul failed: 0x%x\n", r); return 1; }
	/* exact check against the CPU integer path */
	int32_t *yd = malloc((size_t)M * w.ntiles * 128); memcpy(yd, E.y, (size_t)M * w.ntiles * 128);
	struct mm_args a = { 0, w.nblk, (uint32_t)M, 0, w.ntiles, 0, 0, 0 };
	int32_t *yc = malloc((size_t)M * w.ntiles * 128);
	cpu_matmul(&w, &a, E.xq, E.aux, yc);
	long bad = 0; for (size_t i = 0; i < (size_t)M * w.ntiles * 32; i++) { if (yd[i] != yc[i] && bad < 6) printf("  idx %zu lane %zu: dsp %d cpu %d\n", i, i % 32, yd[i], yc[i]); bad += yd[i] != yc[i]; }
	double e2 = 0, r2 = 0;
	for (int m = 0; m < M; m++)
		for (int n = 0; n < N; n++) {
			double f = 0; for (int k = 0; k < K; k++) f += (double)W[(size_t)n * K + k] * X[(size_t)m * K + k];
			e2 += (Y[(size_t)m * N + n] - f) * (Y[(size_t)m * N + n] - f); r2 += f * f;
		}
	memset(&E.st, 0, sizeof E.st);
	double t0 = now();
	(void)0;
	for (int i = 0; i < reps; i++) qmat_mul(&E, &w, M, X, Y, N);
	double dt = (now() - t0) / reps;
	printf("%s N=%d K=%d M=%d lanes=%d: integer results %s (%ld differ), error vs float %.2f %%; "
	       "%.3f ms per call (DSP busy %.3f ms) -> %.2f GB/s, %.1f GMAC/s\n",
	       E.mode == MODE_CPU ? "CPU" : E.mode == MODE_RPC ? "DSP/rpc" : "DSP/poll", N, K, M, E.nl, bad ? "DIFFER" : "match", bad, 100 * sqrt(e2 / r2),
	       dt * 1e3, E.st.dsp_busy / reps * 1e3, sz / dt / 1e9, (double)M * N * K / dt / 1e9);
	const char *mode = E.mode == MODE_CPU ? "CPU" : E.mode == MODE_RPC ? "DSP/rpc" : "DSP/poll";
	(void)mode;
	engine_free(&E);
	return bad != 0;
}
#endif
