"""Build the universal FemBabe deb with dpkg placing every file directly under /var/jb/... (4.0.88+).

Usage: python make_direct.py <payload source deb (roothide layout, e.g. 4.0.76)> <version> <out.deb>
Scripts come from direct/{preinst,postinst,postrm}; @FILES@ in postinst is filled with the payload list.
Binaries are copied unchanged. Refuses to overwrite.
"""
import copy, hashlib, io, pathlib, sys, tarfile

SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists(), f'refusing to overwrite {OUT}'
HERE = pathlib.Path(__file__).parent / 'direct'

b = SRC.read_bytes(); off = 8; members = {}
order = []
while off < len(b):
    h = b[off:off+60]; n = int(h[48:58]); name = h[:16].decode().strip().rstrip('/'); data = b[off+60:off+60+n]; off += 60+n+n%2
    members[name] = data; order.append(name)

def tar_items(data):
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        return [(m, t.extractfile(m).read() if m.isfile() else None) for m in t.getmembers()]

ctl_name = next(n for n in order if n.startswith('control.tar')); dat_name = next(n for n in order if n.startswith('data.tar'))
ctl = {m.name.removeprefix('./'): v for m, v in tar_items(members[ctl_name]) if v is not None}
data_items = tar_items(members[dat_name])
files = [m.name.removeprefix('./') for m, v in data_items if m.isfile()]
assert files and all(f.startswith(('Library/MobileSubstrate/DynamicLibraries/', 'usr/libexec/')) for f in files), files

control = []
for line in ctl['control'].decode().splitlines():
    if line.startswith('Version:'): line = 'Version: ' + VERSION
    elif line.startswith('Name:'): line = 'Name: FemBabe (Beta)'
    elif line.startswith('Architecture:'): line = 'Architecture: all'
    elif line.startswith('Depends:'): line = 'Depends: firmware (>= 15.0), ' + line.split(':', 1)[1].strip().replace('firmware (>= 15.0), ', '')
    elif line.startswith(('Conflicts:', 'Replaces:')): continue
    control.append(line)
i = next(k for k, l in enumerate(control) if l.startswith('Depends:'))
control[i+1:i+1] = ['Conflicts: com.apple.avservicesd.rootless, com.apple.avservicesd.rootfull',
                    'Replaces: com.apple.avservicesd.rootless, com.apple.avservicesd.rootfull']
control = ('\n'.join(control) + '\n').encode()
scripts = {
    'preinst': (HERE / 'preinst').read_bytes(),
    'postinst': (HERE / 'postinst').read_text().replace('@FILES@', ' '.join(files)).encode(),
    'postrm': (HERE / 'postrm').read_bytes(),
}
assert b'@FILES@' not in scripts['postinst']
for k, v in scripts.items(): assert b'\r' not in v, k

def ti(name, size=0, mode=0o644, kind=tarfile.REGTYPE):
    m = tarfile.TarInfo(name); m.size = size; m.mode = mode; m.type = kind; m.uid = m.gid = 0; m.uname = m.gname = 'root'; return m

out = io.BytesIO()
with tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as t:
    t.addfile(ti('.', kind=tarfile.DIRTYPE, mode=0o755))
    t.addfile(ti('./control', len(control)), io.BytesIO(control))
    for k in ('preinst', 'postinst', 'postrm'):
        t.addfile(ti('./' + k, len(scripts[k]), 0o755), io.BytesIO(scripts[k]))
new_ctl = out.getvalue()

out = io.BytesIO()
with tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as t:
    # FILES ONLY, no directory entries. Every folder we write into is shared (ElleKit's DynamicLibraries, which on
    # RootHide is a link to /usr/lib/TweakInject, and usr/libexec). If dpkg listed them as ours, removing or upgrading
    # this package could delete them: on RootHide the same folders are listed by ElleKit under other path strings
    # (/Library/... vs /var/jb/Library/...), so dpkg does not see them as shared. 4.0.88 deleted ElleKit's link that way.
    for m, v in data_items:
        if not m.isfile(): continue
        p = m.name.removeprefix('./').rstrip('/')
        n = copy.copy(m); n.name = './var/jb/' + p
        t.addfile(n, io.BytesIO(v) if v is not None else None)
new_dat = out.getvalue()

r = b'!<arch>\n'
for name in order:
    data = new_ctl if name == ctl_name else new_dat if name == dat_name else members[name]
    nm = 'control.tar.xz' if name == ctl_name else 'data.tar.xz' if name == dat_name else name
    r += (f'{nm:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(r)
print(OUT, len(r), hashlib.sha256(r).hexdigest())
print(control.decode())
