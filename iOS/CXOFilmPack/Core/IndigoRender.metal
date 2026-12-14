#include <metal_stdlib>
using namespace metal;

struct IndigoUniforms {
    uint fullW;
    uint fullH;
    int outMinX;
    int outMaxY;
    int inMinX;
    int inMaxY;
    float startX;
    float startY;
    float stepX;
    float stepY;
    uint hasGainMap;
    uint gmPointsV;
    uint gmPointsH;
    uint gmPointsN;
    float gmOriginV;
    float gmOriginH;
    float gmSpacingV;
    float gmSpacingH;
    float gmGamma;
    float gmW0;
    float gmW1;
    float gmW2;
    float gmW3;
    float gmW4;
    uint curveCount;
    uint tableCount;
    uint sequential;
};

struct IndigoTableMeta {
    uint divisions;
    uint gammaType;     // 0: linear, 1: sRGB, 2: 1.8, 3: 2.2, 4: Rec.2020
    uint primaries;     // 0: sRGB, 1: AdobeRGB, 2: P3, 3: Rec.2020, 4: ProPhoto
    uint extendsGamut;
    uint hasMask;
    uint dataOffset;
    uint maskOffset;
    uint maskWidth;
    uint maskHeight;
    int maskLeft;
    int maskTop;
    uint maskFullWidth;
    uint maskFullHeight;
};

static inline float3 mul3x3(float3 r0, float3 r1, float3 r2, float3 v) {
    return float3(dot(r0, v), dot(r1, v), dot(r2, v));
}

// Linear ProPhoto RGB (D50) -> Table primaries (Bradford chromatic adaptation to D50)
static inline float3 proPhotoToPrimaries(float3 pp, uint primaries) {
    switch (primaries) {
        case 0: // sRGB (D65)
            return mul3x3(float3( 2.034369f, -0.727635f, -0.306734f),
                          float3(-0.228827f,  1.231753f, -0.002927f),
                          float3(-0.008565f, -0.153273f,  1.161838f), pp);
        case 1: // AdobeRGB (D65)
            return mul3x3(float3( 1.398283f, -0.398283f,  0.000000f),
                          float3( 0.000000f,  1.000000f,  0.000000f),
                          float3( 0.000000f, -0.042938f,  1.042938f), pp);
        case 2: // Display P3 (D65)
            return mul3x3(float3( 1.660491f, -0.587641f, -0.072850f),
                          float3(-0.124550f,  1.132900f, -0.008349f),
                          float3(-0.018151f, -0.100579f,  1.118730f), pp);
        case 3: // Rec.2020 (D65)
            return mul3x3(float3( 1.345787f, -0.255580f, -0.090207f),
                          float3(-0.028259f,  1.028259f,  0.000000f),
                          float3( 0.000000f, -0.025792f,  1.025792f), pp);
        default: // 4: ProPhoto (D50)
            return pp;
    }
}

static inline float3 primariesToProPhoto(float3 c, uint primaries) {
    switch (primaries) {
        case 0: // sRGB (D65)
            return mul3x3(float3( 0.529317f,  0.330092f,  0.140588f),
                          float3( 0.098368f,  0.873465f,  0.028169f),
                          float3( 0.016879f,  0.117663f,  0.865457f), c);
        case 1: // AdobeRGB (D65)
            return mul3x3(float3( 0.715163f,  0.284837f,  0.000000f),
                          float3( 0.000000f,  1.000000f,  0.000000f),
                          float3( 0.000000f,  0.041170f,  0.958830f), c);
        case 2: // Display P3 (D65)
            return mul3x3(float3( 0.627404f,  0.329283f,  0.043313f),
                          float3( 0.069097f,  0.919540f,  0.011362f),
                          float3( 0.016391f,  0.088013f,  0.895595f), c);
        case 3: // Rec.2020 (D65)
            return mul3x3(float3( 0.746915f,  0.187347f,  0.065738f),
                          float3( 0.020534f,  0.979466f,  0.000000f),
                          float3( 0.000516f,  0.024631f,  0.974853f), c);
        default: // 4: ProPhoto (D50)
            return c;
    }
}

