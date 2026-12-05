//
//  WinePourShader.metal
//  Flagon
//
//  Hardware-accelerated Metal shader for "金樽斟满琉璃杯" (Gilded-Bronze Flagon pouring
//  golden amber wine into a translucent Crystal-Jade Cup until brimming full).
//  Renders three coordinated passes via `u.mode`:
//    0 = cardBackground : Subtle rising amber-gold ambient wine wave behind card content
//    1 = cardForeground : Tilted gilded-bronze Flagon ("金樽") at top-left pouring a parabolic
//                         golden wine arc into a translucent Crystal-Jade Goblet ("琉璃玉杯")
//                         at bottom-right that fills smoothly from 0% to 100% with caustics & bubbles
//    2 = banner         : Wide horizontal download/install banner with golden wine wave fill
//                         and tilted 金樽 pouring into a filling 琉璃玉杯
//

#include <metal_stdlib>
using namespace metal;

static inline float hash11(float p) {
    p = fract(p * 0.1031f);
    p *= p + 33.33f;
    p *= p + p;
    return fract(p);
}

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

// Straight-color alpha-over composite into premultiplied accumulator.
static inline void compositeOver(thread float3 &dstRGB, thread float &dstA, float3 srcRGB, float srcA) {
    float a = clamp(srcA, 0.0f, 1.0f);
    if (a <= 0.0005f) {
        return;
    }
    dstRGB = srcRGB * a + dstRGB * (1.0f - a);
    dstA = a + dstA * (1.0f - a);
}

// ============================================================================
// 1. Antique Gilded-Bronze Flagon ("金樽" / Shang-Zhou Zun) SDF & Renderer
// ============================================================================
static inline float zunHalfWidth(float u) {
    float neckT = clamp((u + 1.00f) / 0.70f, 0.0f, 1.0f);
    float mouthCurve = pow(1.0f - neckT, 1.75f);
    float wNeck = mix(0.255f, 0.50f, mouthCurve) + 0.095f * smoothstep(-0.88f, -0.97f, u);

    float bellyU = (u - 0.06f) / 0.41f;
    float wBelly = 0.48f * sqrt(max(0.0f, 1.0f - bellyU * bellyU));

    float footT = clamp((u - 0.42f) / 0.54f, 0.0f, 1.0f);
    float wFoot = mix(0.23f, 0.41f, pow(footT, 1.65f)) + 0.03f * smoothstep(0.86f, 0.94f, u);

    float topMask = 1.0f - smoothstep(-0.34f, -0.18f, u);
    float botMask = smoothstep(0.32f, 0.48f, u);
    float wBase = wNeck * topMask + wFoot * botMask;

    float k = 0.075f;
    float h = clamp(0.5f + 0.5f * (wBelly - wBase) / k, 0.0f, 1.0f);
    return mix(wBase, wBelly, h) + k * h * (1.0f - h);
}

static inline float sdZun(float2 q, float S) {
    float u = q.y / S;
    float uC = clamp(u, -1.00f, 0.96f);
    float w = zunHalfWidth(uC);
    float dw = (zunHalfWidth(min(uC + 0.015f, 0.96f)) - zunHalfWidth(max(uC - 0.015f, -1.00f))) / 0.03f;
    float dRad = (abs(q.x) / S - w) / sqrt(1.0f + dw * dw);
    float dCap = max(-1.00f - u, u - 0.96f);
    float d = (dRad > 0.0f && dCap > 0.0f) ? length(float2(dRad, dCap)) : max(dRad, dCap);
    return d * S;
}

static inline float2 zunSpoutWorld(float2 zunPos, float S, float theta) {
    float c = cos(theta);
    float s = sin(theta);
    float2 lipLocal = float2(0.54f * S, -0.95f * S);
    return zunPos + float2(lipLocal.x * c - lipLocal.y * s, lipLocal.x * s + lipLocal.y * c);
}

