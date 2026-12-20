#!/usr/bin/env python3
"""Parse one queue-bench.sh run into normalized metrics (JSON + CSV row)."""
import glob
import json
import os
import sys


def parse_perf(path):
    out = {}
    if not os.path.exists(path):
        return out
    with open(path) as f:
        for line in f:
            parts = line.strip().split(',')
            if len(parts) < 3:
                continue
            val, unit, event = parts[0].strip(), parts[1].strip(), parts[2].strip()
            if not val or val.startswith('<'):
                continue
            try:
                v = float(val)
            except ValueError:
                continue
            out[event] = (v, unit)
    return out


def main():
    if len(sys.argv) < 5:
        print('usage: bench-metrics.py <outdir> <tag> <N> <DUR> [image] [procs]', file=sys.stderr)
        sys.exit(2)
    outdir, tag, n, dur = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    image = sys.argv[5] if len(sys.argv) > 5 else ''
    procs = int(sys.argv[6]) if len(sys.argv) > 6 else 0

    perf = parse_perf(os.path.join(outdir, 'perf.csv'))
    cpu_s = perf.get('task-clock', (0.0, 'msec'))[0] / 1000.0
    cycles = perf.get('cycles', (0.0, ''))[0]
    instructions = perf.get('instructions', (0.0, ''))[0]

    pairs = []
    for path in sorted(glob.glob(os.path.join(outdir, f'n{n}-p*.json'))):
        try:
            with open(path) as f:
                j = json.load(f)
            s = j['end']['sum']
            sent_mbps = s['bits_per_second'] / 1e6
            loss = s.get('lost_percent', 0.0)
            delivered = sent_mbps * (1.0 - loss / 100.0)
            pairs.append((delivered, loss, s.get('jitter_ms', 0.0)))
        except Exception:
            continue

    if not pairs:
        print(f'{tag}: no iperf results in {outdir}', file=sys.stderr)
        sys.exit(1)

    delivered = [p[0] for p in pairs]
    loss = sum(p[1] for p in pairs) / len(pairs)
    jitter = sum(p[2] for p in pairs) / len(pairs)
    agg = sum(delivered)
    metrics = {
        'tag': tag,
        'image': image,
        'n': n,
        'dur': dur,
        'emane_procs': procs,
        'delivered_mbps': round(agg, 3),
        'min_pair_mbps': round(min(delivered), 3),
        'max_pair_mbps': round(max(delivered), 3),
        'loss_pct': round(loss, 3),
        'jitter_ms': round(jitter, 3),
        'emane_cpu_s': round(cpu_s, 3),
        'emane_cores': round(cpu_s / dur, 3),
        'cycles': int(cycles),
        'instructions': int(instructions),
    }
    with open(os.path.join(outdir, 'metrics.json'), 'w') as f:
        json.dump(metrics, f, indent=2)

    cols = ['tag', 'image', 'n', 'dur', 'emane_procs', 'delivered_mbps',
            'min_pair_mbps', 'max_pair_mbps', 'loss_pct', 'jitter_ms',
            'emane_cpu_s', 'emane_cores', 'cycles', 'instructions']
    print(','.join(str(metrics[c]) for c in cols))


if __name__ == '__main__':
    main()
