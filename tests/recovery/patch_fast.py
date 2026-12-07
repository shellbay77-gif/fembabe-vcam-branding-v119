"""Make the universal deb's install scripts fast without changing what they do.

The "Configuring" step took 11.7 s on an iOS 18 RootHide phone. Nearly all of it was starting helper programs (~0.08 s
each there): 33 rm, 33 mv, 15 cp, 12 date, plus cat/sed/wc/tr and $(...) forks.

- Load bash's built-in rm/sleep/sync/mkdir/mktemp/rmdir from <jailbreak root>/usr/lib/bash when the bootstrap ships them
  (Procursus does). Same behaviour, no program launch. If they are missing nothing changes. Shell functions still take
  priority over builtins, so test hooks that wrap rm/mv keep working.
- date / cat / sed / wc / tr / $(fb_target) replaced by bash builtins with identical results.
- fb_bounded (from patch_daemon_speed) no longer sleeps 0.2 s just to probe sleep; polls 0.1 s.
- Start/finish lines with elapsed time are printed to the Sileo console.

Usage: python patch_fast.py <in.deb (4.0.83+)> <version> <out.deb>
"""
import copy, hashlib, io, pathlib, sys, tarfile

SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists(), f'refusing to overwrite {OUT}'

def head(script):
    return ('#!/bin/bash\n'
        '# Built-in versions of small commands (no program launch per call) when the bootstrap ships them.\n'
        'FB_BASHLIB=""\n'
        'for _d in "${JBROOT:-}" /var/jb ""; do [ -f "$_d/usr/lib/bash/rm" ] && { FB_BASHLIB="$_d/usr/lib/bash"; break; }; done\n'
        'if [ -z "$FB_BASHLIB" ] && command -v jbroot >/dev/null 2>&1; then _d="$(jbroot 2>/dev/null)"; _d="${_d%/}"; [ -f "$_d/usr/lib/bash/rm" ] && FB_BASHLIB="$_d/usr/lib/bash"; fi\n'
        'if [ -n "$FB_BASHLIB" ]; then for _b in rm sleep sync mkdir mktemp rmdir; do enable -f "$FB_BASHLIB/$_b" "$_b" 2>/dev/null; done; fi\n'
        'unset _d _b\n'
        'echo "[FemBabe] ' + script + ' ($*) start"\n')

FINISH = 'echo "[FemBabe] {s} finished in ${{SECONDS}}s"'

