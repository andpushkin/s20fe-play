// contend: all cores fight over the same cache lines, as direct reclaim does over its
// locks: atomic adds, compare-and-swap loops and plain stores to a few shared lines.
//   contend SECONDS [NTHREADS]
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static struct { _Alignas(64) unsigned long v[8]; } lines[4];
static volatile int stop;

static void *run(void *arg)
{
	long id = (long)arg;
	cpu_set_t set;
	unsigned long n = 0;

	CPU_ZERO(&set);
	CPU_SET(id % CPU_SETSIZE, &set);
	sched_setaffinity(0, sizeof(set), &set);
	while (!stop) {
		unsigned long *a = &lines[n & 3].v[0], old;

		__atomic_fetch_add(a, 1, __ATOMIC_SEQ_CST);
		old = __atomic_load_n(a + 1, __ATOMIC_RELAXED);
		__atomic_compare_exchange_n(a + 1, &old, old + id, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
		lines[(n + 1) & 3].v[1 + (id & 7) % 7] = n;	/* false sharing */
		n++;
	}
	return NULL;
}

int main(int argc, char **argv)
{
	int secs = argc > 1 ? atoi(argv[1]) : 60;
	long nt = argc > 2 ? atol(argv[2]) : sysconf(_SC_NPROCESSORS_ONLN), i;
	pthread_t t[64];

	for (i = 0; i < nt && i < 64; i++)
		pthread_create(&t[i], NULL, run, (void *)i);
	for (int s = 0; s < secs; s += 5) {
		sleep(5);
		printf("%ds count %lu\n", s + 5, lines[0].v[0]);
		fflush(stdout);
	}
	stop = 1;
	for (i = 0; i < nt && i < 64; i++)
		pthread_join(t[i], NULL);
	return 0;
}
