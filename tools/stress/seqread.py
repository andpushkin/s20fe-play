# seqread.py FILE SECONDS : sequential O_DIRECT reads of 4 MiB, looping over FILE (no page cache)
import mmap, os, sys, time
f, dur = sys.argv[1], float(sys.argv[2])
fd = os.open(f, os.O_RDONLY | os.O_DIRECT)
size = os.fstat(fd).st_size // (4 << 20) * (4 << 20)
buf = mmap.mmap(-1, 4 << 20)
end = time.time() + dur; off = 0; total = 0
while time.time() < end:
    total += os.preadv(fd, [buf], off)
    off = (off + (4 << 20)) % size
print("read GB", round(total / 1e9, 1))
