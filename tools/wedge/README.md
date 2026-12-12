# Tools for the crashes when memory runs out

These are the tools behind the README section "Crashes when memory runs out". A core of
the SM8250 stops in hardware when RAM is nearly full while the UFS disk is busy. These
tools reproduce the crash and show what each core was doing just before it stopped.

## Kernel modules

Build them against the kernel tree that `make kernel` leaves in `work/`, inside the builder
container:

```sh
docker run --rm -u $(id -u):$(id -g) -v $PWD:/src -w /src -e HOME=/src/work/.home s20fe-builder \
  make -C work/linux-<version> O=/src/work/kbuild ARCH=arm64 LLVM=1 M=/src/tools/wedge modules
```

| Module | What it does |
|---|---|
| `wedgesamp.ko` | Samples every core's program counter about 1000 times a second from a CPU-cycles perf counter. With `irqchip.gicv3_pseudo_nmi=1` the counter interrupt is an NMI, so it also samples code that runs with interrupts off. Two watcher threads, on cpu0 and cpu6, print a core's last 40 samples with a short backtrace as soon as it stops sampling while its idle time stops growing. That happens about 2 s after the core stops, long before the RCU panic. `echo 1 > /sys/module/wedgesamp/parameters/dump_now` prints every core's samples, to try it out. With `panic_on_silent=1` it panics right after that print, so the trail is the newest text in the crash record (pstore/ramoops, `/var/lib/systemd/pstore/` after the reboot) and needs no network log. |
| `ramsweep.ko` | Reads one word from every page of RAM that the kernel maps (`start=`, `end=` physical addresses), with fault-safe reads, logging every MB. A page that the secure world protects stops the reading core; the last logged address shows where. Always fails to load (`EAGAIN`) after the sweep, so it needs no rmmod. |
| `dmasweep.ko` | For each 2 MB block of RAM, in address order: takes the block from the page allocator (`alloc_contig_range`), has the UFS controller read 2 MB of `dev=` (default `/dev/sda`) into it, and gives it back. Finds memory that devices may not write. Only reads the disk. |
| `cmahold.ko` | Holds CMA ranges (`r0=base,size` ... `r3=`) so ordinary allocations cannot use them; ranges that are partly in use are held in 256 KB chunks. |
| `rangehold.ko` | Holds every free page of up to 8 physical ranges of ordinary RAM (`start=a,b end=c,d`) away from the page allocator until rmmod; pages in use are migrated out, in 2 MB blocks or 256 KB chunks. Used to bisect which RAM the crash needs. |
| `rangewatch.ko` | Like `rangehold.ko`, but fills the held pages with a value made from each word's own address and cleans it to DRAM; `echo 1 > /sys/module/rangewatch/parameters/check` reports every word a device changed. With `poison=1`, every word of the other ranges is a page/table descriptor and DMA address that points into the first range (a trap), to catch a stale IOMMU walk or DMA descriptor that reads them. |
| `memlat.ko` | Times two passes over 256 KB at each physical address (`addr=a,b,...`) through the linear map: RAM that is non-cacheable below Linux would be as slow on the second pass. |

Results on the S20 FE: `ramsweep` and `dmasweep` found nothing, and holding all free CMA
changed nothing. `tlbstorm`, `contend` and forced compaction (`echo 1 >
/proc/sys/vm/compact_memory` in a loop), each with full-speed disk reads, ran 10 minutes
without a crash. `rangehold.ko` found the RAM that matters: with `0xa0000000`-`0xbbafffff`
held (the RAM the UEFI firmware used), the disk swap storm ran 15 minutes; with only part
of it usable, it crashed (README, "Where it comes from"). `rangewatch.ko` saw no device
write into that RAM, plain or poisoned, and `memlat.ko` found it cacheable like the rest.

The cores' external debug registers (`0x07n10000`), whose PC sample register would show
where a hung core is stuck, are no help: debug is fused off (`EDAUTHSTATUS` = `0xAA`, the PC
sample reads `0xFFFFFFFF`), and a read without the QDSS clock on resets the phone at once.

## Programs

| Program | What it does |
|---|---|
| `memchurn.c` | `memchurn CYCLES NBUF MB [half]`: allocates NBUF blocks of MB megabytes, writes every page, and frees them, over and over. `120 64` (7.7 GB) on the 8 GB phone with swap on the disk crashed it within 2 minutes in 9 of 9 runs. `half` writes half-random data, so that zram has to store real data. |
| `kmsgd.c` | A log channel that keeps working while RAM is full: it locks itself in memory, runs as a real-time task, and streams new kernel messages to one TCP client, plus available memory and free swap once a second. The ssh log stream stops in that situation, because sshd itself gets paged out. Run it as root: `kmsgd 9999`. |
| `kcat.py` | The PC side of `kmsgd`: `python3 kcat.py PHONE 9999 log.txt` appends the stream with timestamps until it closes. |
| `tlbstorm.c` | `tlbstorm SECONDS [THREADS]`: every thread writes and drops (`MADV_DONTNEED`) a page of its own in a loop, about 565,000 broadcast TLB invalidations a second over 8 cores, without memory pressure. |
| `contend.c` | `contend SECONDS [THREADS]`: all cores hammer the same few cache lines with atomic adds, compare-and-swap and false sharing, as direct reclaim does on its locks. |

Build the programs on the phone: `gcc -O2 -o memchurn memchurn.c`, `gcc -O2 -o kmsgd kmsgd.c`.

## A capture run

1. On the phone, as root: start `kmsgd 9999` (for example with `systemd-run`), then
   `insmod wedgesamp.ko`.
2. On the PC: `python3 kcat.py <phone-ip> 9999 run.log`.
3. On the phone: `./memchurn 100000 120 64`.
4. After the crash, `run.log` holds `wedgesamp: cpuN SILENT` and the samples of that core,
   followed by the RCU stall report.

Without the network log: `insmod wedgesamp.ko panic_on_silent=1`, run the load, and after
the reboot read `/var/lib/systemd/pstore/dmesg-ramoops-*` (the record has ECC, so it
survives the reset). `tools/stress/run.sh` does all of this from the host and reports
whether the phone survived.

Keep the number of swap tests low: one run writes tens of GB of swap to the phone's flash.
