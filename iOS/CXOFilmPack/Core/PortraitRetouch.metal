#include <metal_stdlib>
using namespace metal;

struct PortraitBlemishSpot {
    float2 center;     // normalized [0, 1] top-left
    float radius;      // normalized radius (relative to image width)
    float aspect;      // width / height
};

struct PortraitWarpPoint {
    float2 anchor;     // normalized [0, 1] control point
    float2 delta;      // kind==0: inward push vector; kind==1: (enlargeStrength, 0)
    float radius;      // normalized influence radius
    float aspect;      // width / height
    uint kind;         // 0 = directional slim, 1 = radial eye enlarge
    float _pad;
};

struct PortraitBodyBone {
    float2 p0;         // normalized [0, 1] bone start (or head center for kind==1)
    float2 p1;         // normalized [0, 1] bone end (or neck anchor for kind==1)
    float radius;      // normalized perpendicular influence radius
    float strength;    // slimming or shrink strength
    float aspect;      // width / height
    uint kind;         // 0 = capsule slim (waist/limb), 1 = head shrink
};

struct PortraitLegBand {
    float hipY;        // normalized top of leg stretch band
    float ankleY;      // normalized bottom of leg stretch band
    float strength;    // 0...1 leg lengthening strength
    float _pad;
};

struct PortraitFaceSkinAnchor {
    float4 refLch;         // x = Oklch L_ref, y = C_ref, z = h_ref (rad), w = valid (0 or 1)
    float4 centerAndSize;  // x = midX, y = midY, z = max(width, 0.04), w = max(height, 0.04)
};

struct PortraitUniforms {
    uint tileWidth;
    uint tileHeight;
    uint fullWidth;
    uint fullHeight;
    int tileTop;
    int srcTop;
    uint srcHeight;
    uint smoothMode;        // 0 = neutralGray, 1 = frequencySeparation
    uint blemishSpotCount;
    uint faceWarpCount;
    uint bodyBoneCount;
    uint legBandCount;
    float acne;
    float freckles;
    float deShine;
    float wrinkles;
    float darkCircles;
    float smileLines;
    float smooth;
    float texture;
    float skinTone;
    float skinEven;         // Oklch hue unification (0...1)
    float skinSatEven;      // Oklch luminance-aware saturation unification (0...1)
    float skinShadowLift;   // Low-frequency skin shadow softening (0...1)
    float skinRosy;
    float eyeBrighten;
    float teethWhiten;
    float lipTint;
    float filterRadiusPx;
    float sigmaColor;
    float hasLowFreq;       // 1.0 when lowTex/macroTex hold valid filtered passes, else 0.0
    uint faceAnchorCount;   // Number of per-face skin anchors (including invalid placeholders) in buffer(1)
    float4 refSkinChroma;   // Fallback Oklch anchor: x = L_ref, y = C_ref, z = h_ref (rad), w = valid (0 or 1)
};

