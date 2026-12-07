#!/bin/bash
# Exercises the universal deb's install/remove blocks (from postinst/postrm in this folder) in a fake filesystem,
# with real symlinks. Paths /var/jb, /var/lib/fembabe-payload and the rootful root are redirected into $T.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
PASS=0; FAILN=0
ok() { echo "  PASS $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL $*"; FAILN=$((FAILN+1)); }
FILES_DL="AVServicesd.dylib AVServicesd.plist AVServicesd.sig MSLegacy.dylib MSLegacy.plist VCCamGraph.dylib VCCamGraph.plist FemBabeOneKey.dylib FemBabeOneKey.plist FemBabeCamFix.dylib FemBabeCamFix.plist FemBabeAvatar.png FemBabeSteadyFPS.dylib FemBabeSteadyFPS.plist"

block() {  # $1 = script, $2 = T, $3 = variant ; prints the FemBabe block with paths redirected
    awk '/# ---- FemBabe universal/{p=1} p&&/^VARIANT="\$FB_VARIANT"/{exit} p' "$HERE/$1" | sed \
      -e "s#\"/var/lib/fembabe-payload\"#\"$2/var/lib/fembabe-payload\"#g" \
      -e "s#FB_ROOT=/var/jb#FB_ROOT=$2/var/jb#" \
      -e "s#-d /var/jb#-d $2/var/jb#" \
      -e "s#|| FB_ROOT=\"\"#|| FB_ROOT=\"$2/rootfs\"#"
}
setup() {  # $1 variant -> sets T R STAGEBASE, creates staged payload (+ substrate unless $2=nosub)
    V=$1; T="$(mktemp -d)"
    case $V in roothide) R="$T/jbroot"; SB="$R";; rootless) R="$T/var/jb"; SB="$T";; rootfull) R="$T/rootfs"; SB="$T";; esac
    mkdir -p "$R" "$SB/var/lib/fembabe-payload/Library/MobileSubstrate/DynamicLibraries" "$SB/var/lib/fembabe-payload/usr/libexec"
    for f in $FILES_DL; do echo "$f" > "$SB/var/lib/fembabe-payload/Library/MobileSubstrate/DynamicLibraries/$f"; done
    echo avfsupportd > "$SB/var/lib/fembabe-payload/usr/libexec/avfsupportd"
    if [ "${2:-}" != nosub ]; then mkdir -p "$R/Library/Frameworks/CydiaSubstrate.framework"; echo s > "$R/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"; fi
    block postinst "$T" "$V" > "$T/pi.sh"; block postrm "$T" "$V" > "$T/pr.sh"
}
run() {  # $1 = pi|pr, $2 = dpkg arg ; returns script exit code
    # dpkg removes the package's own (staged) files before it runs postrm on remove/purge
    if [ "$1" = pr ]; then find "$SB/var/lib/fembabe-payload" -type f ! -name .installed -delete 2>/dev/null; fi
    local arch; case $V in rootless) arch=iphoneos-arm64;; rootfull) arch=iphoneos-arm;; *) arch=iphoneos-arm64e;; esac
    local jb=""; [ $V = roothide ] && jb="export JBROOT='${JBR:-$R}';"
    local script="$T/$1.sh"
    # FAILMV=<name>: make the swap of <name> into place fail (simulates a failure late in the upgrade)
    ( unset JBROOT; eval "$jb"; dpkg(){ echo $arch; }
      if [ -n "${FAILMV:-}" ]; then
          mv() { local a=("$@"); local s="${a[-2]}" t="${a[-1]}"
                 case "$s" in *.fbnew) case "$t" in */"$FAILMV") return 1;; esac;; esac; command mv "$@"; }
      fi
      set -- "$2"; . "$script" ) > "$T/log" 2>&1
}
snap() { (cd "$R" && find Library/MobileSubstrate/DynamicLibraries usr/libexec -type f | sort | xargs md5sum); cat "$SB/var/lib/fembabe-payload/.installed"; }
leftovers() { ls -A "$(D)" "$(X)" | grep -E '\.(fbnew|fbold)$'; }
newpayload() { for f in $FILES_DL; do echo "v2-$f" > "$SB/var/lib/fembabe-payload/Library/MobileSubstrate/DynamicLibraries/$f"; done; echo v2-avfsupportd > "$SB/var/lib/fembabe-payload/usr/libexec/avfsupportd"; }
D() { echo "$R/Library/MobileSubstrate/DynamicLibraries"; }
X() { echo "$R/usr/libexec"; }
allfiles() { for f in $FILES_DL; do [ -f "$(D)/$f" ] || return 1; done; [ -f "$(X)/avfsupportd" ]; }
nofiles() { for f in $FILES_DL; do [ -e "$(D)/$f" ] && return 1; done; [ ! -e "$(X)/avfsupportd" ]; }

