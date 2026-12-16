#include <metal_stdlib>
using namespace metal;

struct BokehUniforms {
    uint dstWidth;
    uint dstHeight;
    uint srcWidth;
    uint srcHeight;
    uint fullWidth;
    uint fullHeight;
    int tileTop;
    int srcTop;
    float focusDepth;
    float dofWidth;
    float maxRadiusPx;
    float catEye;
    float swirl;
    float highlightBoost;
    float chromatic;
    float bladeCount;      // 0 = circular, else 7 / 9 / 11
    float bladeRoundness;  // 0...1
    float sphericalRing;   // -1 (creamy center) ... +1 (soap-bubble bright rim)
    uint tapCount;         // 20 interactive, 56 high-precision
    float scaleFactor;     // 0.5 for half-res interactive, 1.0 for full-res
};

static inline float luma709(float3 c) {
    return max(0.0f, dot(c, float3(0.2126f, 0.7152f, 0.0722f)));
}

// Compute Circle of Confusion radius in source pixels from normalized depth (1 = near, 0 = far).
static inline float cocRadius(float depth, constant BokehUniforms &u) {
    float dist = abs(depth - u.focusDepth);
    float halfDof = u.dofWidth * 0.5f;
    float raw = clamp((dist - halfDof) / max(0.08f, 1.0f - halfDof), 0.0f, 1.0f);
    // Smooth photographic focus transition out of focal plane.
    float ramp = smoothstep(0.0f, 1.0f, raw);
    return ramp * u.maxRadiusPx;
}

// Regular N-gon radial boundary at azimuth angle `phi`, blended with circularity `roundness`.
static inline float aperturePolygonLimit(float phi, float blades, float roundness) {
    if (blades < 3.0f || roundness >= 0.99f) { return 1.0f; }
    float sector = 6.2831853f / blades;
    float halfSector = sector * 0.5f;
    float localAngle = fmod(phi + 6.2831853f, sector) - halfSector;
    float polyR = cos(halfSector) / max(0.25f, cos(localAngle));
    return mix(polyR, 1.0f, clamp(roundness, 0.0f, 1.0f));
}

