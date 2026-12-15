/* cdsp-llm: the DSP side. Matrix multiplication with 4-bit weights on the SM8250 compute DSP
 * (Hexagon v66, 128-byte HVX vectors; HVX has no floating point on v66, so all of it is integer).
 *
 * Weights (mapped once by the CPU, addressed by DSP virtual address):
 *   N rows (a multiple of 32) x K columns (a multiple of 128), symmetric 4-bit, blocks of 64
 *   along K: w = S_row * sigma[row][block] / 65535 * (q - 8), q = 0..15.
 *   Stream: for each tile of 32 rows, for each pair of blocks (128 columns): 16 vectors of
 *   packed weights, then 1 vector of scales.
 *     weight vector j (j = 0..15; block = j / 8, columns c = 8 * (j % 8)):
 *       byte 4i+k = q[row i][c + k] | q[row i][c + 4 + k] << 4    (i = 0..31, k = 0..3)
 *     scale vector: word i = sigma[row i][even block] | sigma[row i][odd block] << 16
 * Activations (copied in with each call), for each of M tokens:
 *   xq: int8[K]; per block b: x8[b] = 8 * sum(xq in b) and tau[b] = 0..8191 (block scale
 *   relative to the token's largest block scale).
 * Result, per row and token: acc = sum over blocks of ((P - x8) * tau * sigma) >> 16, where
 *   P = sum q * xq; the CPU turns it into floats with the row and token scales.
 */
#include <stdint.h>
#include <stddef.h>
#define memcpy __builtin_memcpy   /* freestanding: inline copies */

typedef struct { void *pv; size_t nLen; } remote_buf;
typedef union { remote_buf buf; uint32_t h; uint64_t h64; } remote_arg;
#define M_(sc)    (((sc) >> 24) & 0x1f)
#define NIN(sc)   (((sc) >> 16) & 0xff)
#define NOUT(sc)  (((sc) >> 8) & 0xff)
#define NINH(sc)  (((sc) >> 4) & 0x0f)
#define NOUTH(sc) ((sc) & 0x0f)
#define AEE_EBADPARM     0x80000400 + 0x0e
#define AEE_EUNSUPPORTED 0x80000400 + 0x14

extern int qurt_hvx_lock(int mode);    /* resolved by the DSP loader (QuRT) */
extern int qurt_hvx_unlock(void);
extern int qurt_hvx_get_units(void);
extern int qurt_sysenv_get_max_hw_threads(unsigned int *max);
extern int qurt_thread_get_id(void);
extern int qurt_thread_get_priority(int id);
/* QuRT cache maintenance: the DSP caches are not coherent with the CPU's, so data shared
 * through the mailbox is invalidated before reading and flushed after writing. */
extern int qurt_mem_cache_clean(uint32_t addr, uint32_t size, int op, int type);
#define QURT_MEM_CACHE_FLUSH 0
#define QURT_MEM_CACHE_INVALIDATE 1
#define QURT_MEM_DCACHE 1
static inline void dc_inv(const volatile void *p, uint32_t n)
{ uint32_t a = (uint32_t)(uintptr_t)p & ~127u; qurt_mem_cache_clean(a, (((uint32_t)(uintptr_t)p + n + 127) & ~127u) - a, QURT_MEM_CACHE_INVALIDATE, QURT_MEM_DCACHE); }
static inline void dc_flush(const volatile void *p, uint32_t n)
{ uint32_t a = (uint32_t)(uintptr_t)p & ~127u; qurt_mem_cache_clean(a, (((uint32_t)(uintptr_t)p + n + 127) & ~127u) - a, QURT_MEM_CACHE_FLUSH, QURT_MEM_DCACHE); }

typedef int32_t HV __attribute__((vector_size(128), aligned(128)));
#define B(x) __builtin_HEXAGON_##x##_128B
#define VEC_PER_PAIR 17

static inline uint64_t utimer(void) { uint64_t c; __asm__ volatile("%0 = c31:30" : "=r"(c)); return c; }
static inline void l2fetch(const void *p, uint32_t stride, uint32_t width, uint32_t height)
{
	uint64_t r = ((uint64_t)stride << 32) | ((uint64_t)width << 16) | height;
	__asm__ volatile("l2fetch(%0,%1)" :: "r"(p), "r"(r));
}