static inline float luma709(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

// ============================================================================
// Perceptual Oklab / Oklch Color Space Helpers (exact Björn Ottosson matrices)
// ============================================================================
static inline float3 srgbToLinear(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    float3 lo = c / 12.92f;
    float3 hi = pow((c + 0.055f) / 1.055f, float3(2.4f));
    return select(hi, lo, c <= 0.04045f);
}

static inline float3 linearToSrgb(float3 c) {
    c = max(c, float3(0.0f));
    float3 lo = c * 12.92f;
    float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
    return clamp(select(hi, lo, c <= 0.0031308f), 0.0f, 1.0f);
}

static inline float3 srgbToOklab(float3 srgb) {
    float3 lin = srgbToLinear(srgb);
    float l = 0.4122214708f * lin.r + 0.5363325363f * lin.g + 0.0514459929f * lin.b;
    float m = 0.2119034982f * lin.r + 0.6806995451f * lin.g + 0.1073969566f * lin.b;
    float s = 0.0883024619f * lin.r + 0.2817188376f * lin.g + 0.6299787005f * lin.b;
    float l_ = pow(max(l, 0.0f), 1.0f / 3.0f);
    float m_ = pow(max(m, 0.0f), 1.0f / 3.0f);
    float s_ = pow(max(s, 0.0f), 1.0f / 3.0f);
    return float3(
        0.2104542553f * l_ + 0.7936177850f * m_ - 0.0040720468f * s_,
        1.9779984951f * l_ - 2.4285922050f * m_ + 0.4505937099f * s_,
        0.0259040371f * l_ + 0.7827717662f * m_ - 0.8086757660f * s_
    );
}

static inline float3 oklabToLinear(float3 lab) {
    float l_ = lab.x + 0.3963377774f * lab.y + 0.2158037573f * lab.z;
    float m_ = lab.x - 0.1055613458f * lab.y - 0.0638541728f * lab.z;
    float s_ = lab.x - 0.0894841775f * lab.y - 1.2914855480f * lab.z;
    float l = l_ * l_ * l_;
    float m = m_ * m_ * m_;
    float s = s_ * s_ * s_;
    return float3(
         4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s,
        -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s,
        -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s
    );
}

static inline float3 oklabToSrgb(float3 lab) {
    float3 lin = oklabToLinear(lab);
    if (any(lin < 0.0f) || any(lin > 1.0f)) {
        // Equal-L, equal-hue chroma binary search into [0, 1] linear sRGB gamut.
        float lo = 0.0f;
        float hi = 1.0f;
        for (int i = 0; i < 8; ++i) {
            float mid = 0.5f * (lo + hi);
            float3 cand = oklabToLinear(float3(lab.x, lab.y * mid, lab.z * mid));
            if (all(cand >= 0.0f) && all(cand <= 1.0f)) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        lin = oklabToLinear(float3(lab.x, lab.y * lo, lab.z * lo));
    }
    return linearToSrgb(lin);
}

static inline float3 oklabToOklch(float3 lab) {
    float C = sqrt(lab.y * lab.y + lab.z * lab.z);
    float h = (C > 1e-5f) ? atan2(lab.z, lab.y) : 0.0f;
    return float3(lab.x, C, h);
}

static inline float3 oklchToOklab(float3 lch) {
    return float3(lch.x, lch.y * cos(lch.z), lch.y * sin(lch.z));
}

static inline float wrapAnglePi(float a) {
    const float PI = 3.14159265f;
    const float TWO_PI = 6.28318531f;
    a = fmod(a + PI, TWO_PI);
    if (a < 0.0f) { a += TWO_PI; }
    return a - PI;
}

// Smooth skin chromaticity weight in YCbCr with relaxed highlight upper bound (fixes y > 0.95 deShine cutoff).
static inline float skinChromaWeight(float3 rgb) {
    float3 c = clamp(rgb, 0.0f, 1.0f);
    float y  =  0.2990f * c.r + 0.5870f * c.g + 0.1140f * c.b;
    float cb = -0.1687f * c.r - 0.3313f * c.g + 0.5000f * c.b + 0.5f;
    float cr =  0.5000f * c.r - 0.4187f * c.g - 0.0813f * c.b + 0.5f;
    float wY  = smoothstep(0.025f, 0.11f, y) * (1.0f - smoothstep(0.99f, 1.08f, y));
    float wCb = smoothstep(0.30f, 0.37f, cb) * (1.0f - smoothstep(0.52f, 0.58f, cb));
    float wCr = smoothstep(0.49f, 0.535f, cr) * (1.0f - smoothstep(0.73f, 0.80f, cr));
    // Relax warmBias on bright specular skin highlights where R ≈ G ≈ B.
    float specRelax = smoothstep(0.72f, 0.92f, y);
    float warmBias = mix(smoothstep(-0.05f, 0.025f, c.r - c.b), 1.0f, specRelax);
    return clamp(wY * wCb * wCr * warmBias, 0.0f, 1.0f);
}

// Adaptive Oklab/Oklch skin weight anchored to the subject's clean cheek median.
// strictBody == true uses tighter chromaticity gating so full-body personMask includes neck/arms/legs
// while cleanly rejecting clothing, hair, and accessories.
static inline float oklabAdaptiveSkinWeight(float3 srgb, float4 refLch, bool strictBody) {
    float ycbcrW = skinChromaWeight(srgb);
    if (refLch.w < 0.5f) {
        return strictBody ? 0.0f : ycbcrW;
    }
    float3 lch = oklabToOklch(srgbToOklab(srgb));
    float L = lch.x;
    float C = lch.y;
    float dh = abs(wrapAnglePi(lch.z - refLch.z));
    float dC = abs(C - refLch.y);
    float dL = abs(L - refLch.x);

    if (strictBody) {
        float wL = smoothstep(0.18f, 0.30f, L) * (1.0f - smoothstep(0.95f, 1.02f, L))
                 * (1.0f - smoothstep(0.28f, 0.48f, dL));
        float wH = 1.0f - smoothstep(0.18f, 0.42f, dh);
        float wC = smoothstep(0.014f, 0.032f, C) * (1.0f - smoothstep(0.055f, 0.115f, dC));
        return clamp(wL * wH * wC * smoothstep(0.15f, 0.55f, ycbcrW), 0.0f, 1.0f);
    } else {
        // Face region: combine perceptual Oklch anchor with YCbCr fallback for cool-lit/shadowed/specular skin.
        float specRelax = smoothstep(0.76f, 0.94f, L);
        float wL = smoothstep(0.08f, 0.20f, L);
        float wH = mix(1.0f - smoothstep(0.32f, 0.72f, dh), 1.0f, specRelax);
        float wC = mix(1.0f - smoothstep(0.085f, 0.175f, dC), 1.0f, specRelax);
        float okW = clamp(wL * wH * wC, 0.0f, 1.0f);
        return max(ycbcrW, okW * 0.92f);
    }
}

// Resolve per-person Oklch skin anchor so multi-person portraits with differing skin tones never cross-contaminate.
// Spatial nearest-face assignment runs across all detected faces first; if the nearest face failed cheek sampling
// (refLch.w == 0), return that invalid anchor so downstream falls back to local low-frequency reference instead of
// borrowing another person's skin tone.
static inline float4 resolveSkinAnchor(
    float2 uvFull,
    constant PortraitFaceSkinAnchor *anchors,
    uint count,
    float4 fallbackRef
) {
    if (count == 0u) { return fallbackRef; }
    if (count == 1u) { return anchors[0].refLch; }
    float bestD2 = 1e9f;
    float4 bestRef = float4(0.0f);
    for (uint i = 0u; i < count; ++i) {
        PortraitFaceSkinAnchor a = anchors[i];
        float dx = (uvFull.x - a.centerAndSize.x) / max(a.centerAndSize.z, 0.04f);
        float dy = (uvFull.y - a.centerAndSize.y) / max(a.centerAndSize.w, 0.04f);
        // Downward neck/torso bias keeps each person's neck/shoulders bound to their own face anchor.
        float dyEff = (dy > 0.0f) ? (dy * 0.55f) : dy;
        float d2 = dx * dx + dyEff * dyEff;
        if (d2 < bestD2) {
            bestD2 = d2;
            bestRef = a.refLch;
        }
    }
    return bestRef;
}

static inline float3 sampleLinearRGB(texture2d<float, access::sample> tex, float2 uv) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return tex.sample(s, uv).rgb;
}

static inline float4 sampleMask(texture2d<float, access::sample> tex, float2 uv) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return tex.sample(s, uv);
}

