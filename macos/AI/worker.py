#!/usr/bin/env python3
"""Local, offline StopFrame inference. Newline JSON protocol; only scratch JPEGs, no source videos."""
from __future__ import annotations
import contextlib, json, math, os, re, sys, time
from pathlib import Path

os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', TOKENIZERS_PARALLELISM='false',
                  PYTHONDONTWRITEBYTECODE='1', HF_HUB_DISABLE_TELEMETRY='1')
# Keep stdout reserved even when a framework prints during loading.
WIRE = sys.stdout
sys.stdout = sys.stderr
ROOT = Path(__file__).resolve().parent
MODELS = ROOT / 'models'
SESSION = Path(sys.argv[1]).resolve(strict=True)
if not SESSION.is_dir(): raise SystemExit(2)

import cv2
import numpy as np
from PIL import Image, ImageOps
import mediapipe as mp
from mediapipe.tasks.python import vision, BaseOptions
import torch
from transformers import AutoModel, AutoProcessor

torch.set_num_threads(4)
DEVICE = 'mps' if torch.backends.mps.is_available() else 'cpu'
DTYPE = torch.float16 if DEVICE == 'mps' else torch.float32
landmark = vision.FaceLandmarker.create_from_options(vision.FaceLandmarkerOptions(
    base_options=BaseOptions(model_asset_path=str(MODELS/'face_landmarker.task')), num_faces=5,
    output_face_blendshapes=True, min_face_detection_confidence=.4, min_face_presence_confidence=.4,
    min_tracking_confidence=.5))
clip_proc = clip = sig_proc = sig = sig_text = qwen = qwen_proc = None

def respond(data):
    WIRE.write(json.dumps(data, ensure_ascii=False, separators=(',', ':'), allow_nan=False)+'\n'); WIRE.flush()

def decode(item):
    name = item['file']
    if not isinstance(name,str) or not re.fullmatch(r'[A-Za-z0-9_-]+\.jpg',name): raise ValueError('invalid filename')
    p = SESSION/name
    if p.is_symlink() or p.resolve().parent != SESSION or p.stat().st_size>8*1024*1024: raise ValueError('invalid input')
    with Image.open(p) as im:
        if im.width*im.height > 4_000_000: raise ValueError('oversize input')
        return im.convert('RGB')

def model_load(path):
    processor=AutoProcessor.from_pretrained(str(path),local_files_only=True,trust_remote_code=False)
    model=AutoModel.from_pretrained(str(path),local_files_only=True,trust_remote_code=False,
                                    use_safetensors=True,dtype=DTYPE).to(DEVICE).eval()
    return processor,model

def norm(value):
    if not isinstance(value,torch.Tensor): value=value.pooler_output if hasattr(value,'pooler_output') else value[0]
    return torch.nn.functional.normalize(value.float(),dim=-1)

def encode(images,proc,model):
    out=[]
    with torch.inference_mode():
        for start in range(0,len(images),8):
            pix=proc(images=images[start:start+8],return_tensors='pt')['pixel_values'].to(DEVICE,dtype=DTYPE)
            out.extend(norm(model.get_image_features(pixel_values=pix)).cpu().numpy().tolist())
    return out

def crop_box(image, box, padding=.15):
    w,h=image.size; x,y,bw,bh=map(float,box); return image.crop((max(0,int((x-padding*bw)*w)),max(0,int((y-padding*bh)*h)),min(w,int((x+(1+padding)*bw)*w)),min(h,int((y+(1+padding)*bh)*h))))

def sharpness(im):
    if im.width<12 or im.height<12:return 0.
    a=np.asarray(im.convert('L').resize((160,160),Image.Resampling.BILINEAR))
    return float(cv2.Laplacian(a,cv2.CV_32F).var())