static inline float applyGammaEncode(float x, uint gammaType) {
    float c = clamp(x, 0.0f, 1.0f);
    if (gammaType == 1) {
        return c <= 0.0031308f ? (12.92f * c) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);
    }
    if (gammaType == 2) return c > 0.0f ? pow(c, 1.0f / 1.8f) : 0.0f;
    if (gammaType == 3) return c > 0.0f ? pow(c, 1.0f / 2.2f) : 0.0f;
    if (gammaType == 4) {
        const float alpha = 1.0992968f;
        const float beta = 0.018053969f;
        return c < beta ? (4.5f * c) : (alpha * pow(c, 0.45f) - (alpha - 1.0f));
    }
    return c;
}

static inline float applyGammaDecode(float x, uint gammaType) {
    float c = clamp(x, 0.0f, 1.0f);
    if (gammaType == 1) {
        return c <= 0.04045f ? (c / 12.92f) : pow((c + 0.055f) / 1.055f, 2.4f);
    }
    if (gammaType == 2) return c > 0.0f ? pow(c, 1.8f) : 0.0f;
    if (gammaType == 3) return c > 0.0f ? pow(c, 2.2f) : 0.0f;
    if (gammaType == 4) {
        const float alpha = 1.0992968f;
        const float beta = 0.018053969f;
        return c < (4.5f * beta) ? (c / 4.5f) : pow((c + (alpha - 1.0f)) / alpha, 1.0f / 0.45f);
    }
    return c;
}

static inline float applyToneCurve(device const float* curve, uint count, float v) {
    if (count < 4) return v;
    float x = clamp(v, 0.0f, 1.0f);
    uint i = 0;
    while (i + 3 < count && curve[i + 2] < x) {
        i += 2;
    }
    if (i + 3 >= count) return curve[count - 1];
    float x0 = curve[i], y0 = curve[i + 1], x1 = curve[i + 2], y1 = curve[i + 3];
    return x1 > x0 ? y0 + (y1 - y0) * (x - x0) / (x1 - x0) : y1;
}

static inline float gainSample(device const float* gains, uint pointsH, uint n, uint vi, uint hi, uint i0, uint i1, float ft) {
    uint base = (vi * pointsH + hi) * n;
    float a = gains[base + i0], c = gains[base + i1];
    return a + (c - a) * ft;
}

static inline float gainAt(constant IndigoUniforms& u, device const float* gains, float v, float h, float3 rgb) {
    float t = u.gmW0 * rgb.x + u.gmW1 * rgb.y + u.gmW2 * rgb.z
            + u.gmW3 * min(rgb.x, min(rgb.y, rgb.z))
            + u.gmW4 * max(rgb.x, max(rgb.y, rgb.z));
    t = clamp(t, 0.0f, 1.0f);
    float fi = (u.gmPointsN > 1 && t > 0.0f) ? pow(t, u.gmGamma) * float(u.gmPointsN - 1) : 0.0f;
    uint i0 = min(uint(fi), u.gmPointsN - 1);
    uint i1 = min(i0 + 1, u.gmPointsN - 1);
    float ft = fi - float(i0);

    float vv = clamp((v - u.gmOriginV) / u.gmSpacingV, 0.0f, float(u.gmPointsV - 1));
    float hh = clamp((h - u.gmOriginH) / u.gmSpacingH, 0.0f, float(u.gmPointsH - 1));
    uint v0 = uint(vv), h0 = uint(hh);
    uint v1 = min(v0 + 1, u.gmPointsV - 1);
    uint h1 = min(h0 + 1, u.gmPointsH - 1);
    float fv = vv - float(v0), fh = hh - float(h0);
    uint n = u.gmPointsN;

    float top = mix(gainSample(gains, u.gmPointsH, n, v0, h0, i0, i1, ft),
                    gainSample(gains, u.gmPointsH, n, v0, h1, i0, i1, ft), fh);
    float bot = mix(gainSample(gains, u.gmPointsH, n, v1, h0, i0, i1, ft),
                    gainSample(gains, u.gmPointsH, n, v1, h1, i0, i1, ft), fh);
    return mix(top, bot, fv);
}