static inline void drawGoldenFlagon(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 zunPos,
    float S,
    float theta,
    float aa,
    float alphaScale,
    float darkMode
) {
    if (alphaScale <= 0.005f || S <= 0.005f) {
        return;
    }

    float2 rel = pAspect - zunPos;
    if (length(rel) > S * 1.45f) {
        return;
    }

    float c = cos(theta);
    float s = sin(theta);

    // Drop shadow
    float2 relSh = rel - float2(S * 0.07f, S * 0.11f);
    float2 qSh = float2(relSh.x * c + relSh.y * s, -relSh.x * s + relSh.y * c);
    float shMask = smoothstep(aa * 4.5f, -aa * 1.5f, sdZun(qSh, S * 1.02f));
    if (shMask > 0.001f) {
        float3 shCol = darkMode > 0.5f ? float3(0.03f, 0.015f, 0.0f) : float3(0.20f, 0.11f, 0.02f);
        compositeOver(accRGB, accA, shCol, shMask * (darkMode > 0.5f ? 0.44f : 0.24f) * alphaScale);
    }

    float2 q = float2(rel.x * c + rel.y * s, -rel.x * s + rel.y * c);
    float d = sdZun(q, S);
    float mask = smoothstep(aa, -aa, d);
    if (mask <= 0.001f) {
        return;
    }

    float u = clamp(q.y / S, -1.00f, 0.96f);
    float w = max(zunHalfWidth(u), 0.05f);
    float nx = clamp(q.x / (w * S), -1.0f, 1.0f);

    float3 darkBronze = float3(0.24f, 0.15f, 0.04f);
    float3 midBronze  = float3(0.66f, 0.46f, 0.14f);
    float3 gildedGold = float3(0.95f, 0.78f, 0.35f);
    float3 brightSpec = float3(1.00f, 0.96f, 0.78f);

    float lit = clamp(0.52f - 0.50f * nx, 0.0f, 1.0f);
    float specBand = exp(-pow((nx + 0.34f) * 3.8f, 2.0f));
    float rimBounce = exp(-pow((nx - 0.78f) * 5.2f, 2.0f)) * 0.42f;
    float vertShade = 0.86f + 0.18f * cos((u + 0.12f) * 3.1f);

    float3 col = mix(darkBronze, midBronze, smoothstep(0.05f, 0.65f, lit));
    col = mix(col, gildedGold, smoothstep(0.45f, 0.95f, lit) * 0.85f + rimBounce);
    col = mix(col, brightSpec, specBand * 0.82f);
    col *= vertShade;

    bool inNeckBand  = (u > -0.58f && u < -0.40f);
    bool inBellyBand = (u > -0.05f && u <  0.17f);
    if (inNeckBand || inBellyBand) {
        float pattern = sin(nx * 24.0f) * sin(u * 68.0f);
        col = mix(col, darkBronze * 0.85f, smoothstep(0.15f, 0.65f, pattern) * 0.34f);
    }

    float ridges =
        exp(-abs(u + 0.58f) * 95.0f) +
        exp(-abs(u + 0.40f) * 95.0f) +
        exp(-abs(u + 0.05f) * 95.0f) +
        exp(-abs(u - 0.17f) * 95.0f) +
        exp(-abs(u + 0.94f) * 80.0f) +
        exp(-abs(u - 0.90f) * 85.0f);
    col = mix(col, brightSpec, clamp(ridges * 0.45f, 0.0f, 0.65f));

    // Glowing amber wine inside flared mouth rim
    float2 rimLocal = float2(q.x / (0.52f * S), (q.y + 0.97f * S) / (0.10f * S));
    float rimEllipse = smoothstep(1.05f, 0.68f, length(rimLocal));
    if (rimEllipse > 0.01f) {
        float3 wineRimCol = mix(float3(0.55f, 0.25f, 0.04f), float3(1.00f, 0.80f, 0.30f), smoothstep(-0.5f, 0.8f, rimLocal.x));
        col = mix(col, wineRimCol, rimEllipse * 0.85f);
    }

    float inset = clamp(-d / max(S * 0.14f, 1e-4f), 0.0f, 1.0f);
    float edgeContour = 1.0f - smoothstep(0.05f, 0.42f, inset);
    float3 contourCol = darkMode > 0.5f ? float3(0.40f, 0.24f, 0.05f) : float3(0.28f, 0.16f, 0.03f);
    col = mix(col, contourCol, edgeContour * 0.82f);

    compositeOver(accRGB, accA, col, mask * 0.98f * alphaScale);
}

// ============================================================================
// 2. Translucent Crystal-Jade Wine Goblet ("琉璃玉杯") SDF & Layered Renderer
// ============================================================================
// Upright profile half-width for u in [-0.95 (top lip), +0.96 (base foot)]:
//   - Graceful tulip/lotus bowl (u in [-0.95, +0.26]): wide open rim (0.62) curving to a rounded base
//   - Slender crystal stem (u in [+0.26, +0.76]): width ~0.115 with subtle decorative collar at u = +0.34
//   - Flared crystal pedestal foot (u in [+0.76, +0.96]): widening gracefully to 0.46
static inline float cupBowlHalfWidth(float u) {
    // u in [-0.95, +0.26] -> t in [0 (rim), 1 (bowl bottom)]
    float t = clamp((u + 0.95f) / 1.21f, 0.0f, 1.0f);
    // Gentle outward-flared rim + plump lower-belly glass curve
    float rimFlare = 0.045f * pow(max(0.0f, 1.0f - t * 3.2f), 2.0f);
    float curve = sqrt(max(0.0f, 1.0f - pow(t, 2.35f)));
    return 0.58f * curve + rimFlare;
}

