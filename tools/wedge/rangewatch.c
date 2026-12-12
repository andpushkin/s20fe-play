// SPDX-License-Identifier: GPL-2.0
/*
 * rangewatch: does anything but the CPU write into a range of RAM? Takes every free page
 * of the physical ranges away from the page allocator (like rangehold), fills each 8-byte
 * word with a value made from its own physical address, and cleans it out to DRAM.
 * Writing 1 to the check parameter invalidates the cache lines and compares: every changed
 * word was written by a bus master (a device's DMA), since nothing in Linux owns the pages.
 * The value a word holds also shows where a copied block came from.
 *   insmod rangewatch.ko start=0xa0000000 end=0xbbb00000
 *   echo 1 > /sys/module/rangewatch/parameters/check     (prints to the kernel log)
 * With poison=1 the first range is a trap: it keeps the address pattern, while every word
 * of the other ranges becomes a valid page or table descriptor (and a plausible DMA
 * address) pointing into the trap: a stale IOMMU table walk or DMA descriptor that reads
 * them sends the device's writes into the trap, where check sees them.
 *   insmod rangewatch.ko poison=1 start=0xc0000000,0xa0000000 end=0xc1000000,0xbbb00000
 */
#include <linux/module.h>
#include <linux/gfp.h>
#include <linux/mm.h>
#include <linux/vmalloc.h>

#define BLOCK 512
#define CHUNK 64
#define NR 8
#define MAGIC 0x5a17c0de00000000UL

static ulong start[NR], end[NR];
static int nstart, nend;
module_param_array(start, ulong, &nstart, 0400);
module_param_array(end, ulong, &nend, 0400);

static bool poison;
module_param(poison, bool, 0400);

static unsigned long *held;
static unsigned int *heldn;
static unsigned long nheld, max_held, trap_pfn, trap_pages;

/* poisoned word k of page pa: a descriptor (bits 1:0 = 11, AF) to a trap page */
static inline u64 poison_of(phys_addr_t pa, unsigned int k)
{
	return PFN_PHYS(trap_pfn + ((PHYS_PFN(pa) * 512 + k) % trap_pages)) | 0x403;
}

static inline bool is_poisoned(unsigned long pfn)
{
	return poison && !(pfn >= trap_pfn && pfn < trap_pfn + trap_pages);
}

static inline u64 pattern(phys_addr_t pa)
{
	return MAGIC ^ pa;
}

static void civac(void *p, size_t len)
{
	unsigned long a = (unsigned long)p & ~63UL, e = (unsigned long)p + len;

	for (; a < e; a += 64)
		asm volatile("dc civac, %0" : : "r"(a) : "memory");
	asm volatile("dsb sy" : : : "memory");
}

static void fill(unsigned long pfn, unsigned int n)
{
	unsigned long i;

	for (i = 0; i < n; i++) {
		u64 *w = page_address(pfn_to_page(pfn + i));
		phys_addr_t pa = PFN_PHYS(pfn + i);
		unsigned int k;

		for (k = 0; k < PAGE_SIZE / 8; k++)
			w[k] = is_poisoned(pfn + i) ? poison_of(pa, k) : pattern(pa + k * 8);
		civac(w, PAGE_SIZE);
	}
}

static bool take(unsigned long pfn, unsigned int n)
{
	if (!pfn_valid(pfn) || !pfn_valid(pfn + n - 1))
		return false;
	if (alloc_contig_range(pfn, pfn + n, ACR_FLAGS_NONE, GFP_KERNEL | __GFP_NOWARN))
		return false;
	fill(pfn, n);
	held[nheld] = pfn;
	heldn[nheld++] = n;
	return true;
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

static int check_set(const char *val, const struct kernel_param *kp)
{
	unsigned long h, i, words = 0, pages = 0, shown = 0, last_mb = ~0UL;

	for (h = 0; h < nheld; h++) {
		for (i = 0; i < heldn[h]; i++) {
			unsigned long pfn = held[h] + i;
			u64 *w = page_address(pfn_to_page(pfn));
			phys_addr_t pa = PFN_PHYS(pfn);
			unsigned int k, changed = 0;

			civac(w, PAGE_SIZE);
			for (k = 0; k < PAGE_SIZE / 8; k++) {
				u64 want = is_poisoned(pfn) ? poison_of(pa, k) : pattern(pa + k * 8);

				if (w[k] == want)
					continue;
				changed++;
				if (shown < 64) {
					u64 v = w[k];

					shown++;
					pr_warn("rangewatch: %pa: %016llx (pattern of %#llx%s)\n", &(phys_addr_t){ pa + k * 8 },
						v, (v ^ MAGIC) < (1ULL << 40) ? v ^ MAGIC : 0,
						(v ^ MAGIC) < (1ULL << 40) ? "" : ", foreign data");
				}
				w[k] = want;
			}
			if (changed) {
				words += changed;
				pages++;
				civac(w, PAGE_SIZE);
				if (pa >> 20 != last_mb) {
					last_mb = pa >> 20;
					pr_warn("rangewatch: changed page %pa: %u words\n", &pa, changed);
				}
			}
		}
		cond_resched();
	}
	pr_warn("rangewatch: check: %lu words in %lu pages changed (restored)\n", words, pages);
	return 0;
}
static const struct kernel_param_ops check_ops = { .set = check_set };
module_param_cb(check, &check_ops, NULL, 0200);

static void release(void)
{
	while (nheld) {
		nheld--;
		free_contig_range(held[nheld], heldn[nheld]);
	}
	vfree(held);
	vfree(heldn);
}

static int __init rangewatch_init(void)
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
	if (poison) {
		/* the trap must be held (and filled) whole before anything points at it */
		trap_pfn = PHYS_PFN(start[0]);
		trap_pages = PHYS_PFN(end[0]) - trap_pfn;
	}
	for (i = 0; i < nstart; i++) {
		unsigned long pages = hold(PHYS_PFN(start[i]), PHYS_PFN(end[i]));

		if (poison && i == 0 && pages != trap_pages) {
			pr_err("rangewatch: trap %#lx-%#lx not entirely free\n", start[0], end[0]);
			release();
			return -EBUSY;
		}
		pr_info("rangewatch: %s %lu MB of %#lx-%#lx\n", !poison ? "watching" : i ? "poisoned" : "trap",
			pages >> (20 - PAGE_SHIFT), start[i], end[i]);
	}
	return 0;
}

static void __exit rangewatch_exit(void)
{
	release();
}
module_init(rangewatch_init);
module_exit(rangewatch_exit);
MODULE_DESCRIPTION("Fills free RAM ranges with a pattern and reports what device DMA changed");
MODULE_LICENSE("GPL");
