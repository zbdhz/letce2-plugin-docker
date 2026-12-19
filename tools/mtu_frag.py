#!/usr/bin/env python3
import subprocess, sys

n = int(sys.argv[1])
sums = {}
for i in range(1, n + 1):
    c = f'letce2-node-{i}'
    try:
        out = subprocess.check_output(['docker', 'exec', c, 'cat', '/proc/net/snmp'],
                                      stderr=subprocess.DEVNULL, timeout=5).decode()
    except Exception as e:
        print(f'ERROR {c}: {e}', file=sys.stderr)
        continue
    keys = None
    for line in out.splitlines():
        if not line.startswith('Ip:'):
            continue
        fields = line.split()
        if keys is None:
            keys = fields
        else:
            d = dict(zip(keys, fields))
            for k in ['InReceives', 'OutRequests', 'FragOKs', 'FragCreates',
                      'ReasmReqds', 'ReasmOKs', 'ReasmFails']:
                sums[k] = sums.get(k, 0) + int(d.get(k, 0))
print(' '.join(f'{k}={sums.get(k, 0)}' for k in
               ['InReceives', 'OutRequests', 'FragOKs', 'FragCreates',
                'ReasmReqds', 'ReasmOKs', 'ReasmFails']))