static inline float cupOuterHalfWidth(float u) {
    float wBowl = (u <= 0.28f) ? cupBowlHalfWidth(u) : 0.0f;

    // Slender stem + subtle ornamental gold-glass ring collar right under the bowl
    float collar = 0.055f * exp(-pow((u - 0.34f) * 16.0f, 2.0f));
    float wStem = 0.115f + collar;

    // Flared pedestal foot (u in [0.72, 0.96])
    float footT = clamp((u - 0.72f) / 0.24f, 0.0f, 1.0f);
    float wFoot = mix(0.115f, 0.45f, pow(footT, 1.55f));
    float wLower = max(wStem, wFoot);

    // Smooth-max join between tulip bowl and stem
    float k = 0.065f;
    float h = clamp(0.5f + 0.5f * (wBowl - wLower) / k, 0.0f, 1.0f);
    return mix(wLower, wBowl, h) + k * h * (1.0f - h);
}

static inline float sdCupOuter(float2 q, float S) {
    float u = q.y / S;
    float uC = clamp(u, -0.95f, 0.96f);
    float w = cupOuterHalfWidth(uC);
    float dw = (cupOuterHalfWidth(min(uC + 0.015f, 0.96f)) - cupOuterHalfWidth(max(uC - 0.015f, -0.95f))) / 0.03f;
    float dRad = (abs(q.x) / S - w) / sqrt(1.0f + dw * dw);
    float dCap = max(-0.95f - u, u - 0.96f);
    float d = (dRad > 0.0f && dCap > 0.0f) ? length(float2(dRad, dCap)) : max(dRad, dCap);
    return d * S;
}

// Inner cavity SDF for clipping the amber wine cleanly inside the glass walls of the bowl.
static inline float sdCupInnerBowl(float2 q, float S) {
    float u = q.y / S;
    float uC = clamp(u, -0.93f, 0.18f);
    float w = max(cupBowlHalfWidth(uC) - 0.075f, 0.02f);
    float dw = (cupBowlHalfWidth(min(uC + 0.015f, 0.18f)) - cupBowlHalfWidth(max(uC - 0.015f, -0.93f))) / 0.03f;
    float dRad = (abs(q.x) / S - w) / sqrt(1.0f + dw * dw);
    float dCap = max(-0.93f - u, u - 0.18f);
    float d = (dRad > 0.0f && dCap > 0.0f) ? length(float2(dRad, dCap)) : max(dRad, dCap);
    return d * S;
}

// Returns the world-space Y coordinate of the wine surface inside the cup for fill fraction `p`.
static inline float cupWineSurfaceY(float2 cupPos, float cupS, float p) {
    // Bottom of inner bowl is u = +0.16, brimming full is u = -0.80
    float uLevel = mix(0.12f, -0.80f, clamp(p, 0.0f, 1.0f));
    return cupPos.y + uLevel * cupS;
}

// Layer A (Back): Contact shadow + back translucent crystal-jade cup body + back half of gilded rim.
static inline void drawCrystalCupBack(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 cupPos,
    float S,
    float aa,
    float alphaScale,
    float darkMode
) {
    float2 q = pAspect - cupPos;
    if (abs(q.x) > S * 1.15f || abs(q.y) > S * 1.25f) {
        return;
    }

    // 1. Soft grounding shadow under pedestal foot
    float2 footShadow = (q - float2(0.0f, 0.98f * S)) / float2(0.56f * S, 0.13f * S);
    float fSh = smoothstep(1.1f, 0.15f, length(footShadow));
    if (fSh > 0.001f) {
        float3 shCol = darkMode > 0.5f ? float3(0.02f, 0.01f, 0.0f) : float3(0.18f, 0.14f, 0.08f);
        compositeOver(accRGB, accA, shCol, fSh * (darkMode > 0.5f ? 0.45f : 0.24f) * alphaScale);
    }

    // 2. Translucent crystal-jade glass silhouette (back glass wall)
    float d = sdCupOuter(q, S);
    float mask = smoothstep(aa, -aa, d);
    if (mask > 0.001f) {
        float u = clamp(q.y / S, -0.95f, 0.96f);
        float w = max(cupOuterHalfWidth(u), 0.04f);
        float nx = clamp(q.x / (w * S), -1.0f, 1.0f);

        // Cool translucent jade-crystal body (creates luminous contrast against warm amber wine!)
        float3 jadeEdge = darkMode > 0.5f ? float3(0.76f, 0.93f, 0.90f) : float3(0.32f, 0.54f, 0.52f);
        float3 jadeCore = darkMode > 0.5f ? float3(0.42f, 0.62f, 0.60f) : float3(0.76f, 0.89f, 0.87f);
        float fresnel = pow(abs(nx), 2.1f);
        float3 glassCol = mix(jadeCore, jadeEdge, fresnel);

        // Stem & foot are solid thicker crystal, slightly more opaque than the thin bowl
        float isSolidGlass = smoothstep(0.14f, 0.30f, u);
        float baseAlpha = darkMode > 0.5f
            ? mix(0.18f, 0.46f, fresnel) + isSolidGlass * 0.20f
            : mix(0.22f, 0.50f, fresnel) + isSolidGlass * 0.22f;

        compositeOver(accRGB, accA, glassCol, mask * clamp(baseAlpha, 0.0f, 0.78f) * alphaScale);
    }

    // 3. Back arc of the gilded top mouth ellipse (drawn behind the pouring stream!)
    float2 rimE = (q - float2(0.0f, -0.94f * S)) / float2(0.61f * S, 0.135f * S);
    if (rimE.y < 0.05f) {
        float rimDist = abs(length(rimE) - 1.0f) * (0.61f * S);
        float rimMask = smoothstep(aa * 1.9f, 0.0f, rimDist);
        if (rimMask > 0.005f) {
            float3 backGold = darkMode > 0.5f ? float3(0.84f, 0.68f, 0.30f) : float3(0.66f, 0.48f, 0.14f);
            compositeOver(accRGB, accA, backGold, rimMask * 0.78f * alphaScale);
        }
    }
}

