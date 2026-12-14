/* Minimal FastRPC skeleton for the SM8250 cDSP (Hexagon v66), built with upstream LLVM. */
#include <stdint.h>
#include <stddef.h>
typedef struct { void *pv; size_t nLen; } remote_buf;
typedef union { remote_buf buf; uint32_t h; uint64_t h64; } remote_arg;
#define M(sc)   (((sc) >> 24) & 0x1f)
#define NIN(sc) (((sc) >> 16) & 0xff)
#define NOUT(sc) (((sc) >> 8) & 0xff)
#define NINH(sc) (((sc) >> 4) & 0x0f)
#define NOUTH(sc) ((sc) & 0x0f)

/* resolved by the DSP's loader from the shell (QuRT) */
extern int qurt_hvx_lock(int mode);
extern int qurt_hvx_unlock(void);
typedef int32_t v32i __attribute__((vector_size(128)));

static inline uint64_t pcycles(void) { uint64_t c; __asm__ volatile("%0 = c15:14" : "=r"(c)); return c; }

int npuhello_skel_invoke(uint32_t sc, remote_arg *pra);

/* handle64 entry point: method 0 = open (returns a handle), 1 = close, 2.. = ours */
int npuhello_skel_handle_invoke(uint64_t h, uint32_t sc, remote_arg *pra)
{
	(void)h;
	if (M(sc) == 0) {
		unsigned i = NIN(sc) + NOUT(sc) + NINH(sc);
		if (NOUTH(sc)) pra[i].h64 = 0x4e50550001ull;
		return 0;
	}
	if (M(sc) == 1) return 0;
	return npuhello_skel_invoke(sc, pra);
}

int npuhello_skel_invoke(uint32_t sc, remote_arg *pra)
{
	switch (M(sc)) {
	case 2: { /* sum: in[0]=int32[], out[0]=int64 sum, int64 pcycles */
		if (NIN(sc) != 1 || NOUT(sc) != 1 || pra[1].buf.nLen < 16) return 0x80000400 + 0x2e;
		const int32_t *a = pra[0].buf.pv; size_t n = pra[0].buf.nLen / 4;
		uint64_t t0 = pcycles(); int64_t s = 0;
		for (size_t i = 0; i < n; i++) s += a[i];
		int64_t *o = pra[1].buf.pv; o[0] = s; o[1] = (int64_t)(pcycles() - t0);
		return 0;
	}
	case 3: { /* HVX add: in[0]=a, in[1]=b (int32, multiple of 32), out[0]=a+b, out[1]=int32 hvx_lock ret */
		if (NIN(sc) != 2 || NOUT(sc) != 2) return 0x80000400 + 0x2e;
		int r = qurt_hvx_lock(1 /* 128B */);
		*(int32_t *)pra[3].buf.pv = r;
		if (r != 0) return 0;
		const v32i *a = pra[0].buf.pv, *b = pra[1].buf.pv; v32i *c = pra[2].buf.pv;
		size_t nv = pra[0].buf.nLen / 128;
		for (size_t i = 0; i < nv; i++)
			c[i] = __builtin_HEXAGON_V6_vaddw_128B(a[i], b[i]);
		qurt_hvx_unlock();
		return 0;
	}
	}
	return 0x80000400 + 0x14; /* AEE_EUNSUPPORTED: unknown method */
}
