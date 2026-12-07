"""Batch the universal installer's file transaction: ~7 program launches instead of ~50.

Per target folder D (tweaks, libexec):
  staging : cp -p -t D/.fembabe-new  <all new files for D>          (1 launch)
  backup  : cp -p -l -t D/.fembabe-old <existing targets in D>      (1 launch, hard links: originals stay in place)
  swap    : mv -f -t D  D/.fembabe-new/<names>                      (1 launch, each file still an atomic rename)
  commit  : rm -rf D/.fembabe-new D/.fembabe-old                    (builtin rm)
Recovery restores from D/.fembabe-old (and still understands the per-file .NAME.fbold/.fbnew names of 4.0.81-4.0.85).
Same journal, same three flushes, same commit record.

Usage: python patch_batch.py <in.deb (4.0.85)> <version> <out.deb>
"""
import copy, hashlib, io, pathlib, sys, tarfile
SRC, VERSION, OUT = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
assert not OUT.exists()

RECOVER = r'''fb_recover_transaction() {
    local id recorded kind p d n l
    FB_TX="$FB_STAGE/.transaction"
    [ -e "$FB_TX" ] || return 0
    fb_validate_journal || { echo '[FemBabe] ERROR: invalid transaction journal; preserving recovery files'; return 1; }
    id=""; IFS= read -r id < "$FB_TX/id"
    recorded=""; if [ -f "$FB_STAGE/.installed" ]; then while IFS= read -r _l; do case "$_l" in transaction=*) recorded="${_l#transaction=}" ;; esac; done < "$FB_STAGE/.installed"; fi
    if [ "$recorded" = "$id" ]; then
        echo '[FemBabe] Finishing cleanup of a committed installation'
        while IFS='|' read -r kind p; do
            d="${p%/*}"; n="${p##*/}"
            rm -f "$d/.$n.fbnew" "$d/.$n.fbold" || return 1
        done < "$FB_TX/plan"
        rm -rf "$FB_TWEAKS/.fembabe-new" "$FB_LIBEXEC/.fembabe-new" "$FB_TWEAKS/.fembabe-old" "$FB_LIBEXEC/.fembabe-old" || return 1
    else
        echo '[FemBabe] Restoring the previous installation after an interruption'
        while IFS='|' read -r kind p; do
            d="${p%/*}"; n="${p##*/}"
            if [ "$kind" = old ]; then
                if fb_exists "$d/.fembabe-old/$n"; then
                    # The backup is a hard link: if the swap never reached this file it IS the original already.
                    if [ "$d/.fembabe-old/$n" -ef "$p" ]; then rm -f "$d/.fembabe-old/$n" || return 1
                    else mv -f "$d/.fembabe-old/$n" "$p" || return 1; fi
                elif fb_exists "$d/.$n.fbold"; then
                    mv -f "$d/.$n.fbold" "$p" || return 1
                elif ! fb_exists "$p"; then
                    echo "[FemBabe] ERROR: missing original and backup for $p; journal preserved"
                    return 1
                fi
            else
                rm -f "$p" || return 1
            fi
            rm -f "$d/.$n.fbnew" || return 1
        done < "$FB_TX/plan"
        rm -rf "$FB_TWEAKS/.fembabe-new" "$FB_LIBEXEC/.fembabe-new" || return 1
        while IFS= read -r l; do
            if [ -L "$l" ] && [ "$(readlink "$l")" = "${FB_ROOT:-/}" ]; then
                rm -f "$l" || return 1
            fi
        done < "$FB_TX/links"
        if [ -d "$FB_STAGE/.installed.tmp" ] && [ ! -L "$FB_STAGE/.installed.tmp" ]; then
            rmdir "$FB_STAGE/.installed.tmp" || return 1
        else
            rm -f "$FB_STAGE/.installed.tmp" || return 1
        fi
    fi
    # Rollback needs a flush before discarding its recovery journal; committed cleanup does not (it is repeated
    # idempotently from the flushed install record).
    if [ "$recorded" != "$id" ]; then sync || return 1; fi
    rm -rf "$FB_TWEAKS/.fembabe-old" "$FB_LIBEXEC/.fembabe-old" || return 1
    rm -rf "$FB_TX" || return 1
}
'''