// Layer B (Middle): Rising golden amber wine clipped cleanly INSIDE the crystal bowl!
static inline void drawCrystalCupWine(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 cupPos,
    float S,
    float p,
    float time,
    float aa,
    float alphaScale,
    float darkMode
) {
    float2 q = pAspect - cupPos;
    if (abs(q.x) > S * 0.85f || q.y < -S * 1.05f || q.y > S * 0.35f) {
        return;
    }

    float dInner = sdCupInnerBowl(q, S);
    float innerMask = smoothstep(aa, -aa, dInner);
    if (innerMask <= 0.001f) {
        return;
    }

    float surfaceY = cupWineSurfaceY(cupPos, S, p);
    float calm = smoothstep(0.95f, 1.0f, p);
    float waveAmp = mix(0.032f, 0.008f, calm) * S;
    float wave = sin(q.x / max(S, 1e-4f) * 8.5f - time * 6.5f) * waveAmp
               + sin(q.x / max(S, 1e-4f) * 16.0f + time * 9.0f) * waveAmp * 0.4f;
    float localSurfaceY = surfaceY + wave;

    float3 deepWine   = darkMode > 0.5f ? float3(0.66f, 0.30f, 0.04f) : float3(0.68f, 0.32f, 0.04f);
    float3 midWine    = darkMode > 0.5f ? float3(0.95f, 0.62f, 0.14f) : float3(0.92f, 0.56f, 0.10f);
    float3 brightGold = darkMode > 0.5f ? float3(1.00f, 0.87f, 0.42f) : float3(1.00f, 0.81f, 0.30f);
    float3 specWhite  = float3(1.00f, 0.97f, 0.86f);

    // 1. Liquid body below the undulating surface
    float liqMask = smoothstep(localSurfaceY - aa, localSurfaceY + aa, pAspect.y) * innerMask;
    if (liqMask > 0.001f) {
        float depth = clamp((pAspect.y - localSurfaceY) / max(cupPos.y + 0.18f * S - localSurfaceY, 0.02f), 0.0f, 1.0f);
        float u = clamp(q.y / S, -0.93f, 0.18f);
        float w = max(cupBowlHalfWidth(u) - 0.075f, 0.04f);
        float nx = clamp(q.x / (w * S), -1.0f, 1.0f);

        // Refracted golden caustic core glowing through the center of the crystal cup
        float c1 = sin(nx * 6.0f + depth * 5.0f - time * 3.0f);
        float c2 = sin(nx * 10.0f - depth * 7.0f + time * 2.2f);
        float caustic = pow(clamp(0.5f + 0.5f * sin(c1 + c2), 0.0f, 1.0f), 2.5f);
        float edgeDark = pow(abs(nx), 2.2f) * 0.42f;

        float3 wineCol = mix(brightGold, midWine, smoothstep(0.0f, 0.45f, depth));
        wineCol = mix(wineCol, deepWine, smoothstep(0.40f, 1.0f, depth) + edgeDark);
        wineCol += specWhite * caustic * 0.24f;

        // Rising crisp effervescent golden bubbles inside the cup
        for (int b = 0; b < 5; b++) {
            float fb = float(b);
            float bPhase = fract(time * (0.48f + 0.22f * hash11(fb * 7.1f)) + hash11(fb * 13.3f));
            float bx = (hash11(fb * 5.3f + 1.7f) - 0.5f) * 0.62f * S + sin(time * 4.0f + fb * 2.1f) * 0.03f * S;
            float by = mix(cupPos.y + 0.12f * S, localSurfaceY + 0.04f * S, bPhase);
            float r = S * (0.042f + 0.024f * hash11(fb * 3.9f));
            if (by > localSurfaceY + r * 1.2f) {
                float2 bLoc = pAspect - float2(cupPos.x + bx, by);
                float bm = smoothstep(aa, -aa, length(bLoc) - r);
                if (bm > 0.01f) {
                    float ring = smoothstep(r * 0.50f, r * 0.95f, length(bLoc));
                    float glint = smoothstep(aa, -aa, length(bLoc - float2(-r * 0.30f, -r * 0.30f)) - r * 0.30f);
                    wineCol = mix(wineCol, specWhite, clamp(ring * 0.55f + glint * 0.95f, 0.0f, 1.0f) * bm);
                }
            }
        }

        compositeOver(accRGB, accA, wineCol, liqMask * 0.90f * alphaScale);
    }

    // 2. 3D elliptical top liquid surface meniscus inside the crystal bowl!
    float uSurf = clamp((surfaceY - cupPos.y) / S, -0.90f, 0.16f);
    float rxSurf = max(cupBowlHalfWidth(uSurf) - 0.078f, 0.05f) * S;
    float rySurf = rxSurf * 0.23f;
    float2 surfLocal = (pAspect - float2(cupPos.x, surfaceY + wave * 0.45f)) / float2(rxSurf, max(rySurf, 1e-4f));
    float surfMask = smoothstep(1.0f + aa / max(rySurf, 1e-4f), 1.0f - aa / max(rySurf, 1e-4f), length(surfLocal)) * innerMask;
    if (surfMask > 0.001f) {
        float radial = clamp(length(surfLocal), 0.0f, 1.0f);
        float ripple = 0.5f + 0.5f * sin(radial * 14.0f - time * 12.0f);
        float3 topCol = mix(brightGold, specWhite, 0.32f + 0.35f * ripple + smoothstep(0.72f, 1.0f, radial) * 0.45f);
        compositeOver(accRGB, accA, topCol, surfMask * 0.88f * alphaScale);
    }
}

