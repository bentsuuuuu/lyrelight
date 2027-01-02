#include <metal_stdlib>
using namespace metal;

struct GlowUniforms {
    float4 viewportAndTime;
    float4 audioAndShape;
    float4 notchParams;
    float4 modeParams;
    float4 colorA;
    float4 colorB;
};

struct VertexOut {
    float4 position [[position]];
};

vertex VertexOut vertexBorderFrame(uint vid [[vertex_id]], constant GlowUniforms &u [[buffer(0)]]) {
    float W = max(u.viewportAndTime.x, 1.0);
    float H = max(u.viewportAndTime.y, 1.0);
    float notchH = u.notchParams.y;
    float margin = max(u.modeParams.w, 64.0);
    float sideBand = min(margin, min(W * 0.5, H * 0.5));
    float topBand = min(margin + notchH, H - sideBand);
    float botY = H - sideBand;
    uint quadIdx = vid / 6;
    uint cornerIdx = vid % 6;
    float x0, y0, x1, y1;
    if (quadIdx == 0) { x0 = 0.0; y0 = 0.0; x1 = W; y1 = topBand; }
    else if (quadIdx == 1) { x0 = 0.0; y0 = botY; x1 = W; y1 = H; }
    else if (quadIdx == 2) { x0 = 0.0; y0 = topBand; x1 = sideBand; y1 = botY; }
    else { x0 = W - sideBand; y0 = topBand; x1 = W; y1 = botY; }
    float2 pt;
    switch (cornerIdx) {
        case 0: pt = float2(x0, y0); break;
        case 1: pt = float2(x1, y0); break;
        case 2: pt = float2(x0, y1); break;
        case 3: pt = float2(x1, y0); break;
        case 4: pt = float2(x1, y1); break;
        default: pt = float2(x0, y1); break;
    }
    VertexOut out;
    out.position = float4((pt.x / W) * 2.0 - 1.0, 1.0 - (pt.y / H) * 2.0, 0.0, 1.0);
    return out;
}

