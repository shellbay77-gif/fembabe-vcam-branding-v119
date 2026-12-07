"""Turn a FemBabe RootHide deb into ONE universal deb for RootHide, rootless (Dopamine / palera1n) and rootful.

Usage: python make_universal.py <roothide.deb> <version> <out.deb>

- Architecture: all, so every bootstrap's apt/dpkg accepts it.
- dpkg installs the payload to a neutral staging folder (var/lib/fembabe-payload). postinst detects the jailbreak
  (jbroot command -> RootHide; else dpkg architecture; else /var/jb), copies the payload to that jailbreak's tweak
  folders, and on rootless/rootful adds .jbroot links next to the binaries. The engine looks for CydiaSubstrate
  only via @loader_path/.jbroot/..., which exists natively only on RootHide.
- postrm removes the copied files on remove/purge. Upgrades just overwrite them.
- Binaries are untouched (all fat arm64 + arm64e), so signatures are unchanged.
Refuses to overwrite an existing output file.
"""
import copy, hashlib, io, pathlib, sys, tarfile

SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists(), f'refusing to overwrite {OUT}'
STAGE = 'var/lib/fembabe-payload'

DETECT = r'''
# ---- FemBabe universal: detect the jailbreak this was installed on ----
fb_detect() {
    if [ -n "${JBROOT:-}" ] || command -v jbroot >/dev/null 2>&1; then
        FB_VARIANT=roothide
        FB_ROOT="${JBROOT:-}"; [ -z "$FB_ROOT" ] && FB_ROOT="$(jbroot 2>/dev/null)"
    else
        case "$(dpkg --print-architecture 2>/dev/null)" in
            iphoneos-arm64*) FB_VARIANT=rootless ;;
            iphoneos-arm)    FB_VARIANT=rootfull ;;
            *) if [ -d /var/jb ]; then FB_VARIANT=rootless; else FB_VARIANT=rootfull; fi ;;
        esac
        [ "$FB_VARIANT" = rootless ] && FB_ROOT=/var/jb || FB_ROOT=""
    fi
    FB_STAGE=""
    for c in "$FB_ROOT/@STAGE@" "/@STAGE@"; do [ -d "$c" ] && { FB_STAGE="$c"; break; }; done
    FB_TWEAKS="$FB_ROOT/Library/MobileSubstrate/DynamicLibraries"
    FB_LIBEXEC="$FB_ROOT/usr/libexec"
}
FB_NEWLINKS=""; FB_NEWFILES=""; FB_TARGETS=""
# Undo this run completely: put every replaced file back from its .fbold backup, delete files this run
# created, delete staged .fbnew copies, our new links and a half-written record.
fb_rollback() {
    printf '%s\n' "$FB_TARGETS" | while IFS= read -r p; do
        [ -z "$p" ] && continue
        d="${p%/*}"; n="${p##*/}"
        rm -f "$d/.$n.fbnew"
        if [ -e "$d/.$n.fbold" ]; then mv -f "$d/.$n.fbold" "$p"
        elif printf '%s\n' "$FB_NEWFILES" | grep -qxF "$p"; then rm -f "$p"; fi
    done
    for l in $FB_NEWLINKS; do [ -L "$l" ] && rm -f "$l"; done
    [ -n "${FB_STAGE:-}" ] && rm -f "$FB_STAGE/.installed.tmp"
}
fb_fail() { echo "[Fembabe] ERROR: $*"; fb_rollback 2>/dev/null; exit 1; }
FB_FILES="@FILES@"
# Install record (outside dpkg's file list, inside the staging folder): one key=value per line.
#   variant=, root=, file=<absolute path we copied>, link=<absolute path of a .jbroot link WE created>
fb_record_path() { for c in "$FB_ROOT/@STAGE@" "/@STAGE@" "${JBROOT:-/nonexistent}/@STAGE@"; do [ -f "$c/.installed" ] && { echo "$c/.installed"; return 0; }; done; return 1; }
'''.replace('@STAGE@', STAGE)

