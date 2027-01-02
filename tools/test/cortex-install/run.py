#!/usr/bin/env python3
"""run.py DIR CASE: one case of the cortex-install test, in a user and mount
namespace of its own (test.sh starts it with unshare -Urm)."""
import base64, glob, hashlib, io, json, os, re, shutil, subprocess, sys, tarfile, tempfile, time

D, CASE = os.path.abspath(sys.argv[1]), sys.argv[2]
T = os.environ['CASE_DIR']
OLD, NEW = '1.400.10', json.load(open(D + '/srv/cortex.json'))['version']
PACKAGES = json.load(tarfile.open(glob.glob(D + '/srv/cortex-*.tar')[0]).extractfile('./info.json'))['packages']
CONF = '/etc/config/cortex-update'


def sh(*a, **k):
    return subprocess.run(a, check=True, **k)


def must(ok, what):
    if not ok:
        raise AssertionError(what)


def packages(root):
    """what apk's database says is installed"""
    d = {}
    for s in open(root + '/lib/apk/db/installed').read().split('\n\n'):
        m = dict(l.split(':', 1) for l in s.split('\n') if l[1:2] == ':')
        if 'P' in m:
            d[m['P']] = m['V']
    return d


UPDATER = packages(D + '/img')['cortex-update']


class Router:
    """image + a flash of `size`, as on a router: /rom, and an overlay on it"""

    def __init__(self, size='40m', img=None):
        self.n = getattr(Router, 'count', 0) + 1
        Router.count = self.n
        self.t = f'{T}/r{self.n}'
        os.makedirs(self.t)
        sh('mount', '-t', 'tmpfs', '-o', f'size={size}', 'flash', self.t)
        for d in ('up', 'work'):
            os.mkdir(f'{self.t}/{d}')
        self.ram = f'{T}/ram{self.n}'
        self.r = f'{T}/root{self.n}'
        os.makedirs(self.ram)
        os.makedirs(self.r)
        self.srv = f'{T}/srv{self.n}'
        shutil.copytree(D + '/srv', self.srv)
        self.img = img or D + '/img'
        self.mount()
        self.boot(first=True)

    def mount(self):
        r, x = self.r, D + '/x86'
        sh('mount', '-t', 'overlay', 'o', '-o', f'lowerdir={self.img},upperdir={self.t}/up,workdir={self.t}/work', r)
        sh('mount', '--bind', self.img, r + '/rom')
        sh('mount', '-t', 'tmpfs', 'ram', r + '/tmp')
        for a, b in (('/bin/busybox', '/bin/busybox'), ('/bin/apk', '/usr/bin/apk'), ('/bin/ucode', '/usr/bin/ucode'),
                     ('/bin/ubus', '/bin/ubus'), ('/bin/curl', '/usr/bin/curl'),
                     ('/bin/rc.common', '/etc/rc.common'), ('', '/x86'), ('/lib', '/lib64'), ('/lib/cut.so', None)):
            if b:
                sh('mount', '--bind', x + a, r + b)
        sh('mount', '--bind', self.srv, r + '/srv')
        sh('mount', '-t', 'tmpfs', '-o', 'mode=755', 'dev', r + '/dev')
        for n in ('null', 'zero', 'urandom', 'random'):
            open(f'{r}/dev/{n}', 'w').close()
            sh('mount', '--bind', '/dev/' + n, f'{r}/dev/{n}')
        os.makedirs(r + '/tmp/fake')
        os.makedirs(r + '/tmp/run')
        os.makedirs(r + '/tmp/lock')
        os.makedirs(r + '/tmp/log')
        open(self.ram + '/rpcd', 'w').write('''#!/bin/sh
[ -e /tmp/fake/rpcd-broken ] && { : > /tmp/fake/objects; exit 0; }
echo "rpcd $1" >> /tmp/fake/log
{ printf 'session\\nuci\\nservice\\nsystem\\ncortex.voice\\n'; for f in /usr/share/rpcd/ucode/*.uc; do tr '\\n\\t' '  ' < "$f" | grep -o "return { *'[a-z0-9.-]*'" | tail -n 1 | sed "s/.*'\\(.*\\)'/\\1/"; done; } | sort -u > /tmp/fake/objects
''')
        os.chmod(self.ram + '/rpcd', 0o755)
        open(self.ram + '/logger', 'w').write('#!/bin/sh\n[ "$1" = -t ] && shift 2\necho "$*" >> /tmp/fake/syslog\n')
        os.chmod(self.ram + '/logger', 0o755)
        open(self.ram + '/uci', 'w').write(r'''#!/bin/sh
case $1 in
-q) [ "$2" = get ] && sed -n "s/^[ 	]*option ${3##*.} '\(.*\)'.*/\1/p" /etc/config/${3%%.*} | grep . ;;
set) c=${2%%.*}; kv=${2#*.*.}; k=${kv%%=*}; v=${kv#*=}
	{ grep -v "^[ 	]*option $k " /etc/config/$c; printf "\toption %s '%s'\n" "$k" "$v"; } > /etc/config/.$c && mv /etc/config/.$c /etc/config/$c ;;
esac
''')
        os.chmod(self.ram + '/uci', 0o755)
        sh('mount', '--bind', self.ram + '/rpcd', r + '/etc/init.d/rpcd')
        sh('mount', '--bind', self.ram + '/uci', r + '/sbin/uci')
        for l in ('/usr/bin/logger',):
            # a link to busybox in the image: a folder in PATH comes first
            os.makedirs(r + '/tmp/bin', exist_ok=True)
            shutil.copy(self.ram + '/logger', r + '/tmp/bin/logger')

    def umount(self):
        sh('umount', '-R', '-l', self.r)

    def run(self, cmd, cut=None, count=False, timeout=60):
        """a command on the router; cut=N: the power goes at the Nth change"""
        for f in ('steps',):
            p = self.r + '/tmp/fake/steps'
            if cut or count:
                open(p, 'wb').write((0).to_bytes(4, 'little') + (cut or 0).to_bytes(4, 'little'))
            elif os.path.exists(p):
                os.unlink(p)
        env = {'PATH': '/tmp/bin:/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': '/root'}
        if cut or count:
            env['LD_PRELOAD'] = '/x86/lib/cut.so'
        p = subprocess.run(['unshare', '-pf', '--kill-child', '--mount-proc=' + self.r + '/proc', '/usr/bin/env', '-i'] +
                           [f'{k}={v}' for k, v in env.items()] + [D + '/x86/lib/ld-linux-x86-64.so.2', '--library-path', D + '/x86/lib', D + '/x86/bin/busybox', 'chroot', self.r, '/bin/sh', '-c', cmd + '\nexit $?'],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        self.out = p.stdout.decode(errors='replace')
        self.rc = p.returncode
        if count:
            self.steps = int.from_bytes(open(self.r + '/tmp/fake/steps', 'rb').read(4), 'little')
        return self.out

    def boot(self, first=False):
        """a start: memory empty, the recovery, rpcd, the services"""
        if not first:
            self.umount()
            self.mount()
        f = self.r + '/tmp/fake/'
        for n in ('services', 'log', 'syslog', 'objects', 'grants'):
            open(f + n, 'w').close()
        open(f + 'pid', 'w').write('1000\n')
        if first:
            # the first start runs these and removes them
            self.run('rm -f /etc/uci-defaults/*')
        self.run('/etc/init.d/cortex-recover boot; /etc/init.d/rpcd start; for s in /etc/rc.d/S??cortex-*; do case $s in *recover|*update) ;; *) /etc/init.d/${s#/etc/rc.d/S??} start ;; esac; done')
        open(f + 'log', 'w').close()

    def cli(self, args, **k):
        # a test does not want the 45 seconds a router gets
        out = self.run('/usr/sbin/cortex-update ' + args + ' --patience 4', **k)
        try:
            return json.loads(out.strip().splitlines()[-1])
        except Exception:
            return {'ok': None, 'out': out}

    def update(self, **k):
        c = self.cli('cortex-check')
        must(c.get('ok'), f'check: {c}')
        return self.cli('cortex-install --wait', **k)

    def read(self, p):
        try:
            return open(self.r + p).read()
        except FileNotFoundError:
            return None

    def write(self, p, s):
        open(self.r + p, 'w').write(s)

    def version(self):
        v, w = self.read('/lib/cortex/version').strip(), self.read('/usr/share/cortex/version').strip()
        must(v == w, f'two versions: {v} and {w}')
        return v

    def tree(self):
        """{path: what} of everything on the flash side, as programs see it"""
        out = {}
        for d, dirs, files in os.walk(self.r):
            rel = d[len(self.r):]
            dirs[:] = [x for x in dirs if rel + '/' + x not in ('/rom', '/tmp', '/proc', '/dev', '/x86', '/srv', '/lib64', '/var')]
            for f in files + [x for x in dirs if os.path.islink(f'{d}/{x}')]:
                p = f'{d}/{f}'
                out[f'{rel}/{f}'] = ('-> ' + os.readlink(p)) if os.path.islink(p) else (open(p, 'rb').read(), os.stat(p).st_mode & 0o777)
        return out

    def same_as(self, want, skip=(), what=''):
        now = self.tree()
        for t in (now, want):
            # the order in apk's database means nothing
            d = t['/lib/apk/db/installed']
            t['/lib/apk/db/installed'] = (b'\n\n'.join(sorted(d[0].strip().split(b'\n\n'))), d[1])
        bad = [p for p in sorted(set(now) | set(want)) if now.get(p) != want.get(p) and not re.match(r'/lib/cortex/last$|/etc/crontabs/cron\.update$|/lib/apk/db/(lock)|' + '|'.join(skip or ['$^']), p)]
        must(not bad, f'{what}: not as before: {bad[:8]} ({len(bad)})')

    def db(self):
        return packages(self.r)

    def complete(self, v):
        """a whole Cortex of version v, all of it and nothing half"""
        must(self.version() == v, f'version {self.version()}, not {v}')
        left = self.run('find / -xdev \\( -name ".apk.*" -o -name "*.cortex-new" -o -name "*.apk-new" -o -name "undo*" \\) ! -name undo ! -path "/rom/*" ! -path "/tmp/*"').strip()
        must(not left, 'left over: ' + left)
        bad = self.run('apk audit --system --no-network 2>/dev/null | grep -E "cortex|luci" | grep -vE "etc/config|etc/uci-defaults|bin/cortex-sigverify|etc/crontabs|lib/cortex/|share/cortex/|cortex/logo.svg|share/cortex-update/keys/test"').strip()
        must(not bad, 'apk audit: ' + bad[:300])
        must(self.db()['cortex-update'] == (PACKAGES['cortex-update'] if v == NEW else UPDATER), 'cortex-update is ' + self.db()['cortex-update'])


exec(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'cases.py')).read())
t0 = time.time()
try:
    note = CASES[CASE]()
    print(f'ok   {CASE}{": " + note if note else ""} ({time.time() - t0:.0f} s)')
except Exception as e:
    print(f'FAIL {CASE}: {type(e).__name__}: {e}')
    sys.exit(1)
