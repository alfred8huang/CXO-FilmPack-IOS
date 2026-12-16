#include <metal_stdlib>
using namespace metal;

struct PortraitSlimPoint {
    float2 anchor;     // normalized [0, 1] jaw/cheek anchor
    float2 delta;      // normalized inward push vector (pre-scaled by faceSlim)
    float radius;      // normalized influence radius inside cheek/jaw
    float aspect;      // width / height for isotropic falloff
    float2 _pad;
};

struct PortraitUniforms {
    uint tileWidth;
    uint tileHeight;
    uint fullWidth;
    uint fullHeight;
    int tileTop;
    int srcTop;
    uint srcHeight;
    uint slimCount;
    float smooth;
    float texture;
    float skinTone;
    float darkCircles;
    float smileLines;
    float eyeBrighten;
    float teethWhiten;
    float filterRadiusPx;
    float sigmaColor;
    float _pad0;
    float _pad1;
    float _pad2;
};

static inline float luma709(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

// Smooth skin chromaticity weight in YCbCr so hair strands, eyelashes, glasses, and collars are protected.
static inline float skinChromaWeight(float3 rgb) {
    float3 c = clamp(rgb, 0.0f, 1.0f);
    float y  =  0.2990f * c.r + 0.5870f * c.g + 0.1140f * c.b;
    float cb = -0.1687f * c.r - 0.3313f * c.g + 0.5000f * c.b + 0.5f;
    float cr =  0.5000f * c.r - 0.4187f * c.g - 0.0813f * c.b + 0.5f;
    float wY  = smoothstep(0.05f, 0.16f, y) * (1.0f - smoothstep(0.95f, 1.02f, y));
    float wCb = smoothstep(0.32f, 0.38f, cb) * (1.0f - smoothstep(0.51f, 0.57f, cb));
    float wCr = smoothstep(0.50f, 0.54f, cr) * (1.0f - smoothstep(0.71f, 0.77f, cr));
    // Also reject strongly cool/green pixels.
    float warmBias = smoothstep(-0.04f, 0.03f, c.r - c.b);
    return clamp(wY * wCb * wCr * warmBias, 0.0f, 1.0f);
}

static inline float3 sampleLinearRGB(texture2d<float, access::sample> tex, float2 uv) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return tex.sample(s, uv).rgb;
}

static inline float4 sampleMask(texture2d<float, access::sample> tex, float2 uv) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return tex.sample(s, uv);
}

