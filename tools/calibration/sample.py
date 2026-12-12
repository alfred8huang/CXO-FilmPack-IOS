"""Read ColorChecker Classic patch centres from matched linear buffers."""
import argparse,csv,sys
from pathlib import Path
import numpy as np

def sample(path,w,h,channels,corners,gain=1.):
    if w<=0 or h<=0 or path.stat().st_size!=w*h*channels*4: raise ValueError('Unexpected buffer dimensions')
    image=np.memmap(path,dtype='<f4',mode='r',shape=(h,w,channels))
    a=[];b=[]
    for (u,v),(x,y) in zip([(0,0),(6,0),(6,4),(0,4)],np.array(corners).reshape(4,2)):
        a.extend([[u,v,1,0,0,0,-u*x,-v*x],[0,0,0,u,v,1,-u*y,-v*y]])
        b.extend([x,y])
    H=np.append(np.linalg.solve(a,b),1).reshape(3,3)
    def project(uv):
        xy=np.einsum('ij,jk->ik',H,np.vstack([uv,np.ones(uv.shape[1])]))
        return (xy[:2]/xy[2]).T
    result=[]
    for i in range(24):
        u=i%6+.5; v=i//6+.5
        grid=np.mgrid[-.18:.181:.02,-.18:.181:.02].reshape(2,-1)
        xy=project(grid+np.array([[u],[v]]))
        if not np.isfinite(xy).all() or (xy<0).any() or (xy>=[w,h]).any(): raise ValueError('Invalid patch coordinates')
        ij=np.unique(xy.astype(int),axis=0)
        if len(ij)<16: raise ValueError('Patch too small')
        patch=image[ij[:,1],ij[:,0],:3]*gain
        if not np.isfinite(patch).all(): raise ValueError('Non-finite samples')
        result.append(np.median(patch,axis=0))
    return result

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('family',choices=['proraw','indigo'])
    parser.add_argument('model');parser.add_argument('scene')
    for tag in ['mobile','reference']:
        parser.add_argument('--'+tag,type=Path,required=True)
        parser.add_argument('--'+tag+'-size',type=int,nargs=2,required=True)
        parser.add_argument('--'+tag+'-corners',type=float,nargs=8,required=True)
    args=parser.parse_args()
    x=sample(args.mobile,*args.mobile_size,4,args.mobile_corners,4 if args.family=='proraw' else 1)
    y=sample(args.reference,*args.reference_size,3,args.reference_corners)
    w=csv.writer(sys.stdout)
    w.writerow('family model scene patch r g b ref_r ref_g ref_b'.split())
    for i,(a,b) in enumerate(zip(x,y)):w.writerow([args.family,args.model,args.scene,i+1,*a,*b])
