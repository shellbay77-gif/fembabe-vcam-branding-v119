#!/bin/bash
# Real-dpkg tests for the direct-install universal deb. Runs INSIDE a fresh container as root:
#   run.sh <roothide|rootless|rootfull> <scenario>
# Layout fakes: rootless -> /var/jb -> /opt/procursus ; roothide -> jbroot "/." with /var/jb -> / ;
# rootful -> no /var/jb (preinst must create it). launchctl/killall are stubs; dpkg --print-architecture is faked.
set -u
V=$1; S=$2; D=/w/tests/direct/debs
NEW=$D/fembabe_4.0.101_TEST.deb
BAD088=$D/fembabe_4.0.88_universal.deb
PASS=0; FAIL=0
ok() { echo "  PASS $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL $*"; FAIL=$((FAIL+1)); }
FILES="Library/MobileSubstrate/DynamicLibraries/AVServicesd.dylib Library/MobileSubstrate/DynamicLibraries/AVServicesd.plist Library/MobileSubstrate/DynamicLibraries/AVServicesd.sig Library/MobileSubstrate/DynamicLibraries/MSLegacy.dylib Library/MobileSubstrate/DynamicLibraries/MSLegacy.plist Library/MobileSubstrate/DynamicLibraries/VCCamGraph.dylib Library/MobileSubstrate/DynamicLibraries/VCCamGraph.plist usr/libexec/avfsupportd Library/MobileSubstrate/DynamicLibraries/FemBabeOneKey.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeOneKey.plist Library/MobileSubstrate/DynamicLibraries/FemBabeCamFix.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeCamFix.plist Library/MobileSubstrate/DynamicLibraries/FemBabeAvatar.png Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyFPS.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyFPS.plist Library/MobileSubstrate/DynamicLibraries/FemBabePreviewFill.dylib Library/MobileSubstrate/DynamicLibraries/FemBabePreviewFill.plist Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyLoader.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyLoader.plist Library/MobileSubstrate/DynamicLibraries/FemBabeDaemonFPS.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeDaemonFPS.plist"

# ---- stubs ----
mkdir -p /usr/local/bin
cat > /usr/local/bin/launchctl <<'X'
#!/bin/bash
echo "launchctl $*" >> /tmp/launchctl.log
case "$1" in
  print) [ -f /tmp/lc-loaded ] ;;
  bootstrap|load) touch /tmp/lc-loaded ;;
  bootout|unload) rm -f /tmp/lc-loaded ;;
  *) exit 0 ;;
