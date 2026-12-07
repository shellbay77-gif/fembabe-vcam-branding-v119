"""Remove the install/remove pause before the respring prompt.

The vendor daemon code runs `launchctl bootout` on the running avfsupportd. bootout waits for the daemon to exit, and
with no ExitTimeOut in its plist launchd waits up to 20 s before SIGKILL. Then a start check polls 1 s at a time for 5 s.

This patch (exact-string replacements, each asserted):
- kills avfsupportd with SIGKILL before bootout (KeepAlive relaunch is throttled 10 s, so bootout finds it stopped);
- runs every launchctl stop/start call with a 3 s cap;
- writes ExitTimeOut=1 into the daemon plist so later stops are quick too;
- polls the start check every 0.2 s for up to 3 s.

Usage: python patch_daemon_speed.py <in.deb> <version> <out.deb>   (refuses to overwrite)
"""
import copy, hashlib, io, pathlib, sys, tarfile

SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists(), f'refusing to overwrite {OUT}'

BOUNDED = r'''
# Run a command with a time cap (seconds). Returns its status, or 1 if it had to be killed.
fb_bounded() {
    local t="$1"; shift
    "$@" >/dev/null 2>&1 &
    local p=$! i=0 step=0.2 n
    sleep 0 2>/dev/null; sleep "$step" 2>/dev/null || step=1
    n=$(( t * 5 )); [ "$step" = 1 ] && n="$t"
    while kill -0 "$p" 2>/dev/null; do
        [ "$i" -ge "$n" ] && { kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; return 1; }
        sleep "$step"; i=$((i + 1))
    done
    wait "$p"
}
fb_nap() { sleep 0.2 2>/dev/null || sleep 1; }
'''

PI = [
    # stop the old daemon immediately instead of waiting for launchd's exit timeout
    ('launchctl bootout system/$LABEL >/dev/null 2>&1 || launchctl bootout system "$PLIST" >/dev/null 2>&1\n',
     BOUNDED + 'killall -9 avfsupportd >/dev/null 2>&1\n'
     'fb_bounded 3 launchctl bootout system/$LABEL || fb_bounded 3 launchctl bootout system "$PLIST"\n'),
    ('\t<key>LegacyTimers</key><true/>\n',
     '\t<key>LegacyTimers</key><true/>\n\t<key>ExitTimeOut</key><integer>1</integer>\n'),
    ('    launchctl bootstrap system "$PLIST" >/dev/null 2>&1; RC=$?\n',
     '    fb_bounded 3 launchctl bootstrap system "$PLIST"; RC=$?\n'),
    ('        launchctl load -w "$PLIST" >/dev/null 2>&1; RC2=$?\n',
     '        fb_bounded 3 launchctl load -w "$PLIST"; RC2=$?\n'),
    ('        launchctl kickstart -k system/$LABEL >/dev/null 2>&1\n',
     '        killall -9 avfsupportd >/dev/null 2>&1; fb_bounded 3 launchctl kickstart system/$LABEL\n'),
    ('        launchctl kickstart system/$LABEL >/dev/null 2>&1\n',
     '        fb_bounded 3 launchctl kickstart system/$LABEL\n'),
    ('    for _ in 1 2 3 4 5; do\n        PID="$(_lc_field pid)"\n        [ -n "$PID" ] && break\n        sleep 1\n    done\n',
     '    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do\n        PID="$(_lc_field pid)"\n        [ -n "$PID" ] && break\n        fb_nap\n    done\n'),
]
PR = [
    ('if launchctl bootout system/$LABEL >/dev/null 2>&1 || launchctl bootout system "$PLIST" >/dev/null 2>&1; then\n',
     BOUNDED + 'killall -9 avfsupportd >/dev/null 2>&1\n'
     'if fb_bounded 3 launchctl bootout system/$LABEL || fb_bounded 3 launchctl bootout system "$PLIST"; then\n'),
]

def patch(text, rules, name):
    for old, new in rules:
        assert text.count(old) == 1, (name, old[:60], text.count(old))
        text = text.replace(old, new)
    return text

b = SRC.read_bytes(); off = 8; parts = []
while off < len(b):
    h = b[off:off + 60]; n = int(h[48:58]); name = h[:16].decode().strip().rstrip('/')
    data = b[off + 60:off + 60 + n]; off += 60 + n + n % 2
    if name.startswith('control.tar'):
        out = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(data)) as src, tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as dst:
            for entry in src.getmembers():
                m = copy.copy(entry); v = src.extractfile(entry).read() if entry.isfile() else None
                p = m.name.removeprefix('./')
                if p == 'control':
                    v = b'\n'.join(b'Version: ' + VERSION.encode() if l.startswith(b'Version:') else l for l in v.split(b'\n'))
                elif p == 'postinst':
                    v = patch(v.decode(), PI, p).encode()
                elif p == 'postrm':
                    v = patch(v.decode(), PR, p).encode()
                if v is not None: m.size = len(v)
                dst.addfile(m, io.BytesIO(v) if v is not None else None)
        data = out.getvalue()
    parts.append((name, data))
result = b'!<arch>\n'
for name, data in parts:
    result += (f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(result)
print(OUT, len(result), hashlib.sha256(result).hexdigest())
