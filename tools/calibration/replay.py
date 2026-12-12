"""Check the pre-film math using existing Sony 2000px float pairs, without training any phone profile."""
from fit import *
import sys
root=Path(sys.argv[1])
names=['DSC01791','DSC01841','DSC01842']
def blocks(a):
    return a[:1328].reshape(166,8,250,8,3).mean((1,3)).reshape(-1,3)
def align(a):
    pos=(np.arange(1333)+.5)*1334/1333-.5
    idx=pos.astype(int); f=(pos-idx)[:,None,None]
    return blocks(a[idx]*(1-f)+a[idx+1]*f)
def source(name):
    return np.fromfile(root/(name+'-new-2000x1334.bin'),'<f4').reshape(1334,2000,4)[:,:,:3]*4
def replay(x,m,ev):
    return np.vstack([render(b.reshape(-1,3),m,ev).reshape(b.shape) for b in np.array_split(x,32)])
pairs={n:(align(source(n)),blocks(np.fromfile(root/(n+'-lib-working.bin'),'<f4').reshape(1333,2000,3))) for n in names}
report={}
for name in names:
    a,b=[np.vstack([pairs[n][i] for n in names if n!=name]) for i in (0,1)]
    m,ev=fit(a,b,.1)
    x=source(name)
    prev=np.fromfile(root/(name+'-new-working.bin'),'<f4').reshape(x.shape)
    error=float(np.abs(replay(x,I,.1)-prev).max())
    assert error<.0001,error
    y=pairs[name][1]
    report[name]=dict(maxReconstructionError=error,baseline=metrics(align(prev),y),
        candidate=metrics(align(replay(x,m,.10+ev)),y),evDelta=ev)
print(json.dumps(report,indent=2))
