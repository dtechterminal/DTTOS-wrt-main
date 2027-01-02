# the cases of run.py (which reads this file); each returns a note or raises
CASES = {}


def case(f):
    CASES[f.__name__.replace('_', '-')] = f
    return f


def expect(r, res, ok, text=''):
    must(res.get('ok') is ok and text in str(res.get('error', '')), f'{res} syslog: {r.read("/tmp/fake/syslog")[-400:]}')


@case
def update():
    r = Router()
    before = r.tree()
    r.write(CONF, r.read(CONF).replace("option time '03:00'", "option time '04:10'"))
    for f in ('/etc/g2425g-release', '/etc/g2425g-commit-pending'):
        if r.read(f) is None:
            r.write(f, 'x')
    fw = {p: r.read(p) for p in ('/etc/g2425g-release', '/etc/g2425g-commit-pending')}
    s0 = r.read('/tmp/fake/services')
    res = r.update()
    expect(r, res, True)
    r.complete(NEW)
    must('04:10' in r.read(CONF), 'the setting is lost')
    must(f"option cortex '{NEW}'" in r.read(CONF), 'the version is not remembered')
    must(all(r.read(p) == v for p, v in fw.items()), 'a firmware counter file changed')
    must('id="own"' in r.read('/www/luci-static/cortex/logo.svg'), "the router's own logo is gone")
    db = r.db()
    must(all(db.get(n) == v for n, v in PACKAGES.items()), f'not the packages of the release: {db}')
    world = r.read('/etc/apk/world')
    must(world == before['/etc/apk/world'][0].decode(), 'the wish list of apk changed')
    pid = lambda s: {l.split()[0]: l.split()[1] for l in s.splitlines()}
    a, b = pid(s0), pid(r.read('/tmp/fake/services'))
    new = sorted(n for n in a if a[n] != b.get(n))
    # the services whose program, or a module of it, is another one now, and no others
    now = r.tree()
    prog = {l.split()[0]: [w for w in l.split()[2:] if w in before] for l in s0.splitlines()}

    def uses(w, seen):
        # itself and the cortex modules it imports
        if w in now and w not in seen and not isinstance(now[w], str):
            seen.add(w)
            for m in re.findall(rb'''(?:from|require\()[ \t]*['"](cortex\.[a-z0-9_.]+)['"]''', now[w][0]):
                uses('/usr/share/ucode/' + m.decode().replace('.', '/') + '.uc', seen)
        return seen
    want = sorted(n for n in a if any(w not in before or before[w][0] != now[w][0] for p in prog[n] for w in uses(p, set())))
    must(want and len(want) < len(a), f'the release has to change some of the services, not {want} of {sorted(a)}')
    # a package may restart its own service when it is upgraded
    with tarfile.open(fileobj=io.BytesIO(now['/lib/apk/db/scripts.tar.gz'][0])) as t:
        own = {n for m in t if m.isfile() for n in re.findall(r'/etc/init\.d/([\w-]+) restart', t.extractfile(m).read().decode())}
    must(set(want) <= set(new) <= set(want) | own, f'restarted: {new}, changed: {want}, by their package: {sorted(own)}')
    log = r.read('/tmp/fake/log')
    must(not re.search(r'^(network|firewall|dnsmasq|uhttpd|asterisk|wpad)', log, re.M), 'a service of the firmware was touched: ' + log)
    last = r.read('/lib/cortex/last')
    must('result=ok' in last and f'to={NEW}' in last, last)
    expect(r, r.cli('cortex-install --wait'), False, 'up to date')
    r.boot()
    r.complete(NEW)
    return 'restarted only ' + ', '.join(new)


