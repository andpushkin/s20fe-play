// SPDX-License-Identifier: GPL-2.0
/*
 * rangehold: take every free page of physical ranges away from the page allocator and
 * hold it until rmmod, so that ordinary allocations cannot land there (to find which RAM
 * is unsafe to use). Works on any movable RAM, not only CMA: alloc_contig_range()
 * migrates out what already uses a block; blocks it cannot take (reserved pages, pinned
 * users) are tried in 64-page chunks and otherwise left alone. The CPU never touches the
 * held pages.
 *   insmod rangehold.ko start=0xc0000000 end=0x100000000
 *   insmod rangehold.ko start=0x96400000,0xc0000000 end=0xa0000000,0x100000000
 */
#include <linux/module.h>
#include <linux/gfp.h>
#include <linux/mm.h>
#include <linux/vmalloc.h>

#define BLOCK 512	/* pages, 2 MB */
#define CHUNK 64

#define NR 8
static ulong start[NR], end[NR];
static int nstart, nend;
module_param_array(start, ulong, &nstart, 0400);
module_param_array(end, ulong, &nend, 0400);

static unsigned long *held;	/* first pfn of each held piece */
static unsigned int *heldn;
static unsigned long nheld, max_held;

static bool take(unsigned long pfn, unsigned int n)
{
	if (!pfn_valid(pfn) || !pfn_valid(pfn + n - 1))
		return false;
	if (alloc_contig_range(pfn, pfn + n, ACR_FLAGS_NONE, GFP_KERNEL | __GFP_NOWARN))
		return false;
	held[nheld] = pfn;
	heldn[nheld++] = n;
	return true;
}

static void release(void)
{
	while (nheld) {
		nheld--;
		free_contig_range(held[nheld], heldn[nheld]);
	}
	vfree(held);
	vfree(heldn);
}

static unsigned long hold(unsigned long s, unsigned long e)
{
	unsigned long pfn, pages = 0, c;

	for (pfn = ALIGN_DOWN(s, BLOCK); pfn < e; pfn += BLOCK) {
		if (pfn >= s && pfn + BLOCK <= e && take(pfn, BLOCK)) {
			pages += BLOCK;
			continue;
		}
		for (c = pfn; c < pfn + BLOCK; c += CHUNK)
			if (c >= s && c + CHUNK <= e && take(c, CHUNK))
				pages += CHUNK;
		cond_resched();
	}
	return pages;
}

static int __init rangehold_init(void)
{
	int i;

	if (!nstart || nstart != nend)
		return -EINVAL;
	for (i = 0; i < nstart; i++) {
		if (end[i] <= start[i])
			return -EINVAL;
		max_held += (PHYS_PFN(end[i]) - PHYS_PFN(start[i])) / CHUNK + 1;
	}
	held = vmalloc(array_size(max_held, sizeof(*held)));
	heldn = vmalloc(array_size(max_held, sizeof(*heldn)));
	if (!held || !heldn) {
		release();
		return -ENOMEM;
	}
	for (i = 0; i < nstart; i++) {
		unsigned long pages = hold(PHYS_PFN(start[i]), PHYS_PFN(end[i]));

		pr_info("rangehold: holding %lu MB of %#lx-%#lx\n",
			pages >> (20 - PAGE_SHIFT), start[i], end[i]);
	}
	return 0;
}

static void __exit rangehold_exit(void)
{
	release();
}
module_init(rangehold_init);
module_exit(rangehold_exit);
MODULE_DESCRIPTION("Holds the free pages of a physical range away from the allocator");
MODULE_LICENSE("GPL");
