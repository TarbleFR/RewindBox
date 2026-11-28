#!/usr/bin/env python3
"""Symbolize RewindBox cpuprof.txt captures (patch 0054/0074) with the S2ArmEngine ld map of the build that ran them.

usage: cpuprof_symbolize.py <S2ArmEngine.map.gz> <cpuprof.txt>... [--thread NAME ...] [--top N]
Prints, per thread name (summed over the captures), the samples (100 a second, 400 = one core for 4 s), the leaf functions (self) and the
S2ArmEngine functions on the stack (inclusive, once per sample). Addresses outside S2ArmEngine are named by their image (I lines).
"""
import bisect, collections, gzip, re, sys

args = sys.argv[1:]
top = 25; threads = None
if "--top" in args: i = args.index("--top"); top = int(args[i + 1]); del args[i:i + 2]
if "--thread" in args:
    i = args.index("--thread"); threads = set(); j = i + 1
    while j < len(args) and not args[j].startswith("--") and not args[j].endswith(".txt"): threads.add(args[j]); j += 1
    del args[i:j]
mapf, profs = args[0], args[1:]
addrs, names = [], []
with gzip.open(mapf, "rt", errors="replace") as f:
    on = False
    for l in f:
        if l.startswith("# Symbols:"): on = True; continue
        if not on or l.startswith("#"): continue
        m = re.match(r"0x([0-9A-F]+)\s+0x([0-9A-F]+)\s+\[\s*\d+\]\s+(.*)", l)
        if m and int(m.group(2), 16): addrs.append(int(m.group(1), 16)); names.append(m.group(3).strip())
order = sorted(range(len(addrs)), key=addrs.__getitem__); addrs = [addrs[i] for i in order]; names = [names[i] for i in order]
def sym(off):
    i = bisect.bisect_right(addrs, off) - 1
    return names[i] if i >= 0 else f"+{off:x}"
selfc = collections.defaultdict(collections.Counter); incl = collections.defaultdict(collections.Counter); total = collections.Counter()
for p in profs:
    images, tname = [], {}
    base = None
    for l in open(p, errors="replace"):
        t = l.split()
        if not t: continue
        if t[0] == "I":
            a = int(t[1], 16); images.append((a, " ".join(t[2:])))
            if t[2] == "S2ArmEngine": base = a
        elif t[0] == "M": images.append((int(t[1], 16), "guest:" + t[3]))
        elif t[0] == "T": tname[t[1]] = " ".join(t[4:])
    images.sort()
    ia = [a for a, _ in images]
    def name(pc):
        if base is not None and base <= pc < base + 0x4000000: return sym(pc - base)
        i = bisect.bisect_right(ia, pc) - 1
        return f"[{images[i][1]}]" if i >= 0 else "[?]"
    for l in open(p, errors="replace"):
        t = l.split()
        if not t or t[0] != "S": continue
        th = tname.get(t[1], "?")
        if threads and th not in threads: continue
        pcs = [int(x, 16) for x in t[2:]]
        if not pcs: continue
        total[th] += 1
        selfc[th][name(pcs[0])] += 1
        for n in {name(x) for x in pcs}: incl[th][n] += 1
for th, n in total.most_common():
    print(f"\n== {th}: {n} samples")
    print("  self:      " + "; ".join(f"{k} {v}" for k, v in selfc[th].most_common(top)))
    print("  inclusive: " + "; ".join(f"{k} {v}" for k, v in incl[th].most_common(top)))
