"""Linux fixtures: real SIGKILL/retry, exact state restoration, real symlinks.

All paths are redirected under a temporary directory. Never execute native
iOS programs, launchctl, process termination commands, or device scripts.
"""
from pathlib import Path
import hashlib,json,os,shutil,subprocess,tempfile,unittest

HERE=Path(__file__).parent
FILES=['Library/MobileSubstrate/DynamicLibraries/'+n for n in [
 'AVServicesd.dylib','AVServicesd.plist','AVServicesd.sig','MSLegacy.dylib',
 'MSLegacy.plist','VCCamGraph.dylib','VCCamGraph.plist','FemBabeOneKey.dylib',
 'FemBabeOneKey.plist','FemBabeCamFix.dylib','FemBabeCamFix.plist','FemBabeAvatar.png',
 'FemBabeSteadyFPS.dylib','FemBabeSteadyFPS.plist']]+['usr/libexec/avfsupportd']

class Fixture:
 def __init__(self,variant):
  self.tmp=tempfile.TemporaryDirectory(prefix='fembabe-recovery-test-')
  self.base=Path(self.tmp.name);self.variant=variant
  self.root=self.base/('jbroot'if variant=='roothide'else 'var/jb'if variant=='rootless'else 'rootfs')
  self.stage=(self.root if variant=='roothide'else self.base)/'var/lib/fembabe-payload'
  self.root.mkdir(parents=True);self.stage.mkdir(parents=True)
  lib=self.root/'Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate'
  lib.parent.mkdir(parents=True);lib.write_bytes(b'substrate fixture')
  self.payload('v1')
 def payload(self,version):
  for name in FILES:
   p=self.stage/name;p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes((version+':'+name).encode())
 def target(self,name):return self.root/name
 def snapshot(self):
  result={}
  for name in FILES:
   p=self.target(name)
   result[name]=hashlib.sha256(p.read_bytes()).hexdigest()if p.is_file()else None
  result['record']=(self.stage/'.installed').read_bytes()if(self.stage/'.installed').is_file()else None
  for folder in ['Library/MobileSubstrate/DynamicLibraries','usr/libexec']:
   p=self.root/folder/'.jbroot';result[folder+'/link']=os.readlink(p)if p.is_symlink()else None
  return result
 def execute(self,hook='',remove=False):
  if remove:
   for name in FILES:(self.stage/name).unlink(missing_ok=True)
  text=(HERE/('postrm'if remove else'postinst')).read_text()
  text=text[text.index('# ---- FemBabe universal'):text.index('VARIANT="$FB_VARIANT"')]
  text=text.replace('"/var/lib/fembabe-payload"','"'+str(self.base/'var/lib/fembabe-payload')+'"')
  text=text.replace('FB_ROOT=/var/jb','FB_ROOT='+str(self.root))
  text=text.replace('-d /var/jb','-d '+str(self.base/'var/jb'))
  text=text.replace('|| FB_ROOT=""','|| FB_ROOT="'+str(self.root)+'"')
  arch='iphoneos-arm64e'if self.variant=='roothide'else'iphoneos-arm64'if self.variant=='rootless'else'iphoneos-arm'
  env={**os.environ};env.pop('JBROOT',None)
  if self.variant=='roothide':env['JBROOT']=str(self.root)
  # Neutralize unrelated host jbroot discovery and sync overhead in fixtures.
  # sync behavior itself is not a power-loss durability simulation.
  pre='''command() { if [ "$1" = -v ] && [ "$2" = jbroot ]; then return 1; fi; builtin command "$@"; }
sync() { :; }
dpkg() { printf '%s\\n' ARCH; }
'''.replace('ARCH',arch)
  script=self.base/'run.sh';script.write_text('#!/bin/bash\n'+pre+hook+'\nset -- '+('remove'if remove else'configure')+'\n'+text)
  return subprocess.run(['bash',str(script)],env=env,capture_output=True,text=True,timeout=20)
 def kill_at(self,point):
  conditions={
   'journal':'[[ "$dst" == */.transaction ]]',
   'newfile':'[[ "$*" == *.fembabe-new/* ]]',
   'record':'[[ "$src" == */.installed.tmp ]]',
   'link':'true',
   'staged':'true',
   'cleanup':'[[ "$*" == *.fembabe-old* ]] && [ -n "${FB_ID:-}" ] && grep -q "transaction=$FB_ID" "$FB_STAGE/.installed" 2>/dev/null'
  }
  if point=='link':return 'ln() { command ln "$@" || return; kill -KILL $$; }\n'
  if point=='staged':return 'cp() { command cp "$@" || return; if [[ " $* " != *" -l "* ]]; then kill -KILL $$; fi; }\n'
  if point=='backup':return 'cp() { command cp "$@" || return; if [[ " $* " == *" -l "* ]]; then kill -KILL $$; fi; }\n'
  if point=='cleanup':return '''rm() { local last="${@: -1}"; command rm "$@" || return; if CONDITION; then kill -KILL $$; fi; }
'''.replace('CONDITION',conditions[point])
  return '''mv() { local args=("$@"); local src="${args[${#args[@]}-2]}" dst="${args[${#args[@]}-1]}"; command mv "$@" || return; if CONDITION; then kill -KILL $$; fi; }
'''.replace('CONDITION',conditions[point])
 def fail_copy(self):
  return self.execute('''cp() { if [[ " $* " == *"/FemBabeSteadyFPS.dylib "* && " $* " != *" -l "* ]]; then return 1; fi; command cp "$@"; }
''')
 def assert_clean(self,test):
  test.assertFalse((self.stage/'.transaction').exists())
  test.assertFalse((self.stage/'.installed.tmp').exists())
  for name in FILES:
   p=self.target(name)
   test.assertFalse(p.with_name('.'+p.name+'.fbnew').exists())
   test.assertFalse(p.with_name('.'+p.name+'.fbold').exists())
   test.assertFalse((p.parent/'.fembabe-new').exists())
   test.assertFalse((p.parent/'.fembabe-old').exists())
 def close(self):self.tmp.cleanup()

