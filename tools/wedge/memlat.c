// SPDX-License-Identifier: GPL-2.0
/*
 * memlat: is RAM at some physical addresses mapped differently below Linux (for example
 * non-cacheable at the hypervisor's stage 2)? Reads 256 KB at each address twice through
 * the kernel's linear map, with interrupts off, and prints both times: in cacheable RAM
 * the second pass hits the cache and is several times faster. Read-only. Fails to load
 * (EAGAIN) after printing.
 *   insmod memlat.ko addr=0xa8000000,0xc8000000
 */
#include <linux/module.h>
#include <linux/mm.h>
#include <linux/io.h>
#include <linux/ktime.h>
#include <linux/irqflags.h>
#include <linux/uaccess.h>

#define NR 16
#define LEN (256 * 1024)
static ulong addr[NR];
static int naddr;
module_param_array(addr, ulong, &naddr, 0400);

static u64 pass(const u64 *p)
{
	u64 t = ktime_get_ns(), sum = 0;
	unsigned int i;

	for (i = 0; i < LEN / 8; i += 8)	/* one word per 64-byte line */
		sum += READ_ONCE(p[i]);
	t = ktime_get_ns() - t;
	asm volatile("" : : "r"(sum));
	return t;
}

static int __init memlat_init(void)
{
	int i;

	for (i = 0; i < naddr; i++) {
		unsigned long pfn = PHYS_PFN(addr[i]);
		const u64 *p;
		unsigned long flags;
		unsigned int j;
		u64 t1, t2;

		if (!pfn_valid(pfn) || !pfn_valid(pfn + LEN / PAGE_SIZE - 1)) {
			pr_info("memlat: %#lx: not in the linear map\n", addr[i]);
			continue;
		}
		p = page_address(pfn_to_page(pfn));
		for (j = 0; j < LEN / PAGE_SIZE; j++) {	/* pfn_valid() is not "mapped" */
			u64 v;

			if (copy_from_kernel_nofault(&v, (const char *)p + j * PAGE_SIZE, sizeof(v)))
				break;
		}
		if (j < LEN / PAGE_SIZE) {
			pr_info("memlat: %#lx: page %u not mapped\n", addr[i], j);
			continue;
		}
		local_irq_save(flags);
		t1 = pass(p);
		t2 = pass(p);
		local_irq_restore(flags);
		pr_info("memlat: %#lx: first pass %llu us, second %llu us (%llu ns/line)\n",
			addr[i], t1 / 1000, t2 / 1000, t2 / (LEN / 64));
	}
	return -EAGAIN;
}
module_init(memlat_init);
MODULE_DESCRIPTION("Times cached and uncached reads at physical addresses");
MODULE_LICENSE("GPL");
