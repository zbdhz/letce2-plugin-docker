#!/usr/bin/env python3
import os, sys, time, glob

DUR = int(sys.argv[1]) if len(sys.argv) > 1 else 12
CATS = ['emane', 'iperf3', 'olsrd', 'otestpointd', 'emaneeventservice', 'otestpoint-broker']

def read_proc():
    procs = {}
    for d in glob.glob('/proc/[0-9]*'):
        try:
            with open(d + '/stat') as f:
                s = f.read()
            r = s.rfind(')')
            comm = s[s.rfind('(') + 1:r]
            fields = s[r + 2:].split()
            utime = int(fields[11]); stime = int(fields[12])
            procs[int(d.split('/')[-1])] = (comm, utime + stime)
        except Exception:
            pass
    return procs

def read_cpu():
    per = {}
    with open('/proc/stat') as f:
        for line in f:
            if line.startswith('cpu') and line[3].isdigit():
                parts = line.split()
                busy = sum(int(x) for x in parts[1:]) - int(parts[4]) - int(parts[5])
                total = sum(int(x) for x in parts[1:])
                per[parts[0]] = (busy, total)
    return per

p0 = read_proc()
c0 = read_cpu()
t0 = time.time()
time.sleep(DUR)
p1 = read_proc()
c1 = read_cpu()
dt = time.time() - t0

cat_cpu = {c: 0.0 for c in CATS}
cat_cnt = {c: 0 for c in CATS}
emane_procs = []
for pid, (comm, tot) in p1.items():
    if pid in p0 and comm == p0[pid][0]:
        delta = (tot - p0[pid][1]) / 100.0
        if delta > 0.05:
            if comm in cat_cpu:
                cat_cpu[comm] += delta
                cat_cnt[comm] += 1
                if comm == 'emane':
                    emane_procs.append(round(delta / dt, 2))
print(f'interval {dt:.1f}s; process CPU seconds (cores used avg):')
for c in CATS:
    print(f'  {c:22s} {cat_cpu[c]:8.2f} CPU-s  = {cat_cpu[c]/dt:6.2f} cores ({cat_cnt[c]} procs)')
tot_busy = 0; tot_all = 0
print('per-cpu busy%:')
for cp in sorted(c1, key=lambda x: int(x[3:])):
    b = c1[cp][0] - c0[cp][0]; t = c1[cp][1] - c0[cp][1]
    if t > 0:
        print(f'  {cp}: {100*b/t:5.1f}%')
