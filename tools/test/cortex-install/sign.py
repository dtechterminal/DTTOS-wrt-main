#!/usr/bin/env python3
"""sign.py DIR: sign DIR/srv/SHA256SUMS with the throwaway keys (release
signature format v1, tools/release/lib.sh) and write GitHub's release.json."""
import base64, hashlib, json, subprocess, sys
d = sys.argv[1]
out = ['g2425g-signature v1']
for a in ('ed25519', 'ml-dsa-65'):
    k = f'{d}/keys/{a}.key'
    der = subprocess.check_output(['openssl', 'pkey', '-in', k, '-pubout', '-outform', 'DER'])
    sig = subprocess.check_output(['openssl', 'pkeyutl', '-sign', '-rawin', '-inkey', k, '-in', d + '/srv/SHA256SUMS'])
    out.append(f'{a} {hashlib.sha256(der).hexdigest()[:16]} {base64.b64encode(sig).decode()}')
open(d + '/srv/SHA256SUMS.sig', 'w').write('\n'.join(out) + '\n')
v = json.load(open(d + '/srv/cortex.json'))['version']
json.dump({'tag_name': 'v' + v, 'draft': False, 'prerelease': False, 'published_at': '2027-01-02T00:00:00Z', 'body': '- x',
           'html_url': 'https://github.com/dtechterminal/luci-cortex/releases/tag/v' + v,
           'assets': [{'name': n} for n in ('cortex.json', 'SHA256SUMS', 'SHA256SUMS.sig', 'cortex-mipsel_24kc.tar')]}, open(d + '/srv/release.json', 'w'))