// Layer C (Front): Crystal specular reflections over the wine + crisp glass rim contour + gilded gold lip & collar!
static inline void drawCrystalCupFront(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 cupPos,
    float S,
    float p,
    float time,
    float aa,
    float alphaScale,
    float darkMode
) {
    float2 q = pAspect - cupPos;
    if (abs(q.x) > S * 1.15f || abs(q.y) > S * 1.25f) {
        return;
    }

    float d = sdCupOuter(q, S);
    float mask = smoothstep(aa, -aa, d);
    float u = clamp(q.y / S, -0.95f, 0.96f);

    if (mask > 0.001f) {
        float w = max(cupOuterHalfWidth(u), 0.04f);
        float nx = clamp(q.x / (w * S), -1.0f, 1.0f);

        // 1. Crisp crystal outer rim highlight & subtle glass contour
        float edgeRim = smoothstep(aa * 2.2f, 0.0f, abs(d));
        float3 rimCol = darkMode > 0.5f ? float3(0.88f, 0.97f, 0.95f) : float3(0.28f, 0.46f, 0.44f);
        compositeOver(accRGB, accA, rimCol, edgeRim * (darkMode > 0.5f ? 0.88f : 0.72f) * alphaScale);

        // 2. Curved glass specular reflection streak along left side of tulip bowl (over the amber wine!)
        if (u > -0.88f && u < 0.16f) {
            float specL = exp(-pow((nx + 0.58f) * 6.8f, 2.0f)) * smoothstep(-0.90f, -0.74f, u) * smoothstep(0.18f, -0.08f, u);
            float specR = exp(-pow((nx - 0.72f) * 8.5f, 2.0f)) * smoothstep(-0.86f, -0.68f, u) * smoothstep(0.12f, -0.14f, u) * 0.52f;
            float spec = clamp(specL + specR, 0.0f, 1.0f);
            if (spec > 0.01f) {
                compositeOver(accRGB, accA, float3(0.97f, 1.00f, 0.99f), spec * (darkMode > 0.5f ? 0.68f : 0.76f) * mask * alphaScale);
            }
        }

        // 3. Stem vertical crystal gleam + decorative gilded collar ring right below bowl
        if (u >= 0.24f && u <= 0.86f) {
            float stemGleam = exp(-pow((nx + 0.35f) * 4.5f, 2.0f)) * 0.65f;
            compositeOver(accRGB, accA, float3(0.95f, 0.99f, 0.98f), stemGleam * mask * 0.55f * alphaScale);
        }
        float collarBand = exp(-pow((u - 0.34f) * 28.0f, 2.0f));
        if (collarBand > 0.02f) {
            float3 goldCol = mix(float3(0.76f, 0.56f, 0.16f), float3(1.00f, 0.92f, 0.58f), clamp(0.55f - 0.45f * nx, 0.0f, 1.0f));
            compositeOver(accRGB, accA, goldCol, collarBand * mask * 0.95f * alphaScale);
        }
        // Thin gilded rim around base pedestal foot
        float footGold = exp(-pow((u - 0.94f) * 32.0f, 2.0f));
        if (footGold > 0.02f) {
            float3 goldCol = mix(float3(0.72f, 0.52f, 0.14f), float3(1.00f, 0.90f, 0.52f), clamp(0.55f - 0.45f * nx, 0.0f, 1.0f));
            compositeOver(accRGB, accA, goldCol, footGold * mask * 0.88f * alphaScale);
        }
    }

    // 4. Gleaming front arc of the gilded gold mouth rim (sits in front of the pouring arc & wine!)
    float2 rimE = (q - float2(0.0f, -0.94f * S)) / float2(0.61f * S, 0.135f * S);
    if (rimE.y >= -0.06f) {
        float rimDist = abs(length(rimE) - 1.0f) * (0.61f * S);
        float rimMask = smoothstep(aa * 2.1f, 0.0f, rimDist);
        if (rimMask > 0.005f) {
            float glint = 0.60f + 0.40f * sin(rimE.x * 4.0f - time * 3.5f);
            float3 lipGold = mix(float3(0.84f, 0.62f, 0.18f), float3(1.00f, 0.95f, 0.70f), glint);
            compositeOver(accRGB, accA, lipGold, rimMask * 0.96f * alphaScale);
        }
    }

    // 5. Celebratory full-cup golden sparkle halo when brimming full ("满酒")
    float fullGlow = smoothstep(0.88f, 1.0f, p);
    if (fullGlow > 0.01f) {
        float2 rimCenter = q - float2(0.0f, -0.88f * S);
        float halo = exp(-dot(rimCenter / (S * 0.75f), rimCenter / (S * 0.45f)) * 2.2f);
        float pulse = 0.72f + 0.28f * sin(time * 5.0f);
        compositeOver(accRGB, accA, float3(1.00f, 0.90f, 0.54f), halo * fullGlow * pulse * 0.45f * alphaScale);
    }
}