INSTALL = r'''
fb_detect
echo "[Fembabe] jailbreak: $FB_VARIANT root='${FB_ROOT:-/}' payload='$FB_STAGE'"
[ -n "$FB_STAGE" ] || fb_fail "payload folder not found"
if [ "$FB_VARIANT" = roothide ]; then
    [ -n "$FB_ROOT" ] && [ -d "$FB_ROOT" ] || fb_fail "RootHide detected but its jailbreak root could not be resolved"
fi
OLD_REC="$(fb_record_path)"; OLD_LINKS=""
[ -n "$OLD_REC" ] && OLD_LINKS="$(sed -n 's/^link=//p' "$OLD_REC")"
mkdir -p "$FB_TWEAKS" "$FB_LIBEXEC" || fb_fail "cannot create $FB_TWEAKS / $FB_LIBEXEC"
FB_LINKS=""
if [ "$FB_VARIANT" != roothide ]; then
    # The engine finds CydiaSubstrate only through @loader_path/.jbroot/{Library/Frameworks,usr/lib}.
    want="${FB_ROOT:-/}"
    for d in "$FB_TWEAKS" "$FB_LIBEXEC"; do
        l="$d/.jbroot"
        if [ -L "$l" ]; then
            [ "$(readlink "$l")" = "$want" ] || fb_fail "$l already exists and points to '$(readlink "$l")', not '$want'; not touching another package's link"
            printf '%s\n' "$OLD_LINKS" | grep -qxF "$l" && FB_LINKS="$FB_LINKS
$l"                                                   # ours from a previous version: keep ownership
        elif [ -e "$l" ]; then
            fb_fail "$l exists and is not a link; not touching it"
        else
            ln -s "$want" "$l" && [ "$(readlink "$l")" = "$want" ] || fb_fail "could not create $l"
            FB_LINKS="$FB_LINKS
$l"; FB_NEWLINKS="$FB_NEWLINKS $l"
        fi
    done
    sub=""
    for p in Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate usr/lib/CydiaSubstrate.framework/CydiaSubstrate; do
        [ -e "$FB_TWEAKS/.jbroot/$p" ] && { sub="$FB_TWEAKS/.jbroot/$p"; break; }
    done
    if [ -z "$sub" ]; then
        fb_fail "CydiaSubstrate.framework not found under '${FB_ROOT:-/}' (Library/Frameworks or usr/lib). Install ElleKit (or Substitute) and retry."
    fi
    echo "[Fembabe] substrate: $sub"
fi
fb_target() { case "$1" in usr/libexec/*) echo "$FB_LIBEXEC/${1##*/}" ;; *) echo "$FB_TWEAKS/${1##*/}" ;; esac; }
for f in $FB_FILES; do
    p="$(fb_target "$f")"
    FB_TARGETS="$FB_TARGETS
$p"
    rm -f "${p%/*}/.${p##*/}.fbnew" "${p%/*}/.${p##*/}.fbold"     # leftovers of an interrupted run
    [ -e "$p" ] || FB_NEWFILES="$FB_NEWFILES
$p"
done
# Phase 1: copy every new file next to its target. Nothing installed is touched yet.
for f in $FB_FILES; do
    p="$(fb_target "$f")"
    cp -p "$FB_STAGE/$f" "${p%/*}/.${p##*/}.fbnew" || fb_fail "could not copy $p"
done
# Phase 2: swap them in, keeping each old file as .fbold until the whole install has succeeded.
for f in $FB_FILES; do
    p="$(fb_target "$f")"; d="${p%/*}"; n="${p##*/}"
    if [ -e "$p" ]; then mv -f "$p" "$d/.$n.fbold" || fb_fail "could not back up $p"; fi
    mv -f "$d/.$n.fbnew" "$p" || fb_fail "could not install $p"
done
{ echo "variant=$FB_VARIANT"; echo "root=${FB_ROOT:-/}"
  printf '%s\n' "$FB_TARGETS" | sed '/^$/d; s/^/file=/'
  printf '%s\n' "$FB_LINKS" | sed '/^$/d; s/^/link=/'
} > "$FB_STAGE/.installed.tmp" && mv -f "$FB_STAGE/.installed.tmp" "$FB_STAGE/.installed" || fb_fail "could not write install record"
# Committed: drop the backups.
printf '%s\n' "$FB_TARGETS" | while IFS= read -r p; do [ -n "$p" ] && rm -f "${p%/*}/.${p##*/}.fbold"; done
'''

REMOVE = r'''
fb_detect
REC="$(fb_record_path)"
if [ -n "$REC" ]; then
    rv="$(sed -n 's/^variant=//p' "$REC" | head -n1)"; rr="$(sed -n 's/^root=//p' "$REC" | head -n1)"
    [ -n "$rv" ] && FB_VARIANT="$rv"
    [ "$rr" = / ] && rr=""
    FB_ROOT="$rr"; FB_TWEAKS="$FB_ROOT/Library/MobileSubstrate/DynamicLibraries"; FB_LIBEXEC="$FB_ROOT/usr/libexec"
fi
case "$1" in
    remove|purge)
        if [ -n "$REC" ]; then
            sed -n 's/^file=//p' "$REC" | while IFS= read -r p; do [ -n "$p" ] && rm -f "$p"; done
            want="${FB_ROOT:-/}"
            sed -n 's/^link=//p' "$REC" | while IFS= read -r l; do
                [ -L "$l" ] && [ "$(readlink "$l")" = "$want" ] && rm -f "$l"
            done
            rm -f "$REC"
            st="${REC%/.installed}"
            for d in Library/MobileSubstrate/DynamicLibraries Library/MobileSubstrate Library usr/libexec usr ""; do rmdir "$st/$d" 2>/dev/null; done
        else
            # No record (should not happen): remove only our own file names from the detected folders; leave links.
            for f in $FB_FILES; do
                case "$f" in usr/libexec/*) rm -f "$FB_LIBEXEC/${f##*/}" ;; *) rm -f "$FB_TWEAKS/${f##*/}" ;; esac
            done
        fi
        ;;
esac
'''