static inline float sdRoundedBox(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float sminPoly(float a, float b, float k) {
    if (k <= 0.001) { return min(a, b); }
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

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
    p0 *= norm.x; p1 *= norm.y; p2 *= norm.z; p3 *= norm.w;
    float4 m = max(0.5 - float4(dot(x0, x0), dot(x1, x1), dot(x2, x2), dot(x3, x3)), 0.0);
    m = m * m;
    return 105.0 * dot(m * m, float4(dot(p0, x0), dot(p1, x1), dot(p2, x2), dot(p3, x3)));
}

struct EdgeSample {
    float distEdge;
    float distSoft;
    float notchMask;
};

static inline EdgeSample sampleDisplayEdge(float2 pt, constant GlowUniforms &u) {
    float2 size = u.viewportAndTime.xy;
    float cornerR = u.audioAndShape.w;
    float2 halfSize = size * 0.5;
    float dOuter = sdRoundedBox(pt - halfSize, halfSize, cornerR);
    float distBezel = max(0.0, -dOuter);
    float dHoriz = max(0.0, min(pt.x, size.x - pt.x));
    float dVert = max(0.0, min(pt.y, size.y - pt.y));
    float distSoftBase = max(0.0, sminPoly(dHoriz, dVert, 52.0));
    EdgeSample res;
    float notchW = u.notchParams.x;
    float notchH = u.notchParams.y;
    if (notchW > 1.0 && notchH > 1.0) {
        float2 notchCenter = float2(halfSize.x, 0.0);
        float2 notchHalf = float2(notchW * 0.5, notchH);
        float dNotch = sdRoundedBox(pt - notchCenter, notchHalf, u.notchParams.z);
        res.distEdge = max(0.0, sminPoly(distBezel, max(0.0, dNotch), u.notchParams.w));
        res.distSoft = max(0.0, sminPoly(distSoftBase, max(0.0, dNotch), u.notchParams.w + 10.0));
        res.notchMask = smoothstep(-0.75, 1.25, dNotch);
    } else {
        res.distEdge = distBezel;
        res.distSoft = distSoftBase;
        res.notchMask = 1.0;
    }
    return res;
}

static inline float perimeterCoord(float2 pt, float2 size) {
    float w = size.x;
    float h = size.y;
    if (pt.y < 8.0) { return pt.x; }
    if (pt.x > w - 8.0) { return w + pt.y; }
    if (pt.y > h - 8.0) { return w + h + (w - pt.x); }
    return w + h + w + (h - pt.y);
}

fragment half4 fragmentGlow(VertexOut in [[stage_in]], constant GlowUniforms &u [[buffer(0)]]) {
    float scale = max(u.viewportAndTime.z, 0.1);
    float2 pt = in.position.xy / scale;
    float2 size = u.viewportAndTime.xy;
    float time = u.viewportAndTime.w;
    float beat = clamp(u.audioAndShape.x, 0.0, 1.0);
    float loudness = clamp(u.audioAndShape.y, 0.0, 1.0);
    float intensity = max(u.audioAndShape.z, 0.0);
    int styleId = int(round(u.modeParams.x));
    float thickness = max(u.modeParams.z, 0.25);
    bool singleColor = u.modeParams.y > 0.5;
    EdgeSample edge = sampleDisplayEdge(pt, u);
    float maxReach = 168.0 * thickness;
    if (edge.distSoft > maxReach && edge.distEdge > maxReach) {
        return half4(0.0);
    }

    float3 colorA = u.colorA.rgb;
    float3 colorB = singleColor ? u.colorA.rgb : u.colorB.rgb;
    float2 centered = (pt - size * 0.5) / max(size * 0.5, float2(1.0));
    float angle = atan2(centered.y, centered.x);
    float3 base = mix(colorA, colorB, 0.5 + 0.5 * cos(angle));

    float3 rgb = base;
    float alpha = 0.0;
    float dSoft = edge.distSoft;
    float dRim = edge.distEdge;

    if (styleId == 4) {
        float rim = exp(-dRim / max(4.0 * thickness, 1.0));
        float mid = exp(-dSoft / max(18.0 * thickness, 1.0));
        alpha = clamp((rim * 0.55 + mid * 0.28) * intensity * edge.notchMask, 0.0, 0.9);
        rgb = base;
    } else if (styleId == 1) {
        float peri = 2.0 * (size.x + size.y);
        float coord = perimeterCoord(pt, size);
        float speed = 0.18 + 0.55 * beat;
        float head = fract(time * speed);
        float dist = abs(fract(coord / peri - head + 0.5) - 0.5) * peri;
        float trace = exp(-dist / (28.0 + 40.0 * beat));
        float rim = exp(-dRim / max((3.0 + 4.0 * beat) * thickness, 1.0));
        alpha = clamp((rim * 0.35 + trace * rim * 1.1) * intensity * edge.notchMask, 0.0, 0.95);
        rgb = mix(base, float3(1.0), 0.35 * trace);
    } else if (styleId == 2) {
        float breath = beat;
        float rim = exp(-dRim / max((4.0 + 2.0 * breath) * thickness, 1.0));
        float bloom = exp(-dSoft / max((16.0 + 14.0 * breath) * thickness, 1.0));
        alpha = clamp((rim * 0.5 + bloom * 0.32) * intensity * (0.45 + 0.55 * breath) * edge.notchMask, 0.0, 0.9);
        rgb = base;
    } else if (styleId == 3) {
        float minDim = max(min(size.x, size.y), 1.0);
        float2 sp = pt / minDim;
        float t = time * (0.16 + 0.24 * loudness);
        float n1 = snoise3D(float3(sp * 2.1 + float2(t * 0.45, -t * 0.25), t * 0.35));
        float n2 = snoise3D(float3(sp * 4.2 + float2(n1 * 0.62 - t * 0.50, n1 * 0.52 + t * 0.32), t * 0.58 + 13.7));
        float n3 = snoise3D(float3(sp * 8.5 + float2(n2 * 0.40 + t * 0.38, -n2 * 0.34 - t * 0.42), t * 0.90 + 29.3));
        float fbm = 0.55 * n1 + 0.30 * n2 + 0.15 * n3;
        float curtain = smoothstep(-0.45, 0.75, fbm);
        float reach = (16.0 + 34.0 * loudness + 10.0 * beat) * thickness * (0.55 + 0.85 * curtain);
        float rim = exp(-dRim / max((4.0 + 4.0 * loudness) * thickness, 1.0));
        float body = exp(-dSoft / max(reach, 4.0));
        float energy = (0.28 + 0.62 * loudness + 0.14 * beat) * intensity;
        alpha = clamp((rim * 0.68 + body * 0.42) * energy * edge.notchMask, 0.0, 0.94);
        rgb = mix(colorA, colorB, clamp(0.5 + 0.42 * n1, 0.0, 1.0));
    } else {
        float rimWidth = (3.5 + 3.8 * beat) * thickness;
        float midWidth = (13.0 + 18.0 * beat + 6.0 * loudness) * thickness;
        float bloomWidth = (22.0 + 20.0 * beat + 8.0 * loudness) * thickness;
        float rim = exp(-dRim / max(rimWidth, 1.0));
        float mid = exp(-dSoft / max(midWidth, 1.0));
        float bloom = exp(-dSoft / max(bloomWidth, 1.0));
        float energy = (0.34 + 0.66 * beat + 0.14 * loudness) * intensity;
        alpha = clamp((rim * 0.78 + mid * 0.48 + bloom * 0.20) * energy * edge.notchMask, 0.0, 0.96);
        rgb = mix(base, float3(1.0, 0.96, 1.0), 0.35 * rim * beat);
    }

    float fadeOut = 1.0 - smoothstep(maxReach * 0.50, maxReach, dSoft);
    alpha *= fadeOut;
    if (alpha <= 0.0005) {
        return half4(0.0);
    }
    return half4(half3(rgb * alpha), half(alpha));
}