def saliency_sharp(image):
    # Salient/central patches deliberately ignore unrelated sharp UI bars and borders.
    w,h=image.size; reduced=np.asarray(image.resize((160,90),Image.Resampling.BILINEAR)); gray=cv2.cvtColor(reduced,cv2.COLOR_RGB2GRAY)
    spectrum=cv2.dft(gray.astype(np.float32),flags=cv2.DFT_COMPLEX_OUTPUT); mag,phase=cv2.cartToPolar(spectrum[:,:,0],spectrum[:,:,1]); logmag=np.log(mag+1e-6); residual=logmag-cv2.blur(logmag,(3,3)); real,imag=cv2.polarToCart(np.exp(residual),phase); inv=cv2.idft(np.dstack((real,imag))); sal=cv2.GaussianBlur(np.sum(inv*inv,axis=-1),(9,9),0); sal[:5,:]=0;sal[-5:,:]=0;sal[:,:8]=0;sal[:,-8:]=0
    _,_,_,(sx,sy)=cv2.minMaxLoc(sal); cx=min(.85,max(.15,sx/160));cy=min(.85,max(.15,sy/90)); box=(max(0,cx-.18),max(0,cy-.22),.36,.44)
    return sharpness(crop_box(image,box,0))

def inspect(image,hints):
    w,h=image.size; mi=mp.Image(image_format=mp.ImageFormat.SRGB,data=np.ascontiguousarray(image)); result=landmark.detect(mi); faces=[]
    for points,shapes in zip(result.face_landmarks,result.face_blendshapes):
        xs=[p.x for p in points];ys=[p.y for p in points]; box=[max(0.,min(xs)),max(0.,min(ys)),max(xs)-min(xs),max(ys)-min(ys)]; area=box[2]*box[3]
        if area<.002 or box[2]*w<25 or box[3]*h<25:continue
        dist=lambda i,j:math.hypot((points[i].x-points[j].x)*w,(points[i].y-points[j].y)*h)
        mar=dist(13,14)/max(1e-6,dist(78,308)); ear=min((dist(159,145)+dist(158,153))/(2*max(1e-6,dist(33,133))), (dist(386,374)+dist(385,380))/(2*max(1e-6,dist(362,263))))
        blend={x.category_name:x.score for x in shapes};blink=max(blend.get('eyeBlinkLeft',0),blend.get('eyeBlinkRight',0))
        faces.append({'box':box,'area':area,'blink':float(blink),'ear':float(ear),'mar':float(mar),'sharpness':sharpness(crop_box(image,box)),'source':'mediapipe'})
    faces.sort(key=lambda f:-f['area']); main=faces[0]['area'] if faces else 0.
    relevant=[f for f in faces if f['area']>=.006 and f['area']>=main*.55][:3]
    # Vision provides a conservative second detector: a prominent face that MediaPipe
    # missed must be confirmed instead of being mistaken for a landscape.
    for box in (hints or []):
        if not isinstance(box,list) or len(box)!=4:continue
        x,y,bw,bh=map(float,box);area=bw*bh
        if area<.006 or area<main*.55:continue
        def overlap(f):
            X,Y,W,H=f['box'];i=max(0.,min(x+bw,X+W)-max(x,X))*max(0.,min(y+bh,Y+H)-max(y,Y));return i/max(.0001,min(area,f['area']))
        if not any(overlap(f)>.45 for f in relevant):relevant.append({'box':box,'area':area,'blink':None,'ear':None,'mar':None,'sharpness':sharpness(crop_box(image,box)),'source':'vision'})
    relevant.sort(key=lambda f:-f['area']);relevant=relevant[:3]
    bad=any(f['source']=='mediapipe' and (f['blink']>.65 or f['ear']<.08 or f['mar']>.16) for f in relevant)
    return {'faces':relevant,'face_state':'bad' if bad else 'candidate' if relevant else 'none',
            'subject_sharpness':min(f['sharpness'] for f in relevant) if relevant else saliency_sharp(image)}

def scan(items):
    global clip_proc,clip
    if clip is None:clip_proc,clip=model_load(MODELS/'clip-laion')
    images=[decode(x) for x in items]; vectors=encode(images,clip_proc,clip)
    return [dict(id=x['id'],embedding=vec,**inspect(im,x.get('hints'))) for x,im,vec in zip(items,images,vectors)]

