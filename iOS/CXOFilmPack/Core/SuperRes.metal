#include <metal_stdlib>
using namespace metal;

// MARK: - 16-bit 线性亮度细节迁移超分合成（完整保留 Display P3 宽色域与 >1.0 RAW 高光余量）

struct SRDetailTransferUniforms {
    int2 baseOffset;        // offset 0  (out.minX - base.minX, base.maxY - out.maxY)
    int2 srOffset;          // offset 8  (out.minX - sr.minX, sr.maxY - out.maxY)
    float strength;         // offset 16 (0...1, 默认 1.0)
    float _pad0;            // offset 20
};                          // stride 24
static_assert(sizeof(SRDetailTransferUniforms) == 24, "SRDetailTransferUniforms size must be 24");
static_assert(alignof(SRDetailTransferUniforms) == 8, "SRDetailTransferUniforms align must be 8");
static_assert(__builtin_offsetof(SRDetailTransferUniforms, baseOffset) == 0, "baseOffset offset");
static_assert(__builtin_offsetof(SRDetailTransferUniforms, srOffset) == 8, "srOffset offset");
static_assert(__builtin_offsetof(SRDetailTransferUniforms, strength) == 16, "strength offset");
static_assert(__builtin_offsetof(SRDetailTransferUniforms, _pad0) == 20, "padding offset");

static inline float srSrgbToLinear(float c) {
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.04045f) ? (c / 12.92f) : pow((c + 0.055f) / 1.055f, 2.4f);
}

kernel void srDetailTransferPass(
    texture2d<float, access::read> baseTex [[texture(0)]],
    texture2d<float, access::read> srTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant SRDetailTransferUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint outW = outTex.get_width();
    uint outH = outTex.get_height();
    if (gid.x >= outW || gid.y >= outH) return;

    int2 basePos = clamp(int2(gid) + u.baseOffset,
                         int2(0), int2(int(baseTex.get_width()) - 1, int(baseTex.get_height()) - 1));
    float4 base = baseTex.read(uint2(basePos));

    float k = clamp(u.strength, 0.0f, 1.0f);
    if (k <= 1e-4f) {
        outTex.write(base, gid);
        return;
    }

    int2 srPos = clamp(int2(gid) + u.srOffset,
                       int2(0), int2(int(srTex.get_width()) - 1, int(srTex.get_height()) - 1));
    float srSrgbY = srTex.read(uint2(srPos)).r;
    float srLinY = srSrgbToLinear(srSrgbY);

    float baseY = dot(base.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    if (baseY <= 1e-4f) {
        outTex.write(base, gid);
        return;
    }

    // 保护死黑底噪 (< 0.004) 与 >1.0 线性 RAW 高光余量（模型仅在 [0,1] 工作，平滑退回原图高光）
    float blackGuard = smoothstep(0.0005f, 0.005f, baseY);
    float hdrGuard = 1.0f - smoothstep(0.88f, 1.12f, baseY);
    float effStrength = k * blackGuard * hdrGuard;

    float ratio = clamp(srLinY / baseY, 0.35f, 2.80f);
    float gain = mix(1.0f, ratio, effStrength);

    // 线性扩展空间全通道等比例缩放：严格保持 Display P3（含负通道）色度与色相不变
    float3 outRGB = base.rgb * gain;
    outTex.write(float4(outRGB, base.a), gid);
}
