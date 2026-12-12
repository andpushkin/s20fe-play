# cacheread.py FILE SECONDS : buffered sequential reads (through the page cache) that drop
# each 64 MB back out of the cache at once, so the disk DMA keeps landing in fresh pages
# that are freed and reused, without filling RAM (no reclaim)
import os, sys, time
f, dur = sys.argv[1], float(sys.argv[2])
fd = os.open(f, os.O_RDONLY)
size = os.fstat(fd).st_size
end = time.time() + dur; off = 0; total = 0; CH = 64 << 20
while time.time() < end:
    n = 0
    while n < CH:
        b = os.pread(fd, 4 << 20, off + n)
        if not b: break
        n += len(b)
    os.posix_fadvise(fd, off, CH, os.POSIX_FADV_DONTNEED)
    total += n; off = (off + CH) % (size - CH)
print("read GB", round(total / 1e9, 1))