// Pass 1 (optional): Subtle cosine-squared jawline slimming strictly inside cheek contour.
kernel void cxoPortraitSlim(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskBTex [[texture(1)]],
    texture2d<float, access::write> dstTex [[texture(2)]],
    constant PortraitUniforms &u [[buffer(0)]],
    constant PortraitSlimPoint *slimPoints [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.srcHeight) { return; }

    float globalY = float(u.srcTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2((float(gid.x) + 0.5f) / float(u.fullWidth),
                           globalY / float(u.fullHeight));

    float2 offset = float2(0.0f);
    if (u.slimCount > 0u) {
        // MaskB.b restricts displacement to interior cheek/jaw boundary, preventing background straight lines from warping.
        float boundaryGuard = sampleMask(maskBTex, uvFull).b;
        if (boundaryGuard > 0.001f) {
            for (uint i = 0u; i < u.slimCount; ++i) {
                PortraitSlimPoint pt = slimPoints[i];
                float2 diff = uvFull - pt.anchor;
                diff.x *= pt.aspect;
                float dist = length(diff);
                if (dist < pt.radius && pt.radius > 1e-5f) {
                    float t = dist / pt.radius;
                    float w = cos(t * 1.5707963f);
                    w = w * w * boundaryGuard;
                    // Inverse mapping: pull outer cheek inward by sampling slightly outward.
                    offset -= pt.delta * w;
                }
            }
        }
    }

    float2 warpedFull = clamp(uvFull + offset, float2(0.0f), float2(1.0f));
    float srcY = warpedFull.y * float(u.fullHeight) - float(u.srcTop);
    float2 srcUV = float2(warpedFull.x, clamp(srcY / float(u.srcHeight), 0.0f, 1.0f));
    float3 rgb = sampleLinearRGB(srcTex, srcUV);
    dstTex.write(float4(rgb, 1.0f), gid);
}

// Pass 2: Edge-preserving bilateral low/high frequency separation + regional portrait refinements.
kernel void cxoPortraitRetouch(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskATex [[texture(1)]], // R: skin, G: darkCircles, B: smileLines, A: eyeIris
    texture2d<float, access::sample> maskBTex [[texture(2)]], // R: teeth, G: sclera, B: slimGuard, A: unused
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant PortraitUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.tileHeight) { return; }

    float globalX = float(gid.x) + 0.5f;
    float globalY = float(u.tileTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2(globalX / float(u.fullWidth), globalY / float(u.fullHeight));

    float srcY = float((u.tileTop - u.srcTop) + int(gid.y)) + 0.5f;
    float2 srcUV = float2(globalX / float(u.tileWidth), srcY / float(u.srcHeight));

    float3 orig = sampleLinearRGB(srcTex, srcUV);
    float4 mA = sampleMask(maskATex, uvFull);
    float4 mB = sampleMask(maskBTex, uvFull);

    float skinMask = mA.r;
    float darkMask = mA.g;
    float smileMask = mA.b;
    float irisMask = mA.a;
    float teethMask = mB.r;
    float scleraMask = mB.g;

    float anyMask = max(max(skinMask, max(darkMask, smileMask)), max(irisMask, max(teethMask, scleraMask)));
    if (anyMask <= 0.001f) {
        dstTex.write(float4(orig, 1.0f), gid);
        return;
    }

    float skinW = skinChromaWeight(orig);
    float effSkin = skinMask * skinW;
    float effDark = darkMask * mix(0.35f, 1.0f, skinW);
    float effSmile = smileMask * mix(0.35f, 1.0f, skinW);

    float3 color = orig;

    // 1. Edge-preserving bilateral filter for frequency separation (only computed when needed).
    bool needLowFreq = (effSkin * u.smooth > 0.001f) || (effDark * u.darkCircles > 0.001f) || (effSmile * u.smileLines > 0.001f);
    float3 low = orig;
    if (needLowFreq) {
        // Two-ring 17-tap golden-angle bilateral filter scaled to face size (resolution independent).
        float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));
        float rad = max(1.5f, u.filterRadiusPx);
        float invTwoSigmaSpace = 1.0f / (2.0f * rad * rad * 0.32f);
        float invTwoSigmaColor = 1.0f / max(1e-4f, 2.0f * u.sigmaColor * u.sigmaColor);

        float3 acc = orig;
        float wSum = 1.0f;

        // 16 isotropic taps across 2 concentric rings.
        const float golden = 2.39996323f;
        for (int i = 1; i <= 16; ++i) {
            float fi = float(i);
            float rNorm = sqrt(fi / 16.0f);
            float angle = fi * golden;
            float2 dPx = float2(cos(angle), sin(angle)) * (rNorm * rad);
            float2 sampleUV = clamp(srcUV + dPx * texel, float2(0.0f), float2(1.0f));
            float3 sCol = sampleLinearRGB(srcTex, sampleUV);
            float3 diff = sCol - orig;
            float dist2 = dot(dPx, dPx);
            float colorDist2 = dot(diff, diff);
            float w = exp(-dist2 * invTwoSigmaSpace - colorDist2 * invTwoSigmaColor);
            acc += sCol * w;
            wSum += w;
        }
        low = acc / max(wSum, 1e-5f);
    }

    // 2. High/low frequency separation skin smoothing:
    //    high = orig - low; mix(orig, low + high * texture, effSkin * smooth)
    if (effSkin * u.smooth > 0.001f) {
        float3 high = orig - low;
        // Clamp extreme single-pixel pore spikes slightly while retaining micro-texture cleanly.
        float3 preservedHigh = high * clamp(u.texture, 0.0f, 1.0f);
        float3 recomposed = low + preservedHigh;
        color = mix(color, recomposed, clamp(effSkin * u.smooth, 0.0f, 1.0f));
    }

    // 3. Under-eye dark circles softening (preserves aegyo-sal 3D ridge via feathered maskA.g).
    if (effDark * u.darkCircles > 0.001f) {
        float amt = clamp(effDark * u.darkCircles, 0.0f, 1.0f);
        float3 high = orig - low;
        float3 softened = low + high * 0.80f;
        // Gentle local shadow lift + reduce cool purple/blue undertone under eye.
        float y = luma709(softened);
        float lift = amt * 0.14f * (1.0f - y) * smoothstep(0.05f, 0.25f, y);
        float3 lifted = softened + float3(lift * 1.06f, lift * 1.00f, lift * 0.88f);
        color = mix(color, lifted, amt * 0.82f);
    }

    // 4. Nasolabial smile lines softening.
    if (effSmile * u.smileLines > 0.001f) {
        float amt = clamp(effSmile * u.smileLines, 0.0f, 1.0f);
        float3 high = orig - low;
        float3 softened = low + high * 0.74f;
        float y = luma709(softened);
        float lift = amt * 0.10f * (1.0f - y) * smoothstep(0.06f, 0.28f, y);
        color = mix(color, softened + float3(lift), amt * 0.78f);
    }

    // 5. Skin tone brightening & evenness (-1...1).
    if (effSkin > 0.001f && abs(u.skinTone) > 0.001f) {
        float amt = effSkin * u.skinTone;
        float y = luma709(color);
        // Bell-shaped highlight-safe tone curve so bright specular skin never clips flat.
        float curve = y * (1.0f - y) * 4.0f;
        float delta = amt * 0.16f * (0.35f + 0.65f * curve);
        // Subtle rosy/clean balance when lifting skin tone.
        float3 tint = amt > 0.0f ? float3(1.03f, 1.00f, 0.97f) : float3(0.98f, 0.99f, 1.01f);
        color = clamp(color + delta * tint, 0.0f, 1.0f);
    }

    // 6. Eye brightening / catchlight (iris micro-contrast + sclera subtle clarity).
    if ((irisMask > 0.001f || scleraMask > 0.001f) && u.eyeBrighten > 0.001f) {
        float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));
        float3 blur3 = (
            sampleLinearRGB(srcTex, srcUV + float2( texel.x,  texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2(-texel.x,  texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2( texel.x, -texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2(-texel.x, -texel.y))
        ) * 0.25f;
        float3 detail = color - blur3;

        if (irisMask > 0.001f) {
            float amt = irisMask * u.eyeBrighten;
            // Local unsharp clarity + subtle catchlight pop on bright speculars inside iris.
            float y = luma709(color);
            float catchlight = smoothstep(0.45f, 0.85f, y) * 0.16f * amt;
            float3 boosted = color + detail * (0.85f * amt) + float3(catchlight);
            // Slight chroma clarity in iris.
            float yB = luma709(boosted);
            boosted = mix(float3(yB), boosted, 1.0f + 0.18f * amt);
            color = mix(color, clamp(boosted, 0.0f, 1.0f), amt);
        }

        if (scleraMask > 0.001f) {
            float amt = scleraMask * u.eyeBrighten * 0.55f;
            float y = luma709(color);
            // Brighten white of eye gently and reduce warm/reddish bloodshot cast.
            float3 neutral = mix(color, float3(y), 0.35f * amt);
            float3 brightened = neutral + float3(0.06f * amt * (1.0f - y));
            color = mix(color, clamp(brightened, 0.0f, 1.0f), amt);
        }
    }

    // 7. Natural teeth whitening (desaturate yellow & lift gently only on bright tooth pixels).
    if (teethMask > 0.001f && u.teethWhiten > 0.001f) {
        float y = luma709(color);
        float maxC = max(color.r, max(color.g, color.b));
        float minC = min(color.r, min(color.g, color.b));
        float sat = (maxC > 1e-4f) ? (maxC - minC) / maxC : 0.0f;
        // Target bright-ish tooth enamel, avoiding dark mouth interior and saturated red lips.
        float toothLumaW = smoothstep(0.22f, 0.48f, y);
        float notRedLip = 1.0f - smoothstep(0.14f, 0.32f, color.r - color.g);
        float yellowCast = clamp((color.r + color.g) * 0.5f - color.b, 0.0f, 0.5f);
        float amt = teethMask * toothLumaW * notRedLip * u.teethWhiten;
        if (amt > 0.001f) {
            float3 deYellow = color;
            deYellow.b = min(1.0f, deYellow.b + yellowCast * 0.72f * amt);
            float yNew = luma709(deYellow);
            float3 whitened = mix(deYellow, float3(yNew), clamp(0.45f * amt * (0.4f + sat), 0.0f, 0.75f));
            whitened += float3(0.085f * amt * (1.0f - yNew));
            color = mix(color, clamp(whitened, 0.0f, 1.0f), amt);
        }
    }

    dstTex.write(float4(clamp(color, 0.0f, 1.0f), 1.0f), gid);
}
