// Same float32 operations on Metal and in the host regression harness.
// The 16-word header and grid layout come from RawHsvFilmRenderer.metalParameters.
#pragma once
#ifdef __METAL_VERSION__
#define CXO_TABLE device const float*
#else
#include <algorithm>
#include <cmath>
using std::min;
using std::max;
using std::sqrt;
using std::floor;
using std::fmod;
using std::rint;
using float3 = float __attribute__((ext_vector_type(3)));
#define CXO_TABLE const float*
#endif
static inline float bounded(float a) { return min(1.f,max(0.f,a)); }
static inline float3 clipRGB(float3 a) { return float3{bounded(a.x),bounded(a.y),bounded(a.z)}; }
static inline float3 readRGB(CXO_TABLE a) { return float3{a[0],a[1],a[2]}; }
static inline float smallest(float3 a) { return min(a.x,min(a.y,a.z)); }
static inline float largest(float3 a) { return max(a.x,max(a.y,a.z)); }
static inline float3 protectRGB(float3 x,CXO_TABLE p) {
    float gray=(x.x*.34375f+x.y*.40625f)+x.z*.25f;
    float3 d=x-gray;
    float pos=1.f/max(1.f-gray,1.52587890625e-5f),neg=-1.f/max(gray,1.52587890625e-5f);
    float3 n=d*float3{d.x<0?neg:pos,d.y<0?neg:pos,d.z<0?neg:pos};
    n=n*n;
    float r=sqrt(sqrt((n.y*n.y+n.x*n.x)+n.z*n.z));
    float k=1.f;
    if(r>=p[14]) k=1.f/r;
    else if(r>p[13]) {
        float t=r-p[14]; t*=t; t*=t;
        k=(1.f/r)*(1.f-t*t/p[15]);
    }
    return clipRGB(gray+d*k);
}
static inline float3 valueMix(CXO_TABLE a,float v) {
    return readRGB(a+3)*v+readRGB(a)*(1.f-v);
}
static inline float3 hueMix(CXO_TABLE a,float h,float v) {
    return valueMix(a+36,v)*h+valueMix(a,v)*(1.f-h);
}
static inline float postAt(CXO_TABLE a,float x) {
    float z=x*32767.f;
    int i=int(z);
    return (a[i]+(z-i)*(a[i+1]-a[i]))*(1.f/32767.f);
}
static inline float naka(float v) { return (v*11.f)/(1.f+v*10.f); }
static inline float3 filmQ15(float3 codes,CXO_TABLE p) {
    const float eps=1.1920928955078125e-7f;
    const int stride=91*12*3;
    float3 x=codes*(1.f/32767.f),base=x;
    if(p[3]>0.f) {
        for(int c=0;c<3;c++){
            CXO_TABLE m=p+4+c*3;
            x[c]=(base.x*m[0]+base.y*m[1])+base.z*m[2];
        }
        if(p[0]<1.f) base=protectRGB(x,p);
    }
    float hi=largest(x),d=hi-smallest(x),divisor=d==0.f?1.f:d;
    float h=(hi==x.x?(x.y-x.z)/divisor:hi==x.y?2.f+(x.z-x.x)/divisor:4.f+(x.x-x.y)/divisor)*60.f;
    if(h<0.f) h+=360.f;
    float s=d/(hi==0.f?1.f:hi);
    float sc=bounded(s)*15.f,hc=h*.25f,vc=bounded(hi)*10.f;
    int si=min(int(sc),15),j=min(int(hc),89),vi=min(int(vc),10);
    CXO_TABLE a=p+16+si*stride+j*36+vi*3;
    float3 hsv=hueMix(a+stride,hc-j,vc-vi)*(sc-si)+hueMix(a,hc-j,vc-vi)*(1.f-(sc-si));
    h=fmod(h+hsv.x,360.f);
    if(h<0.f) h+=360.f;
    s*=hsv.y;
    float v=hi*hsv.z,sector=h/60.f;
    int whole=int(floor(sector));
    float f=sector-whole,lo=v*(1.f-s),q=v*(1.f-s*f),t=v*(1.f-s*(1.f-f));
    switch(whole%6) {
        case 0:x=float3{v,t,lo};break;
        case 1:x=float3{q,v,lo};break;
        case 2:x=float3{lo,v,t};break;
        case 3:x=float3{lo,q,v};break;
        case 4:x=float3{t,lo,v};break;
        default:x=float3{v,lo,q};
    }
    x=p[3]>0.f?protectRGB(x,p):clipRGB(x);
    CXO_TABLE curve=p+16+17*stride;
    if(p[2]==3.f) {
        for(int c=0;c<3;c++) x[c]=postAt(curve+32769*c,x[c]);
    } else {
        float first=smallest(x),last=largest(x);
        float low=postAt(curve,first),high=postAt(curve,last);
        x=clipRGB(low+(high-low)*((x-first)/max(last-first,eps)));
    }
    if(p[0]<1.f) x=clipRGB(base+(x-base)*p[0]);
    if(p[1]>0.f) {
        float g=(x.x*.390625f+x.y*.546875f)+x.z*.0625f;
        x=float3{g,g,g};
    }
    float first=smallest(x),last=largest(x),root=sqrt(first),span=max(sqrt(last)-root,eps);
    float lower=naka(first),range=naka(last)-lower;
    for(int c=0;c<3;c++) x[c]=rint(bounded(lower+range*((sqrt(x[c])-root)/span))*32767.f);
    return x;
}
#undef CXO_TABLE
