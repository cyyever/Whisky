//
//  WinePourShader.metal
//  Flagon
//
//  Hardware-accelerated Metal fluid shader for the pouring-wine ("斟酒") launch animation.
//

#include <metal_stdlib>
using namespace metal;

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

// Multi-harmonic wave + central pour-impact ripple height at normalized x in [0, 1].
static inline float waveHeight(float x, float t, float progress) {
    float calm = smoothstep(0.92f, 1.0f, progress);
    float ampScale = mix(1.0f, 0.28f, calm);

    // Three layered gravity/capillary waves
    float w1 = sin(x * 7.2f + t * 3.1f) * 0.022f;
    float w2 = sin(x * 13.5f - t * 4.7f + 1.3f) * 0.011f;
    float w3 = sin(x * 23.0f + t * 6.8f - 0.7f) * 0.005f;

    // Concentric ripple radiating outward from central pour impact (x = 0.5)
    float dist = abs(x - 0.5f);
    float pourActive = 1.0f - smoothstep(0.95f, 1.0f, progress);
    float ripple = sin(dist * 34.0f - t * 11.5f) * exp(-dist * 4.8f) * 0.016f * pourActive;

    return (w1 + w2 + w3 + ripple) * ampScale;
}

static inline half4 winePour(
    float2 position,
    half4 color,
    float2 size,
    float time,
    float progress,
    float darkMode
) {
    if (size.x <= 1.0f || size.y <= 1.0f) {
        return half4(0.0h);
    }

    float2 uv = position / size;
    float p = clamp(progress, 0.0f, 1.0f);
    float baseSurfaceY = 1.0f - p;

    // Front and back fluid surfaces for volumetric depth
    float frontSurfaceY = baseSurfaceY + waveHeight(uv.x, time, p);
    float backSurfaceY = baseSurfaceY + waveHeight(uv.x + 0.17f, time * 0.85f + 1.4f, p) * 0.85f - 0.012f;

    // Warm bronze-amber wine palette (adapted for Light & Dark mode)
    float3 deepWine = darkMode > 0.5f
        ? float3(0.76f, 0.48f, 0.16f)
        : float3(0.68f, 0.43f, 0.14f);
    float3 brightWine = darkMode > 0.5f
        ? float3(0.97f, 0.78f, 0.42f)
        : float3(0.88f, 0.65f, 0.28f);
    float3 specularGold = float3(1.0f, 0.92f, 0.68f);

    float3 outRGB = float3(0.0f);
    float outA = 0.0f;

    // 1. Back translucent wave layer
    float backMask = smoothstep(backSurfaceY - 0.012f, backSurfaceY + 0.012f, uv.y);
    if (backMask > 0.001f) {
        float backAlpha = (darkMode > 0.5f ? 0.16f : 0.11f) * backMask;
        outRGB = mix(outRGB, deepWine, backAlpha);
        outA = max(outA, backAlpha);
    }

    // 2. Front fluid volume with procedural caustics and rising micro-bubbles
    float frontMask = smoothstep(frontSurfaceY - 0.010f, frontSurfaceY + 0.010f, uv.y);
    if (frontMask > 0.001f) {
        float depth = clamp((uv.y - frontSurfaceY) / max(p, 0.08f), 0.0f, 1.0f);

        // Internal caustic light ribbons drifting through the amber wine
        float c1 = sin(uv.x * 14.0f + uv.y * 8.0f - time * 2.2f);
        float c2 = sin(uv.x * 9.5f - uv.y * 12.0f + time * 1.7f + c1 * 0.8f);
        float caustic = pow(clamp(0.5f + 0.5f * sin(c1 + c2), 0.0f, 1.0f), 3.0f);
        caustic *= (1.0f - depth * 0.55f);

        // Subtle rising effervescent micro-bubbles inside the liquid
        float bubbleGlow = 0.0f;
        for (int i = 0; i < 6; i++) {
            float fi = float(i);
            float bx = 0.16f + 0.68f * hash21(float2(fi * 17.3f, 3.1f));
            float speed = 0.22f + 0.16f * hash21(float2(fi * 9.7f, 7.4f));
            float by = 1.0f - fract(time * speed + hash21(float2(fi, 11.2f)));
            float sway = sin(time * 2.5f + fi * 2.1f) * 0.025f;
            float2 bPos = float2(bx + sway, by);
            float d = length((uv - bPos) * float2(size.x / size.y, 1.0f));
            float r = 0.012f + 0.008f * hash21(float2(fi, 5.9f));
            float inLiquid = smoothstep(frontSurfaceY + 0.02f, frontSurfaceY + 0.08f, by);
            bubbleGlow += smoothstep(r, r * 0.2f, d) * inLiquid * 0.35f;
        }

        float3 bodyCol = mix(brightWine, deepWine, pow(depth, 0.75f));
        bodyCol += specularGold * (caustic * 0.18f + bubbleGlow * 0.55f);

        float baseAlpha = darkMode > 0.5f
            ? mix(0.24f, 0.40f, depth)
            : mix(0.16f, 0.30f, depth);
        float a = clamp(baseAlpha + caustic * 0.06f + bubbleGlow * 0.18f, 0.0f, 0.62f) * frontMask;

        outRGB = mix(outRGB, bodyCol, a / max(a + outA * (1.0f - a), 0.001f));
        outA = a + outA * (1.0f - a);
    }

    // 3. Luminous meniscus rim along the front wave crest
    float meniscusDist = abs(uv.y - frontSurfaceY);
    float meniscus = exp(-meniscusDist * 110.0f) * smoothstep(0.01f, 0.05f, p);
    if (meniscus > 0.005f) {
        float mA = meniscus * (darkMode > 0.5f ? 0.72f : 0.55f);
        outRGB = mix(outRGB, specularGold, mA);
        outA = clamp(outA + mA * (1.0f - outA), 0.0f, 1.0f);
    }

    // 4. Physical pouring golden stream from top lip down to the rising surface
    float pourFade = 1.0f - smoothstep(0.95f, 0.995f, p);
    if (pourFade > 0.005f && uv.y <= frontSurfaceY + 0.025f) {
        float wobble = sin(uv.y * 12.0f - time * 9.0f) * 0.0045f * uv.y;
        float streamCenter = 0.5f + wobble;
        // Stream narrows slightly under gravity as it falls, then flares into a meniscus collar at impact
        float nearImpact = exp(-abs(uv.y - frontSurfaceY) * 28.0f);
        float halfWidth = mix(0.014f, 0.0085f, uv.y) + nearImpact * 0.022f;
        float dx = abs(uv.x - streamCenter);
        float streamMask = smoothstep(halfWidth, halfWidth * 0.25f, dx)
            * smoothstep(frontSurfaceY + 0.025f, frontSurfaceY - 0.005f, uv.y);

        // Animated liquid flow streaks moving downward inside the stream
        float flow = 0.78f + 0.22f * sin(uv.y * 36.0f - time * 18.0f);
        float coreHighlight = smoothstep(halfWidth * 0.6f, 0.0f, dx);
        float3 streamCol = mix(brightWine, specularGold, coreHighlight * 0.65f);
        float sA = streamMask * flow * pourFade * (darkMode > 0.5f ? 0.85f : 0.72f);

        // Soft splash glow where stream strikes the wine surface
        float2 impactDelta = float2((uv.x - streamCenter) * 0.85f, (uv.y - frontSurfaceY) * 3.2f);
        float splash = exp(-dot(impactDelta, impactDelta) * 260.0f) * pourFade * 0.55f;

        float totalStreamA = clamp(sA + splash, 0.0f, 0.92f);
        if (totalStreamA > 0.001f) {
            outRGB = mix(outRGB, streamCol, totalStreamA);
            outA = clamp(totalStreamA + outA * (1.0f - totalStreamA), 0.0f, 1.0f);
        }
    }

    // Premultiplied alpha output
    return half4(half3(outRGB * outA), half(outA));
}

struct WinePourUniforms {
    float2 size;
    float time;
    float progress;
    float darkMode;
    float _pad;
};

struct WinePourVertexOut {
    float4 position [[position]];
};

vertex WinePourVertexOut winePourVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[3] = {
        float2(-1.0f, -1.0f),
        float2( 3.0f, -1.0f),
        float2(-1.0f,  3.0f),
    };
    WinePourVertexOut out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    return out;
}

fragment half4 winePourFragment(
    WinePourVertexOut in [[stage_in]],
    constant WinePourUniforms &u [[buffer(0)]]
) {
    return winePour(in.position.xy, half4(1.0h), u.size, u.time, u.progress, u.darkMode);
}