@case
def service_gone():
    """the new version has one start script less: its service stops, and no other does"""
    r = Router()
    db = r.read('/lib/apk/db/installed')
    at = db.index('\nF:', db.index('\nP:luci-app-cortex\n'))
    script = '#!/bin/sh /etc/rc.common\nSTART=95\nSTOP=9\n'
    # with its sum: apk leaves a file that somebody changed
    sha = base64.b64encode(hashlib.sha256(script.encode()).digest()[:20]).decode()
    r.write('/lib/apk/db/installed', db[:at] + f'\nF:etc/init.d\nR:cortex-old\na:0:0:755\nZ:Q1{sha}' + db[at:])
    for n in ('cortex-old', 'by-hand'):
        r.write('/etc/init.d/' + n, script)
        os.chmod(r.r + '/etc/init.d/' + n, 0o755)
        for l in ('S95', 'K9'):
            os.symlink('../init.d/' + n, f'{r.r}/etc/rc.d/{l}{n}')
        r.write('/tmp/fake/services', r.read('/tmp/fake/services') + f'{n} 77 /usr/sbin/{n}\n')
    a = {l.split()[0] for l in r.read('/tmp/fake/services').splitlines()}
    expect(r, r.update(), True)
    r.complete(NEW)
    b = {l.split()[0] for l in r.read('/tmp/fake/services').splitlines()}
    must(a - b == {'cortex-old'}, f'stopped: {sorted(a - b)}')
    links = lambda n: sorted(l for l in os.listdir(r.r + '/etc/rc.d') if l.endswith(n))
    must(r.read('/etc/init.d/cortex-old') is None and not links('cortex-old'), f'left: {links("cortex-old")}')
    must(links('by-hand') == ['K9by-hand', 'S95by-hand'], 'the links of another service')
    dead = [l for l in os.listdir(r.r + '/etc/rc.d') if not os.path.lexists(f'{r.r}/etc/init.d/' + re.sub(r'^[SK]\d+', '', l))]
    must(not dead, f'links to nothing: {dead}')
    must(re.findall(r'^(\S+) delete$', r.read('/tmp/fake/log'), re.M) == ['cortex-old'], 'asked procd for more than that')


@case
def service_new_and_back():
    """the new version starts one service more, and does not work: it stops again"""
    r = Router()
    n = 'cortex-latency'
    must(re.search(rf'^{n} ', r.read('/tmp/fake/services'), re.M), 'it runs in the image')
    db = r.read('/lib/apk/db/installed')
    must(f'\nR:{n}\n' in db, 'its script is a package\'s')
    i = db.index('\nF:etc/init.d\n', db.index(f'\nP:{n}\n'))
    j = db.index(f'\nR:{n}\n', i)
    k = re.compile(r'\n(?![aZ]:)').search(db, j + 1).start()
    r.write('/lib/apk/db/installed', db[:j] + db[k:])
    r.run(f'/etc/init.d/{n} stop; /etc/init.d/{n} disable; rm /etc/init.d/{n}')
    # an older one is installed, so that the update brings the script
    s = r.read('/lib/apk/db/installed')
    m = re.compile(rf'(P:{n}\nV:)[^\n]*').search(s)
    r.write('/lib/apk/db/installed', s[:m.start()] + f'P:{n}\nV:0.9-r1' + s[m.end():])
    before = r.tree()
    r.cli('cortex-check')
    shutil.copy(D + '/x86/bin/curl', r.ram + '/curl')
    s = open(r.ram + '/curl').read().replace('https://127.0.0.1/*)', f'https://127.0.0.1/*) [ "$(cat /lib/cortex/version)" = 1.400.10 ] || {{ /etc/init.d/{n} start; /etc/init.d/{n} enable; exit 7; }};')
    open(r.ram + '/curl', 'w').write(s)
    sh('mount', '--bind', r.ram + '/curl', r.r + '/usr/bin/curl')
    res = r.cli('cortex-install --wait')
    expect(r, res, False, 'login page')
    must(res.get('back') is True, 'did not go back')
    must(not re.search(rf'^{n} ', r.read('/tmp/fake/services'), re.M), 'it still runs')
    asked = re.findall(r'^(\S+) delete$', r.read('/tmp/fake/log'), re.M)
    must(n in asked and not [x for x in asked if f'/etc/init.d/{x}' in before], f'asked procd to stop {asked}')
    r.same_as(before, what='after going back', skip=('/usr/bin/curl', '/etc/init.d/rpcd'))


