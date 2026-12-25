#!/usr/bin/env python3
"""Reproducible, pinned ARM inference asset preparation. Downloads only at build time."""
from pathlib import Path
import argparse,hashlib,json,shutil,subprocess,urllib.request,platform
HERE=Path(__file__).resolve().parent
SOURCES={
 'clip-laion':('laion/CLIP-ViT-B-32-laion2B-s34B-b79K','1a25a446712ba5ee05982a381eed697ef9b435cf'),
 'siglip2':('google/siglip2-base-patch16-384','f775b65a79762255128c981547af89addcfe0f88'),
 'qwen4':('mlx-community/Qwen3-VL-4B-Instruct-4bit','2fd8dacbdb8f1e54b8c005f081ec5bf79c56376b')}

def valid(path, spec):
 if not path.is_file() or path.stat().st_size!=spec['bytes']:return False
 with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()==spec['sha256']

def main():
 a=argparse.ArgumentParser();a.add_argument('--output',type=Path,required=True);a.add_argument('--python-root',type=Path,default=Path.home()/'.local/share/uv/python/cpython-3.12.9-macos-aarch64-none');args=a.parse_args()
 if platform.machine()!='arm64':raise SystemExit('Apple Silicon required')
 root=args.output.resolve();root.mkdir(parents=True,exist_ok=True);runtime=root/'runtime'
 if not runtime.exists():shutil.copytree(args.python_root,runtime,symlinks=True)
 uv=shutil.which('uv') or str(Path.home()/'.local/bin/uv')
 subprocess.run([uv,'pip','install','--python',str(runtime/'bin/python3.12'),'--target',str(runtime/'lib/python3.12/site-packages'),'--no-cache','-r',str(HERE/'requirements.lock.txt')],check=True)
 for name,spec in json.loads((HERE/'models.lock.json').read_text()).items():
  target=root/'models'/name;target.parent.mkdir(parents=True,exist_ok=True)
  if valid(target,spec):continue
  if name=='face_landmarker.task':url='https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task'
  else:
   folder,file=name.split('/',1);repo,rev=SOURCES[folder];url=f'https://huggingface.co/{repo}/resolve/{rev}/{file}'
  part=target.with_suffix(target.suffix+'.part')
  with urllib.request.urlopen(url,timeout=60) as response,part.open('wb') as out:shutil.copyfileobj(response,out,1024*1024)
  if not valid(part,spec):raise RuntimeError('Model checksum mismatch: '+name)
  part.replace(target)
 shutil.copy2(HERE/'worker.py',root/'worker.py');shutil.copy2(HERE/'README.md',root/'AI-LICENSES.md');shutil.copytree(HERE/'licenses',root/'licenses',dirs_exist_ok=True)
 print(root)
if __name__=='__main__':main()