for V0 in roothide rootless rootfull; do
  echo "== $V0: fresh install, upgrade, remove"
  setup $V0
  run pi configure && ok "install exit 0" || { bad "install failed"; cat "$T/log"; }
  allfiles && ok "all 15 files copied" || bad "files missing"
  grep -q "variant=$V0" "$T"*/var/lib/fembabe-payload/.installed "$R/var/lib/fembabe-payload/.installed" 2>/dev/null && ok "record variant=$V0" || bad "record missing"
  if [ $V0 != roothide ]; then
    [ -L "$(D)/.jbroot" ] && [ "$(readlink "$(D)/.jbroot")" = "$R" ] && ok ".jbroot link in tweaks -> root" || bad "tweaks link"
    [ -L "$(X)/.jbroot" ] && ok ".jbroot link in libexec" || bad "libexec link"
    [ -e "$(D)/.jbroot/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate" ] && ok "rpath resolves CydiaSubstrate" || bad "rpath does not resolve"
  else
    [ ! -e "$(D)/.jbroot" ] && ok "no .jbroot link on roothide" || bad "link created on roothide"
  fi
  run pi configure && ok "re-install (upgrade) exit 0" || { bad "upgrade failed"; cat "$T/log"; }
  [ $V0 != roothide ] && { grep -q "^link=" "$(ls "$T"/var/lib/fembabe-payload/.installed "$R"/var/lib/fembabe-payload/.installed 2>/dev/null | head -1)" && ok "link ownership kept across upgrade" || bad "ownership lost on upgrade"; }
  run pr remove && ok "remove exit 0" || { bad "remove failed"; cat "$T/log"; }
  nofiles && ok "all files removed" || bad "files left"
  [ ! -L "$(D)/.jbroot" ] && [ ! -L "$(X)/.jbroot" ] && ok "our links removed" || bad "links left"
  [ ! -e "$SB/var/lib/fembabe-payload" ] && ok "staging folder cleaned" || bad "staging left: $(ls -A "$SB/var/lib/fembabe-payload")"
  rm -rf "$T"
done

echo "== rootless: another package's matching .jbroot link is kept"
setup rootless; mkdir -p "$(D)" "$(X)"; ln -s "$R" "$(D)/.jbroot"
run pi configure && ok "install exit 0" || { bad "install failed"; cat "$T/log"; }
grep -qx "link=$(D)/.jbroot" "$T/var/lib/fembabe-payload/.installed" && bad "claimed foreign link" || ok "foreign link not claimed"
run pr remove; [ -L "$(D)/.jbroot" ] && ok "foreign link survives remove" || bad "foreign link deleted"
[ ! -L "$(X)/.jbroot" ] && ok "our own libexec link removed" || bad "own link left"
rm -rf "$T"

echo "== rootless: conflicting .jbroot link -> refuse, copy nothing"
setup rootless; mkdir -p "$(D)"; ln -s /elsewhere "$(D)/.jbroot"
run pi configure && bad "install should fail" || ok "install refused"
grep -q "already exists and points to" "$T/log" && ok "clear message" || bad "no message"
[ "$(readlink "$(D)/.jbroot")" = /elsewhere ] && ok "foreign link untouched" || bad "foreign link changed"
nofiles && ok "nothing copied" || bad "files copied anyway"
rm -rf "$T"

echo "== rootless: no CydiaSubstrate -> refuse, roll back links"
setup rootless nosub
run pi configure && bad "install should fail" || ok "install refused"
grep -q "CydiaSubstrate.framework not found" "$T/log" && ok "clear message" || bad "no message"
[ ! -L "$(D)/.jbroot" ] && [ ! -L "$(X)/.jbroot" ] && ok "links rolled back" || bad "links left behind"
nofiles && ok "nothing copied" || bad "files copied anyway"
rm -rf "$T"

echo "== roothide: unresolvable jailbreak root -> refuse"
setup roothide; JBR="$T/missing"
run pi configure && bad "install should fail" || ok "install refused"
nofiles && ok "nothing copied" || bad "files copied"
unset JBR; rm -rf "$T"

echo "== rootfull: substrate only under usr/lib -> accepted"
setup rootfull nosub; mkdir -p "$R/usr/lib/CydiaSubstrate.framework"; echo s > "$R/usr/lib/CydiaSubstrate.framework/CydiaSubstrate"
run pi configure && ok "install exit 0" || { bad "install failed"; cat "$T/log"; }
rm -rf "$T"

