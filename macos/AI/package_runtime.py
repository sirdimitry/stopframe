#!/usr/bin/env python3
"""Embed and seal standalone AI runtime, preserving the app sandbox entitlement."""
from pathlib import Path
import argparse,shutil,subprocess,plistlib,tempfile,os
HERE=Path(__file__).resolve().parent
MAGIC={b'\xcf\xfa\xed\xfe',b'\xce\xfa\xed\xfe',b'\xfe\xed\xfa\xcf',b'\xfe\xed\xfa\xce',b'\xca\xfe\xba\xbe',b'\xbe\xba\xfe\xca'}
def run(*args):subprocess.run(args,check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
def is_macho(p):
 if p.is_symlink() or not p.is_file():return False
 try:
  with p.open('rb') as f:return f.read(4) in MAGIC
 except OSError:return False

def main():
 p=argparse.ArgumentParser();p.add_argument('--ai',type=Path,required=True);p.add_argument('--app',type=Path,required=True);args=p.parse_args();app=args.app.resolve();source=args.ai.resolve();target=app/'Contents/Resources/AI'
 if target.exists():raise SystemExit('Build into a fresh app; AI target already exists')
 # APFS clone is space-efficient; regular copy fallback preserves symlinks.
 try:run('/bin/cp','-cR',str(source),str(target))
 except subprocess.CalledProcessError:
  if target.exists():raise RuntimeError('Partial runtime copy; use a fresh staging app')
  shutil.copytree(source,target,symlinks=True)
 with tempfile.TemporaryDirectory(prefix='stopframe-sign-') as d:
  d=Path(d);helper=d/'helper.plist';helper.write_bytes(plistlib.dumps({'com.apple.security.app-sandbox':True,'com.apple.security.inherit':True}))
  app_ent=d/'app.plist';app_ent.write_bytes((HERE.parent/'StopFrame/StopFrame.entitlements').read_bytes())
  executable=target/'runtime/bin/python3.12';count=0
  for file in sorted(target.rglob('*')):
   if is_macho(file) and file!=executable:
    run('/usr/bin/codesign','--force','--sign','-',str(file));count+=1
  run('/usr/bin/codesign','--force','--sign','-','--entitlements',str(helper),str(executable))
  run('/usr/bin/codesign','--force','--sign','-','--entitlements',str(app_ent),str(app))
  subprocess.run(['/usr/bin/codesign','--verify','--deep','--strict',str(app)],check=True)
  print('Signed',count,'embedded Mach-O files, Python helper and sandboxed app:',app)
if __name__=='__main__':main()