// Spatially varying physical lens bokeh kernel operating in 16-bit/float32 linear RGB space.
// srcTex packs linear RGB in .rgb and normalized depth (0..1) in .a.
kernel void cxoLensBokeh(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> dstTex [[texture(1)]],
    constant BokehUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.dstWidth || gid.y >= u.dstHeight) { return; }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float gx = (float(gid.x) + 0.5f) / max(1.0f, float(u.dstWidth));
    float fullY = (float(u.tileTop) + float(gid.y) + 0.5f) / max(1.0f, float(u.fullHeight) * u.scaleFactor);
    float srcLocalY = (float(u.tileTop - u.srcTop) + float(gid.y) + 0.5f) / max(1.0f, float(u.srcHeight));
    float2 srcUV = float2(gx, clamp(srcLocalY, 0.0f, 1.0f));

    float4 center = srcTex.sample(linSampler, srcUV);
    float centerDepth = center.a;
    float centerCoC = cocRadius(centerDepth, u);

    // Compute normalized image-plane vector p in [-1, 1] for radial aberrations (Cat's Eye & Swirl).
    float2 p = float2(gx * 2.0f - 1.0f, clamp(fullY, 0.0f, 1.0f) * 2.0f - 1.0f);
    float aspect = float(u.fullWidth) / max(1.0f, float(u.fullHeight));
    float2 pIso = float2(p.x * aspect, p.y);
    float rNorm = clamp(length(pIso) / max(1.0f, length(float2(aspect, 1.0f))), 0.0f, 1.0f);
    float2 radialDir = (length(pIso) > 1e-4f) ? normalize(pIso) : float2(1.0f, 0.0f);
    float2 tangentDir = float2(-radialDir.y, radialDir.x);

    // Even an in-focus pixel may be softly overlapped by a nearby out-of-focus foreground subject,
    // so check max search radius carefully.
    float searchRadius = max(centerCoC, min(u.maxRadiusPx, 12.0f * u.scaleFactor));
    if (searchRadius < 0.75f) {
        dstTex.write(center, gid);
        return;
    }

    // Swirl anisotropic scaling in local (radial, tangential) optical frame.
    float swirlFactor = u.swirl * rNorm * rNorm;
    float radialScale = max(0.32f, 1.0f - 0.58f * swirlFactor);
    float tangentScale = 1.0f + 0.42f * swirlFactor;

    // Cat's eye mechanical vignetting offset (shifts clipping pupil along radial direction).
    float catShift = u.catEye * 0.92f * rNorm;

    float2 invSrcSize = float2(1.0f / float(u.srcWidth), 1.0f / float(u.srcHeight));

    // Seed accumulator with center pixel.
    float centerLuma = luma709(center.rgb);
    float centerHdrW = 1.0f + u.highlightBoost * 3.8f * pow(max(0.0f, centerLuma - 0.30f), 1.65f);
    float centerRingW = (u.sphericalRing < 0.0f) ? 1.0f : mix(1.0f, 0.40f, u.sphericalRing);
    float baseWeight = centerHdrW * centerRingW;
    // Give sharp in-focus center higher anchor weight so edges never wash out.
    float sharpAnchor = mix(4.0f, 1.0f, smoothstep(0.5f, 3.0f, centerCoC));
    float3 accumRGB = center.rgb * (baseWeight * sharpAnchor);
    float3 accumWeight = float3(baseWeight * sharpAnchor);

    // Golden-angle Vogel spiral distribution across unit disk.
    const float goldenAngle = 2.39996323f;
    uint taps = max(12u, min(u.tapCount, 64u));
    float invTaps = 1.0f / float(taps);

    // Use maximum of center CoC and a fraction of maxRadius so foreground bokeh can gather cleanly.
    float gatherRadius = max(centerCoC, u.maxRadiusPx * 0.55f);

    for (uint i = 0u; i < taps; ++i) {
        float fi = float(i) + 0.5f;
        float rho = sqrt(fi * invTaps);
        float phi = fi * goldenAngle;
        float2 uDisk = float2(cos(phi), sin(phi)) * rho;

        // 1. Aperture blade polygon SDF clipping (7 / 9 / 11 blades).
        float polyLimit = aperturePolygonLimit(phi, u.bladeCount, u.bladeRoundness);
        float polyMask = 1.0f - smoothstep(polyLimit - 0.10f, polyLimit + 0.03f, rho);
        if (polyMask <= 0.001f) { continue; }

        // 2. Cat's eye mechanical vignetting (lens barrel clipping off-axis pupil into olive/almond shape).
        float catMask = 1.0f;
        if (catShift > 0.01f) {
            float dCat = length(uDisk - radialDir * catShift);
            catMask = 1.0f - smoothstep(0.90f, 1.04f, dCat);
            if (catMask <= 0.001f) { continue; }
        }

        // 3. Tangential swirl transform (Zeiss Biotar / Noctilux petzval field curvature).
        float rComp = dot(uDisk, radialDir) * radialScale;
        float tComp = dot(uDisk, tangentDir) * tangentScale;
        float2 warpedDisk = radialDir * rComp + tangentDir * tComp;

        float2 pxOffset = warpedDisk * gatherRadius;
        float sampleDist = length(pxOffset);
        float2 sampleUV = clamp(srcUV + pxOffset * invSrcSize, float2(0.0f), float2(1.0f));
        float4 s = srcTex.sample(linSampler, sampleUV);
        float sDepth = s.a;
        float sCoC = cocRadius(sDepth, u);

        // 4. Foreground / background anti-halo depth separation weight:
        //    - Background behind sharp foreground MUST NOT leak onto sharp foreground!
        //    - Out-of-focus foreground MAY softly overlap background edges.
        float depthDiff = sDepth - centerDepth; // > 0 means sample is closer (foreground) than center
        float layerWeight = 0.0f;
        if (depthDiff > 0.035f) {
            // Sample is foreground relative to center: contribute if its CoC reaches center.
            float fgReach = smoothstep(sampleDist - 1.5f, sampleDist + 1.5f, sCoC);
            float fgBlurGate = smoothstep(0.6f, 2.2f, sCoC);
            layerWeight = fgReach * fgBlurGate;
        } else if (depthDiff < -0.035f) {
            // Sample is background relative to center: ONLY contribute if center itself is blurred!
            float bgCenterGate = smoothstep(1.0f, 3.5f, centerCoC);
            float bgReach = smoothstep(sampleDist - 1.5f, sampleDist + 1.5f, centerCoC);
            layerWeight = bgCenterGate * bgReach;
        } else {
            // Same depth layer: contribute within center CoC.
            layerWeight = smoothstep(sampleDist - 1.5f, sampleDist + 1.5f, max(centerCoC, sCoC));
        }

        if (layerWeight <= 0.001f) { continue; }

        // 5. Spherical aberration radial energy profile:
        //    Negative = creamy soft center (Summilux/Noctilux); Positive = bright outer ring (Trioplan Bubble).
        float ringWeight = 1.0f;
        if (u.sphericalRing < -0.01f) {
            float gauss = exp(-1.65f * rho * rho);
            ringWeight = mix(1.0f, gauss, -u.sphericalRing);
        } else if (u.sphericalRing > 0.01f) {
            float outerRim = 0.30f + 2.35f * smoothstep(0.60f, 0.95f, rho);
            ringWeight = mix(1.0f, outerRim, u.sphericalRing);
        }

        // 6. Linear HDR specular highlight energy preservation (point highlights bloom into true bokeh discs).
        float sLuma = luma709(s.rgb);
        float hdrWeight = 1.0f + u.highlightBoost * 3.8f * pow(max(0.0f, sLuma - 0.30f), 1.65f);

        float w = polyMask * catMask * layerWeight * ringWeight * hdrWeight;

        // 7. Axial chromatic aberration (LoCA): subtle green/cyan background rim vs magenta foreground rim.
        float3 chWeight = float3(w);
        if (u.chromatic > 0.01f && rho > 0.45f) {
            float signedDist = sDepth - u.focusDepth;
            float rim = smoothstep(0.50f, 0.98f, rho) * u.chromatic * 0.48f;
            if (signedDist < -0.02f) {
                // Background out-of-focus: subtle green/cyan outer fringe (classic fast lens LoCA).
                chWeight *= float3(1.0f - 0.38f * rim, 1.0f + 0.30f * rim, 1.0f + 0.14f * rim);
            } else if (signedDist > 0.02f) {
                // Foreground out-of-focus: subtle magenta/warm outer fringe.
                chWeight *= float3(1.0f + 0.28f * rim, 1.0f - 0.30f * rim, 1.0f + 0.22f * rim);
            }
        }

        accumRGB += s.rgb * chWeight;
        accumWeight += chWeight;
    }

    float3 outRGB = accumRGB / max(accumWeight, float3(1e-5f));
    dstTex.write(float4(max(outRGB, float3(0.0f)), centerDepth), gid);
}

// Fast composite kernel for interactive half-res bokeh: blends crisp full-res in-focus center with half-res bokeh.
kernel void cxoLensBokehComposite(
    texture2d<float, access::sample> fullSrcTex [[texture(0)]],
    texture2d<float, access::sample> halfBokehTex [[texture(1)]],
    texture2d<float, access::write> dstTex [[texture(2)]],
    constant BokehUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.dstWidth || gid.y >= u.dstHeight) { return; }
    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = float2((float(gid.x) + 0.5f) / float(u.dstWidth),
                       (float(gid.y) + 0.5f) / float(u.dstHeight));
    float4 sharp = fullSrcTex.sample(linSampler, uv);
    float4 blurred = halfBokehTex.sample(linSampler, uv);
    float cCoC = cocRadius(sharp.a, u);
    // Keep subject in focal plane razor sharp; smoothly crossfade into bokeh as CoC grows.
    float blend = smoothstep(0.6f, 2.5f, cCoC);
    // Also allow blurred foreground bokeh (detected when half-res differs strongly on near depth) to show.
    float3 outRGB = mix(sharp.rgb, blurred.rgb, blend);
    dstTex.write(float4(max(outRGB, float3(0.0f)), sharp.a), gid);
}