echo "== rootless: conflict at the SECOND link (libexec) -> first new link rolled back"
setup rootless; mkdir -p "$(X)"; ln -s /elsewhere "$(X)/.jbroot"
run pi configure && bad "install should fail" || ok "install refused"
[ ! -L "$(D)/.jbroot" ] && ok "tweaks link we had just created was removed" || bad "first link left behind"
[ "$(readlink "$(X)/.jbroot")" = /elsewhere ] && ok "foreign libexec link untouched" || bad "foreign link changed"
nofiles && ok "nothing copied" || bad "files copied"
rm -rf "$T"

echo "== rootless: copy fails halfway on a fresh install -> files and links rolled back"
setup rootless; rm "$SB/var/lib/fembabe-payload/Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyFPS.dylib"
run pi configure && bad "install should fail" || ok "install refused"
grep -q "could not install" "$T/log" && ok "clear message" || bad "no message"
nofiles && ok "already-copied files removed" || bad "partial files left: $(ls -A "$(D)")"
ls -A "$(D)" | grep -q fbnew && bad "temp files left" || ok "no temp files left"
[ ! -L "$(D)/.jbroot" ] && [ ! -L "$(X)/.jbroot" ] && ok "new links removed" || bad "links left"
[ ! -e "$SB/var/lib/fembabe-payload/.installed" ] && ok "no record written" || bad "record written"
rm -rf "$T"

echo "== upgrade where the copy fails -> previous install left intact"
setup rootless; run pi configure && ok "first install" || bad "first install failed"
rm "$SB/var/lib/fembabe-payload/Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyFPS.dylib"
run pi configure && bad "upgrade should fail" || ok "upgrade refused"
allfiles && ok "previous files still in place" || bad "previous files removed"
[ -L "$(D)/.jbroot" ] && grep -q '^link=' "$SB/var/lib/fembabe-payload/.installed" && ok "previous links + record intact" || bad "previous links/record damaged"
rm -rf "$T"

for V0 in rootless roothide; do
  echo "== $V0 upgrade to DIFFERENT contents, swap fails on a later file -> every original byte + record restored"
  setup $V0; run pi configure || bad "first install failed"
  before="$(snap)"; newpayload
  FAILMV=FemBabeSteadyFPS.dylib run pi configure && bad "upgrade should fail" || ok "upgrade refused"
  [ "$(snap)" = "$before" ] && ok "all file hashes + install record identical to before" || { bad "state changed"; diff <(echo "$before") <(snap) | head; }
  [ -z "$(leftovers)" ] && ok "no .fbnew/.fbold left" || bad "leftovers: $(leftovers)"

  echo "== $V0 upgrade where writing the install record fails -> everything restored"
  mkdir "$SB/var/lib/fembabe-payload/.installed.tmp"          # a directory there makes the record write fail
  run pi configure && bad "upgrade should fail" || ok "upgrade refused"
  rmdir "$SB/var/lib/fembabe-payload/.installed.tmp"
  [ "$(snap)" = "$before" ] && ok "all file hashes + install record identical to before" || bad "state changed"
  [ -z "$(leftovers)" ] && ok "no .fbnew/.fbold left" || bad "leftovers"

  echo "== $V0 upgrade succeeds -> all new contents, no backups left"
  run pi configure && ok "upgrade exit 0" || { bad "upgrade failed"; cat "$T/log"; }
  grep -q '^v2-' "$(D)/AVServicesd.dylib" && grep -q '^v2-' "$(D)/FemBabeSteadyFPS.dylib" && grep -q '^v2-' "$(X)/avfsupportd" && ok "new contents in place" || bad "old contents"
  [ -z "$(leftovers)" ] && ok "no .fbnew/.fbold left" || bad "leftovers"
  rm -rf "$T"
done

echo "== fresh install, swap fails on a later file -> nothing left"
setup rootless
FAILMV=FemBabeSteadyFPS.dylib run pi configure && bad "install should fail" || ok "install refused"
nofiles && ok "no files left" || bad "files left"
[ -z "$(leftovers)" ] && ok "no .fbnew/.fbold left" || bad "leftovers"
[ ! -L "$(D)/.jbroot" ] && ok "links removed" || bad "links left"
rm -rf "$T"

echo "== daemon plist uses the recorded root"
grep -B1 -F 'PLIST="$JB/Library/LaunchDaemons/com.apple.avfsupportd.plist"' "$HERE/postrm" | grep -qF '[ -n "$REC" ] && JB="$FB_ROOT"' && ok "postrm: JB = recorded root before plist removal" || bad "postrm re-detects root for the plist"
grep -B1 -F 'if [ ! -x "$JB/usr/libexec/avfsupportd" ]; then' "$HERE/postinst" | grep -qF 'JB="$FB_ROOT"' && ok "postinst: JB = install root before daemon setup" || bad "postinst re-detects root for the daemon"

echo; echo "RESULT: $PASS passed, $FAILN failed"
[ $FAILN -eq 0 ]
