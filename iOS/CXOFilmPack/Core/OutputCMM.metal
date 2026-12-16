#include <metal_stdlib>
using namespace metal;

// Match LcmsOptimizedQ15Transform, including wrapping accumulation and signed shifts.
static inline uchar4 cxoPack(uint3 q,device const ushort *lut) {
    uint3 encoded = q * 2u + (q >> 14u);
    uint3 product = encoded * 32u;
    uint3 fixed = product + (product + 32767u) / 65535u;
    uint3 stride = uint3(3267,99,3);
    uint3 pos = (fixed >> 16u) * stride;
    uint base = pos.x + pos.y + pos.z;
    uint3 steps = select(stride, uint3(0), encoded == 65535u);
    uint3 f = fixed & 65535u;
    uint3 axes = f.x >= f.y ?
        (f.y >= f.z ? uint3(0,1,2) : (f.z >= f.x ? uint3(2,0,1) : uint3(0,2,1))) :
        (f.x >= f.z ? uint3(1,0,2) : (f.y >= f.z ? uint3(1,2,0) : uint3(2,1,0)));
    uchar4 pixel = uchar4(255);
    for(uint c=0; c<3; ++c) {
        uint index=base+c, first=lut[index], previous=first, rest=0x8001u;
        for(uint k=0; k<3; ++k) {
            uint axis=axes[k];
            index+=steps[axis];
            uint next=lut[index];
            rest+=(next-previous)*f[axis];
            previous=next;
        }
        rest+=uint(as_type<int>(rest)>>16);
        uint code=(first+uint(as_type<int>(rest)>>16))&65535u;
        pixel[c]=uchar((code+128u)/257u);
    }
    return pixel;
}

#include "FilmRGB.h"

kernel void cxoOutput(device const float *src [[buffer(0)]],
                      device const ushort *lut [[buffer(1)]],
                      device uchar4 *out [[buffer(2)]],
                      device const uint *grain [[buffer(4)]],
                      constant uint &origin [[buffer(5)]],
                      constant uint &count [[buffer(6)]],
                      uint id [[thread_position_in_grid]]) {
    if (id >= count) return;
    float3 q=rint(float3(src[id*3],src[id*3+1],src[id*3+2])*32767.f);
    out[id]=cxoPack(uint3(grainQ15(q,grain,origin+id)),lut);
}


kernel void cxoFilm(device const ushort *src [[buffer(0)]],
                    device const ushort *lut [[buffer(1)]],
                    device uchar4 *out [[buffer(2)]],
                    device const float *params [[buffer(3)]],
                    device const uint *grain [[buffer(4)]],
                    constant uint &origin [[buffer(5)]],
                    constant uint &count [[buffer(6)]],
                    uint id [[thread_position_in_grid]]) {
    if (id >= count) return;
    float3 codes=float3(src[3*id],src[3*id+1],src[3*id+2]);
    float3 q=params[2]==0.f ? rgbFilmQ15(codes,params) : filmQ15(codes,params);
    out[id]=cxoPack(uint3(grainQ15(q,grain,origin+id)),lut);
}
