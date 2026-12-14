#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include "remote.h"
#define CDSP_DOMAIN_ID 3
int main(void)
{
	struct remote_rpc_control_unsigned_module u = { .domain = CDSP_DOMAIN_ID, .enable = 1 };
	int r = remote_session_control(DSPRPC_CONTROL_UNSIGNED_MODULE, &u, sizeof(u));
	printf("unsigned PD control: 0x%x\n", r);
	remote_handle64 h = 0;
	r = remote_handle64_open("file:///libnpuhello_skel.so?npuhello_skel_handle_invoke&_modver=1.0&_dom=cdsp", &h);
	printf("remote_handle64_open: 0x%x handle=0x%llx\n", r, (unsigned long long)h);
	if (r) return 1;

	static int32_t a[1 << 16], b[1 << 16], c[1 << 16];
	int64_t want = 0;
	for (int i = 0; i < (1 << 16); i++) { a[i] = i * 7 - 1000; b[i] = 3 * i + 1; want += a[i]; }
	int64_t out[2] = {0};
	remote_arg ra[4];
	ra[0].buf.pv = a; ra[0].buf.nLen = sizeof(a);
	ra[1].buf.pv = out; ra[1].buf.nLen = sizeof(out);
	struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
	r = remote_handle64_invoke(h, REMOTE_SCALARS_MAKE(2, 1, 1), ra);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	printf("scalar sum on DSP: ret=0x%x sum=%lld (expected %lld) %s, %lld DSP cycles, round trip %.2f ms\n", r,
	       (long long)out[0], (long long)want, out[0] == want ? "OK" : "MISMATCH", (long long)out[1],
	       (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6);

	int32_t lock = -1;
	ra[0].buf.pv = a; ra[0].buf.nLen = sizeof(a);
	ra[1].buf.pv = b; ra[1].buf.nLen = sizeof(b);
	ra[2].buf.pv = c; ra[2].buf.nLen = sizeof(c);
	ra[3].buf.pv = &lock; ra[3].buf.nLen = sizeof(lock);
	r = remote_handle64_invoke(h, REMOTE_SCALARS_MAKE(3, 2, 2), ra);
	int bad = 0;
	for (int i = 0; i < (1 << 16); i++) bad += c[i] != a[i] + b[i];
	printf("HVX vadd on DSP: ret=0x%x hvx_lock=%d mismatches=%d/%d %s\n", r, lock, bad, 1 << 16,
	       (!r && !lock && !bad) ? "OK" : "FAIL");
	remote_handle64_close(h);
	return 0;
}
