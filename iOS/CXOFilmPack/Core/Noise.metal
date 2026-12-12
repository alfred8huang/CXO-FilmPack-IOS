#include <metal_stdlib>
using namespace metal;
kernel void cxoNoiseMix(device const packed_float3 *a [[buffer(0)]],
                        device packed_float3 *b [[buffer(1)]],
                        constant float *p [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    float3 base=a[i],d=float3(b[i])-base-float3(p[0],p[1],p[2]);
    float y=dot(d,float3(.2126f,.7152f,.0722f));
    b[i]=packed_float3(base+d*p[4]+y*(p[3]-p[4]));
}