// ============================================================================
// 3. Parabolic Golden Wine Pour Stream & Ballistic Impact Splashes
// ============================================================================
static inline void drawSplashOrb(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 center,
    float radius,
    float aa,
    float alphaScale,
    float darkMode
) {
    if (alphaScale <= 0.005f || radius <= 0.0005f) {
        return;
    }
    float2 local = pAspect - center;
    if (abs(local.x) > radius * 2.0f || abs(local.y) > radius * 2.0f) {
        return;
    }
    float d = length(local) - radius;
    float mask = smoothstep(aa, -aa, d);
    if (mask <= 0.001f) {
        return;
    }
    float inset = clamp(-d / max(radius, 1e-4f), 0.0f, 1.0f);
    float3 rimCol = darkMode > 0.5f ? float3(0.58f, 0.26f, 0.03f) : float3(0.46f, 0.19f, 0.02f);
    float3 fillCol = darkMode > 0.5f ? float3(1.00f, 0.82f, 0.36f) : float3(0.96f, 0.68f, 0.18f);
    float3 col = mix(rimCol, fillCol, smoothstep(0.05f, 0.55f, inset));
    float glint = smoothstep(aa, -aa, length(local - float2(-radius * 0.30f, -radius * 0.30f)) - radius * 0.32f);
    col = mix(col, float3(1.0f, 0.98f, 0.90f), glint * 0.94f);
    compositeOver(accRGB, accA, col, mask * 0.96f * alphaScale);
}