/* One tile (32 rows) times M tokens (M = 1..4, a constant after inlining), over nbp block
 * pairs; first = 0 continues from the partial sums in out (a later piece of K). */
static inline __attribute__((always_inline)) void
tile_mm(const HV *w, uint32_t nbp, const uint32_t *x, uint32_t kw, const int32_t *x8,
        const int32_t *tau, uint32_t nblk, const int M, int32_t *out, int first)
{
	const HV m0f = B(V6_lvsplatb)(0x0f);
	HV acc[4];
	for (int m = 0; m < M; m++) {
		if (first) acc[m] = B(V6_vd0)();
		else memcpy(&acc[m], out + m * 32, 128);
	}
	for (uint32_t bp = 0; bp < nbp; bp++, w += VEC_PER_PAIR) {
		const HV sc = w[16], sc_hi = B(V6_vlsrw)(sc, 16);
		for (int h = 0; h < 2; h++) {
			const uint32_t b = 2 * bp + h;
			HV p[4];
			for (int m = 0; m < M; m++) p[m] = B(V6_vd0)();
			for (int j = 0; j < 8; j++) {
				const HV v = w[h * 8 + j];
				const HV lo = B(V6_vand)(v, m0f), hi = B(V6_vand)(B(V6_vlsrh)(v, 4), m0f);
				for (int m = 0; m < M; m++) {
					const uint32_t *xm = x + m * kw + b * 16 + 2 * j;
					p[m] = B(V6_vrmpybus_acc)(p[m], lo, xm[0]);
					p[m] = B(V6_vrmpybus_acc)(p[m], hi, xm[1]);
				}
			}
			for (int m = 0; m < M; m++) {
				HV t = B(V6_vsubw)(p[m], B(V6_lvsplatw)(x8[m * nblk + b]));
				t = B(V6_vmpyiwh)(t, tau[m * nblk + b] * 0x10001);   /* Rt.h: low half for even lanes, high for odd */
				acc[m] = B(V6_vaddwsat)(acc[m], B(V6_vmpyewuh)(t, h ? sc_hi : sc));
			}
		}
	}
	for (int m = 0; m < M; m++) memcpy(out + m * 32, &acc[m], 128);
}

struct mm_args {
	uint32_t wva;      /* DSP address of the weight stream */
	uint32_t nblk;     /* K / 64 */
	uint32_t m;        /* tokens */
	uint32_t t0, t1;   /* tiles to compute: [t0, t1) */
	uint32_t seg, mg;  /* seg > 0: K in pieces of seg block pairs, tokens in groups of mg */
	uint32_t pad;
};

/* tokens m0.. of one tile, pairs [s, s + sp) */
static inline void tile_tokens(const HV *w, uint32_t sp, uint32_t s, const struct mm_args *a, const int8_t *xq,
                               const int32_t *x8, const int32_t *tau, int32_t *yt, int first)
{
	const uint32_t kw = a->nblk * 16;
	for (uint32_t m0 = 0; m0 < a->m; m0 += 4) {
		const uint32_t *x = (const uint32_t *)(xq + (size_t)m0 * a->nblk * 64) + 32 * s;
		const int32_t *x8m = x8 + m0 * a->nblk + 2 * s, *taum = tau + m0 * a->nblk + 2 * s;
		int32_t *o = yt + m0 * 32;
		switch (a->m - m0 >= 4 ? 4 : a->m - m0) {
		case 4: tile_mm(w, sp, x, kw, x8m, taum, a->nblk, 4, o, first); break;
		case 3: tile_mm(w, sp, x, kw, x8m, taum, a->nblk, 3, o, first); break;
		case 2: tile_mm(w, sp, x, kw, x8m, taum, a->nblk, 2, o, first); break;
		default: tile_mm(w, sp, x, kw, x8m, taum, a->nblk, 1, o, first); break;
		}
	}
}