// ============================================================================
// Pass 1: Auto Acne / Freckles / De-Shine / Wrinkles + Manual Blemish Spots
// ============================================================================
kernel void cxoPortraitBlemish(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskATex [[texture(1)]], // R: skin
    texture2d<float, access::sample> maskCTex [[texture(2)]], // R: wrinkles, G: personMask, B: bodySkinAllow
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant PortraitUniforms &u [[buffer(0)]],
    constant PortraitBlemishSpot *spots [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.srcHeight) { return; }

    float globalX = float(gid.x) + 0.5f;
    float globalY = float(u.srcTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2(globalX / float(u.fullWidth), globalY / float(u.fullHeight));
    float2 srcUV = float2(globalX / float(u.tileWidth), (float(gid.y) + 0.5f) / float(u.srcHeight));

    float3 orig = sampleLinearRGB(srcTex, srcUV);
    float3 color = orig;

    float skinMask = sampleMask(maskATex, uvFull).r;
    float wrinkleMask = sampleMask(maskCTex, uvFull).r;

    bool doAutoBlemish = (skinMask > 0.002f) && (u.acne > 0.001f || u.freckles > 0.001f || u.deShine > 0.001f);
    bool doWrinkles = (wrinkleMask > 0.002f) && (u.wrinkles > 0.001f);

    if (doAutoBlemish || doWrinkles) {
        float skinW = skinChromaWeight(orig);
        float effSkin = skinMask * mix(0.25f, 1.0f, skinW);
        float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));
        float rad = max(2.2f, u.filterRadiusPx * 1.45f);

        // Sample clean surrounding background skin ring (12 outer + 4 mid taps), down-weighting darker/redder blemishes.
        float3 bgAcc = float3(0.0f);
        float bgWSum = 0.0f;
        float3 fineAcc = orig;
        float fineWSum = 1.0f;

        const float golden = 2.39996323f;
        float origY = luma709(orig);
        for (int i = 0; i < 12; ++i) {
            float angle = float(i) * (6.2831853f / 12.0f) + 0.25f;
            float2 dPx = float2(cos(angle), sin(angle)) * rad;
            float2 sUV = clamp(srcUV + dPx * texel, float2(0.0f), float2(1.0f));
            float3 sCol = sampleLinearRGB(srcTex, sUV);
            float sSkin = skinChromaWeight(sCol);
            float sY = luma709(sCol);
            // Prefer clean, non-specular, non-dark-red surrounding skin.
            float sRed = max(0.0f, (sCol.r - sCol.g) - 0.18f);
            float notDarkOutlier = smoothstep(-0.18f, 0.04f, sY - origY + 0.06f);
            float notSpecOutlier = 1.0f - smoothstep(0.84f, 0.98f, sY);
            float w = (0.15f + 0.85f * sSkin) * notDarkOutlier * mix(1.0f, notSpecOutlier, u.deShine) * exp(-sRed * 4.0f);
            bgAcc += sCol * w;
            bgWSum += w;
        }
        // Small inner ring for subtle micro-texture extraction.
        for (int i = 1; i <= 4; ++i) {
            float angle = float(i) * golden;
            float2 dPx = float2(cos(angle), sin(angle)) * max(1.0f, rad * 0.32f);
            float2 sUV = clamp(srcUV + dPx * texel, float2(0.0f), float2(1.0f));
            float3 sCol = sampleLinearRGB(srcTex, sUV);
            fineAcc += sCol;
            fineWSum += 1.0f;
        }

        float3 bg = (bgWSum > 1e-4f) ? (bgAcc / bgWSum) : orig;
        float3 microDetail = orig - (fineAcc / fineWSum);
        float bgY = luma709(bg);
        float darkDeficit = max(0.0f, bgY - origY);

        // 1A. Auto Acne (targets reddish spots, dark-red marks, and side-lit 3D skin-colored bumps / closed comedones).
        if (u.acne > 0.001f && effSkin > 0.002f) {
            float origRG = orig.r - orig.g;
            float bgRG = bg.r - bg.g;
            float redExcess = max(0.0f, origRG - bgRG);
            // Acne spots exhibit redness excess, often paired with local darkening.
            float acneScore = smoothstep(0.012f, 0.075f, redExcess + darkDeficit * 0.55f)
                            * smoothstep(0.006f, 0.032f, redExcess);
            // Also catch small isolated inflamed dark-red marks.
            float darkRedScore = smoothstep(0.030f, 0.11f, darkDeficit) * smoothstep(0.004f, 0.025f, origRG - bgRG + 0.01f);

            // 3D dipole closed-comedone / small bump detection under strong side lighting:
            float brightExcess = max(0.0f, origY - bgY);
            float bumpScore = 0.0f;
            if (brightExcess > 0.012f || darkDeficit > 0.014f) {
                float maxOppDark = 0.0f;
                float maxOppBright = 0.0f;
                float sameBrightCount = 0.0f;
                float sameDarkCount = 0.0f;
                for (int d = 0; d < 8; ++d) {
                    float ang = float(d) * (6.2831853f / 8.0f);
                    float2 dir = float2(cos(ang), sin(ang));
                    float2 uvNear = clamp(srcUV + dir * (rad * 0.58f) * texel, float2(0.0f), float2(1.0f));
                    float2 uvFar  = clamp(srcUV + dir * (rad * 1.00f) * texel, float2(0.0f), float2(1.0f));
                    float yNear = luma709(sampleLinearRGB(srcTex, uvNear));
                    float yFar  = luma709(sampleLinearRGB(srcTex, uvFar));
                    maxOppDark = max(maxOppDark, max(bgY - yNear, bgY - yFar));
                    maxOppBright = max(maxOppBright, max(yNear - bgY, yFar - bgY));
                    if (yNear - bgY > 0.015f) { sameBrightCount += 1.0f; }
                    if (bgY - yNear > 0.015f) { sameDarkCount += 1.0f; }
                }
                float litIsolated = 1.0f - smoothstep(4.0f, 6.5f, sameBrightCount);
                float litBump = smoothstep(0.014f, 0.065f, brightExcess)
                              * smoothstep(0.012f, 0.055f, maxOppDark)
                              * litIsolated
                              * (1.0f - smoothstep(0.26f, 0.44f, brightExcess));
                float darkIsolated = 1.0f - smoothstep(4.0f, 6.5f, sameDarkCount);
                float shadowBump = smoothstep(0.016f, 0.072f, darkDeficit)
                                 * smoothstep(0.012f, 0.055f, maxOppBright)
                                 * darkIsolated
                                 * (1.0f - smoothstep(0.26f, 0.44f, darkDeficit));
                bumpScore = max(litBump, shadowBump);
            }

            float baseAcne = max(acneScore, darkRedScore * 0.85f);
            float bumpTerm = bumpScore * 0.92f;
            float maskAcne = clamp(max(baseAcne, bumpTerm) * u.acne * effSkin, 0.0f, 0.96f);
            if (maskAcne > 0.001f) {
                float detailKeep = (bumpTerm > baseAcne) ? 0.14f : 0.32f;
                float3 rebuilt = bg + microDetail * detailKeep;
                color = mix(color, rebuilt, maskAcne);
            }
        }

        // 1B. Auto Freckles (targets dark/brownish small spots independently from acne).
        if (u.freckles > 0.001f && effSkin > 0.002f) {
            float curY = luma709(color);
            float brownDeficit = max(0.0f, bgY - curY);
            float spotW = smoothstep(0.022f, 0.095f, brownDeficit) * (1.0f - smoothstep(0.28f, 0.45f, brownDeficit));
            float maskFreckle = clamp(spotW * u.freckles * effSkin * 0.92f, 0.0f, 0.92f);
            if (maskFreckle > 0.001f) {
                float3 rebuilt = bg + microDetail * 0.38f;
                color = mix(color, rebuilt, maskFreckle);
            }
        }

        // 1C. De-Shine (suppresses oily specular highlights on skin & restores surrounding skin chroma).
        if (u.deShine > 0.001f && skinMask > 0.002f) {
            float curY = luma709(color);
            float maxC = max(color.r, max(color.g, color.b));
            float minC = min(color.r, min(color.g, color.b));
            float sat = (maxC > 1e-4f) ? (maxC - minC) / maxC : 0.0f;
            float specExcess = max(0.0f, curY - bgY);
            float brightW = smoothstep(0.58f, 0.86f, curY);
            float lowSatW = 1.0f - smoothstep(0.18f, 0.42f, sat);
            float shineScore = brightW * max(lowSatW * 0.85f, smoothstep(0.03f, 0.14f, specExcess));
            float amt = clamp(shineScore * u.deShine * skinMask, 0.0f, 0.88f);
            if (amt > 0.001f) {
                float targetY = mix(curY, min(curY, bgY + 0.06f), amt * 0.78f);
                float3 bgChroma = bg / max(bgY, 0.08f);
                float3 matteSkin = clamp(bgChroma * targetY, 0.0f, 1.0f);
                color = mix(color, matteSkin, amt * 0.85f);
            }
        }

        // 1D. Forehead & Crow's-Feet Fine Wrinkles (directional dark groove lift inside wrinkleMask).
        if (doWrinkles) {
            float curY = luma709(color);
            float groove = max(0.0f, bgY - curY);
            float creaseW = smoothstep(0.008f, 0.065f, groove);
            float amt = clamp(creaseW * u.wrinkles * wrinkleMask * mix(0.35f, 1.0f, skinW), 0.0f, 0.88f);
            if (amt > 0.001f) {
                float3 lifted = mix(color, bg + microDetail * 0.45f, amt * 0.78f);
                color = lifted;
            }
        }
    }

    // 1E. Manual Tap Blemish Spots (outer clean annulus sampling 1.25r ~ 1.95r + smooth feather).
    if (u.blemishSpotCount > 0u) {
        float2 texelFull = float2(1.0f / float(u.fullWidth), 1.0f / float(u.fullHeight));
        for (uint i = 0u; i < u.blemishSpotCount; ++i) {
            PortraitBlemishSpot sp = spots[i];
            float2 diff = uvFull - sp.center;
            diff.y /= max(0.25f, sp.aspect);
            float dist = length(diff);
            if (dist < sp.radius && sp.radius > 1e-4f) {
                float t = dist / sp.radius;
                float feather = 1.0f - smoothstep(0.35f, 1.0f, t);

                float3 ringAcc = float3(0.0f);
                float ringW = 0.0f;
                for (int k = 0; k < 12; ++k) {
                    float a = float(k) * (6.2831853f / 12.0f);
                    float rr = sp.radius * ((k % 2 == 0) ? 1.42f : 1.78f);
                    float2 offsetNorm = float2(cos(a) * rr, sin(a) * rr * sp.aspect);
                    float2 sampleFull = clamp(sp.center + offsetNorm, float2(0.0f), float2(1.0f));
                    float sy = sampleFull.y * float(u.fullHeight) - float(u.srcTop);
                    float2 sUV = float2(sampleFull.x, clamp(sy / float(u.srcHeight), 0.0f, 1.0f));
                    ringAcc += sampleLinearRGB(srcTex, sUV);
                    ringW += 1.0f;
                }
                float3 patchBase = ringAcc / max(ringW, 1.0f);
                float2 texSrcFull = clamp(sp.center + float2(sp.radius * 1.65f, 0.0f) + (uvFull - sp.center), float2(0.0f), float2(1.0f));
                float ty = texSrcFull.y * float(u.fullHeight) - float(u.srcTop);
                float2 tUV = float2(texSrcFull.x, clamp(ty / float(u.srcHeight), 0.0f, 1.0f));
                float3 tSample = sampleLinearRGB(srcTex, tUV);
                float3 tBlur = (
                    sampleLinearRGB(srcTex, clamp(tUV + float2(texelFull.x * 2.0f, 0.0f), 0.0f, 1.0f)) +
                    sampleLinearRGB(srcTex, clamp(tUV - float2(texelFull.x * 2.0f, 0.0f), 0.0f, 1.0f))
                ) * 0.5f;
                float3 borrowedGrain = (tSample - tBlur) * 0.65f;
                color = mix(color, clamp(patchBase + borrowedGrain, 0.0f, 1.0f), feather);
            }
        }
    }

    dstTex.write(float4(clamp(color, 0.0f, 1.0f), 1.0f), gid);
}

