#include <metal_stdlib>
using namespace metal;

struct IndigoUniforms {
    uint fullW;
    uint fullH;
    int regionMinX;
    int regionMinY;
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
    uint gammaType;     // 0: linear, 2: 1.8, 3: 2.2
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

static inline float applyGammaEncode(float x, uint gammaType) {
    float c = clamp(x, 0.0f, 1.0f);
    if (gammaType == 2) return pow(c, 1.0f / 1.8f);
    if (gammaType == 3) return pow(c, 1.0f / 2.2f);
    return c;
}

static inline float applyGammaDecode(float x, uint gammaType) {
    float c = clamp(x, 0.0f, 1.0f);
    if (gammaType == 2) return pow(c, 1.8f);
    if (gammaType == 3) return pow(c, 2.2f);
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
    float fi = pow(t, u.gmGamma) * float(u.gmPointsN);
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

static inline float3 applyTable(IndigoTableMeta m, device const float* data, float3 rgb) {
    float3 clamped = clamp(rgb, 0.0f, 1.0f);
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
    return color + (rgb - clamped); // Preserve out-of-table headroom for CXO.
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

    float4 src = inTex.read(gid);
    float3 srgbToPP0 = float3(0.5294f, 0.3302f, 0.1405f);
    float3 srgbToPP1 = float3(0.0984f, 0.8734f, 0.0282f);
    float3 srgbToPP2 = float3(0.0169f, 0.1176f, 0.8651f);
    float3 rgb = float3(dot(srgbToPP0, src.rgb), dot(srgbToPP1, src.rgb), dot(srgbToPP2, src.rgb));

    uint fullX = uint(max(0, u.regionMinX + int(gid.x)));
    uint ciY = uint(max(0, u.regionMinY + int(gid.y)));
    uint topDownY = (u.fullH > 0 && ciY < u.fullH) ? (u.fullH - 1 - ciY) : 0;
    float hPos = u.startX + float(fullX) * u.stepX;
    float vPos = u.startY + float(topDownY) * u.stepY;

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

    float3 ppToSRGB0 = float3(2.0338f, -0.7276f, -0.3067f);
    float3 ppToSRGB1 = float3(-0.2288f, 1.2318f, -0.0029f);
    float3 ppToSRGB2 = float3(-0.0086f, -0.1533f, 1.1623f);
    float3 outRGB = float3(dot(ppToSRGB0, rgb), dot(ppToSRGB1, rgb), dot(ppToSRGB2, rgb));
    outTex.write(float4(outRGB, 1.0f), gid);
}