/* y[(t - t0)][m][32] for tiles t0..t1 */
static void matmul(const struct mm_args *a, const int8_t *xq, const int32_t *aux, int32_t *y)
{
	const uint32_t nbp = a->nblk / 2, tile_vecs = nbp * VEC_PER_PAIR;
	const int32_t *x8 = aux, *tau = aux + a->m * a->nblk;
	const HV *w = (const HV *)(uintptr_t)a->wva + (size_t)a->t0 * tile_vecs;
	if (a->seg) {
		/* Several tokens times a long K. Read in the usual order, the activations of all
		 * tokens (scalar loads) are fetched again for every tile, and they and the tiles no
		 * longer fit the caches. Instead: groups of mg tokens; for each tile, K in pieces of
		 * seg block pairs, and the activations of the next piece are prefetched with the
		 * weights (the partial sums wait in y; the order of additions is unchanged). */
		const uint32_t mg = a->mg ? a->mg : a->m, seg = a->seg < nbp ? a->seg : nbp;
		const uint32_t xrow = a->nblk * 64;
		for (uint32_t g0 = 0; g0 < a->m; g0 += mg) {
			const uint32_t g1 = g0 + mg < a->m ? g0 + mg : a->m;
			struct mm_args ag = *a;
			ag.m = g1 - g0;
			const int8_t *xg = xq + (size_t)g0 * xrow;
			const int32_t *x8g = x8 + g0 * a->nblk, *taug = tau + g0 * a->nblk;
			for (uint32_t t = a->t0; t < a->t1; t++) {
				const HV *wt = (const HV *)(uintptr_t)a->wva + (size_t)t * tile_vecs;
				int32_t *yt = y + (size_t)(t - a->t0) * a->m * 32 + g0 * 32;
				for (uint32_t s = 0; s < nbp; s += seg) {
					const uint32_t sp = nbp - s < seg ? nbp - s : seg;
					if (s + sp < nbp) {          /* the next piece of this tile */
						const uint32_t ns = nbp - s - sp < seg ? nbp - s - sp : seg;
						l2fetch(wt + (s + sp) * VEC_PER_PAIR, ns * VEC_PER_PAIR * 128, ns * VEC_PER_PAIR * 128, 1);
						l2fetch(xg + (s + sp) * 128, xrow, ns * 128, ag.m);
					} else if (t + 1 < a->t1) {  /* the first piece of the next tile */
						l2fetch(wt + tile_vecs, seg * VEC_PER_PAIR * 128, seg * VEC_PER_PAIR * 128, 1);
						l2fetch(xg, xrow, seg * 128, ag.m);
					} else if (g1 < a->m) {      /* the next group's first tile */
						l2fetch((const HV *)(uintptr_t)a->wva + (size_t)a->t0 * tile_vecs, seg * VEC_PER_PAIR * 128, seg * VEC_PER_PAIR * 128, 1);
						l2fetch(xq + (size_t)g1 * xrow, xrow, seg * 128, (a->m - g1 < mg ? a->m - g1 : mg));
					}
					tile_tokens(wt + s * VEC_PER_PAIR, sp, s, &ag, xg, x8g, taug, yt, s == 0);
				}
			}
		}
		return;
	}
	for (uint32_t t = a->t0; t < a->t1; t++, w += tile_vecs) {
		if (t + 1 < a->t1)   /* the whole next tile, while this one computes */
			l2fetch(w + tile_vecs, VEC_PER_PAIR * 128, VEC_PER_PAIR * 128, nbp);
		tile_tokens(w, nbp, 0, a, xq, x8, tau, y + (size_t)(t - a->t0) * a->m * 32, 1);
	}
}

/* Poll mode: a mailbox in shared memory (256 bytes per lane). The CPU fills cmd and then
 * bumps seq; the DSP answers by setting done = seq. Addresses are DSP addresses. */
struct mbox {
	volatile uint32_t seq; uint32_t cmd;
	struct mm_args a;
	uint32_t xq, aux, y, pad0[19];             /* 128 bytes: written by the CPU */
	volatile uint32_t done; int32_t ret;
	uint64_t ticks; uint32_t ncmd, pad1[27];   /* 128 bytes: written by the DSP */
};
enum { CMD_QUIT = 0, CMD_MATMUL = 1, CMD_PING = 2 };

