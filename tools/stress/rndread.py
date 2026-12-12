# rndread.py FILE SECONDS [BS] : random O_DIRECT reads of BS bytes (default 16 KiB) over FILE
import mmap, os, random, sys, time
f, dur = sys.argv[1], float(sys.argv[2]); bs = int(sys.argv[3]) if len(sys.argv) > 3 else 16384
fd = os.open(f, os.O_RDONLY | os.O_DIRECT)
nb = os.fstat(fd).st_size // bs
buf = mmap.mmap(-1, bs)
end = time.time() + dur; n = 0
while time.time() < end:
    os.preadv(fd, [buf], random.randrange(nb) * bs); n += 1
print("reads", n, "per s", int(n / dur))