// ============================================================================
// Pass 2A & 2B: 2-Pass Separable Oklab Edge-Preserving Filter (Zero-Noise 61MP)
// ============================================================================
kernel void cxoPortraitSkinFilterH(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> dstLowHTex [[texture(1)]],
    texture2d<float, access::write> dstMacroHTex [[texture(2)]],
    constant PortraitUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.srcHeight) { return; }

    float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));
    float2 uv = float2((float(gid.x) + 0.5f) * texel.x, (float(gid.y) + 0.5f) * texel.y);
    float3 center = sampleLinearRGB(srcTex, uv);
    float3 centerLab = srgbToOklab(center);

    float rad = max(1.5f, u.filterRadiusPx);
    float stepLow = rad / 5.0f;
    float invSpaceLow = 1.0f / (2.0f * (rad * 0.55f) * (rad * 0.55f));
    float invLabLow = 1.0f / (2.0f * 0.072f * 0.072f);

    float3 lowAcc = center;
    float lowWSum = 1.0f;
    for (int k = -5; k <= 5; ++k) {
        if (k == 0) { continue; }
        float dx = float(k) * stepLow;
        float2 sUV = clamp(uv + float2(dx * texel.x, 0.0f), float2(0.0f), float2(1.0f));
        float3 sCol = sampleLinearRGB(srcTex, sUV);
        float3 dLab = srgbToOklab(sCol) - centerLab;
        float labDist2 = dLab.x * dLab.x + 1.96f * (dLab.y * dLab.y + dLab.z * dLab.z);
        float w = exp(-(dx * dx) * invSpaceLow - labDist2 * invLabLow);
        lowAcc += sCol * w;
        lowWSum += w;
    }
    dstLowHTex.write(float4(lowAcc / max(lowWSum, 1e-5f), 1.0f), gid);

    float macroRad = rad * 2.15f;
    float stepMacro = macroRad / 6.0f;
    float invSpaceMacro = 1.0f / (2.0f * (macroRad * 0.58f) * (macroRad * 0.58f));
    float invLabMacro = 1.0f / (2.0f * 0.135f * 0.135f);

    float3 macroAcc = center;
    float macroWSum = 1.0f;
    for (int k = -6; k <= 6; ++k) {
        if (k == 0) { continue; }
        float dx = float(k) * stepMacro;
        float2 sUV = clamp(uv + float2(dx * texel.x, 0.0f), float2(0.0f), float2(1.0f));
        float3 sCol = sampleLinearRGB(srcTex, sUV);
        float3 dLab = srgbToOklab(sCol) - centerLab;
        float labDist2 = dLab.x * dLab.x + 1.96f * (dLab.y * dLab.y + dLab.z * dLab.z);
        float w = exp(-(dx * dx) * invSpaceMacro - labDist2 * invLabMacro);
        macroAcc += sCol * w;
        macroWSum += w;
    }
    dstMacroHTex.write(float4(macroAcc / max(macroWSum, 1e-5f), 1.0f), gid);
}