// Draws an exact ballistic parabolic wine arc connecting `spoutPos` -> `targetPos` (the liquid
// surface inside the Crystal-Jade Cup!) plus splash collar & leaping micro-droplets.
static inline void drawTargetedPourArc(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,
    float2 spoutPos,
    float2 targetPos,
    float baseHalfW,
    float time,
    float pourFade,
    float aa,
    float darkMode
) {
    if (pourFade <= 0.005f) {
        return;
    }

    float totalDx = max(targetPos.x - spoutPos.x, 0.04f);
    float totalDy = targetPos.y - spoutPos.y;
    // Quadratic parabola y(t) = y0 + v0*t + a*t^2 for t in [0, 1] with natural slight arc out of spout
    // Choose initial slope v0 = min(0.0, totalDy * 0.25) - 0.05 * totalDx so stream arcs gracefully before plunging!
    float v0 = min(totalDy * 0.15f, -0.02f) - 0.08f * totalDx;
    float aCoeff = totalDy - v0;

    float3 rimContour = darkMode > 0.5f ? float3(0.54f, 0.23f, 0.03f) : float3(0.42f, 0.17f, 0.02f);
    float3 midAmber   = darkMode > 0.5f ? float3(0.94f, 0.60f, 0.15f) : float3(0.88f, 0.50f, 0.09f);
    float3 brightGold = darkMode > 0.5f ? float3(1.00f, 0.86f, 0.42f) : float3(1.00f, 0.79f, 0.30f);
    float3 specWhite  = float3(1.00f, 0.98f, 0.90f);

    float dx = pAspect.x - spoutPos.x;
    if (dx >= -baseHalfW * 1.4f && dx <= totalDx + baseHalfW * 2.2f && pAspect.y <= targetPos.y + baseHalfW * 1.5f) {
        float t = clamp(dx / totalDx, 0.0f, 1.0f);
        float jetY = spoutPos.y + v0 * t + aCoeff * t * t;
        float dy_dx = (v0 + 2.0f * aCoeff * t) / totalDx;
        float invLen = rsqrt(1.0f + dy_dx * dy_dx);
        float signedPerp = (pAspect.y - jetY) * invLen;

        float rippleW = 1.0f + 0.10f * sin(t * 16.0f - time * 19.0f);
        float impactFlare = exp(-pow((1.0f - t) * 8.0f, 2.0f)) * baseHalfW * 0.65f;
        float halfW = (mix(baseHalfW, baseHalfW * 0.58f, t) * rippleW + impactFlare) * smoothstep(0.0f, 0.15f, pourFade);

        float startCap = smoothstep(-baseHalfW * 0.6f, baseHalfW * 0.25f, dx);
        float endCap = smoothstep(targetPos.y + baseHalfW * 0.8f, targetPos.y - baseHalfW * 0.15f, pAspect.y);
        float streamMask = smoothstep(aa, -aa, abs(signedPerp) - halfW) * startCap * endCap;

        if (streamMask > 0.001f) {
            float nAcross = clamp(signedPerp / max(halfW, 1e-4f), -1.0f, 1.0f);
            float rimFactor = smoothstep(0.55f, 0.96f, abs(nAcross));
            float streak = 0.5f + 0.5f * sin(t * 20.0f - time * 22.0f + nAcross * 2.4f);

            float3 col = mix(midAmber, brightGold, 0.45f + 0.45f * streak);
            col = mix(col, rimContour, rimFactor * 0.88f);

            float specLine = exp(-pow((nAcross + 0.32f) * 4.5f, 2.0f)) * (0.78f + 0.22f * sin(t * 14.0f - time * 16.0f));
            col = mix(col, specWhite, specLine * 0.92f);

            float streamA = mix(0.88f, 0.98f, clamp(rimFactor + specLine, 0.0f, 1.0f)) * streamMask * pourFade;
            compositeOver(accRGB, accA, col, streamA);
        }
    }

    // Impact splash collar & 5 tiny golden splash beads leaping from the cup's liquid surface
    float2 impLocal = pAspect - targetPos;
    if (length(impLocal) < baseHalfW * 7.5f) {
        float pulse = 0.85f + 0.15f * sin(time * 16.0f);
        float collarD = length(impLocal / float2(baseHalfW * 2.1f * pulse, baseHalfW * 0.68f)) - 1.0f;
        float collarMask = smoothstep(aa / max(baseHalfW, 1e-4f), -aa / max(baseHalfW, 1e-4f), collarD);
        if (collarMask > 0.001f) {
            compositeOver(accRGB, accA, mix(brightGold, specWhite, 0.55f), collarMask * 0.85f * pourFade);
        }

        for (int i = 0; i < 5; i++) {
            float fi = float(i);
            float rate = 1.75f + 0.35f * hash11(fi * 7.1f + 2.3f);
            float raw = time * rate + fi * 0.21f;
            float su = fract(raw);
            float cid = floor(raw);
            float h = hash11(cid * 19.3f + fi * 5.7f);

            float side = (i % 2 == 0) ? -1.0f : 1.0f;
            float svx = side * (baseHalfW * 3.4f + baseHalfW * 3.2f * h);
            float svy = (baseHalfW * 9.0f + baseHalfW * 4.5f * h);
            float sgrav = baseHalfW * 26.0f;

            float ox = targetPos.x + svx * su;
            float oy = targetPos.y - svy * su + 0.5f * sgrav * su * su;
            float orbR = baseHalfW * (0.40f + 0.22f * h) * mix(1.0f, 0.55f, su);
            float sFade = smoothstep(0.0f, 0.10f, su) * (1.0f - smoothstep(0.62f, 1.0f, su));
            if (oy <= targetPos.y + orbR * 0.7f) {
                drawSplashOrb(accRGB, accA, pAspect, float2(ox, oy), orbR, aa, sFade * pourFade, darkMode);
            }
        }
    }
}