def blur_scores(images):
    global sig_proc,sig,sig_text
    if sig is None:
        sig_proc,sig=model_load(MODELS/'siglip2'); text=sig_proc(text=['a sharp well-focused clear photograph','a blurry photograph with motion blur or missed focus'],padding='max_length',truncation=True,return_tensors='pt'); text={k:v.to(DEVICE) for k,v in text.items() if isinstance(v,torch.Tensor)}
        with torch.inference_mode():sig_text=norm(sig.get_text_features(**text))
    vectors=encode(images,sig_proc,sig); v=torch.tensor(vectors,device=DEVICE); logits=(v@sig_text.T)*sig.logit_scale.exp().float(); return torch.softmax(logits,dim=-1)[:,1].cpu().tolist()

def verify_face(image,box):
    global qwen,qwen_proc
    from mlx_vlm import load,generate,apply_chat_template
    import mlx.core as mx
    if qwen is None:qwen,qwen_proc=load(str(MODELS/'qwen4'),trust_remote_code=False);mx.eval(qwen.parameters())
    crop=crop_box(image,box);ratio=448/max(crop.size);crop=crop.resize((max(1,int(crop.width*ratio)),max(1,int(crop.height*ratio))),Image.Resampling.BICUBIC)
    prompt='Examine the photographed face. Are the eyes open, closed, or uncertain? Are the lips parted so that there is a visible opening, closed with lips touching, or uncertain? Give exactly two words separated by a comma: first describe eyes (open/closed/uncertain), second mouth (open/closed/uncertain). Look carefully at the eyelids and lip gap, do not infer from expression.'
    fmt=apply_chat_template(qwen_proc,qwen.config,prompt,num_images=1)
    # Loosely coupled worker has no source path access; this crop is temporary inside app sandbox.
    from tempfile import NamedTemporaryFile
    with NamedTemporaryFile(dir=SESSION,suffix='.jpg') as f:
        crop.save(f.name,quality=95); result=generate(qwen,qwen_proc,fmt,image=[f.name],max_tokens=14,temperature=0.,verbose=False)
    answers=re.findall(r'\b(open|closed|uncertain)\b',result.text.lower())
    if answers==['open','closed']:return 'good'
    if len(answers)==2 and ('uncertain' not in answers):return 'bad'
    return 'unknown'

def verify(items):
    images=[decode(x) for x in items]; probs=blur_scores(images);out=[]
    for item,image,blur in zip(items,images,probs):
        record=inspect(image,item.get('hints')); state=record['face_state']; verification='good'
        if state=='bad':verification='bad'
        elif state=='candidate':
            for face in record['faces']:
                status=verify_face(image,face['box'])
                if status!='good':verification=status;break
        if blur>.85:verification='bad'
        out.append(dict(id=item['id'],status=verification,blur=float(blur),subject_sharpness=record['subject_sharpness']))
    return out

try:
    for line in sys.stdin:
        try:
            request=json.loads(line); op=request.get('op'); request_id=request.get('request_id')
            if op=='hello':result={'protocol':1,'device':DEVICE,'models':['mediapipe','clip','siglip2','qwen4']}
            elif op in ('scan','verify'):
                items=request.get('frames');
                if not isinstance(items,list) or not 1<=len(items)<=8:raise ValueError('invalid batch')
                result={'records':scan(items) if op=='scan' else verify(items)}
            elif op=='quit':break
            else:raise ValueError('invalid operation')
            respond(dict(request_id=request_id,ok=True,**result))
        except Exception as exc:
            # Never echo frame names, filesystem paths, or arbitrary runtime details in the UI.
            print('Worker failure:',type(exc).__name__,str(exc)[:500],file=sys.stderr,flush=True)
            respond({'request_id':locals().get('request_id'), 'ok':False,'error':type(exc).__name__})
finally:
    landmark.close()
