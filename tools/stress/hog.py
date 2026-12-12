# hog.py SECONDS TARGET_MB : hold MemAvailable near TARGET_MB by growing/shrinking 64 MiB chunks,
# touching them so the kernel must keep reclaiming and swapping; backs off when swap use
# passes 1 GB. First in line for the OOM killer.
import os, random, sys, time
open("/proc/self/oom_score_adj", "w").write("1000")
dur, target = float(sys.argv[1]), int(sys.argv[2]); C = 64 << 20; chunks = []; end = time.time() + dur
def meminfo(key):
    for l in open("/proc/meminfo"):
        if l.startswith(key): return int(l.split()[1]) // 1024
def avail():
    # never push swap use past 1 GB: an exhausted swap freezes the phone by itself
    a = meminfo("MemAvailable")
    return a if meminfo("SwapTotal") - meminfo("SwapFree") < 1024 else 0
t = 0
while time.time() < end:
    a = avail()
    if a > target + 100: b = bytearray(C); b[::4096] = b"\x01" * (C // 4096); chunks.append(b)
    elif a < target - 50 and chunks: chunks.pop()
    if chunks:
        c = random.choice(chunks); c[::4096] = bytes([random.randrange(256)]) * (C // 4096)
    time.sleep(0.05 if a > target + 100 else 0.3)
    if time.time() - t > 10: t = time.time(); print(time.strftime("%T"), "hog", len(chunks) * 64, "MB avail", a, flush=True)
