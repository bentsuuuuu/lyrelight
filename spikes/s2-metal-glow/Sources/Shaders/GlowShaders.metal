#include <metal_stdlib>
using namespace metal;

struct GlowUniforms {
    // xy = viewport size in points, z = backingScaleFactor, w = time (seconds)
    float4 viewportAndTime;
    // x = beatEnvelope [0..1], y = loudness [0..1], z = intensity, w = cornerRadius (pts)
    float4 audioAndShape;
    // x = notchWidth (pts), y = notchHeight (pts), z = notchCornerRadius (pts), w = notchFillet (pts)
    float4 notchParams;
    // x = styleId (0=G1 Pulse, 1=G8 Aurora, 2=G1 Static), y = showNotchPill (0/1), z = thicknessScale, w = borderMarginPts
    float4 modeParams;
    // Palette colors (sRGB)
    float4 colorA;
    float4 colorB;
    float4 colorC;
};

struct VertexOut {
    float4 position [[position]];
};

// Fullscreen triangle (3 vertices, no vertex buffer).
vertex VertexOut vertexFullscreen(uint vid [[vertex_id]]) {
    float2 pos[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    return out;
}

// Non-overlapping 4-strip hollow border frame (24 vertices = 8 triangles, no vertex buffer).
// Covers the outer perimeter + top notch region so Apple TBDR skips interior tiles completely.
vertex VertexOut vertexBorderFrame(
    uint vid [[vertex_id]],
    constant GlowUniforms &u [[buffer(0)]]
) {
    float W = max(u.viewportAndTime.x, 1.0);
    float H = max(u.viewportAndTime.y, 1.0);
    float notchH = u.notchParams.y;
    float margin = max(u.modeParams.w, 64.0);

    float sideBand = min(margin, min(W * 0.5, H * 0.5));
    float topBand = min(margin + notchH, H - sideBand);
    float botY = H - sideBand;

    // 4 axis-aligned non-overlapping quads in top-left-origin points:
    // 0: Top    [0, W] x [0, topBand]
    // 1: Bottom [0, W] x [botY, H]
    // 2: Left   [0, sideBand] x [topBand, botY]
    // 3: Right  [W - sideBand, W] x [topBand, botY]
    uint quadIdx = vid / 6;
    uint cornerIdx = vid % 6;

    float x0, y0, x1, y1;
    if (quadIdx == 0) {
        x0 = 0.0; y0 = 0.0; x1 = W; y1 = topBand;
    } else if (quadIdx == 1) {
        x0 = 0.0; y0 = botY; x1 = W; y1 = H;
    } else if (quadIdx == 2) {
        x0 = 0.0; y0 = topBand; x1 = sideBand; y1 = botY;
    } else {
        x0 = W - sideBand; y0 = topBand; x1 = W; y1 = botY;
    }

    // Two triangles per quad: (0,0)-(1,0)-(0,1) and (1,0)-(1,1)-(0,1)
    float2 pt;
    switch (cornerIdx) {
        case 0: pt = float2(x0, y0); break;
        case 1: pt = float2(x1, y0); break;
        case 2: pt = float2(x0, y1); break;
        case 3: pt = float2(x1, y0); break;
        case 4: pt = float2(x1, y1); break;
        default: pt = float2(x0, y1); break;
    }

    float2 ndc = float2(
        (pt.x / W) * 2.0 - 1.0,
        1.0 - (pt.y / H) * 2.0
    );

    VertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    return out;
}

// MARK: - SDF Helpers

static inline float sdRoundedBox(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float sminPoly(float a, float b, float k) {
    if (k <= 0.001) {
        return min(a, b);
    }
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

// Tiny screen-space triangular hash dither to prevent 8-bit banding in soft glow falloff.
static inline float ditherHash(float2 px) {
    float3 p3 = fract(float3(px.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    float n = fract((p3.x + p3.y) * p3.z);
    return (n - 0.5) / 255.0;
}

// MARK: - 3D Simplex Noise (Ashima / Gustavson) for G8 Aurora

static inline float4 mod289(float4 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static inline float3 mod289(float3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static inline float4 permute(float4 x) { return mod289(((x * 34.0) + 10.0) * x); }
static inline float4 taylorInvSqrt(float4 r) { return 1.79284291400159 - 0.85373472095314 * r; }

static float snoise3D(float3 v) {
    const float2 C = float2(1.0 / 6.0, 1.0 / 3.0);
    const float4 D = float4(0.0, 0.5, 1.0, 2.0);

    float3 i = floor(v + dot(v, C.yyy));
    float3 x0 = v - i + dot(i, C.xxx);

    float3 g = step(x0.yzx, x0.xyz);
    float3 l = 1.0 - g;
    float3 i1 = min(g.xyz, l.zxy);
    float3 i2 = max(g.xyz, l.zxy);

    float3 x1 = x0 - i1 + C.xxx;
    float3 x2 = x0 - i2 + C.yyy;
    float3 x3 = x0 - D.yyy;

    i = mod289(i);
    float4 p = permute(permute(permute(
        i.z + float4(0.0, i1.z, i2.z, 1.0))
        + i.y + float4(0.0, i1.y, i2.y, 1.0))
        + i.x + float4(0.0, i1.x, i2.x, 1.0));

    float n_ = 0.142857142857;
    float3 ns = n_ * D.wyz - D.xzx;

    float4 j = p - 49.0 * floor(p * ns.z * ns.z);
    float4 x_ = floor(j * ns.z);
    float4 y_ = floor(j - 7.0 * x_);

    float4 x = x_ * ns.x + ns.yyyy;
    float4 y = y_ * ns.x + ns.yyyy;
    float4 h = 1.0 - abs(x) - abs(y);

    float4 b0 = float4(x.xy, y.xy);
    float4 b1 = float4(x.zw, y.zw);

    float4 s0 = floor(b0) * 2.0 + 1.0;
    float4 s1 = floor(b1) * 2.0 + 1.0;
    float4 sh = -step(h, float4(0.0));

    float4 a0 = b0.xzyw + s0.xzyw * sh.xxyy;
    float4 a1 = b1.xzyw + s1.xzyw * sh.zzww;

    float3 p0 = float3(a0.xy, h.x);
    float3 p1 = float3(a0.zw, h.y);
    float3 p2 = float3(a1.xy, h.z);
    float3 p3 = float3(a1.zw, h.w);

    float4 norm = taylorInvSqrt(float4(dot(p0, p0), dot(p1, p1), dot(p2, p2), dot(p3, p3)));
    p0 *= norm.x;
    p1 *= norm.y;
    p2 *= norm.z;
    p3 *= norm.w;

    float4 m = max(0.5 - float4(dot(x0, x0), dot(x1, x1), dot(x2, x2), dot(x3, x3)), 0.0);
    m = m * m;
    return 105.0 * dot(m * m, float4(dot(p0, x0), dot(p1, x1), dot(p2, x2), dot(p3, x3)));
}

// MARK: - Edge Distance with Mocked / Real Notch Safe Area

struct EdgeSample {
    float distEdge;
    float distSoft;
    float notchMask;
    float dNotch;
};

static inline EdgeSample sampleDisplayEdge(float2 pt, constant GlowUniforms &u) {
    float2 size = u.viewportAndTime.xy;
    float cornerR = u.audioAndShape.w;
    float2 halfSize = size * 0.5;

    float dOuter = sdRoundedBox(pt - halfSize, halfSize, cornerR);
    float distBezel = max(0.0, -dOuter);

    // Smoothly rounded interior distance field prevents 45-degree corner miter creases in wide bloom.
    float dHoriz = max(0.0, min(pt.x, size.x - pt.x));
    float dVert = max(0.0, min(pt.y, size.y - pt.y));
    float distSoftBase = max(0.0, sminPoly(dHoriz, dVert, 52.0));

    float notchW = u.notchParams.x;
    float notchH = u.notchParams.y;
    float notchR = u.notchParams.z;
    float notchFillet = u.notchParams.w;

    EdgeSample res;
    if (notchW > 1.0 && notchH > 1.0) {
        // Notch protrudes downward from top-center (y = 0..notchH).
        float2 notchCenter = float2(halfSize.x, 0.0);
        float2 notchHalf = float2(notchW * 0.5, notchH);
        float dNotch = sdRoundedBox(pt - notchCenter, notchHalf, notchR);

        // Smooth union of outer bezel boundary and notch wall boundary.
        res.distEdge = max(0.0, sminPoly(distBezel, max(0.0, dNotch), notchFillet));
        res.distSoft = max(0.0, sminPoly(distSoftBase, max(0.0, dNotch), notchFillet + 10.0));
        res.notchMask = smoothstep(-0.75, 1.25, dNotch);
        res.dNotch = dNotch;
    } else {
        res.distEdge = distBezel;
        res.distSoft = distSoftBase;
        res.notchMask = 1.0;
        res.dNotch = 1e5;
    }
    return res;
}

// MARK: - Fragment Shader (G1 Pulse, G8 Aurora, G1 Static)

fragment half4 fragmentGlow(
    VertexOut in [[stage_in]],
    constant GlowUniforms &u [[buffer(0)]]
) {
    float scale = max(u.viewportAndTime.z, 0.1);
    float2 pt = in.position.xy / scale;
    float2 size = u.viewportAndTime.xy;
    float time = u.viewportAndTime.w;

    float beat = clamp(u.audioAndShape.x, 0.0, 1.0);
    float loudness = clamp(u.audioAndShape.y, 0.0, 1.0);
    float intensity = max(u.audioAndShape.z, 0.0);
    int styleId = int(round(u.modeParams.x));
    bool showNotchPill = u.modeParams.y > 0.5;
    float thicknessScale = max(u.modeParams.z, 0.25);

    EdgeSample edge = sampleDisplayEdge(pt, u);

    // Optional mocked hardware notch visualization pill (for HITL review on non-notched displays).
    if (showNotchPill && edge.dNotch < 1.5 && u.notchParams.x > 1.0 && u.notchParams.y > 1.0) {
        float pillAlpha = smoothstep(1.0, -0.75, edge.dNotch) * 0.92;
        float rimLine = exp(-abs(edge.dNotch) * 1.6) * 0.35;
        float3 pillCol = float3(0.04, 0.04, 0.06) + float3(0.55, 0.65, 0.85) * rimLine;
        return half4(half3(pillCol * pillAlpha), half(pillAlpha));
    }

    // Early out for interior pixels beyond maximum glow reach.
    float maxReach = (styleId == 1 ? 175.0 : 160.0) * thicknessScale;
    if (edge.distSoft > maxReach && edge.distEdge > maxReach) {
        return half4(0.0);
    }

    // Normalized angular gradient around perimeter (continuous via cos/sin).
    float2 centered = (pt - size * 0.5) / max(size * 0.5, float2(1.0));
    float angle = atan2(centered.y, centered.x);

    float3 rgb = float3(0.0);
    float alpha = 0.0;

    if (styleId == 0 || styleId == 2) {
        // G1 Pulse (default) and G1 Static (Reduce Motion, NFR-AX-01).
        float activeBeat = (styleId == 2) ? 0.28 : beat;
        float activeLoud = (styleId == 2) ? 0.45 : loudness;
        float phase = (styleId == 2) ? 0.0 : time * 0.35;

        float rimWidth = (3.5 + 3.8 * activeBeat) * thicknessScale;
        float midWidth = (13.0 + 18.0 * activeBeat + 6.0 * activeLoud) * thicknessScale;
        float bloomWidth = (22.0 + 20.0 * activeBeat + 8.0 * activeLoud) * thicknessScale;

        float dRim = edge.distEdge;
        float dSoft = edge.distSoft;
        float rim = exp(-dRim / max(rimWidth, 1.0));
        float mid = exp(-dSoft / max(midWidth, 1.0));
        float bloom = exp(-dSoft / max(bloomWidth, 1.0));

        // Smooth angular 3-stop palette blend (no seam at +-pi).
        float w1 = 0.5 + 0.5 * cos(angle + phase);
        float w2 = 0.5 + 0.5 * sin(angle * 1.0 - phase * 0.7);
        float3 baseColor = mix(u.colorA.rgb, u.colorB.rgb, w1);
        baseColor = mix(baseColor, u.colorC.rgb, w2 * 0.48);

        // Hot luminous core right along the screen bezel on kicks.
        float3 coreTint = mix(baseColor, float3(1.0, 0.96, 1.0), 0.45 * rim * (0.4 + 0.6 * activeBeat));

        float energy = (0.34 + 0.66 * activeBeat + 0.14 * activeLoud) * intensity;
        float glow = (rim * 0.78 + mid * 0.48 + bloom * 0.20) * energy;

        // Wide, gentle tail fade well past the core glow so there is zero visible box edge on dark scenes.
        float fadeOut = 1.0 - smoothstep(maxReach * 0.50, maxReach, dSoft);
        alpha = clamp(glow * fadeOut * edge.notchMask, 0.0, 0.96);
        rgb = coreTint * (0.95 + 0.35 * rim);
    } else {
        // G8 Aurora: 3-octave domain-warped 3D simplex noise field along screen edge, driven by loudness.
        float minDim = max(min(size.x, size.y), 1.0);
        float2 sp = pt / minDim;

        float flowSpeed = 0.16 + 0.24 * loudness;
        float t = time * flowSpeed;

        // 3 octaves of authentic 3D simplex noise (seamless across all 4 edges).
        float n1 = snoise3D(float3(sp * 2.1 + float2(t * 0.45, -t * 0.25), t * 0.35));
        float n2 = snoise3D(float3(sp * 4.2 + float2(n1 * 0.62 - t * 0.50, n1 * 0.52 + t * 0.32), t * 0.58 + 13.7));
        float n3 = snoise3D(float3(sp * 8.5 + float2(n2 * 0.40 + t * 0.38, -n2 * 0.34 - t * 0.42), t * 0.90 + 29.3));

        float fbm = 0.55 * n1 + 0.30 * n2 + 0.15 * n3;
        float curtain = smoothstep(-0.45, 0.75, fbm);
        float ribbonCrest = pow(clamp(0.5 + 0.5 * sin(fbm * 4.0 + time * 0.5), 0.0, 1.0), 2.0);

        // Loudness drives silky curtain reach and luminance; beat adds subtle shimmer.
        float reach = (16.0 + 34.0 * loudness + 10.0 * beat) * thicknessScale * (0.55 + 0.85 * curtain);
        float dRim = edge.distEdge;
        float dSoft = edge.distSoft;

        float rim = exp(-dRim / max((4.0 + 4.0 * loudness) * thicknessScale, 1.0));
        float auroraBody = exp(-dSoft / max(reach, 4.0));
        float mist = exp(-dSoft / max(reach * 1.25, 8.0));

        // Spectral aurora gradient: emerald-teal core -> polar cyan ribbons -> wispy violet outer tips.
        float distNorm = clamp(dSoft / max(reach * 1.35, 12.0), 0.0, 1.0);
        float waveShift = clamp(0.5 + 0.42 * n1 + 0.18 * n2, 0.0, 1.0);
        float3 auroraColor = mix(u.colorA.rgb, u.colorB.rgb, clamp(waveShift * 0.75 + distNorm * 0.35, 0.0, 1.0));
        float violetWeight = smoothstep(0.28, 0.95, distNorm * 0.75 + (0.5 + 0.5 * n2) * 0.45);
        auroraColor = mix(auroraColor, u.colorC.rgb, violetWeight * 0.68);
        auroraColor = mix(auroraColor, float3(0.86, 1.0, 0.96), 0.38 * rim * (0.45 + 0.55 * ribbonCrest));

        float energy = (0.28 + 0.62 * loudness + 0.14 * beat) * intensity;
        float glow = (rim * 0.68 + auroraBody * (0.36 + 0.34 * ribbonCrest) + mist * 0.14 * curtain) * energy;

        float fadeOut = 1.0 - smoothstep(maxReach * 0.50, maxReach, dSoft);
        alpha = clamp(glow * fadeOut * edge.notchMask, 0.0, 0.94);
        rgb = auroraColor * (0.95 + 0.35 * ribbonCrest);
    }

    // Apply subtle dither and output premultiplied alpha for clean macOS compositing.
    float dith = ditherHash(in.position.xy);
    alpha = clamp(alpha + dith, 0.0, 1.0);
    if (alpha <= 0.0005) {
        return half4(0.0);
    }

    float3 premul = clamp(rgb, 0.0, 1.5) * alpha;
    return half4(half3(premul), half(alpha));
}
