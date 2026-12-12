#pragma once
#include "FilmHSV.h"
#ifdef __METAL_VERSION__
#define CXO_DEVICE device
#else
#define CXO_DEVICE
#endif

// Keep the original order of operations for the two JPEG transfers, including
// ties in the channel sort and the float constants in RgbFilmLut.rational.
static inline float3 rgbTransfer(float3 x, bool inverseMode) {
    int i=0,j=1,k=2;
    if(x[i]>x[j]) { int t=i;i=j;j=t; }
    if(x[j]>x[k]) { int t=j;j=k;k=t; }
    if(x[i]>x[j]) { int t=i;i=j;j=t; }
    float lo=x[i],mid=x[j],hi=x[k];
    const float eps=1.1920928955078125e-7f;
    if(inverseMode) {
        const float ten=0x1.d1745cp-1f, scale=0x1.745d18p-4f;
        x[i]=lo*scale/(1.f-lo*ten);
        x[k]=hi*scale/(1.f-hi*ten);
        float root=sqrt(x[i])+(sqrt(x[k])-sqrt(x[i]))*((mid-lo)/max(hi-lo,eps));
        x[j]=root*root;
    } else {
        x[i]=naka(lo);
        x[k]=naka(hi);
        x[j]=x[i]+(x[k]-x[i])*((sqrt(mid)-sqrt(lo))/max(sqrt(hi)-sqrt(lo),eps));
    }
    return x;
}

static inline float3 rgbBlue(CXO_DEVICE const float *a,float f) {
    return readRGB(a)*(1.f-f)+readRGB(a+65*65*4)*f;
}
static inline float3 rgbGreen(CXO_DEVICE const float *a,float g,float b) {
    return rgbBlue(a+65*4,b)*g+rgbBlue(a,b)*(1.f-g);
}

// Header: strength, runtime monochrome, zero (RGB), transfer kind.
// Packed B65 G65 R65 C4 with duplicated guard nodes on all three axes.
static inline float3 rgbFilmQ15(float3 codes,CXO_DEVICE const float *p) {
    int kind=int(p[3]);
    float3 base=codes*(1.f/32767.f);
    CXO_DEVICE const float *curve=p+4+65*65*65*4;
    if(kind==1) base=rgbTransfer(base,true);
    if(kind==2) for(int c=0;c<3;c++) base[c]=curve[int(codes[c])]*(1.f/32767.f);
    float3 u=base*63.f;
    int r=min(int(u.x),63),g=min(int(u.y),63),b=min(int(u.z),63);
    float fr=u.x-r,fg=u.y-g,fb=u.z-b;
    CXO_DEVICE const float *a=p+4+((b*65+g)*65+r)*4;
    float3 x=rgbGreen(a+4,fg,fb)*fr+rgbGreen(a,fg,fb)*(1.f-fr);
    if(kind!=0 || p[0]<1.f) x=base+(x-base)*p[0];
    x=clipRGB(x);
    if(p[1]>0.f) {
        float gray=(x.x*.390625f+x.y*.546875f)+x.z*.0625f;
        x=float3{gray,gray,gray};
    }
    if(kind==2) {
        curve+=32769;
        for(int c=0;c<3;c++) {
            float v=x[c]*32767.f;
            int i=int(v);
            x[c]=rint(curve[i]+(v-i)*(curve[i+1]-curve[i]));
        }
        return x;
    }
    if(kind==1) x=rgbTransfer(x,false);
    else {
        float lo=smallest(x),hi=largest(x),root=sqrt(lo);
        float span=max(sqrt(hi)-root,1.1920928955078125e-7f);
        float lower=naka(lo),range=naka(hi)-lower;
        for(int c=0;c<3;c++) x[c]=lower+range*((sqrt(x[c])-root)/span);
    }
    for(int c=0;c<3;c++) x[c]=rint(bounded(x[c])*32767.f);
    return x;
}

// One prepared texture per photo. Absolute pixel indices keep the phase
// continuous across both slots and the last, possibly partial, band.
static inline float3 grainQ15(float3 q,CXO_DEVICE const unsigned *g,unsigned pixel) {
    if(!g[0]) return q;
    unsigned luma=(77*int(q.x)+153*int(q.y)+26*int(q.z))>>15;
    if(!luma) return q;
    unsigned row=(pixel/g[3])%g[1],col=(pixel%g[3])%g[1];
    unsigned offset=(row*g[0]+col)*3;
    CXO_DEVICE const unsigned char *bytes=reinterpret_cast<CXO_DEVICE const unsigned char *>(g+260);
    int strength=int(g[4+luma]);
    for(int c=0;c<3;c++) {
        int noise=int(bytes[offset+(g[2]?1:c)])-127;
        q[c]=float(min(32767,max(0,int(q[c])+((strength*noise)>>1))));
    }
    return q;
}
#undef CXO_DEVICE
