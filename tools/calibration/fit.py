"""Offline calibration of recovered linear ROMM to CXO pre-film RGB. Requires NumPy."""
import argparse, csv, json
from pathlib import Path
import numpy as np

M=np.array([[1.1244202,.011672974,-.13609314],[-.069992065,1.0800629,-.010070801],[.0064086914,-.0544281,1.0480194]])
XYZ=np.array([[.7976749,.1351917,.0313534],[.2880402,.7118741,.0000857],[0,0,.82521]])@np.linalg.inv(M)
WHITE=np.array([.96422,1,.82521])
I=np.eye(3)

def mul(x,m):
    return np.einsum('ij,j...->i...',x,m)

def lab(x):
    f=mul(x,XYZ.T)/WHITE
    f=np.where(f>(6/29)**3,np.cbrt(f),f/(3*(6/29)**2)+4/29)
    return np.stack([116*f[:,1]-16,500*(f[:,0]-f[:,1]),200*(f[:,1]-f[:,2])],1)

def render(x,mat=I,ev=0,start=.60,end=.80,quantize=True):
    # MobileRawCalibration.correct precedes the common shoulder. x already includes decoder recovery.
    t=np.clip((x.max(1,keepdims=True)-start)/(end-start),0,1)
    x=x+(1-t*t*(3-2*t))*(mul(x,mat.T)-x)
    peak=x.max(1,keepdims=True)
    d=np.maximum(peak-.9,0)
    x=x*np.where(peak>.9,(.9+d/(1+10*d))/np.maximum(peak,1e-9),1.)
    g=2.**ev
    u=min(1/g,1); v=min(g,1); k=u*.3
    def exp(z):
        d=np.maximum(z-k,0)
        return np.where(z<k,z*g,.3*v+d*(.7*v+d*(1-v)/(1-k))/(u-k+d*(1-u)/(1-k)))
    lo=x.min(1,keepdims=True); hi=x.max(1,keepdims=True)
    a=exp(lo)+(exp(hi)-exp(lo))*(x-lo)/np.maximum(hi-lo,2**-23)
    a=mul(a,M.T)
    gray=mul(a,np.array([[.34375],[.40625],[.25]]))
    delta=a-gray
    norm=delta*np.where(delta<0,-1/np.maximum(gray,2**-16),1/np.maximum(1-gray,2**-16))
    radius=np.maximum((norm**4).sum(1,keepdims=True)**.25,1e-12)
    w=.01/1.01; p=-.25/w; q=-2*p*(1+w); s=1+p*(1+w)**2
    f=np.where(radius<=1-w,1,np.where(radius>=1+w,1/radius,q+p*radius+s/radius))
    a=np.clip(gray+delta*f,0,1)
    return np.rint(a*32767)/32767 if quantize else a

def fit(x,y,base=0,gray=None):
    good=(x.min(1)>0)&(x.max(1)<.60)&(y.min(1)>.003)&(y.max(1)<.85)
    lum=mul(y,XYZ[1])
    neutral=good&(lum>.08)&(lum<.65)
    if gray is not None: neutral &= gray
    if neutral.sum()<2 or good.sum()<12 or np.linalg.cond(x[good])>150:
        raise ValueError('Insufficient neutral or independent colour samples')
    # Solve exposure from neutral rows only, then freeze EV to avoid trading it for RGB gain.
    l,r=-2.,2.
    for _ in range(26):
        mid=(l+r)/2
        if np.median(np.log2((mul(render(x[neutral],ev=base+mid),XYZ[1]))/lum[neutral]))>0: r=mid
        else: l=mid
    ev=(l+r)/2 if gray is not None else 0.0
    if abs(ev)>1.95: raise ValueError('Check exposure or decoding scale')
    a=x[good]; b=y[good]
    # Invert the working matrix on non-clipped samples. Update the RGB-domain
    # least squares estimate using the nonlinear engine for every forward pass.
    inv=np.linalg.inv(M).T
    m=I.copy()
    for _ in range(12):
        prediction=render(a,m,base+ev,quantize=False)
        error=np.linalg.norm(lab(prediction)-lab(b),axis=1)
        weight=np.sqrt(np.minimum(1,3/np.maximum(error,.001)))[:,None]
        target=mul(b-prediction,inv)/(2**(base+ev))
        step=np.linalg.lstsq(a*weight,target*weight,rcond=None)[0].T
        m+=step
        if np.linalg.norm(step)<1e-7: break
    if np.linalg.det(m)<=0 or np.linalg.cond(m)>8: raise ValueError('Unstable matrix')
    return m,ev

def metrics(a,b,skin=None):
    de=np.linalg.norm(lab(a)-lab(b),axis=1)
    l=mul(b,XYZ[1]); z=mul(a,XYZ[1])
    mid=(l>=.1)&(l<=.7)&(z>0); hi=b.max(1)>.7
    avg=lambda v: round(float(np.mean(v)),5) if len(v) else None
    return dict(meanDE76=avg(de),p95=round(float(np.percentile(de,95)),5),
                midEV=avg(np.log2(z[mid]/l[mid])),highCount=int(hi.sum()),highDE76=avg(de[hi]),
                skinDE76=None if skin is None else avg(de[skin]),nearWhiteFraction=avg(a.min(1)>=254/255))

def chart(path):
    rows=list(csv.DictReader(path.open()))
    if len(rows)!=24 or {int(r['patch']) for r in rows}!=set(range(1,25)): raise ValueError('Expected 24 distinct ColorChecker Classic patches')
    rows.sort(key=lambda r:int(r['patch']))
    keys={(r['family'],r['model'],r['scene']) for r in rows}
    if len(keys)!=1: raise ValueError('Mixed profile or scene')
    data=np.array([[float(r[k]) for k in ('r','g','b','ref_r','ref_g','ref_b')] for r in rows])
    if not np.isfinite(data).all() or data[:,3:].min()<0 or data[:,3:].max()>1: raise ValueError('Invalid linear samples')
    return keys.pop(),data[:,:3],data[:,3:]

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('training',type=Path,nargs='+')
    parser.add_argument('--holdout',required=True,type=Path)
    args=parser.parse_args()
    key,test,ref=chart(args.holdout)
    samples=[chart(p) for p in args.training]
    if key[0] not in ('proraw','indigo') or not key[1] or any(k[:2]!=key[:2] or k==key for k,_,_ in samples):
        raise ValueError('Need same capture family and model, independent holdout')
    x,y=[np.vstack([item[i] for item in samples]) for i in [1,2]]
    m,ev=fit(x,y,gray=np.arange(len(x))%24>=18)
    stat=lambda p:metrics(p,ref,np.arange(24)<2)
    print(json.dumps(dict(profile=':'.join(key[:2]),evDelta=ev,residual=m.tolist(),start=.60,end=.80,
        before=stat(render(test)),after=stat(render(test,m,ev)),status='candidate only, requires highlight and device validation'),indent=2))