esac
X
printf '#!/bin/bash\nexit 1\n' > /usr/local/bin/killall
cat > /usr/local/bin/dpkg <<'X'
#!/bin/bash
if [ "${1:-}" = --print-architecture ]; then cat /tmp/fake-arch; exit 0; fi
exec /usr/bin/dpkg "$@"
X
chmod +x /usr/local/bin/*
export PATH=/usr/local/bin:$PATH

case $V in
  rootless) echo iphoneos-arm64 > /tmp/fake-arch; mkdir -p /opt/procursus; ln -s /opt/procursus /var/jb; R=/var/jb ;;
  roothide) echo iphoneos-arm64e > /tmp/fake-arch; ln -s / /var/jb; printf '#!/bin/bash\necho /.\n' > /usr/local/bin/jbroot; chmod +x /usr/local/bin/jbroot; R=/. ;;
  rootfull) echo iphoneos-arm > /tmp/fake-arch; R="" ;;
esac
# Fake ElleKit laid out like the real one: DynamicLibraries is a LINK to usr/lib/TweakInject, with a tweak in it.
#   RootHide lists it as /Library/..., rootless/rootful-with-/var/jb list it as /var/jb/... or /...
EP=""; [ $V = rootless ] && EP=/var/jb
mkellekit() {   # $1 = 1 with CydiaSubstrate, 0 without
    local t; t=$(mktemp -d); mkdir -p "$t/DEBIAN" "$t$EP/usr/lib/TweakInject" "$t$EP/Library/MobileSubstrate"
    ln -s "$EP/usr/lib/TweakInject" "$t$EP/Library/MobileSubstrate/DynamicLibraries"
    echo tweak > "$t$EP/usr/lib/TweakInject/OtherTweak.dylib"; echo '{}' > "$t$EP/usr/lib/TweakInject/OtherTweak.plist"
    mkdir -p "$t$EP/usr/libexec"
    if [ "$1" = 1 ]; then mkdir -p "$t$EP/Library/Frameworks/CydiaSubstrate.framework"; echo s > "$t$EP/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"; fi
    printf 'Package: ellekit\nVersion: 1.2-3\nArchitecture: all\nMaintainer: test\nDescription: fake ellekit\n' > "$t/DEBIAN/control"
    dpkg-deb -b "$t" /tmp/ellekit.deb >/dev/null && dpkg -i --force-architecture /tmp/ellekit.deb >/dev/null 2>&1 || { echo "    fake ellekit install failed"; dpkg -i --force-architecture /tmp/ellekit.deb; }
}
if [ "$S" = nosubstrate ]; then mkellekit 0; else mkellekit 1; fi
ellekit_intact() {
    local v; v=$(dpkg --verify ellekit 2>&1)
    [ -z "$v" ] && [ -L "$R/Library/MobileSubstrate/DynamicLibraries" ] && [ -f "$R/usr/lib/TweakInject/OtherTweak.dylib" ] && return 0
    echo "    ellekit damaged: ${v:-link/tweak missing}"; return 1
}
TW="${R}/Library/MobileSubstrate/DynamicLibraries"; LE="${R}/usr/libexec"
inst() { dpkg -i --force-depends --force-architecture "$1" > /tmp/out.log 2>&1; local rc=$?; return $rc; }
FILES_OLD="${FILES% Library/MobileSubstrate/DynamicLibraries/FemBabePreviewFill.dylib Library/MobileSubstrate/DynamicLibraries/FemBabePreviewFill.plist Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyLoader.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeSteadyLoader.plist Library/MobileSubstrate/DynamicLibraries/FemBabeDaemonFPS.dylib Library/MobileSubstrate/DynamicLibraries/FemBabeDaemonFPS.plist}"
allfiles_old() { local f; for f in $FILES_OLD; do [ -f "$R/$f" ] || { echo "    missing $R/$f"; return 1; }; done; }
allfiles() { local f; for f in $FILES; do [ -f "$R/$f" ] || { echo "    missing $R/$f"; return 1; }; done; }
nofiles() { local f; for f in $FILES; do [ -e "$R/$f" ] && { echo "    left $R/$f"; return 1; }; done; return 0; }
samebytes() { # compare installed files with the deb's payload
    local t; t=$(mktemp -d); dpkg-deb -x "$NEW" "$t"; local f
    for f in $FILES; do cmp -s "$t/var/jb/$f" "$R/$f" || { echo "    differs $f"; rm -rf "$t"; return 1; }; done; rm -rf "$t"; }
links_ok() { [ $V = roothide ] && return 0; [ "$(readlink "$TW/.jbroot")" = "${R:-/}" ] && [ "$(readlink "$LE/.jbroot")" = "${R:-/}" ] && [ -e "$TW/.jbroot/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate" ]; }
state() { cat "$R/var/lib/fembabe/state" 2>/dev/null; }

echo "== $V / $S"
case $S in
fresh)
  inst $NEW && ok "dpkg -i exit 0" || { bad "install failed"; cat /tmp/out.log; }
  allfiles && ok "all 15 files at '${R:-/}'" || bad "files missing"
  samebytes && ok "installed bytes == package payload" || bad "bytes differ"
  links_ok && ok ".jbroot links + CydiaSubstrate resolve (or RootHide: none needed)" || bad "links"
  [ $V = rootfull ] && { [ "$(readlink /var/jb)" = / ] && ok "rootfull: /var/jb -> / created" || bad "no /var/jb"; }
  state | grep -q "^variant=$V$" && ok "state records variant=$V" || { bad "state"; state; }
  grep -q 'bootstrap ok' /tmp/out.log && ok "daemon registered (full path on first install)" || bad "no bootstrap"
  grep -q 'FemBabePlistFormat2' "$R/Library/LaunchDaemons/com.apple.avfsupportd.plist" && ok "plist has format marker" || bad "plist"
  grep -q '"\?jailbreak: '"$V" /tmp/out.log && ok "detected $V" || bad "detection: $(grep jailbreak: /tmp/out.log)"
  ;;
reinstall)
  inst $NEW || bad "first install"
  inst $NEW && ok "reinstall exit 0" || { bad "reinstall"; cat /tmp/out.log; }
  grep -q 'daemon inalterado' /tmp/out.log && ok "unchanged daemon kept running (fast path)" || { bad "no fast path"; grep -i daemon /tmp/out.log; }
  ! grep -q 'daemon antigo: bootout' /tmp/out.log && ok "no bootout on reinstall" || bad "bootout ran"
  allfiles && links_ok && ok "files + links intact" || bad "state broken"
  ;;
remove)
  inst $NEW || bad "install"
  dpkg -r com.apple.avservicesd.roothide > /tmp/out.log 2>&1 && ok "dpkg -r exit 0" || { bad "remove failed"; cat /tmp/out.log; }
  nofiles && ok "all files removed by dpkg" || bad "files left"
  [ ! -L "$TW/.jbroot" ] && [ ! -L "$LE/.jbroot" ] && ok "our links removed" || bad "links left"
  [ ! -e "$R/var/lib/fembabe/state" ] && ok "state removed" || bad "state left"
  [ ! -e "$R/Library/LaunchDaemons/com.apple.avfsupportd.plist" ] && ok "daemon plist removed" || bad "plist left"
  inst $NEW && allfiles && links_ok && ok "install again after removal works" || bad "reinstall after remove"
  ;;
from087)
  inst $D/fembabe_4.0.87_universal.deb; echo "    (4.0.87 install rc=$?)"; allfiles_old && ok "4.0.87 installed (staged layout)" || bad "4.0.87 setup"
  inst $NEW && ok "upgrade 4.0.87 -> 4.0.88 exit 0" || { bad "upgrade failed"; cat /tmp/out.log; }
  allfiles && ok "all files present after upgrade" || bad "files missing after upgrade"
  samebytes && ok "bytes == 4.0.88 payload" || bad "bytes"
  [ ! -e "$R/var/lib/fembabe-payload" ] && [ ! -e /var/lib/fembabe-payload ] && ok "old staging folder gone" || bad "staging left"
  ls -A "$TW" "$LE" | grep -qE 'fembabe-(new|old)|\.fb(new|old)$' && bad "old temp files left" || ok "no old temp files"
  if [ $V != roothide ]; then state | grep -q "^link=$TW/.jbroot$" && ok "link ownership carried over from 4.0.87" || { bad "ownership lost"; state; }; fi
  dpkg -r com.apple.avservicesd.roothide > /tmp/out.log 2>&1; nofiles && [ ! -L "$TW/.jbroot" ] && ok "then remove: files + links gone" || bad "remove after upgrade"
  ;;
from076)   # roothide only: 4.0.76 owned /Library/... ; 4.0.88 owns /var/jb/Library/... (same files via /var/jb -> /)
  inst $D/fembabe_roothide_4.0.76_debug_iphoneos-arm64e.deb; echo "    (4.0.76 install rc=$?)"; allfiles_old && ok "4.0.76 installed" || bad "4.0.76 setup"
  inst $NEW && ok "upgrade 4.0.76 -> 4.0.88 exit 0" || { bad "upgrade failed"; cat /tmp/out.log; }
  allfiles && ok "all files survive the upgrade (no alias deletion)" || bad "FILES DELETED by alias"
  samebytes && ok "bytes == 4.0.88 payload" || bad "bytes"
  dpkg -r com.apple.avservicesd.roothide > /tmp/out.log 2>&1; nofiles && ok "then remove: files gone" || bad "remove after upgrade"
  ;;
from076_unprotected)   # control experiment: same upgrade WITHOUT the preinst list fix must lose files
  t=$(mktemp -d); dpkg-deb -R $NEW $t; sed -i 's/dpkg --compare-versions "\$2" lt 4.0.77/false/' $t/DEBIAN/preinst; dpkg-deb -b $t /tmp/unprotected.deb >/dev/null
  inst $D/fembabe_roothide_4.0.76_debug_iphoneos-arm64e.deb
  inst /tmp/unprotected.deb; if allfiles >/dev/null; then echo "  INFO this dpkg keeps aliased files even without the preinst fix (fix stays as extra safety)"; else echo "  INFO without the preinst fix this dpkg deletes the aliased files (fix is required)"; fi; grep -iE "same|alias|not removing" /tmp/out.log | head -3
  ;;
foreignlink)
  mkdir -p "$TW"; ln -s "${R:-/}" "$TW/.jbroot"
  inst $NEW && ok "install with another package's matching link" || bad "install"
  state | grep -q "^link=$TW/.jbroot$" && bad "claimed foreign link" || ok "foreign link not claimed"
  dpkg -r com.apple.avservicesd.roothide >/dev/null 2>&1
  [ -L "$TW/.jbroot" ] && ok "foreign link survives removal" || bad "foreign link deleted"
  [ ! -L "$LE/.jbroot" ] && ok "our own libexec link removed" || bad "own link left"
  ;;
conflictlink)
  mkdir -p "$TW"; ln -s /elsewhere "$TW/.jbroot"
  inst $NEW && bad "install should fail" || ok "install refused"
  grep -q 'already exists and points to' /tmp/out.log && ok "clear message" || bad "message"
  [ "$(readlink "$TW/.jbroot")" = /elsewhere ] && ok "foreign link untouched" || bad "link changed"
  [ ! -L "$LE/.jbroot" ] && ok "no half-made links left" || bad "link left"
  ;;
nosubstrate)
  inst $NEW && bad "install should fail" || ok "install refused"
  grep -q 'CydiaSubstrate.framework not found' /tmp/out.log && ok "clear message" || bad "message"
  [ ! -L "$TW/.jbroot" ] && [ ! -L "$LE/.jbroot" ] && ok "links rolled back" || bad "links left"
  ;;
bug088)   # reproduce the 4.0.88 bug: removing it must damage ElleKit on RootHide (proves this test can see it)
  inst $BAD088 >/dev/null; dpkg -r com.apple.avservicesd.roothide >/dev/null 2>&1
  if ellekit_intact >/dev/null; then echo "  INFO 4.0.88 removal left ElleKit intact on $V"; [ $V = roothide ] && bad "expected the 4.0.88 bug to reproduce on roothide" || ok "4.0.88 harmless on $V (same path strings as ElleKit)"
  else ok "REPRODUCED: removing 4.0.88 damages ElleKit on $V (the test detects the bug)"; fi
  ;;
from088)   # someone who installed 4.0.88 upgrades to 4.0.89, then removes it: ElleKit must survive both
  inst $BAD088 >/dev/null; ellekit_intact >/dev/null && ok "4.0.88 installed" || bad "setup"
  inst $NEW && ok "upgrade 4.0.88 -> 4.0.89 exit 0" || { bad "upgrade failed"; cat /tmp/out.log; }
  grep -E "saved ElleKit|restored" /tmp/out.log | sed "s/^/    /"
  ellekit_intact && ok "ElleKit intact after upgrade" || bad "ElleKit damaged by upgrade"
  allfiles && ok "all files present" || bad "files"
  dpkg -r com.apple.avservicesd.roothide > /tmp/out.log 2>&1 && ok "remove exit 0" || bad "remove"
  nofiles && ok "files removed" || bad "files left"
  ;;
from088_purge)
  inst $BAD088 >/dev/null; inst $NEW >/dev/null || bad "upgrade"; dpkg -P com.apple.avservicesd.roothide > /tmp/out.log 2>&1 && ok "purge exit 0" || bad "purge"
  nofiles && ok "files removed" || bad "files left"
  ;;
noellekitdir)  # tweak folder missing -> refuse before unpacking anything
  rm -f "$R/Library/MobileSubstrate/DynamicLibraries"; rm -rf "$R/Library/MobileSubstrate"   # ElleKit folder gone (as on the broken phone)
  inst $NEW && bad "install should fail" || ok "install refused"
  grep -q 'Install or reinstall ElleKit' /tmp/out.log && ok "clear message" || { bad "message"; cat /tmp/out.log; }
  nofiles && ok "nothing unpacked" || bad "files unpacked"
  mkellekit 1
  ;;
esac
if [ "$S" != bug088 ]; then ellekit_intact && ok "ElleKit intact (dpkg --verify clean, DynamicLibraries link + other tweak present)" || bad "ELLEKIT DAMAGED"; fi
echo "RESULT $V/$S: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