@case
def broken_login():
    r = Router()
    before = r.tree()
    r.cli('cortex-check')
    # the page stops working once the new files are there
    shutil.copy(D + '/x86/bin/curl', r.ram + '/curl')
    s = open(r.ram + '/curl').read().replace('https://127.0.0.1/*)', 'https://127.0.0.1/*) [ "$(cat /lib/cortex/version)" = 1.400.10 ] || exit 7;')
    open(r.ram + '/curl', 'w').write(s)
    sh('mount', '--bind', r.ram + '/curl', r.r + '/usr/bin/curl')
    res = r.cli('cortex-install --wait')
    expect(r, res, False, 'login page')
    must(res.get('back') is True, 'did not go back')
    r.complete(OLD)
    r.same_as(before, what='after going back', skip=('/usr/bin/curl', '/etc/init.d/rpcd'))
    must('result=back' in r.read('/lib/cortex/last') and 'why=health' in r.read('/lib/cortex/last'), r.read('/lib/cortex/last'))
    must(json.loads(r.run('cat /tmp/run/cortex-update/cortex-progress.json'))['phase'] == 'back', 'progress')
    # it does not try that version again by itself
    r.write(CONF, r.read(CONF).replace("option auto_install '0'", "option auto_install '1'"))
    a = r.cli('auto')
    must('did not work here' in str(a.get('cortex')), str(a))


@case
def broken_rpcd():
    r = Router()
    before = r.tree()
    r.cli('cortex-check')
    # the new plugin does not load
    s = open(r.ram + '/rpcd').read().replace('| sort -u', '| { if [ "$(cat /lib/cortex/version)" = 1.400.10 ]; then cat; else grep -v cortex.hw; fi; } | sort -u')
    open(r.ram + '/rpcd', 'w').write(s)
    res = r.cli('cortex-install --wait')
    expect(r, res, False, 'rpcd does not offer cortex.hw')
    r.complete(OLD)
    r.same_as(before, what='after going back', skip=('/usr/bin/curl', '/etc/init.d/rpcd'))


@case
def no_space():
    r = Router(size='40m')
    before = r.tree()
    r.cli('cortex-check')
    # fill the flash up to 1 MB
    st = os.statvfs(r.r)
    open(r.r + '/root/full', 'wb').write(b'x' * (st.f_bavail * st.f_bsize - 1000000))
    res = r.cli('cortex-install --wait')
    expect(r, res, False, 'not enough space')
    os.unlink(r.r + '/root/full')
    r.same_as(before, what='nothing changed')
    return res['error']


@case
def full_in_the_middle():
    """something else fills the flash while apk writes: back to the old one,
    with the flash still full"""
    done = []
    for room in (0, 300000, 900000, 1800000):
        r = Router()
        before = r.tree()
        r.cli('cortex-check')
        open(r.ram + '/apk', 'w').write(open(D + '/x86/bin/apk').read().replace('exec', f'''case "$*" in *simulate*) ;; *"add --upgrade"*)
    n=$(($(df -k / | awk 'END {{ print $4 }}') - {room // 1024})); dd if=/dev/urandom of=/root/full bs=1024 count=$n 2>/dev/null ;; esac
exec''', 1))
        os.chmod(r.ram + '/apk', 0o755)
        sh('mount', '--bind', r.ram + '/apk', r.r + '/usr/bin/apk')
        res = r.cli('cortex-install --wait')
        must(res.get('ok') is False and res.get('back') is True, f'{room}: {res} {r.read("/tmp/fake/syslog")[-500:]}')
        r.boot()
        r.complete(OLD)
        r.same_as(before, what=f'{room} bytes free', skip=('/root/full',))
        done.append(res['error'][-60:].replace('\n', ' '))
    return ', '.join(done)