kernel void cxoPortraitSkinFilterV(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> lowHTex [[texture(1)]],
    texture2d<float, access::sample> macroHTex [[texture(2)]],
    texture2d<float, access::write> dstLowTex [[texture(3)]],
    texture2d<float, access::write> dstMacroTex [[texture(4)]],
    constant PortraitUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.tileHeight) { return; }

    float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));
    float srcY = float((u.tileTop - u.srcTop) + int(gid.y)) + 0.5f;
    float2 uv = float2((float(gid.x) + 0.5f) * texel.x, srcY * texel.y);

    float3 centerGuide = sampleLinearRGB(srcTex, uv);
    float3 centerLab = srgbToOklab(centerGuide);
    float3 centerLowH = sampleLinearRGB(lowHTex, uv);
    float3 centerMacroH = sampleLinearRGB(macroHTex, uv);

    float rad = max(1.5f, u.filterRadiusPx);
    float stepLow = rad / 5.0f;
    float invSpaceLow = 1.0f / (2.0f * (rad * 0.55f) * (rad * 0.55f));
    float invLabLow = 1.0f / (2.0f * 0.072f * 0.072f);

    float3 lowAcc = centerLowH;
    float lowWSum = 1.0f;
    for (int k = -5; k <= 5; ++k) {
        if (k == 0) { continue; }
        float dy = float(k) * stepLow;
        float2 sUV = clamp(uv + float2(0.0f, dy * texel.y), float2(0.0f), float2(1.0f));
        float3 gCol = sampleLinearRGB(srcTex, sUV);
        float3 dLab = srgbToOklab(gCol) - centerLab;
        float labDist2 = dLab.x * dLab.x + 1.96f * (dLab.y * dLab.y + dLab.z * dLab.z);
        float w = exp(-(dy * dy) * invSpaceLow - labDist2 * invLabLow);
        lowAcc += sampleLinearRGB(lowHTex, sUV) * w;
        lowWSum += w;
    }
    dstLowTex.write(float4(lowAcc / max(lowWSum, 1e-5f), 1.0f), gid);

    float macroRad = rad * 2.15f;
    float stepMacro = macroRad / 6.0f;
    float invSpaceMacro = 1.0f / (2.0f * (macroRad * 0.58f) * (macroRad * 0.58f));
    float invLabMacro = 1.0f / (2.0f * 0.135f * 0.135f);

    float3 macroAcc = centerMacroH;
    float macroWSum = 1.0f;
    for (int k = -6; k <= 6; ++k) {
        if (k == 0) { continue; }
        float dy = float(k) * stepMacro;
        float2 sUV = clamp(uv + float2(0.0f, dy * texel.y), float2(0.0f), float2(1.0f));
        float3 gCol = sampleLinearRGB(srcTex, sUV);
        float3 dLab = srgbToOklab(gCol) - centerLab;
        float labDist2 = dLab.x * dLab.x + 1.96f * (dLab.y * dLab.y + dLab.z * dLab.z);
        float w = exp(-(dy * dy) * invSpaceMacro - labDist2 * invLabMacro);
        macroAcc += sampleLinearRGB(macroHTex, sUV) * w;
        macroWSum += w;
    }
    dstMacroTex.write(float4(macroAcc / max(macroWSum, 1e-5f), 1.0f), gid);
}