static int serve(struct mbox *mb, uint32_t idle_ms)
{
	const uint64_t idle = (uint64_t)idle_ms * 19200;
	dc_inv(mb, sizeof *mb);
	uint32_t last = mb->done;
	uint64_t t_last = utimer();
	for (;;) {
		dc_inv(mb, 128);
		const uint32_t s = mb->seq;
		if (s == last) {
			if (utimer() - t_last > idle) return 0;   /* the CPU starts us again when needed */
			__asm__ volatile("pause(#64)");            /* give the hardware thread's cycles to the others */
			continue;
		}
		const uint32_t cmd = mb->cmd;
		int ret = 0;
		uint64_t c0 = utimer();
		if (cmd == CMD_MATMUL) {
			const struct mm_args a = mb->a;
			const uint8_t *xq = (const uint8_t *)(uintptr_t)mb->xq;
			const int32_t *aux = (const int32_t *)(uintptr_t)mb->aux;
			int32_t *y = (int32_t *)(uintptr_t)mb->y;
			if (a.nblk % 2 || a.t1 < a.t0) ret = AEE_EBADPARM;
			else {
				dc_inv(xq, a.m * a.nblk * 64);
				dc_inv(aux, a.m * a.nblk * 8);
				matmul(&a, (const int8_t *)xq, aux, y);
				dc_flush(y, (a.t1 - a.t0) * a.m * 128);
			}
		}
		mb->ret = ret; mb->ticks = utimer() - c0; mb->ncmd++;
		__asm__ volatile("barrier" ::: "memory");
		mb->done = s;
		dc_flush(&mb->done, 128);
		last = s; t_last = utimer();
		if (cmd == CMD_QUIT) return 0;
	}
}

/* Method 2: in = {mm_args, xq int8[m*K], aux int32[2*m*nblk]}; out = {y, uint64 utimer ticks} */
static int invoke(uint32_t sc, remote_arg *pra)
{
	switch (M_(sc)) {
	case 2: {
		if (NIN(sc) != 3 || NOUT(sc) != 2) return AEE_EBADPARM;
		const struct mm_args *a = pra[0].buf.pv;
		if (pra[0].buf.nLen < sizeof *a || a->nblk % 2 || a->t1 < a->t0 ||
		    pra[1].buf.nLen < (size_t)a->m * a->nblk * 64 ||
		    pra[2].buf.nLen < (size_t)a->m * a->nblk * 8 ||
		    pra[3].buf.nLen < (size_t)(a->t1 - a->t0) * a->m * 128 || pra[4].buf.nLen < 8)
			return AEE_EBADPARM;
		int r = qurt_hvx_lock(1 /* 128-byte vectors */);
		if (r) return r;
		uint64_t c0 = utimer();
		matmul(a, pra[1].buf.pv, pra[2].buf.pv, pra[3].buf.pv);
		uint64_t c1 = utimer();
		memcpy(pra[4].buf.pv, &(uint64_t){ c1 - c0 }, 8);
		qurt_hvx_unlock();
		return 0;
	}
	case 3: { /* poll mode: in = {mailbox DSP address, idle ms}; returns after idle ms without work */
		if (NIN(sc) != 1 || pra[0].buf.nLen < 8) return AEE_EBADPARM;
		const uint32_t *in = pra[0].buf.pv;
		int r = qurt_hvx_lock(1);
		if (r) return r;
		r = serve((struct mbox *)(uintptr_t)in[0], in[1]);
		qurt_hvx_unlock();
		return r;
	}
	case 4: { /* info: out = {hardware threads, HVX units (qurt_hvx_get_units), this thread's priority, 0} */
		if (NOUT(sc) != 1 || pra[0].buf.nLen < 16) return AEE_EBADPARM;
		uint32_t *o = pra[0].buf.pv;
		unsigned int ht = 0;
		qurt_sysenv_get_max_hw_threads(&ht);
		o[0] = ht; o[1] = (uint32_t)qurt_hvx_get_units();
		o[2] = (uint32_t)qurt_thread_get_priority(qurt_thread_get_id()); o[3] = 0;
		return 0;
	}
	}
	return AEE_EUNSUPPORTED;
}

/* handle64 entry point: method 0 = open (returns a handle), 1 = close */
int cdsp_llm_skel_handle_invoke(uint64_t h, uint32_t sc, remote_arg *pra)
{
	(void)h;
	if (M_(sc) == 0) {
		unsigned i = NIN(sc) + NOUT(sc) + NINH(sc);
		if (NOUTH(sc)) pra[i].h64 = 0x11d5700001ull;
		return 0;
	}
	if (M_(sc) == 1) return 0;
	return invoke(sc, pra);
}