// ============================================================================
// Mode 0: Card Background — Subtle Warm Golden Wine Glow & Gentle Wave
// ============================================================================
static inline half4 renderCardBackground(
    float2 position,
    float2 size,
    float time,
    float progress,
    float darkMode
) {
    float2 uv = position / size;
    float aa = 1.4f / min(size.x, size.y);
    bool indeterminate = progress < 0.0f;
    float p = indeterminate ? (0.30f + 0.52f * (0.5f - 0.5f * cos(time * 1.35f))) : clamp(progress, 0.0f, 1.0f);

    float level = mix(0.08f, 0.94f, p);
    float waveY = (1.0f - level)
        + sin(uv.x * 6.5f + time * 2.6f) * 0.016f
        + sin(uv.x * 13.0f - time * 4.1f) * 0.008f;

    float3 deepWine = darkMode > 0.5f ? float3(0.66f, 0.35f, 0.07f) : float3(0.72f, 0.38f, 0.06f);
    float3 midWine  = darkMode > 0.5f ? float3(0.92f, 0.62f, 0.18f) : float3(0.92f, 0.58f, 0.14f);
    float3 specGold = darkMode > 0.5f ? float3(1.00f, 0.92f, 0.66f) : float3(0.88f, 0.62f, 0.16f);

    float3 accRGB = float3(0.0f);
    float accA = 0.0f;

    float mask = smoothstep(waveY - aa, waveY + aa, uv.y);
    if (mask > 0.001f) {
        float depth = clamp((uv.y - waveY) / max(level, 0.10f), 0.0f, 1.0f);
        float c1 = sin(uv.x * 12.0f + uv.y * 8.0f - time * 2.2f);
        float c2 = sin(uv.x * 8.5f - uv.y * 11.0f + time * 1.6f);
        float caustic = pow(clamp(0.5f + 0.5f * sin(c1 + c2), 0.0f, 1.0f), 3.0f);

        float3 col = mix(midWine, deepWine, depth) + specGold * caustic * 0.16f;
        // Soft ambient wash so the foreground 金樽 & 琉璃玉杯 stand out crystal-clear!
        float a = (darkMode > 0.5f ? mix(0.18f, 0.32f, depth) : mix(0.12f, 0.24f, depth)) * mask;
        compositeOver(accRGB, accA, col, a);
    }

    float crest = smoothstep(aa * 1.6f, 0.0f, abs(uv.y - waveY));
    if (crest > 0.005f) {
        compositeOver(accRGB, accA, specGold, crest * (darkMode > 0.5f ? 0.55f : 0.48f));
    }

    return half4(half3(accRGB), half(accA));
}

// ============================================================================
// Mode 1: Card Foreground — Tilted 金樽 Pouring Golden Wine into 琉璃玉杯
// ============================================================================
static inline half4 renderCardForeground(
    float2 position,
    float2 size,
    float time,
    float progress,
    float darkMode
) {
    float2 uv = position / size;
    float aspect = size.x / size.y;
    float2 pAspect = float2(uv.x * aspect, uv.y);
    float aa = 1.4f / min(size.x, size.y);

    bool indeterminate = progress < 0.0f;
    float p = indeterminate ? (0.30f + 0.56f * (0.5f - 0.5f * cos(time * 1.35f))) : clamp(progress, 0.0f, 1.0f);
    float levelUp = indeterminate ? 0.0f : smoothstep(0.88f, 1.0f, p);
    float pourFade = indeterminate ? 1.0f : (1.0f - smoothstep(0.93f, 0.995f, p));

    // Top-left: Gilded-bronze Flagon ("金樽") tilted gracefully to pour
    float zunScale = 0.152f;
    float2 zunPos = float2(0.165f * aspect, mix(0.220f, 0.190f, levelUp));
    float theta = mix(1.06f, 0.44f, levelUp) + sin(time * 2.4f) * 0.032f * (1.0f - levelUp);
    float2 spoutPos = zunSpoutWorld(zunPos, zunScale, theta);

    // Middle-right: Translucent Crystal-Jade Goblet ("琉璃玉杯") catching the pour cleanly above card caption
    float cupScale = 0.192f;
    float2 cupPos = float2(0.815f * aspect, 0.615f);
    float wineSurfY = cupWineSurfaceY(cupPos, cupScale, p);
    float2 targetPos = float2(cupPos.x - 0.03f * cupScale, wineSurfY);

    float3 accRGB = float3(0.0f);
    float accA = 0.0f;

    // Strict back-to-front optical layering:
    //   1. Back glass wall & back gilded rim of the Crystal-Jade Cup
    drawCrystalCupBack(accRGB, accA, pAspect, cupPos, cupScale, aa, 1.0f, darkMode);

    //   2. Rising golden amber wine + caustics + rising bubbles + elliptical surface INSIDE the cup
    drawCrystalCupWine(accRGB, accA, pAspect, cupPos, cupScale, p, time, aa, 1.0f, darkMode);

    //   3. Parabolic golden wine pour arc + impact splashes entering the cup
    drawTargetedPourArc(
        accRGB, accA,
        pAspect,
        spoutPos,
        targetPos,
        0.022f,
        time,
        pourFade,
        aa,
        darkMode
    );

    //   4. Front crystal specular reflections + gilded rim of the Crystal-Jade Cup (in front of wine & stream!)
    drawCrystalCupFront(accRGB, accA, pAspect, cupPos, cupScale, p, time, aa, 1.0f, darkMode);

    //   5. Sculpted antique Gilded-Bronze Flagon ("金樽") at top-left
    drawGoldenFlagon(accRGB, accA, pAspect, zunPos, zunScale, theta, aa, 1.0f, darkMode);

    return half4(half3(accRGB), half(accA));
}

struct WinePourUniforms {
    float2 size;
    float time;
    float progress;
    float darkMode;
    float mode;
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
    if (u.size.x <= 1.0f || u.size.y <= 1.0f) {
        return half4(0.0h);
    }
    if (u.mode > 0.5f) {
        return renderCardForeground(in.position.xy, u.size, u.time, u.progress, u.darkMode);
    }
    return renderCardBackground(in.position.xy, u.size, u.time, u.progress, u.darkMode);
}