@case
def wrong_keys():
    # a changed checksum list, no signature, another key, a changed bundle
    r = Router()
    before = r.tree()
    sums = open(r.srv + '/SHA256SUMS').read()
    good = open(r.srv + '/SHA256SUMS.sig').read()
    open(r.srv + '/SHA256SUMS', 'w').write(sums.replace('a', 'b'))
    c = r.cli('cortex-check')
    must('signature' in str(c.get('error')), str(c))
    open(r.srv + '/SHA256SUMS', 'w').write(sums)
    for bad in ('', 'g2425g-signature v1\n', good.splitlines()[0] + '\n' + good.splitlines()[1] + '\n'):
        r.run('rm -rf /tmp/run/cortex-update')
        open(r.srv + '/SHA256SUMS.sig', 'w').write(bad)
        c = r.cli('cortex-check')
        must('signature' in str(c.get('error')), f'{bad[:30]!r}: {c}')
        must(r.cli('cortex-install --wait').get('ok') is False, 'installed without a signature')
    open(r.srv + '/SHA256SUMS.sig', 'w').write(good)
    r.run('rm -rf /tmp/run/cortex-update')
    must(r.cli('cortex-check').get('ok'), 'the good one')
    tar = r.srv + '/cortex-mipsel_24kc.tar'
    b = bytearray(open(tar, 'rb').read())
    b[len(b) // 2] ^= 1
    open(tar, 'wb').write(b)
    expect(r, r.cli('cortex-install --wait'), False, 'does not match')
    # by hand: a bundle whose package key this router does not trust
    r.run('cp /rom/etc/apk/keys/openwrt-snapshots.pem /tmp/k; rm /etc/apk/keys/public-key.pem')
    shutil.copy(D + '/srv/cortex-mipsel_24kc.tar', r.r + '/tmp/b.tar')
    expect(r, r.cli('cortex-file /tmp/b.tar'), False, 'do not fit')
    r.run('cp -p /rom/etc/apk/keys/public-key.pem /etc/apk/keys/')
    r.same_as(before, what='nothing changed')
    shutil.copy(D + '/srv/cortex-mipsel_24kc.tar', r.r + '/tmp/b.tar')
    expect(r, r.cli('cortex-file /tmp/b.tar'), True)
    r.complete(NEW)


@case
def old_firmware():
    r = Router()
    before = r.tree()
    r.write('/lib/cortex/base', 'LEVEL=0\n')
    must(r.cli('cortex-check').get('ok'), 'check')
    expect(r, r.cli('cortex-install --wait'), False, 'needs firmware v2027.1.1 or newer')
    r.write('/lib/cortex/base', before['/lib/cortex/base'][0].decode())
    # a firmware without the undo (from before): nothing happens
    r.run('mv /lib/cortex/undo /tmp/u')
    expect(r, r.cli('cortex-install --wait'), False, 'cannot update Cortex')
    r.run('cp -p /rom/lib/cortex/undo /lib/cortex/undo')
    r.same_as(before, what='nothing changed')


@case
def downgrade():
    r = Router()
    for v in ('9.0.0', NEW):
        r.write('/lib/cortex/version', v + '\n')
        r.write('/usr/share/cortex/version', v + '\n')
        r.run('rm -rf /tmp/run/cortex-update')
        r.cli('cortex-check')
        expect(r, r.cli('cortex-install --wait'), False, 'up to date')
    # an old signed release published again under a newer tag
    r.run('rm -rf /tmp/run/cortex-update')
    rel = json.load(open(r.srv + '/release.json'))
    rel['tag_name'] = 'v99.0.0'
    json.dump(rel, open(r.srv + '/release.json', 'w'))
    c = r.cli('cortex-check')
    must('published again' in str(c.get('error')), str(c))


def newer_image(old):
    """another image for the same router: everything of version NEW in it, or (old) today's"""
    i = f'{T}/img2'
    if os.path.exists(i):
        return i
    sh('cp', '-a', D + '/img', i)
    r = Router(img=i)
    expect(r, r.update(), True)
    # the updated router's files are the next image
    sh('cp', '-a', r.r + '/lib/apk', r.r + '/lib/cortex', i + '/lib/')
    sh('cp', '-a', r.r + '/usr/share', r.r + '/usr/sbin', i + '/usr/')
    sh('cp', '-a', r.r + '/www', i + '/')
    sh('cp', '-a', r.r + '/etc/init.d', r.r + '/etc/rc.d', i + '/etc/')
    shutil.rmtree(i + '/lib/cortex/last', ignore_errors=True)
    return i


@case
def later_firmware():
    """sysupgrade keeps settings only: the flash side is empty but for them"""
    r = Router()
    expect(r, r.update(), True)
    conf = r.read(CONF)
    # the next firmware, with today's (older) Cortex
    n = Router()
    n.write(CONF, conf)
    n.boot()
    n.complete(OLD)
    must(n.db()['luci-app-cortex'] != r.db()['luci-app-cortex'], 'the old app is hidden')
    must(f"option cortex '{NEW}'" in n.read(CONF), 'nothing tells that it is older')
    # by itself only with automatic updates
    must(n.cli('boot --wait').get('install') is False, 'installed without being allowed to')
    n.write(CONF, conf.replace("option auto_install '0'", "option auto_install '1'"))
    expect(n, n.cli('boot --wait'), True)
    n.complete(NEW)
    # and one with the newer Cortex in it
    i = newer_image(False)
    m = Router(img=i)
    m.write(CONF, conf)
    m.boot()
    must(m.version() == NEW, m.version())
    must(not os.path.exists(f'{m.t}/up/www') and not os.path.exists(f'{m.t}/up/lib/apk'), 'files over the image')


@case
def lost_data_partition():
    """/usr and /www on a partition of their own that is gone at a start: the
    image's files under the database of the update"""
    r = Router()
    expect(r, r.update(), True)
    r.umount()
    for d in ('usr', 'www'):
        shutil.rmtree(f'{r.t}/up/{d}')
    r.mount()
    r.boot()
    r.complete(OLD)
    must('result=image' in r.read('/lib/cortex/last'), r.read('/lib/cortex/last'))
    must(f"option cortex '{NEW}'" in r.read(CONF), 'settings are lost')


@case
def busy():
    r = Router()
    r.cli('cortex-check')
    out = r.run('mkdir -p /tmp/run/cortex-update/install.lock; sh -c "sleep 9; :" cortex-update & echo $! > /tmp/run/cortex-update/install.lock/pid; /usr/sbin/cortex-update cortex-install --wait; rm -r /tmp/run/cortex-update/install.lock;'
                'mkdir -p /tmp/run/cortex-update/cortex.lock; echo $! > /tmp/run/cortex-update/cortex.lock/pid; /usr/sbin/cortex-update cortex-install')
    must(out.count('running') == 2, out)


@case
def rights():
    """a new page's rights reach the people who are logged in"""
    r = Router()
    acl = '/usr/share/rpcd/acl.d/cortex-update.json'
    r.write(acl, r.read(acl).replace('"cortex_install", ', ''))
    expect(r, r.update(), True)
    g = [json.loads(l) for l in r.read('/tmp/fake/grants').splitlines()]
    must(g and all(x['ubus_rpc_session'].startswith('0123') for x in g), 'grants: ' + str(g)[:200])
    must(any(x['scope'] == 'ubus' and ['cortex.update', 'cortex_install'] in x['objects'] for x in g), 'no right for cortex_install')


def cuts(part, parts):
    """the power goes at every change of the flash (spread over the parts)"""
    r = Router()
    r.update(count=True)
    total = r.steps
    must(total > 100, f'only {total} steps')
    step = max(1, total // int(os.environ.get('CUTS', 60)))
    seen = {}
    for n in range(1 + part * step, total + 1, step * parts):
        r = Router()
        before = r.tree()
        r.update(cut=n)
        # the power goes once more while going back, a few changes in
        r.umount()
        r.mount()
        r.run('/etc/init.d/cortex-recover boot', cut=1 + n % 40)
        r.boot()
        v = r.version()
        try:
            r.complete(v)
        except AssertionError as e:
            raise AssertionError(f'cut at {n} of {total}: {e}; log: {r.read("/tmp/fake/syslog")}')
        if v == OLD:
            r.same_as(before, what=f'cut at {n} of {total}', skip=(r'/etc/rc\.d/',))
        seen[v] = seen.get(v, 0) + 1
        for d in (r.r, r.t):
            sh('umount', '-R', '-l', d)
    must(seen.get(OLD), str(seen))
    return f'{total} changes, cut at {sum(seen.values())} of them, twice each: {seen}'


for p in range(8):
    CASES[f'power-cut-{p + 1}'] = lambda p=p: cuts(p, 8)