// ============================================================================
// Pass 2C: Neutral Gray / Frequency Separation + Oklch Hue/Sat Unification + Features
// ============================================================================
kernel void cxoPortraitRetouch(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> lowTex [[texture(1)]],
    texture2d<float, access::sample> macroTex [[texture(2)]],
    texture2d<float, access::sample> maskATex [[texture(3)]], // R: skin, G: darkCircles, B: smileLines, A: eyeIris
    texture2d<float, access::sample> maskBTex [[texture(4)]], // R: teeth, G: sclera, B: slimGuard, A: lips
    texture2d<float, access::sample> maskCTex [[texture(5)]], // R: wrinkles, G: personMask, B: bodySkinAllow
    texture2d<float, access::write> dstTex [[texture(6)]],
    constant PortraitUniforms &u [[buffer(0)]],
    constant PortraitFaceSkinAnchor *faceAnchors [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.tileHeight) { return; }

    float globalX = float(gid.x) + 0.5f;
    float globalY = float(u.tileTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2(globalX / float(u.fullWidth), globalY / float(u.fullHeight));

    float srcY = float((u.tileTop - u.srcTop) + int(gid.y)) + 0.5f;
    float2 srcUV = float2(globalX / float(u.tileWidth), srcY / float(u.srcHeight));
    float2 tileUV = float2(globalX / float(u.tileWidth), (float(gid.y) + 0.5f) / float(u.tileHeight));

    float3 orig = sampleLinearRGB(srcTex, srcUV);
    float4 mA = sampleMask(maskATex, uvFull);
    float4 mB = sampleMask(maskBTex, uvFull);
    float4 mC = sampleMask(maskCTex, uvFull);

    float skinMask = mA.r;
    float bodySkinAllow = mC.b;
    float darkMask = mA.g;
    float smileMask = mA.b;
    float irisMask = mA.a;
    float teethMask = mB.r;
    float scleraMask = mB.g;
    float lipMask = mB.a;

    float anyMask = max(max(max(skinMask, bodySkinAllow), max(darkMask, smileMask)),
                        max(max(irisMask, lipMask), max(teethMask, scleraMask)));
    if (anyMask <= 0.001f) {
        dstTex.write(float4(orig, 1.0f), gid);
        return;
    }

    float4 skinRef = resolveSkinAnchor(uvFull, faceAnchors, u.faceAnchorCount, u.refSkinChroma);
    float faceSkinW = (skinMask > 0.001f) ? (skinMask * oklabAdaptiveSkinWeight(orig, skinRef, false)) : 0.0f;
    float bodySkinW = (bodySkinAllow > 0.001f) ? (bodySkinAllow * oklabAdaptiveSkinWeight(orig, skinRef, true)) : 0.0f;
    float effSkin = max(faceSkinW, bodySkinW);
    float baseSkinW = skinChromaWeight(orig);
    float effDark = darkMask * mix(0.35f, 1.0f, baseSkinW);
    float effSmile = smileMask * mix(0.35f, 1.0f, baseSkinW);

    float3 color = orig;
    float2 texel = float2(1.0f / float(u.tileWidth), 1.0f / float(u.srcHeight));

    float3 low = orig;
    float3 macroLow = orig;
    if (u.hasLowFreq > 0.5f) {
        low = sampleLinearRGB(lowTex, tileUV);
        macroLow = sampleLinearRGB(macroTex, tileUV);
    }

    // 2A. Skin Smoothing: Neutral Gray (Dodge & Burn) vs Frequency Separation (powered by zero-noise separable Oklab filter).
    if (effSkin * u.smooth > 0.001f) {
        float amt = clamp(effSkin * u.smooth, 0.0f, 1.0f);
        if (u.smoothMode == 0u) {
            float3 finePores = orig - low;
            float3 midUneven = low - macroLow;
            float poreKeep = mix(0.62f, 1.0f, clamp(u.texture, 0.0f, 1.0f));
            // Intentional gentle quadratic roll-off (0.82 * amt^2) so low slider values stay ultra-natural.
            float3 dodgeBurn = macroLow + midUneven * (1.0f - amt * 0.82f) + finePores * poreKeep;
            color = mix(color, clamp(dodgeBurn, 0.0f, 1.0f), amt);
        } else {
            float3 high = orig - low;
            float3 recomposed = low + high * clamp(u.texture, 0.0f, 1.0f);
            color = mix(color, clamp(recomposed, 0.0f, 1.0f), amt);
        }
    }

    // 2B. Oklch Hue Unification (locks L & C; pulls redness / sallow yellow cast toward clean cheek median hue with natural deadzone).
    if (effSkin * u.skinEven > 0.001f) {
        float amt = clamp(effSkin * u.skinEven, 0.0f, 1.0f);
        float3 lch = oklabToOklch(srgbToOklab(color));
        float hRef = (skinRef.w > 0.5f)
            ? skinRef.z
            : oklabToOklch(srgbToOklab(macroLow)).z;
        float dh = wrapAnglePi(hRef - lch.z);
        float absDh = abs(dh);
        // Preserve tiny ±2° natural warmth variation so skin never turns painted/flat.
        float excess = max(0.0f, absDh - 0.035f);
        if (excess > 1e-4f) {
            float outlierBoost = smoothstep(0.0f, 0.26f, excess);
            float pull = excess * clamp(amt * (0.48f + 0.44f * outlierBoost), 0.0f, 0.94f);
            lch.z = lch.z + ((dh >= 0.0f) ? pull : -pull);
            color = oklabToSrgb(oklchToOklab(lch));
        }
    }

    // 2C. Oklch Luminance-Aware Saturation Unification (locks L & h; tames oversaturated blotches & lifts gray/pale patches).
    if (effSkin * u.skinSatEven > 0.001f) {
        float amt = clamp(effSkin * u.skinSatEven, 0.0f, 1.0f);
        float3 lch = oklabToOklch(srgbToOklab(color));
        float3 macroLch = oklabToOklch(srgbToOklab(macroLow));
        float LRef = (skinRef.w > 0.5f) ? skinRef.x : macroLch.x;
        float CRef = (skinRef.w > 0.5f) ? skinRef.y : macroLch.y;
        // Natural skin chroma envelope: peaks in midtones, rolls off softly in specular highlights & deep shadows.
        float lumaEnv = smoothstep(0.16f, 0.44f, lch.x) * (1.0f - 0.65f * smoothstep(0.76f, 0.96f, lch.x));
        float refEnv = max(0.25f, smoothstep(0.16f, 0.44f, LRef) * (1.0f - 0.65f * smoothstep(0.76f, 0.96f, LRef)));
        float cTarget = CRef * (lumaEnv / refEnv);
        float dC = cTarget - lch.y;
        float absDC = abs(dC);
        float excessC = max(0.0f, absDC - 0.006f);
        if (excessC > 1e-4f) {
            // When boosting chroma on near-gray/pale patches, stabilize undefined hue toward reference cheek hue.
            if (dC > 0.0f && lch.y < 0.014f && skinRef.w > 0.5f) {
                float grayW = 1.0f - smoothstep(0.003f, 0.014f, lch.y);
                lch.z = lch.z + wrapAnglePi(skinRef.z - lch.z) * grayW;
            }
            // Pull oversaturated red/orange blotches slightly firmer than pale areas.
            float rate = (dC < 0.0f) ? 0.80f : 0.62f;
            float shift = excessC * clamp(amt * rate, 0.0f, 0.88f);
            lch.y = max(0.0f, lch.y + ((dC >= 0.0f) ? shift : -shift));
            color = oklabToSrgb(oklchToOklab(lch));
        }
    }

    // 2D. Low-Frequency Skin Shadow Softening (lifts harsh facial/neck shadows strictly on macroLow illumination layer).
    if (effSkin * u.skinShadowLift > 0.001f) {
        float amt = clamp(effSkin * u.skinShadowLift, 0.0f, 1.0f);
        float macroL = srgbToOklab(macroLow).x;
        float refL = (skinRef.w > 0.5f) ? skinRef.x : 0.68f;
        float shadowDeficit = max(0.0f, refL - macroL);
        if (shadowDeficit > 0.01f) {
            float3 lab = srgbToOklab(color);
            // Protect deep hair/nostril blacks (macroL < 0.16) while softening harsh facial shadows.
            float shadowGate = smoothstep(0.15f, 0.36f, macroL);
            float liftL = clamp(shadowDeficit * 0.42f * amt * shadowGate, 0.0f, 0.14f);
            lab.x = min(0.98f, lab.x + liftL);
            // Gently keep chroma proportional so lifted shadows stay warm and never turn chalky.
            float chromaScale = 1.0f - 0.25f * liftL;
            lab.y *= chromaScale;
            lab.z *= chromaScale;
            color = oklabToSrgb(lab);
        }
    }

    // 2E. Skin Rosy (healthy natural warm-rose glow).
    if (effSkin * u.skinRosy > 0.001f) {
        float amt = clamp(effSkin * u.skinRosy, 0.0f, 1.0f);
        float y = luma709(color);
        float midCurve = smoothstep(0.10f, 0.35f, y) * (1.0f - smoothstep(0.75f, 0.98f, y));
        float3 rosyShift = float3(0.058f, -0.012f, 0.008f) * amt * (0.35f + 0.65f * midCurve);
        color = clamp(color + rosyShift, 0.0f, 1.0f);
    }

    // 2F. Under-eye dark circles softening (preserves aegyo-sal 3D ridge via feathered maskA.g).
    if (effDark * u.darkCircles > 0.001f) {
        float amt = clamp(effDark * u.darkCircles, 0.0f, 1.0f);
        float3 high = orig - low;
        float3 softened = low + high * 0.80f;
        float y = luma709(softened);
        float lift = amt * 0.14f * (1.0f - y) * smoothstep(0.05f, 0.25f, y);
        float3 lifted = softened + float3(lift * 1.06f, lift * 1.00f, lift * 0.88f);
        color = mix(color, lifted, amt * 0.82f);
    }

    // 2G. Nasolabial smile lines softening.
    if (effSmile * u.smileLines > 0.001f) {
        float amt = clamp(effSmile * u.smileLines, 0.0f, 1.0f);
        float3 high = orig - low;
        float3 softened = low + high * 0.74f;
        float y = luma709(softened);
        float lift = amt * 0.10f * (1.0f - y) * smoothstep(0.06f, 0.28f, y);
        color = mix(color, softened + float3(lift), amt * 0.78f);
    }

    // 2H. Skin tone brightening (-1...1).
    if (effSkin > 0.001f && abs(u.skinTone) > 0.001f) {
        float amt = effSkin * u.skinTone;
        float y = luma709(color);
        float curve = y * (1.0f - y) * 4.0f;
        float delta = amt * 0.16f * (0.35f + 0.65f * curve);
        float3 tint = amt > 0.0f ? float3(1.03f, 1.00f, 0.97f) : float3(0.98f, 0.99f, 1.01f);
        color = clamp(color + delta * tint, 0.0f, 1.0f);
    }

    // 2G. Eye brightening / catchlight (iris micro-contrast + sclera subtle clarity).
    if ((irisMask > 0.001f || scleraMask > 0.001f) && u.eyeBrighten > 0.001f) {
        float3 blur3 = (
            sampleLinearRGB(srcTex, srcUV + float2( texel.x,  texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2(-texel.x,  texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2( texel.x, -texel.y)) +
            sampleLinearRGB(srcTex, srcUV + float2(-texel.x, -texel.y))
        ) * 0.25f;
        float3 detail = color - blur3;

        if (irisMask > 0.001f) {
            float amt = irisMask * u.eyeBrighten;
            float y = luma709(color);
            float catchlight = smoothstep(0.45f, 0.85f, y) * 0.16f * amt;
            float3 boosted = color + detail * (0.85f * amt) + float3(catchlight);
            float yB = luma709(boosted);
            boosted = mix(float3(yB), boosted, 1.0f + 0.18f * amt);
            color = mix(color, clamp(boosted, 0.0f, 1.0f), amt);
        }

        if (scleraMask > 0.001f) {
            float amt = scleraMask * u.eyeBrighten * 0.55f;
            float y = luma709(color);
            float3 neutral = mix(color, float3(y), 0.35f * amt);
            float3 brightened = neutral + float3(0.06f * amt * (1.0f - y));
            color = mix(color, clamp(brightened, 0.0f, 1.0f), amt);
        }
    }

    // 2H. Natural teeth whitening.
    if (teethMask > 0.001f && u.teethWhiten > 0.001f) {
        float y = luma709(color);
        float maxC = max(color.r, max(color.g, color.b));
        float minC = min(color.r, min(color.g, color.b));
        float sat = (maxC > 1e-4f) ? (maxC - minC) / maxC : 0.0f;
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

    // 2I. Natural Lip Tint (healthy rose-coral vitality preserving lip highlights & texture).
    if (lipMask > 0.001f && u.lipTint > 0.001f) {
        float amt = clamp(lipMask * u.lipTint, 0.0f, 1.0f);
        float y = luma709(color);
        // Protect bright specular gloss highlights and dark mouth cavity.
        float glossGuard = 1.0f - smoothstep(0.72f, 0.94f, y);
        float cavityGuard = smoothstep(0.06f, 0.22f, y);
        float eff = amt * glossGuard * cavityGuard;
        if (eff > 0.001f) {
            // Subtle warm rose-coral tint + healthy saturation boost.
            float3 targetLip = float3(
                min(1.0f, color.r * 1.12f + 0.055f),
                color.g * 0.91f,
                color.b * 0.93f + 0.012f
            );
            float3 tinted = mix(color, targetLip, eff * 0.62f);
            float yT = luma709(tinted);
            tinted = mix(float3(yT), tinted, 1.0f + 0.22f * eff);
            color = clamp(tinted, 0.0f, 1.0f);
        }
    }

    dstTex.write(float4(clamp(color, 0.0f, 1.0f), 1.0f), gid);
}

// ============================================================================
// Pass 3: Multi-Point Face Reshape (Cheekbone / FaceSlim / V-Face / EyeEnlarge)
// ============================================================================
kernel void cxoPortraitFaceWarp(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskBTex [[texture(1)]], // B: slimGuard
    texture2d<float, access::write> dstTex [[texture(2)]],
    constant PortraitUniforms &u [[buffer(0)]],
    constant PortraitWarpPoint *warps [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.srcHeight) { return; }

    float globalY = float(u.srcTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2((float(gid.x) + 0.5f) / float(u.fullWidth),
                           globalY / float(u.fullHeight));

    float2 offset = float2(0.0f);
    if (u.faceWarpCount > 0u) {
        float boundaryGuard = sampleMask(maskBTex, uvFull).b;
        for (uint i = 0u; i < u.faceWarpCount; ++i) {
            PortraitWarpPoint pt = warps[i];
            float2 diff = uvFull - pt.anchor;
            float2 diffIso = float2(diff.x * pt.aspect, diff.y);
            float dist = length(diffIso);
            if (dist < pt.radius && pt.radius > 1e-5f) {
                float t = dist / pt.radius;
                float c = cos(t * 1.5707963f);
                float w = c * c;
                if (pt.kind == 0u) {
                    // Multi-point facial contour slimming, strictly guarded to prevent background warp.
                    if (boundaryGuard > 0.001f) {
                        offset -= pt.delta * (w * boundaryGuard);
                    }
                } else {
                    // Radial eye enlargement (inverse mapping pulls sample toward eye center).
                    // pt.delta.x is capped <= 0.12 for natural look.
                    float scale = pt.delta.x * w;
                    offset -= diff * scale;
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

// ============================================================================
// Pass 4A: Background Extrapolation Strip (Anti-Warp Protection for Body Slim)
// ============================================================================
kernel void cxoPortraitBgExtrapolate(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskCTex [[texture(1)]], // G: personMask
    texture2d<float, access::write> bgTex [[texture(2)]],
    constant PortraitUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.srcHeight) { return; }

    float globalX = float(gid.x) + 0.5f;
    float globalY = float(u.srcTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2(globalX / float(u.fullWidth), globalY / float(u.fullHeight));
    float2 srcUV = float2(globalX / float(u.tileWidth), (float(gid.y) + 0.5f) / float(u.srcHeight));

    float pMask = sampleMask(maskCTex, uvFull).g;
    if (pMask <= 0.05f) {
        bgTex.write(float4(sampleLinearRGB(srcTex, srcUV), 1.0f), gid);
        return;
    }

    // Search outward in 12 directions for nearest clean background pixels (personMask < 0.08).
    float maxSearch = 0.042f; // ~4.2% of frame width covers maximum body slimming sliver cleanly
    float aspect = float(u.fullWidth) / max(1.0f, float(u.fullHeight));
    float3 acc = float3(0.0f);
    float wSum = 0.0f;

    for (int d = 0; d < 12; ++d) {
        float angle = float(d) * (6.2831853f / 12.0f);
        float2 dir = float2(cos(angle), sin(angle) * aspect);
        for (int step = 1; step <= 6; ++step) {
            float frac = float(step) / 6.0f;
            float2 candFull = clamp(uvFull + dir * (maxSearch * frac), float2(0.0f), float2(1.0f));
            float candMask = sampleMask(maskCTex, candFull).g;
            if (candMask < 0.08f) {
                float sy = candFull.y * float(u.fullHeight) - float(u.srcTop);
                float2 candSrcUV = float2(candFull.x, clamp(sy / float(u.srcHeight), 0.0f, 1.0f));
                float w = 1.0f / (frac * frac + 0.04f);
                acc += sampleLinearRGB(srcTex, candSrcUV) * w;
                wSum += w;
                break;
            }
        }
    }

    float3 outRGB = (wSum > 1e-4f) ? (acc / wSum) : sampleLinearRGB(srcTex, srcUV);
    bgTex.write(float4(outRGB, 1.0f), gid);
}

// ============================================================================
// Pass 4B: Skeleton-Driven Body Slimming + Leg Lengthen + Background Anti-Warp
// ============================================================================
kernel void cxoPortraitBodyWarp(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> bgTex [[texture(1)]],
    texture2d<float, access::sample> maskCTex [[texture(2)]], // G: personMask
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant PortraitUniforms &u [[buffer(0)]],
    constant PortraitBodyBone *bones [[buffer(1)]],
    constant PortraitLegBand *legBands [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.tileWidth || gid.y >= u.tileHeight) { return; }

    float globalX = float(gid.x) + 0.5f;
    float globalY = float(u.tileTop + int(gid.y)) + 0.5f;
    float2 uvFull = float2(globalX / float(u.fullWidth), globalY / float(u.fullHeight));

    // 1. Leg Lengthening (smooth C1 non-uniform Y-axis stretch strictly inside [hipY, ankleY]).
    //    Head and upper torso (y <= hipY) have ZERO distortion.
    float2 legUV = uvFull;
    if (u.legBandCount > 0u) {
        PortraitLegBand band = legBands[0];
        float span = band.ankleY - band.hipY;
        if (band.strength > 0.001f && span > 0.05f && uvFull.y > band.hipY && uvFull.y < band.ankleY) {
            float t = (uvFull.y - band.hipY) / span; // 0 at hip, 1 at ankle
            // C1-smooth bell displacement: zero value and zero derivative at t=0 and t=1.
            // Shifts sample slightly upward in middle of legs so legs appear longer and more proportionate.
            float bell = sin(t * 3.14159265f);
            float bell2 = bell * bell;
            float maxShift = span * 0.14f * clamp(band.strength, 0.0f, 1.0f);
            legUV.y = clamp(uvFull.y - maxShift * bell2 * (1.0f - 0.35f * t), 0.0f, 1.0f);
        }
    }

    float pMask = sampleMask(maskCTex, legUV).g;

    // 2. Skeleton-Driven Inward Slimming (Waist, Limbs, Head Shrink) modulated strictly by personMask.
    float2 slimOffset = float2(0.0f);
    if (u.bodyBoneCount > 0u && pMask > 0.02f) {
        float maskGate = smoothstep(0.02f, 0.28f, pMask);
        for (uint i = 0u; i < u.bodyBoneCount; ++i) {
            PortraitBodyBone bone = bones[i];
            if (bone.kind == 0u) {
                // Capsule slimming along bone segment p0 -> p1 (waist, upper/lower arms, thighs, calves).
                float2 ab = bone.p1 - bone.p0;
                float2 abIso = float2(ab.x * bone.aspect, ab.y);
                float len2 = dot(abIso, abIso);
                if (len2 < 1e-6f || bone.radius <= 1e-5f) { continue; }
                float2 ap = legUV - bone.p0;
                float2 apIso = float2(ap.x * bone.aspect, ap.y);
                float proj = dot(apIso, abIso) / len2;
                if (proj < -0.15f || proj > 1.15f) { continue; }
                float clampedProj = clamp(proj, 0.0f, 1.0f);
                float2 closest = bone.p0 + ab * clampedProj;
                float2 perp = legUV - closest;
                float2 perpIso = float2(perp.x * bone.aspect, perp.y);
                float dist = length(perpIso);
                if (dist < bone.radius && dist > 1e-5f) {
                    // Longitudinal fade at segment ends so waist/limb transitions are silky smooth.
                    float endFade = smoothstep(-0.15f, 0.18f, proj) * (1.0f - smoothstep(0.82f, 1.15f, proj));
                    // Radial falloff: peaks inside body contour, zero at centerline and zero at outer radius.
                    float rNorm = dist / bone.radius;
                    float radial = sin(rNorm * 3.14159265f);
                    radial = radial * radial;
                    // Inverse mapping: sample slightly OUTWARD from bone centerline to pull body INWARD.
                    float push = bone.strength * radial * endFade * maskGate;
                    slimOffset += perp * push;
                }
            } else {
                // Head shrink: anchored at neck (p1), radial compression around head center (p0) (<= 8%).
                float2 diff = legUV - bone.p0;
                float2 diffIso = float2(diff.x * bone.aspect, diff.y);
                float dist = length(diffIso);
                if (dist < bone.radius && bone.radius > 1e-5f) {
                    float t = dist / bone.radius;
                    float c = cos(t * 1.5707963f);
                    float w = c * c * maskGate;
                    // Inverse mapping: sample outward from head center so head shrinks smoothly toward neck/center.
                    float2 anchorCenter = mix(bone.p0, bone.p1, 0.25f);
                    slimOffset += (legUV - anchorCenter) * (bone.strength * w);
                }
            }
        }
    }

    float2 warpedFull = clamp(legUV + slimOffset, float2(0.0f), float2(1.0f));

    // Convert legUV and warpedFull to source tile coordinates.
    float legSrcY = legUV.y * float(u.fullHeight) - float(u.srcTop);
    float2 legSrcUV = float2(legUV.x, clamp(legSrcY / float(u.srcHeight), 0.0f, 1.0f));

    float warpedSrcY = warpedFull.y * float(u.fullHeight) - float(u.srcTop);
    float2 warpedSrcUV = float2(warpedFull.x, clamp(warpedSrcY / float(u.srcHeight), 0.0f, 1.0f));

    float3 outColor;
    if (pMask <= 0.02f) {
        // Strictly outside the person: zero slimming displacement -> doorframes, tiles, walls stay 100% straight!
        outColor = sampleLinearRGB(srcTex, legSrcUV);
    } else {
        float3 fgSample = sampleLinearRGB(srcTex, warpedSrcUV);
        float warpedPMask = sampleMask(maskCTex, warpedFull).g;
        // If body contracted inward and exposed the rim sliver (warpedPMask drops while pMask > 0.05),
        // seamlessly fill the exposed sliver with the unwarped extrapolated background!
        float slimLen = length(slimOffset);
        if (slimLen > 1e-5f && warpedPMask < pMask - 0.04f) {
            float3 cleanBg = sampleLinearRGB(bgTex, legSrcUV);
            float keepFg = smoothstep(0.08f, 0.48f, warpedPMask);
            outColor = mix(cleanBg, fgSample, keepFg);
        } else {
            outColor = fgSample;
        }
    }

    dstTex.write(float4(clamp(outColor, 0.0f, 1.0f), 1.0f), gid);
}