static inline float maskSample(IndigoTableMeta m, device const float* masks, int col, int row) {
    if (col < 0 || row < 0 || col >= int(m.maskWidth) || row >= int(m.maskHeight)) return 0.0f;
    return masks[m.maskOffset + uint(row) * m.maskWidth + uint(col)];
}

static inline float maskWeight(IndigoTableMeta m, device const float* masks, float v, float h) {
    if (m.hasMask == 0) return 0.0f;
    float x = h * float(m.maskFullWidth) - float(m.maskLeft) - 0.5f;
    float y = v * float(m.maskFullHeight) - float(m.maskTop) - 0.5f;
    int x0 = int(floor(x)), y0 = int(floor(y));
    float dx = x - float(x0), dy = y - float(y0);

    float top = mix(maskSample(m, masks, x0, y0), maskSample(m, masks, x0 + 1, y0), dx);
    float bot = mix(maskSample(m, masks, x0, y0 + 1), maskSample(m, masks, x0 + 1, y0 + 1), dx);
    return mix(top, bot, dy);
}

static inline float3 readTableRGB(IndigoTableMeta m, device const float* data, uint d, uint r, uint g, uint b) {
    uint idx = m.dataOffset + ((r * d + g) * d + b) * 3;
    return float3(data[idx], data[idx + 1], data[idx + 2]);
}

static inline float3 applyTable(IndigoTableMeta m, device const float* data, float3 ppRgb) {
    float3 inSpace = proPhotoToPrimaries(ppRgb, m.primaries);
    float3 clamped = clamp(inSpace, 0.0f, 1.0f);
    float er = applyGammaEncode(clamped.x, m.gammaType);
    float eg = applyGammaEncode(clamped.y, m.gammaType);
    float eb = applyGammaEncode(clamped.z, m.gammaType);

    uint d = m.divisions;
    float fr = clamp(er, 0.0f, 1.0f) * float(d - 1);
    float fg = clamp(eg, 0.0f, 1.0f) * float(d - 1);
    float fb = clamp(eb, 0.0f, 1.0f) * float(d - 1);
    uint r0 = min(uint(fr), d - 2);
    uint g0 = min(uint(fg), d - 2);
    uint b0 = min(uint(fb), d - 2);
    uint r1 = r0 + 1;
    uint g1 = g0 + 1;
    uint b1 = b0 + 1;
    float dr = fr - float(r0), dg = fg - float(g0), db = fb - float(b0);

    // 4 点四面体插值（替代 8 点三线性循环，采样减半且渐变更平滑）
    float3 c000 = readTableRGB(m, data, d, r0, g0, b0);
    float3 c111 = readTableRGB(m, data, d, r1, g1, b1);
    float3 out;
    if (dr >= dg) {
        if (dg >= db) {
            float3 c100 = readTableRGB(m, data, d, r1, g0, b0);
            float3 c110 = readTableRGB(m, data, d, r1, g1, b0);
            out = c000 + dr * (c100 - c000) + dg * (c110 - c100) + db * (c111 - c110);
        } else if (dr >= db) {
            float3 c100 = readTableRGB(m, data, d, r1, g0, b0);
            float3 c101 = readTableRGB(m, data, d, r1, g0, b1);
            out = c000 + dr * (c100 - c000) + db * (c101 - c100) + dg * (c111 - c101);
        } else {
            float3 c001 = readTableRGB(m, data, d, r0, g0, b1);
            float3 c101 = readTableRGB(m, data, d, r1, g0, b1);
            out = c000 + db * (c001 - c000) + dr * (c101 - c001) + dg * (c111 - c101);
        }
    } else {
        if (db > dg) {
            float3 c001 = readTableRGB(m, data, d, r0, g0, b1);
            float3 c011 = readTableRGB(m, data, d, r0, g1, b1);
            out = c000 + db * (c001 - c000) + dg * (c011 - c001) + dr * (c111 - c011);
        } else if (db > dr) {
            float3 c010 = readTableRGB(m, data, d, r0, g1, b0);
            float3 c011 = readTableRGB(m, data, d, r0, g1, b1);
            out = c000 + dg * (c010 - c000) + db * (c011 - c010) + dr * (c111 - c011);
        } else {
            float3 c010 = readTableRGB(m, data, d, r0, g1, b0);
            float3 c110 = readTableRGB(m, data, d, r1, g1, b0);
            out = c000 + dg * (c010 - c000) + dr * (c110 - c010) + db * (c111 - c110);
        }
    }

    float3 color = float3(applyGammaDecode(out.x, m.gammaType),
                          applyGammaDecode(out.y, m.gammaType),
                          applyGammaDecode(out.z, m.gammaType));
    float3 outSpace = color + (inSpace - clamped); // Preserve out-of-table headroom for CXO.
    return primariesToProPhoto(outSpace, m.primaries);
}

