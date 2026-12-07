"""Skip the avfsupportd stop/re-register/restart when the daemon has not changed.

avfsupportd has been byte-identical since 4.0.0, yet every install killed it, booted it out of launchd, rewrote its plist,
bootstrapped it and polled until it was back (~1.5-2 s). Now:
  - before the file swap: FB_DAEMON_SAME=1 when the new avfsupportd is byte-identical to the installed one (one cmp);
  - the plist we write carries a format marker key (FemBabePlistFormat2). RootHide rewrites launchd plists (sorts keys,
    adds __Patched, rewrites Program), so we check the marker + program name, not the exact text;
  - if the binary is identical, the marker is present and launchd has the job loaded: keep it running and only
    `launchctl kickstart` (starts it if it is not running). Otherwise the full original path runs unchanged.
  Bump the marker name whenever the plist we write changes, so the next install takes the full path once.

Usage: python patch_daemon_skip.py <in.deb (4.0.86)> <version> <out.deb>
"""
import copy, hashlib, io, pathlib, sys, tarfile
SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists()
MARK = 'FemBabePlistFormat2'

R = [
 # 1. compare the daemon binary before it is swapped
 ('mv -f -t "$FB_TWEAKS" "${FB_TW_NEW[@]}" || fb_fail "could not install into $FB_TWEAKS"\n',
  'FB_DAEMON_SAME=0\n'
  'if [ -f "$FB_LIBEXEC/avfsupportd" ] && cmp -s "$FB_STAGE/usr/libexec/avfsupportd" "$FB_LIBEXEC/avfsupportd"; then FB_DAEMON_SAME=1; fi\n'
  'mv -f -t "$FB_TWEAKS" "${FB_TW_NEW[@]}" || fb_fail "could not install into $FB_TWEAKS"\n'),
 # 2. decide the fast path; skip the stop when unchanged
 ('killall -9 avfsupportd >/dev/null 2>&1\n'
  'fb_bounded 3 launchctl bootout system/$LABEL || fb_bounded 3 launchctl bootout system "$PLIST"\n'
  'log "daemon antigo: bootout"\n',
  'FB_FAST_DAEMON=0\n'
  'if [ "${FB_DAEMON_SAME:-0}" = 1 ] && [ -x "$BIN" ] && [ -f "$PLIST" ]; then\n'
  '    _cur=""; IFS= read -r -d \'\' _cur < "$PLIST"\n'
  '    case "$_cur" in\n'
  '        *"<key>' + MARK + '</key>"*"/usr/libexec/avfsupportd</string>"*|*"/usr/libexec/avfsupportd</string>"*"<key>' + MARK + '</key>"*)\n'
  '            launchctl print system/$LABEL >/dev/null 2>&1 && FB_FAST_DAEMON=1 ;;\n'
  '    esac\n'
  'fi\n'
  'if [ "$FB_FAST_DAEMON" = 1 ]; then\n'
  '    log "daemon inalterado: mantido em execução (sem bootout/bootstrap)"\n'
  'else\n'
  '    killall -9 avfsupportd >/dev/null 2>&1\n'
  '    fb_bounded 3 launchctl bootout system/$LABEL || fb_bounded 3 launchctl bootout system "$PLIST"\n'
  '    log "daemon antigo: bootout"\n'
  'fi\n'),
 # 3. format marker in the plist we write
 ('\t<key>ExitTimeOut</key><integer>1</integer>\n</dict>\n',
  '\t<key>ExitTimeOut</key><integer>1</integer>\n\t<key>' + MARK + '</key><true/>\n</dict>\n'),
 # 4. fast path: no plist rewrite, no bootstrap, no polling
 ('PLIST_OK=0\nif [ -x "$BIN" ]; then\n    mkdir -p "$JB/Library/LaunchDaemons"\n',
  'PLIST_OK=0\n'
  'if [ "$FB_FAST_DAEMON" = 1 ]; then\n'
  '    launchctl kickstart system/$LABEL >/dev/null 2>&1   # starts it only if it is not running\n'
  '    log "daemon: ativo (kickstart)"\n'
  'elif [ -x "$BIN" ]; then\n    mkdir -p "$JB/Library/LaunchDaemons"\n'),
 ('if [ "$PLIST_OK" = 1 ]; then\n    fb_bounded 3 launchctl bootstrap system "$PLIST"; RC=$?\n',
  'if [ "$FB_FAST_DAEMON" = 1 ]; then\n    :\nelif [ "$PLIST_OK" = 1 ]; then\n    fb_bounded 3 launchctl bootstrap system "$PLIST"; RC=$?\n'),
]

def patch(v):
    for a, b in R:
        assert v.count(a) == 1, (a[:60], v.count(a)); v = v.replace(a, b)
    return v

b = SRC.read_bytes(); off = 8; parts = []
while off < len(b):
    h = b[off:off+60]; n = int(h[48:58]); name = h[:16].decode().strip().rstrip('/'); data = b[off+60:off+60+n]; off += 60+n+n%2
    if name.startswith('control.tar'):
        out = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(data)) as src, tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as dst:
            for e in src.getmembers():
                m = copy.copy(e); v = src.extractfile(e).read() if e.isfile() else None; p = m.name.removeprefix('./')
                if p == 'control': v = b'\n'.join(b'Version: ' + VERSION.encode() if l.startswith(b'Version:') else l for l in v.split(b'\n'))
                elif p == 'postinst': v = patch(v.decode()).encode()
                if v is not None: m.size = len(v)
                dst.addfile(m, io.BytesIO(v) if v is not None else None)
        data = out.getvalue()
    parts.append((name, data))
r = b'!<arch>\n'
for name, data in parts: r += (f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(r); print(OUT, len(r), hashlib.sha256(r).hexdigest())