INSTALL = r'''while IFS= read -r l; do
    ln -s "${FB_ROOT:-/}" "$l" || fb_fail "could not create $l"
done < "$FB_TX/links"
# Batched: per folder one copy into .fembabe-new, one hard-link backup into .fembabe-old, one rename pass.
FB_TW_SRC=(); FB_TW_NEW=(); FB_TW_OLD=(); FB_LE_SRC=(); FB_LE_NEW=(); FB_LE_OLD=()
while IFS='|' read -r kind p; do
    d="${p%/*}"; n="${p##*/}"
    case "$p" in
        "$FB_LIBEXEC"/*) FB_LE_SRC+=("$FB_STAGE/usr/libexec/$n"); FB_LE_NEW+=("$d/.fembabe-new/$n"); [ "$kind" = old ] && FB_LE_OLD+=("$p") ;;
        *)               FB_TW_SRC+=("$FB_STAGE/Library/MobileSubstrate/DynamicLibraries/$n"); FB_TW_NEW+=("$d/.fembabe-new/$n"); [ "$kind" = old ] && FB_TW_OLD+=("$p") ;;
    esac
done < "$FB_TX/plan"
rm -rf "$FB_TWEAKS/.fembabe-new" "$FB_LIBEXEC/.fembabe-new" "$FB_TWEAKS/.fembabe-old" "$FB_LIBEXEC/.fembabe-old" || fb_fail 'could not clear staging folders'
mkdir -p "$FB_TWEAKS/.fembabe-new" "$FB_LIBEXEC/.fembabe-new" "$FB_TWEAKS/.fembabe-old" "$FB_LIBEXEC/.fembabe-old" || fb_fail 'could not create staging folders'
cp -p -t "$FB_TWEAKS/.fembabe-new" "${FB_TW_SRC[@]}" || fb_fail "could not copy $FB_TWEAKS"
cp -p -t "$FB_LIBEXEC/.fembabe-new" "${FB_LE_SRC[@]}" || fb_fail "could not copy $FB_LIBEXEC"
if [ "${#FB_TW_OLD[@]}" -gt 0 ]; then cp -p -l -t "$FB_TWEAKS/.fembabe-old" "${FB_TW_OLD[@]}" || fb_fail "could not back up $FB_TWEAKS"; fi
if [ "${#FB_LE_OLD[@]}" -gt 0 ]; then cp -p -l -t "$FB_LIBEXEC/.fembabe-old" "${FB_LE_OLD[@]}" || fb_fail "could not back up $FB_LIBEXEC"; fi
mv -f -t "$FB_TWEAKS" "${FB_TW_NEW[@]}" || fb_fail "could not install into $FB_TWEAKS"
mv -f -t "$FB_LIBEXEC" "${FB_LE_NEW[@]}" || fb_fail "could not install into $FB_LIBEXEC"
'''

def patch(v, script):
    a = v.index('fb_recover_transaction() {'); b = v.index('fb_recover_legacy() {')
    v = v[:a] + RECOVER + v[b:]
    if script == 'postinst':
        a = v.index('while IFS= read -r l; do\n    ln -s "${FB_ROOT:-/}" "$l"')
        b = v.index('# Flush payload before publishing its commit marker.')
        old = v[a:b]
        assert 'cp -p "$FB_STAGE/$f"' in old and 'mv -f "$d/.$n.fbnew" "$p"' in old, old
        v = v[:a] + INSTALL + v[b:]
    # the builtin-loading line: rmdir/rm/sync stay; nothing else to change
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
                elif p in ('postinst', 'postrm'): v = patch(v.decode(), p).encode()
                if v is not None: m.size = len(v)
                dst.addfile(m, io.BytesIO(v) if v is not None else None)
        data = out.getvalue()
    parts.append((name, data))
r = b'!<arch>\n'
for name, data in parts: r += (f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n').encode() + data + b'\n' * (len(data) % 2)
OUT.write_bytes(r); print(OUT, len(r), hashlib.sha256(r).hexdigest())