kernel void indigoProcess(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant IndigoUniforms& u [[buffer(0)]],
    device const float* gains [[buffer(1)]],
    device const float* curve [[buffer(2)]],
    device const IndigoTableMeta* tables [[buffer(3)]],
    device const float* tableData [[buffer(4)]],
    device const float* maskData [[buffer(5)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;

    // CIImageProcessorKernel textures are top-down within their respective Core Image regions
    // (gid.y == 0 is region.maxY - 1). Offset into inTex when input.region differs from output.region.
    int fullX = u.outMinX + int(gid.x);
    int topDownY = int(u.fullH) - u.outMaxY + int(gid.y);
    int inX = clamp(fullX - u.inMinX, 0, int(inTex.get_width()) - 1);
    int inY = clamp((u.inMaxY - u.outMaxY) + int(gid.y), 0, int(inTex.get_height()) - 1);
    float4 src = inTex.read(uint2(uint(inX), uint(inY)));

    float3 rgb = primariesToProPhoto(src.rgb, 0);

    float hPos = u.startX + float(max(0, fullX)) * u.stepX;
    float vPos = u.startY + float(max(0, topDownY)) * u.stepY;

    if (u.hasGainMap != 0) {
        rgb *= gainAt(u, gains, vPos, hPos, rgb);
    }

    if (u.curveCount >= 4) {
        rgb = float3(applyToneCurve(curve, u.curveCount, rgb.x),
                     applyToneCurve(curve, u.curveCount, rgb.y),
                     applyToneCurve(curve, u.curveCount, rgb.z));
    }

    if (u.tableCount > 0) {
        if (u.sequential != 0) {
            float maskedSum = 0.0f;
            for (uint i = 0; i < u.tableCount; i++) {
                if (tables[i].hasMask != 0) maskedSum += maskWeight(tables[i], maskData, vPos, hPos);
            }
            float bgW = max(0.0f, 1.0f - maskedSum);
            for (uint i = 0; i < u.tableCount; i++) {
                float w = tables[i].hasMask != 0 ? maskWeight(tables[i], maskData, vPos, hPos) : bgW;
                if (w > 0.0f) {
                    rgb += w * (applyTable(tables[i], tableData, rgb) - rgb);
                }
            }
        } else {
            float3 sum = float3(0.0f);
            float wSum = 0.0f;
            int bgIdx = -1;
            for (uint i = 0; i < u.tableCount; i++) {
                if (tables[i].hasMask != 0) {
                    float w = maskWeight(tables[i], maskData, vPos, hPos);
                    if (w > 0.0f) {
                        sum += w * applyTable(tables[i], tableData, rgb);
                        wSum += w;
                    }
                } else {
                    bgIdx = int(i);
                }
            }
            float bgW = max(0.0f, 1.0f - wSum);
            if (bgW > 0.0f) {
                float3 bgCol = bgIdx >= 0 ? applyTable(tables[bgIdx], tableData, rgb) : rgb;
                sum += bgW * bgCol;
            }
            rgb = sum / max(1.0f, wSum);
        }
    }

    float3 outRGB = proPhotoToPrimaries(rgb, 0);
    outTex.write(float4(outRGB, 1.0f), gid);
}
