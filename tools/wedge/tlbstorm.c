// tlbstorm: broadcast TLB invalidations at a high rate, without memory pressure.
// Each of NTHREADS threads (one per cpu) writes a page of its own and drops it with
// madvise(MADV_DONTNEED) over and over: every drop unmaps a page, so the kernel issues a
// broadcast TLBI (inner shareable) and waits for it with DSB ISH. Page reclaim does the
// same, so this tests whether reclaim's TLB invalidations alone, together with disk DMA
// through the IOMMU, stop a core.
//   tlbstorm SECONDS [NTHREADS]     prints the drops per second every 5 s
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define PAGES 64
static volatile int stop;
static unsigned long counts[64];

static void *run(void *arg)
{
	long id = (long)arg, ps = sysconf(_SC_PAGESIZE);
	char *m = mmap(NULL, PAGES * ps, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	cpu_set_t set;
	unsigned long n = 0;

	CPU_ZERO(&set);
	CPU_SET(id % CPU_SETSIZE, &set);
	sched_setaffinity(0, sizeof(set), &set);
	if (m == MAP_FAILED)
		return NULL;
	while (!stop) {
		char *p = m + (n % PAGES) * ps;

		*p = (char)n;
		madvise(p, ps, MADV_DONTNEED);
		if (!(++n & 1023))
			__atomic_store_n(&counts[id], n, __ATOMIC_RELAXED);
	}
	return NULL;
}

int main(int argc, char **argv)
{
	int secs = argc > 1 ? atoi(argv[1]) : 60;
	long nt = argc > 2 ? atol(argv[2]) : sysconf(_SC_NPROCESSORS_ONLN), i;
	pthread_t t[64];
	unsigned long last = 0;

	if (nt > 64)
		nt = 64;
	for (i = 0; i < nt; i++)
		pthread_create(&t[i], NULL, run, (void *)i);
	for (int s = 0; s < secs; s += 5) {
		unsigned long sum = 0;

		sleep(5);
		for (i = 0; i < nt; i++)
			sum += __atomic_load_n(&counts[i], __ATOMIC_RELAXED);
		printf("%ds %lu drops/s\n", s + 5, (sum - last) / 5);
		fflush(stdout);
		last = sum;
	}
	stop = 1;
	for (i = 0; i < nt; i++)
		pthread_join(t[i], NULL);
	return 0;
}