COMMON = [  # (old, new, count expected in this script or None for "if present, must be exactly as counted")
    ('p="$(fb_target "$f")"', 'fb_target_v "$f"; p="$FB_T"'),
    ('root="$(cat "$FB_TX/root")"; variant="$(cat "$FB_TX/variant")"',
     'root=""; variant=""; IFS= read -r root < "$FB_TX/root"; IFS= read -r variant < "$FB_TX/variant"'),
    ('case "$(cat "$FB_TX/id")" in', 'local _id=""; IFS= read -r _id < "$FB_TX/id"; case "$_id" in'),
    ('id="$(cat "$FB_TX/id")"', 'id=""; IFS= read -r id < "$FB_TX/id"'),
    ("recorded=\"$(sed -n 's/^transaction=//p' \"$FB_STAGE/.installed\" 2>/dev/null)\"",
     'recorded=""; if [ -f "$FB_STAGE/.installed" ]; then while IFS= read -r _l; do case "$_l" in transaction=*) recorded="${_l#transaction=}" ;; esac; done < "$FB_STAGE/.installed"; fi'),
    ('[ "$(wc -l < "$FB_TX/plan" | tr -d \' \')" = "$(printf \'%s\\n\' $FB_FILES | wc -l | tr -d \' \')" ] || return 1',
     'local _n=0 _m=0 _x; while IFS= read -r _x; do _n=$((_n+1)); done < "$FB_TX/plan"; for _x in $FB_FILES; do _m=$((_m+1)); done; [ "$_n" = "$_m" ] || return 1'),
    ("fb_target() { case \"$1\" in usr/libexec/*) printf '%s/%s\\n' \"$FB_LIBEXEC\" \"${1##*/}\" ;; *) printf '%s/%s\\n' \"$FB_TWEAKS\" \"${1##*/}\" ;; esac; }",
     "fb_target() { case \"$1\" in usr/libexec/*) printf '%s/%s\\n' \"$FB_LIBEXEC\" \"${1##*/}\" ;; *) printf '%s/%s\\n' \"$FB_TWEAKS\" \"${1##*/}\" ;; esac; }\n"
     "fb_target_v() { case \"$1\" in usr/libexec/*) FB_T=\"$FB_LIBEXEC/${1##*/}\" ;; *) FB_T=\"$FB_TWEAKS/${1##*/}\" ;; esac; }"),
    # time-capped launchctl: no 0.2 s probe per call; 0.1 s polling
    ('    local p=$! i=0 step=0.2 n\n    sleep 0 2>/dev/null; sleep "$step" 2>/dev/null || step=1\n    n=$(( t * 5 )); [ "$step" = 1 ] && n="$t"\n',
     '    local p=$! i=0 step=0.1 n\n    [ "${FB_FRACSLEEP:-}" = "" ] && { sleep 0.01 2>/dev/null && FB_FRACSLEEP=1 || FB_FRACSLEEP=0; }\n    n=$(( t * 10 )); [ "$FB_FRACSLEEP" = 0 ] && { step=1; n="$t"; }\n'),
]
PI_ONLY = [
    ('FB_ID="$(date +%s)-$$-$RANDOM-$RANDOM"', "printf -v FB_ID '%(%s)T-%s-%s-%s' -1 \"$$\" \"$RANDOM\" \"$RANDOM\""),
    ("echo \"$(date '+%Y-%m-%d %H:%M:%S') $*\" >&3", "printf '%(%Y-%m-%d %H:%M:%S)T %s\\n' -1 \"$*\" >&3"),
]

def patch(text, script):
    assert text.startswith('#!/bin/bash\n')
    text = head(script) + text[len('#!/bin/bash\n'):]
    for old, new in COMMON + (PI_ONLY if script == 'postinst' else []):
        c = text.count(old)
        if script == 'postinst' or old not in (PI_ONLY[0][0], PI_ONLY[1][0]):
            if c == 0 and script == 'postrm' and old.startswith(('fb_target_v', 'p="$(fb_target', '    local p=$!')):
                pass
        if c == 0:
            print(f'  ({script}: not present) {old[:50]}'); continue
        text = text.replace(old, new)
        print(f'  {script}: replaced x{c}  {old[:50]}')
    # finish marker before every top-level "exit 0" and the upgrade early-exit
    out = []
    for l in text.split('\n'):
        if l.startswith('case "$1" in upgrade|failed-upgrade|abort-upgrade) exit 0;; esac'):
            l = 'case "$1" in upgrade|failed-upgrade|abort-upgrade) ' + FINISH.format(s=script) + '; exit 0;; esac'
        elif l == 'exit 0':
            out.append(FINISH.format(s=script))
        out.append(l)
    return '\n'.join(out)

b = SRC.read_bytes(); off = 8; parts = []
while off < len(b):
    h = b[off:off+60]; n = int(h[48:58]); name = h[:16].decode().strip().rstrip('/'); data = b[off+60:off+60+n]; off += 60+n+n%2
    if name.startswith('control.tar'):
        out = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(data)) as src, tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as dst:
            for e in src.getmembers():
                m = copy.copy(e); v = src.extractfile(e).read() if e.isfile() else None; p = m.name.removeprefix('./')
                if p == 'control': v = b'\n'.join(b'Version: ' + VERSION.encode() if l.startswith(b'Version:') else l for l in v.split(b'\n'))
                elif p in ('postinst', 'postrm'): v = patch(v.decode(), p).encode()
                if v is not None: m.size = len(v)
                dst.addfile(m, io.BytesIO(v) if v is not None else None)
        data = out.getvalue()
    parts.append((name, data))
r = b'!<arch>\n'
for name, data in parts: r += (f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(r); print(OUT, len(r), hashlib.sha256(r).hexdigest())