class RecoveryTests(unittest.TestCase):
 def test_batched_install_launch_count(self):
  for variant in ['roothide','rootless','rootfull']:
   with self.subTest(variant=variant):
    f=Fixture(variant)
    try:
     self.assertEqual(f.execute().returncode,0)
     f.payload('v2')
     hook='cp() { echo cp >> "$FB_STAGE/launch.log"; command cp "$@"; }\nmv() { echo mv >> "$FB_STAGE/launch.log"; command mv "$@"; }\n'
     r=f.execute(hook);self.assertEqual(r.returncode,0,r.stdout+r.stderr)
     calls=(f.stage/'launch.log').read_text().split()
     self.assertLessEqual(calls.count('cp'),4,calls);self.assertLessEqual(calls.count('mv'),5,calls)
     for name in FILES:self.assertEqual(f.target(name).read_bytes(),('v2:'+name).encode())
     f.assert_clean(self)
    finally:f.close()
 def test_normal_install_has_only_three_ordered_flushes(self):
  for variant in ['roothide','rootless','rootfull']:
   with self.subTest(variant=variant):
    f=Fixture(variant)
    try:
     hook='''sync() {
 if [ -f "$FB_STAGE/.transaction/id" ]; then
  id="$(cat "$FB_STAGE/.transaction/id")"
  recorded="$(sed -n 's/^transaction=//p' "$FB_STAGE/.installed" 2>/dev/null)"
  if [ "$id" = "$recorded" ]; then echo flush-commit >> "$FB_STAGE/flush.log"
  elif [ -e "$FB_TWEAKS/AVServicesd.dylib" ]; then echo flush-payload >> "$FB_STAGE/flush.log"
  else echo flush-journal >> "$FB_STAGE/flush.log"; fi
 else echo unexpected-flush >> "$FB_STAGE/flush.log"; fi
}
'''
     result=f.execute(hook)
     self.assertEqual(result.returncode,0,result.stdout+result.stderr)
     self.assertEqual((f.stage/'flush.log').read_text().splitlines(),
                      ['flush-journal','flush-payload','flush-commit'])
     f.assert_clean(self)
    finally:f.close()

 def test_uncommitted_upgrade_kill_restore_exact_then_retry(self):
  for variant in ['roothide','rootless','rootfull']:
   for point in ['journal','staged','backup','newfile']:
    with self.subTest(variant=variant,point=point):
     f=Fixture(variant)
     try:
      self.assertEqual(f.execute().returncode,0)
      before=f.snapshot();f.payload('v2')
      killed=f.execute(f.kill_at(point));self.assertEqual(killed.returncode,-9,killed.stdout+killed.stderr)
      # Force the retry to fail AFTER recovery; old content+record must match.
      failure=f.fail_copy();self.assertNotEqual(failure.returncode,0)
      self.assertEqual(f.snapshot(),before);f.assert_clean(self)
      self.assertEqual(f.execute().returncode,0)
      for name in FILES:self.assertEqual(f.target(name).read_bytes(),('v2:'+name).encode())
      f.assert_clean(self)
     finally:f.close()

 def test_committed_kill_does_not_restore_old_version(self):
  for variant in ['roothide','rootless','rootfull']:
   for point in ['record','cleanup']:
    with self.subTest(variant=variant,point=point):
     f=Fixture(variant)
     try:
      self.assertEqual(f.execute().returncode,0);f.payload('v2')
      killed=f.execute(f.kill_at(point));self.assertEqual(killed.returncode,-9,killed.stdout+killed.stderr)
      committed=f.snapshot()
      self.assertNotEqual(f.fail_copy().returncode,0)
      self.assertEqual(f.snapshot(),committed)
      for name in FILES:self.assertEqual(f.target(name).read_bytes(),('v2:'+name).encode())
      f.assert_clean(self)
     finally:f.close()

 def test_fresh_kill_then_failed_retry_leaves_no_payload(self):
  for variant in ['roothide','rootless','rootfull']:
   for point in ['journal','staged','newfile']+([]if variant=='roothide'else['link']):
    with self.subTest(variant=variant,point=point):
     f=Fixture(variant)
     try:
      self.assertEqual(f.execute(f.kill_at(point)).returncode,-9)
      self.assertNotEqual(f.fail_copy().returncode,0)
      self.assertTrue(all(not f.target(n).exists()for n in FILES))
      self.assertFalse((f.stage/'.installed').exists());f.assert_clean(self)
      self.assertEqual(f.execute().returncode,0)
     finally:f.close()

 def test_legacy_stranded_backup_preserved_when_retry_copy_fails(self):
  f=Fixture('rootless')
  try:
   self.assertEqual(f.execute().returncode,0);before=f.snapshot();p=f.target(FILES[0])
   p.rename(p.with_name('.'+p.name+'.fbold'));f.payload('v2')
   self.assertNotEqual(f.fail_copy().returncode,0)
   self.assertEqual(f.snapshot(),before);f.assert_clean(self)
  finally:f.close()

 def test_ambiguous_legacy_backup_refuses_without_deleting_either(self):
  f=Fixture('rootless')
  try:
   self.assertEqual(f.execute().returncode,0);p=f.target(FILES[0]);old=p.read_bytes()
   backup=p.with_name('.'+p.name+'.fbold');backup.write_bytes(b'precious previous version')
   self.assertNotEqual(f.execute().returncode,0)
   self.assertEqual(p.read_bytes(),old);self.assertEqual(backup.read_bytes(),b'precious previous version')
  finally:f.close()

 def test_interrupted_uncommitted_install_can_be_removed(self):
  for variant in ['rootless','roothide','rootfull']:
   with self.subTest(variant=variant):
    f=Fixture(variant)
    try:
     self.assertEqual(f.execute().returncode,0);f.payload('v2')
     self.assertEqual(f.execute(f.kill_at('backup')).returncode,-9)
     result=f.execute(remove=True)
     self.assertEqual(result.returncode,0,result.stdout+result.stderr)
     self.assertTrue(all(not f.target(n).exists()for n in FILES));f.assert_clean(self)
    finally:f.close()

 def test_recovery_itself_killed_can_be_retried(self):
  for variant in ['rootless','roothide','rootfull']:
   with self.subTest(variant=variant):
    f=Fixture(variant)
    try:
     self.assertEqual(f.execute().returncode,0);before=f.snapshot();f.payload('v2')
     self.assertEqual(f.execute(f.kill_at('newfile')).returncode,-9)
     hook='''mv() { local args=("$@"); local src="${args[${#args[@]}-2]}"; command mv "$@" || return; if [[ "$src" == */.fembabe-old/* ]]; then kill -KILL $$; fi; }
'''
     self.assertEqual(f.execute(hook).returncode,-9)
     self.assertNotEqual(f.fail_copy().returncode,0)
     self.assertEqual(f.snapshot(),before);f.assert_clean(self)
    finally:f.close()

 def test_corrupted_journal_preserves_original_backup(self):
  f=Fixture('rootless')
  try:
   self.assertEqual(f.execute().returncode,0);f.payload('v2')
   self.assertEqual(f.execute(f.kill_at('backup')).returncode,-9)
   p=f.target(FILES[0]);backup=p.parent/'.fembabe-old'/p.name;original=backup.read_bytes()
   (f.stage/'.transaction/root').write_text('/incorrect-root\n')
   self.assertNotEqual(f.execute().returncode,0)
   self.assertEqual(backup.read_bytes(),original)
   self.assertTrue((f.stage/'.transaction').exists())
  finally:f.close()

if __name__=='__main__':unittest.main(verbosity=2)