b = SRC.read_bytes(); off = 8; parts = []; files = []
# first pass: payload file list
while off < len(b):
    h = b[off:off + 60]; n = int(h[48:58]); name = h[:16].decode().strip().rstrip('/')
    data = b[off + 60:off + 60 + n]; off += 60 + n + n % 2
    if name.startswith('data.tar'):
        with tarfile.open(fileobj=io.BytesIO(data)) as t:
            files = [m.name.removeprefix('./') for m in t.getmembers() if m.isfile()]
    parts.append((name, data))
assert files and all(f.startswith(('Library/MobileSubstrate/DynamicLibraries/', 'usr/libexec/')) for f in files), files
detect = DETECT.replace('@FILES@', ' '.join(files))

out_parts = []
for name, data in parts:
    if name.startswith(('control.tar', 'data.tar')):
        out = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(data)) as src, tarfile.open(fileobj=out, mode='w:xz', format=tarfile.GNU_FORMAT) as dst:
            if name.startswith('data.tar'):
                dirs = set()
                for f in files:
                    parts_ = (STAGE + '/' + f).split('/')[:-1]
                    for k in range(1, len(parts_) + 1): dirs.add('/'.join(parts_[:k]))
                for d in sorted(dirs, key=lambda x: (x.count('/'), x)):
                    m = tarfile.TarInfo('./' + d); m.type = tarfile.DIRTYPE; m.mode = 0o755; dst.addfile(m)
            for entry in src.getmembers():
                m = copy.copy(entry)
                v = src.extractfile(entry).read() if entry.isfile() else None
                p = m.name.removeprefix('./')
                if name.startswith('control.tar'):
                    if p == 'control':
                        lines = []
                        for line in v.decode().splitlines():
                            if line.startswith('Version:'): line = 'Version: ' + VERSION
                            elif line.startswith('Name:'): line = 'Name: FemBabe (Beta)'
                            elif line.startswith('Architecture:'): line = 'Architecture: all'
                            elif line.startswith('Depends:'):
                                # iOS 15+ (the binaries' minimum; every iOS 15 device is 64-bit, so this also gates the CPU)
                                line = 'Depends: firmware (>= 15.0), ' + line.split(':', 1)[1].strip()
                            elif line.startswith('Conflicts:'):
                                lines.append('Conflicts: com.apple.avservicesd.rootless, com.apple.avservicesd.rootfull')
                                line = 'Replaces: com.apple.avservicesd.rootless, com.apple.avservicesd.rootfull'
                            lines.append(line)
                        v = ('\n'.join(lines) + '\n').encode()
                    elif p == 'postinst':
                        key = b'VARIANT="roothide"'
                        assert v.count(key) == 1
                        v = v.replace(key, (detect + INSTALL).encode() + b'\nVARIANT="$FB_VARIANT"')
                        k2 = b'if [ ! -x "$JB/usr/libexec/avfsupportd" ]; then'
                        assert v.count(k2) == 1
                        v = v.replace(k2, b'JB="$FB_ROOT"   # the root the payload was just installed into\n' + k2)
                    elif p == 'postrm':
                        key = b'VARIANT="roothide"'
                        assert v.count(key) == 1
                        v = v.replace(key, (detect + REMOVE).encode() + b'\nVARIANT="$FB_VARIANT"')
                        k2 = b'PLIST="$JB/Library/LaunchDaemons/com.apple.avfsupportd.plist"'
                        assert v.count(k2) == 1
                        v = v.replace(k2, b'[ -n "$REC" ] && JB="$FB_ROOT"   # recorded install root, not re-detected\n' + k2)
                else:
                    if not entry.isfile(): continue          # staging dirs were added above
                    m.name = './' + STAGE + '/' + p
                if v is not None: m.size = len(v)
                dst.addfile(m, io.BytesIO(v) if v is not None else None)
        data = out.getvalue()
    out_parts.append((name, data))

result = b'!<arch>\n'
for name, data in out_parts:
    result += (f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(result)
print(OUT, len(result), hashlib.sha256(result).hexdigest())
