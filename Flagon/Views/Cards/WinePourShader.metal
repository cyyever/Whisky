//
//  WinePourShader.metal
//  Flagon
//
//  Hardware-accelerated Metal fluid & wine-droplet ("斟酒") shader for launch and download loaders.
//  Renders three coordinated passes via `u.mode`:
//    0 = cardBackground : Volumetric amber wine body, crisp double-layer waves, caustics, glossy rising bubbles
//    1 = cardForeground : Sculpted 3D falling wine teardrops ("酒滴"), pouring lip pinch-off, impact splash crown & micro-droplets, luminous wave meniscus
//    2 = banner         : Wide horizontal wine-pour progress wave with falling wine teardrops & splashes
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

// Alpha-over compositing helper for straight-color layers into premultiplied accumulator.
static inline void compositeOver(thread float3 &dstRGB, thread float &dstA, float3 srcRGB, float srcA) {
    float a = clamp(srcA, 0.0f, 1.0f);
    if (a <= 0.0005f) {
        return;
    }
    dstRGB = srcRGB * a + dstRGB * (1.0f - a);
    dstA = a + dstA * (1.0f - a);
}

// Exact C1-smooth uneven capsule SDF (Inigo Quilez):
// bottom bulb centered at (0, 0) with radius r1, upper tapered tip at (0, h) with radius r2.
static inline float sdUnevenCapsule(float2 p, float r1, float r2, float h) {
    p.x = abs(p.x);
    float b = (r1 - r2) / max(h, 1e-4f);
    float a = sqrt(max(1.0f - b * b, 1e-6f));
    float k = dot(p, float2(-b, a));
    if (k < 0.0f) {
        return length(p) - r1;
    }
    if (k > a * h) {
        return length(p - float2(0.0f, h)) - r2;
    }
    return dot(p, float2(a, b)) - r1;
}

// Teardrop SDF in screen coordinates (y increases downward):
// plump circular bulb at local (0, 0) with radius `r`, tapered neck pointing upward to (0, -height).
static inline float sdTeardrop(float2 local, float r, float height, float wobblePhase) {
    float neckT = clamp(-local.y / max(height, 1e-4f), 0.0f, 1.0f);
    local.x += sin(wobblePhase) * 0.06f * r * neckT * neckT;
    // Flip Y so +Y points toward the upper tip for sdUnevenCapsule
    return sdUnevenCapsule(float2(local.x, -local.y), r, r * 0.13f, height);
}

// Renders a crystal-clear 3D translucent amber wine droplet ("酒滴") with:
//   - soft contact shadow (lifts the droplet cleanly off both light & dark cards)
//   - dark burnt-amber Fresnel contour rim (razor-sharp silhouette)
//   - glowing refracted golden-honey caustic core in the lower bulb
//   - crisp upper-left curved specular highlight + secondary lower-right glint
static inline void drawWineDroplet(
    thread float3 &accRGB,
    thread float &accA,
    float2 pAspect,      // aspect-corrected coordinates (x in [0, aspect], y in [0, 1])
    float2 bulbCenter,   // bulb center in aspect-corrected coordinates
    float radius,        // bulb radius in normalized-height units
    float stretch,       // neck height / radius ratio (typically 1.7 - 2.4)
    float wobblePhase,
    float aa,            // pixel-scale anti-aliasing width in normalized-height units
    float alphaScale,
    float darkMode
) {
    if (alphaScale <= 0.005f || radius <= 0.001f) {
        return;
    }

    float height = radius * stretch;
    float2 local = pAspect - bulbCenter;

    // Fast bounding-box reject
    if (abs(local.x) > radius * 1.9f || local.y > radius * 1.9f || local.y < -(height + radius * 1.6f)) {
        return;
    }

    // 1. Subtle drop shadow for 3D depth separation
    float2 shadowLocal = local - float2(radius * 0.16f, radius * 0.24f);
    float dShadow = sdTeardrop(shadowLocal, radius * 1.02f, height, wobblePhase);
    float shadowMask = smoothstep(aa * 4.5f, -aa * 1.5f, dShadow);
    if (shadowMask > 0.001f) {
        float3 shadowCol = darkMode > 0.5f ? float3(0.05f, 0.02f, 0.0f) : float3(0.24f, 0.12f, 0.02f);
        float shadowA = shadowMask * (darkMode > 0.5f ? 0.36f : 0.22f) * alphaScale;
        compositeOver(accRGB, accA, shadowCol, shadowA);
    }

    // 2. Main teardrop silhouette
    float d = sdTeardrop(local, radius, height, wobblePhase);
    float mask = smoothstep(aa, -aa, d);
    if (mask <= 0.001f) {
        return;
    }

    // Distance inward from silhouette edge, normalized by bulb radius [0, 1]
    float inset = clamp(-d / max(radius, 1e-4f), 0.0f, 1.0f);

    // Palette tuned for crystal-clear amber/cognac liquid readability in both modes
    float3 rimContour = darkMode > 0.5f
        ? float3(0.54f, 0.23f, 0.03f)
        : float3(0.42f, 0.17f, 0.02f);
    float3 midAmber = darkMode > 0.5f
        ? float3(0.92f, 0.58f, 0.14f)
        : float3(0.84f, 0.48f, 0.09f);
    float3 causticGold = darkMode > 0.5f
        ? float3(1.00f, 0.87f, 0.44f)
        : float3(1.00f, 0.81f, 0.34f);
    float3 specWhite = float3(1.00f, 0.98f, 0.90f);

    // Rich Fresnel edge absorption: crisp darker rim, luminous amber interior
    float rimFactor = 1.0f - smoothstep(0.06f, 0.46f, inset);
    float3 col = mix(midAmber, rimContour, rimFactor * 0.88f);

    // Focused internal caustic glow in the lower-right belly of the bulb (refracted skylight)
    float2 causticCenter = float2(radius * 0.14f, radius * 0.22f);
    float causticDist = length((local - causticCenter) / float2(radius * 0.72f, radius * 0.58f));
    float caustic = smoothstep(1.0f, 0.12f, causticDist) * smoothstep(0.08f, 0.42f, inset);
    col = mix(col, causticGold, caustic * 0.82f);

    // Warm dark meniscus shadow near top tapered neck for 3D volume
    float neckShade = smoothstep(0.0f, -height * 0.85f, local.y);
    col = mix(col, rimContour * 1.15f, neckShade * 0.35f);

    // Razor-sharp curved specular crescent highlight on upper-left of bulb
    float2 specLocal = local - float2(-radius * 0.30f, -radius * 0.22f);
    // Rotate highlight ~28 deg to follow the teardrop curvature
    float2 rotSpec = float2(
        specLocal.x * 0.88f - specLocal.y * 0.47f,
        specLocal.x * 0.47f + specLocal.y * 0.88f
    );
    float specD = length(rotSpec / float2(radius * 0.17f, radius * 0.34f)) - 1.0f;
    float specMask = smoothstep(aa / max(radius * 0.22f, 1e-4f), -aa / max(radius * 0.22f, 1e-4f), specD);

    // Secondary crisp pinpoint glint on lower-right edge (internal total reflection)
    float2 glintLocal = local - float2(radius * 0.26f, radius * 0.34f);
    float glintD = length(glintLocal) - radius * 0.11f;
    float glintMask = smoothstep(aa, -aa, glintD);

    col = mix(col, specWhite, clamp(specMask * 0.94f + glintMask * 0.62f, 0.0f, 1.0f));

    // Rim is nearly opaque (0.98) for unmistakable sharpness; core is jewel-like translucent amber (0.86)
    float bodyAlpha = mix(0.87f, 0.98f, clamp(rimFactor + specMask + glintMask * 0.5f, 0.0f, 1.0f));
    compositeOver(accRGB, accA, col, mask * bodyAlpha * alphaScale);
}

// Renders a crisp tiny spherical splash droplet (ballistic micro-drop with rim + specular dot).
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
    float3 fillCol = darkMode > 0.5f ? float3(1.00f, 0.80f, 0.34f) : float3(0.95f, 0.66f, 0.18f);
    float3 col = mix(rimCol, fillCol, smoothstep(0.05f, 0.55f, inset));

    float glint = smoothstep(aa, -aa, length(local - float2(-radius * 0.30f, -radius * 0.30f)) - radius * 0.32f);
    col = mix(col, float3(1.0f, 0.98f, 0.90f), glint * 0.92f);

    compositeOver(accRGB, accA, col, mask * 0.95f * alphaScale);
}

// Multi-harmonic wave + impact ripple height at normalized x in [0, 1].
static inline float waveHeight(float x, float t, float progress) {
    float calm = smoothstep(0.94f, 1.0f, progress);
    float ampScale = mix(1.0f, 0.32f, calm);

    float w1 = sin(x * 7.0f + t * 3.1f) * 0.022f;
    float w2 = sin(x * 13.8f - t * 4.6f + 1.3f) * 0.011f;
    float w3 = sin(x * 24.0f + t * 6.9f - 0.7f) * 0.005f;

    float pourActive = 1.0f - smoothstep(0.95f, 1.0f, progress);
    float distCenter = abs(x - 0.5f);
    float rippleCenter = sin(distCenter * 36.0f - t * 12.5f) * exp(-distCenter * 5.2f) * 0.017f * pourActive;

    // Subtle secondary ripples from flanking droplet impact zones (x = 0.22 and x = 0.78)
    float distL = abs(x - 0.22f);
    float distR = abs(x - 0.78f);
    float rippleSide = (
        sin(distL * 42.0f - t * 11.0f + 1.2f) * exp(-distL * 9.0f) +
        sin(distR * 42.0f - t * 11.0f + 3.8f) * exp(-distR * 9.0f)
    ) * 0.0085f * pourActive;

    return (w1 + w2 + w3 + rippleCenter + rippleSide) * ampScale;
}

// Mode 0: Rich volumetric wine body behind card content (crisp waves, caustics, glossy rising bubbles).
static inline half4 renderCardBackground(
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

    // Keep a small lively wine pool visible even at early launch progress so drops splash immediately
    float p = clamp(progress, 0.0f, 1.0f);
    float effectiveLevel = mix(0.11f, 0.96f, p);
    float baseSurfaceY = 1.0f - effectiveLevel;

    float frontSurfaceY = baseSurfaceY + waveHeight(uv.x, time, p);
    float backSurfaceY = baseSurfaceY + waveHeight(uv.x + 0.19f, time * 0.84f + 1.5f, p) * 0.82f - 0.018f;

    float3 deepWine = darkMode > 0.5f
        ? float3(0.66f, 0.34f, 0.07f)
        : float3(0.70f, 0.36f, 0.05f);
    float3 midWine = darkMode > 0.5f
        ? float3(0.88f, 0.56f, 0.16f)
        : float3(0.90f, 0.54f, 0.11f);
    float3 brightWine = darkMode > 0.5f
        ? float3(1.00f, 0.82f, 0.38f)
        : float3(0.98f, 0.72f, 0.22f);
    float3 specularGold = darkMode > 0.5f
        ? float3(1.00f, 0.94f, 0.74f)
        : float3(0.88f, 0.62f, 0.16f);

    float3 accRGB = float3(0.0f);
    float accA = 0.0f;

    // 1. Back translucent wave layer (pixel-sharp crest)
    float backMask = smoothstep(backSurfaceY - aa, backSurfaceY + aa, uv.y);
    if (backMask > 0.001f) {
        float backAlpha = (darkMode > 0.5f ? 0.26f : 0.19f) * backMask;
        compositeOver(accRGB, accA, deepWine, backAlpha);
    }

    // 2. Front volumetric wine body with crisp refraction band, caustics & glossy bubbles
    float frontMask = smoothstep(frontSurfaceY - aa, frontSurfaceY + aa, uv.y);
    if (frontMask > 0.001f) {
        float depth = clamp((uv.y - frontSurfaceY) / max(effectiveLevel, 0.10f), 0.0f, 1.0f);

        // Drifting golden caustic light ribbons
        float c1 = sin(uv.x * 13.5f + uv.y * 8.5f - time * 2.4f);
        float c2 = sin(uv.x * 9.0f - uv.y * 12.5f + time * 1.8f + c1 * 0.85f);
        float caustic = pow(clamp(0.5f + 0.5f * sin(c1 + c2), 0.0f, 1.0f), 3.0f);
        caustic *= (1.0f - depth * 0.45f);

        // Thin darker sub-surface refraction line just below the bright wave crest
        float subCrestShade = exp(-max(uv.y - frontSurfaceY, 0.0f) * 62.0f) * 0.22f;

        float3 bodyCol = mix(brightWine, midWine, smoothstep(0.0f, 0.42f, depth));
        bodyCol = mix(bodyCol, deepWine, smoothstep(0.38f, 1.0f, depth));
        bodyCol *= (1.0f - subCrestShade);
        bodyCol += specularGold * (caustic * 0.24f);

        float baseAlpha = darkMode > 0.5f
            ? mix(0.36f, 0.54f, depth)
            : mix(0.28f, 0.46f, depth);
        float bodyA = clamp(baseAlpha + caustic * 0.09f, 0.0f, 0.72f) * frontMask;
        compositeOver(accRGB, accA, bodyCol, bodyA);

        // 3. Crisp glossy rising effervescent bubbles (distinct ring + specular glint, not fuzzy blobs)
        for (int i = 0; i < 8; i++) {
            float fi = float(i);
            float bx = (0.10f + 0.80f * hash21(float2(fi * 17.3f, 3.1f))) * aspect;
            float speed = 0.24f + 0.20f * hash21(float2(fi * 9.7f, 7.4f));
            float phase = fract(time * speed + hash21(float2(fi, 11.2f)));
            float by = 1.0f - phase * max(effectiveLevel - 0.03f, 0.04f);
            float sway = sin(time * 2.8f + fi * 2.3f) * 0.022f;
            float2 bPos = float2(bx + sway, by);
            float r = 0.015f + 0.011f * hash21(float2(fi, 5.9f));

            float inLiquid = smoothstep(frontSurfaceY + r * 1.4f, frontSurfaceY + r * 4.0f, by)
                * smoothstep(0.0f, 0.12f, phase);
            if (inLiquid <= 0.01f) {
                continue;
            }

            float2 bLocal = pAspect - bPos;
            float bd = length(bLocal) - r;
            float bMask = smoothstep(aa, -aa, bd);
            if (bMask > 0.001f) {
                float ring = smoothstep(r * 0.58f, r * 0.95f, length(bLocal));
                float glint = smoothstep(aa, -aa, length(bLocal - float2(-r * 0.34f, -r * 0.34f)) - r * 0.26f);
                float3 bCol = mix(brightWine, specularGold, clamp(ring * 0.65f + glint, 0.0f, 1.0f));
                float bAlpha = (ring * 0.55f + glint * 0.88f + 0.14f) * inLiquid * bMask;
                compositeOver(accRGB, accA, bCol, bAlpha * (darkMode > 0.5f ? 0.78f : 0.68f));
            }
        }
    }

    // 4. Crisp luminous golden meniscus line along the front wave crest
    float meniscusDist = abs(uv.y - frontSurfaceY);
    float meniscusCore = smoothstep(aa * 1.9f, 0.0f, meniscusDist);
    float meniscusGlow = exp(-meniscusDist * 95.0f) * 0.45f;
    float meniscusA = clamp(meniscusCore * 0.85f + meniscusGlow, 0.0f, 0.92f)
        * (darkMode > 0.5f ? 0.92f : 0.78f);
    if (meniscusA > 0.005f) {
        compositeOver(accRGB, accA, specularGold, meniscusA);
    }

    return half4(half3(accRGB), half(accA));
}

// Mode 1: Foreground sculpted wine droplets ("酒滴"), pouring lip bead, & ballistic impact splashes.
// Drawn OVER the card content so droplets are crystal-clear and never buried behind the app icon.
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

    float p = clamp(progress, 0.0f, 1.0f);
    float effectiveLevel = mix(0.11f, 0.96f, p);
    float baseSurfaceY = 1.0f - effectiveLevel;
    float frontSurfaceY = baseSurfaceY + waveHeight(uv.x, time, p);
    float pourFade = 1.0f - smoothstep(0.94f, 0.995f, p);

    float3 accRGB = float3(0.0f);
    float accA = 0.0f;

    if (pourFade <= 0.005f) {
        return half4(0.0h);
    }

    float3 rimContour = darkMode > 0.5f ? float3(0.54f, 0.23f, 0.03f) : float3(0.42f, 0.17f, 0.02f);
    float3 brightWine = darkMode > 0.5f ? float3(1.00f, 0.80f, 0.36f) : float3(0.95f, 0.67f, 0.20f);
    float3 specWhite = float3(1.00f, 0.98f, 0.90f);

    // Three staggered wine-droplet columns:
    //   - Center (x = 0.50): primary rich pouring lip + largest gleaming teardrops
    //   - Left  (x = 0.18) & Right (x = 0.82): clean side margins unobstructed by the centered app icon!
    constexpr float colX[3] = { 0.50f, 0.17f, 0.83f };
    constexpr float colSpeed[3] = { 1.18f, 0.86f, 0.96f };
    constexpr float colPhase[3] = { 0.00f, 0.37f, 0.69f };
    constexpr float colRadius[3] = { 0.044f, 0.034f, 0.036f };

    for (int c = 0; c < 3; c++) {
        float cx = colX[c];
        float cxAspect = cx * aspect;
        float surfaceAtCol = baseSurfaceY + waveHeight(cx, time, p);
        float baseR = colRadius[c];

        // 1. Swelling hanging meniscus bead at top lip (pinches off rhythmically into each droplet)
        float cycleRaw = time * colSpeed[c] + colPhase[c];
        float cycleFrac = fract(cycleRaw);
        float cycleId = floor(cycleRaw);

        // Hanging pendant drop grows at top edge during [0.0, 0.26], then detaches and falls during [0.26, 0.82],
        // and splashes at impact during [0.82, 1.00] (also overlapping with previous droplet's splash!)
        float hangPhase = smoothstep(0.0f, 0.28f, cycleFrac);
        float detachFade = 1.0f - smoothstep(0.24f, 0.32f, cycleFrac);
        if (detachFade > 0.01f && surfaceAtCol > 0.12f) {
            float hangR = baseR * mix(0.42f, 0.92f, hangPhase);
            float hangY = mix(-0.005f, baseR * 1.45f, hangPhase * hangPhase);
            drawWineDroplet(
                accRGB, accA,
                pAspect,
                float2(cxAspect, hangY),
                hangR,
                1.55f + 0.55f * hangPhase,
                time * 8.0f + float(c) * 2.0f,
                aa,
                detachFade * pourFade,
                darkMode
            );
        }

        // 2. Falling sculpted teardrop accelerating under gravity from top lip to the liquid surface
        // Evaluate two consecutive drops (current & previous) so splashes never clip abruptly at wrap
        for (int k = 0; k < 2; k++) {
            // Offset so localAge == 0 is the detach moment (0.24 into cycle)
            float localAge = (cycleFrac - 0.24f) + float(k);
            float dropId = cycleId - float(k);
            float fallDuration = 0.56f;

            if (localAge >= 0.0f && localAge <= fallDuration) {
                float u = localAge / fallDuration;
                // Gravity trajectory: y = startY + (surfaceY - startY) * u^2
                float startY = baseR * 1.35f;
                float fallDist = max(surfaceAtCol - startY, 0.04f);
                float dropY = startY + fallDist * (u * u);

                // Tiny organic horizontal sway
                float jitter = (hash11(dropId * 13.7f + float(c) * 5.1f) - 0.5f) * 0.018f * aspect;
                float dropX = cxAspect + jitter * smoothstep(0.0f, 0.4f, u);

                // Gently elongates as velocity increases, then squishes slightly right before impact
                float stretch = mix(1.75f, 2.38f, smoothstep(0.0f, 0.88f, u));
                float rScale = mix(0.92f, 1.06f, smoothstep(0.0f, 0.25f, u));
                float fadeOut = 1.0f - smoothstep(0.92f, 1.0f, u);

                // Faint vertical golden slipstream filament trailing behind the center droplet
                if (c == 0 && u > 0.05f && u < 0.90f) {
                    float tailTop = max(0.0f, dropY - baseR * 5.2f);
                    float tailBot = dropY - baseR * 1.6f;
                    if (uv.y >= tailTop && uv.y <= tailBot) {
                        float tailT = clamp((uv.y - tailTop) / max(tailBot - tailTop, 1e-4f), 0.0f, 1.0f);
                        float halfW = baseR * 0.16f * tailT;
                        float dx = abs(pAspect.x - dropX);
                        float filMask = smoothstep(halfW + aa, max(halfW - aa, 0.0f), dx);
                        float filA = filMask * tailT * (1.0f - u * 0.4f) * 0.45f * pourFade;
                        compositeOver(accRGB, accA, brightWine, filA);
                    }
                }

                // Only draw above the rising wine surface
                if (dropY <= surfaceAtCol + baseR * 0.4f) {
                    drawWineDroplet(
                        accRGB, accA,
                        pAspect,
                        float2(dropX, dropY),
                        baseR * rScale,
                        stretch,
                        time * 13.0f + dropId * 3.1f,
                        aa,
                        fadeOut * pourFade,
                        darkMode
                    );
                }
            }

            // 3. Ballistic splash crown & flying micro-droplets right after impact!
            float splashAge = localAge - fallDuration;
            float splashDuration = 0.42f;
            if (splashAge >= 0.0f && splashAge <= splashDuration && surfaceAtCol < 0.97f) {
                float su = splashAge / splashDuration;
                float splashFade = smoothstep(0.0f, 0.08f, su) * (1.0f - smoothstep(0.55f, 1.0f, su));

                // Expanding meniscus splash crown arc at the impact site
                float crownRx = baseR * mix(0.65f, 2.8f, sqrt(su));
                float crownRy = baseR * 0.55f * sin(su * 3.14159f);
                float2 crownLocal = pAspect - float2(cxAspect, surfaceAtCol);
                if (crownLocal.y <= aa * 2.0f && crownLocal.y > -crownRy - baseR) {
                    float ellipseD = abs(length(crownLocal / float2(max(crownRx, 1e-4f), max(crownRy + 0.008f, 1e-4f))) - 1.0f) * crownRx;
                    float crownMask = smoothstep(aa * 1.8f, 0.0f, ellipseD);
                    float3 crownCol = mix(brightWine, specWhite, 0.55f);
                    compositeOver(accRGB, accA, crownCol, crownMask * splashFade * 0.85f * pourFade);
                }

                // 4 crisp parabolic micro-droplets shooting left & right out of the impact point
                int orbCount = (c == 0) ? 4 : 2;
                for (int s = 0; s < orbCount; s++) {
                    float side = (s % 2 == 0) ? -1.0f : 1.0f;
                    float tier = (s >= 2) ? 1.45f : 0.88f;
                    float hSeed = hash11(dropId * 29.1f + float(c * 7 + s * 3));
                    float vx = side * (0.09f + 0.06f * hSeed) * tier * (c == 0 ? 1.0f : 0.72f);
                    float vy = (0.19f + 0.08f * hSeed) * (s >= 2 ? 0.82f : 1.05f) * (c == 0 ? 1.0f : 0.78f);
                    float grav = 0.58f;

                    float ox = cxAspect + vx * su;
                    float oy = surfaceAtCol - vy * su + 0.5f * grav * su * su;
                    float orbR = baseR * (s >= 2 ? 0.25f : 0.35f) * mix(1.0f, 0.68f, su);

                    if (oy <= surfaceAtCol + orbR) {
                        drawSplashOrb(
                            accRGB, accA,
                            pAspect,
                            float2(ox, oy),
                            orbR,
                            aa,
                            splashFade * pourFade,
                            darkMode
                        );
                    }
                }
            }
        }
    }

    // Subtle foreground crisp meniscus specular glint across the liquid crest (dimmed over center icon)
    float crestDist = abs(uv.y - frontSurfaceY);
    float crestMask = smoothstep(aa * 1.4f, 0.0f, crestDist);
    if (crestMask > 0.005f) {
        float iconAvoid = mix(0.35f, 1.0f, smoothstep(0.16f, 0.32f, abs(uv.x - 0.5f)));
        float shimmer = 0.55f + 0.45f * sin(uv.x * 16.0f - time * 5.0f);
        compositeOver(accRGB, accA, mix(brightWine, specWhite, shimmer * 0.65f), crestMask * 0.46f * iconAvoid * pourFade);
    }

    // Thin top-lip gilded wine rim accent
    float topRim = smoothstep(aa * 2.2f, 0.0f, uv.y) * smoothstep(0.45f, 0.05f, abs(uv.x - 0.5f));
    if (topRim > 0.005f) {
        compositeOver(accRGB, accA, mix(rimContour, brightWine, 0.7f), topRim * 0.45f * pourFade);
    }

    return half4(half3(accRGB), half(accA));
}

// Mode 2: Wide horizontal status-banner wine-pour loader for downloads & installations.
//   progress >= 0 : fills smoothly left-to-right to `progress` with a curved advancing liquid front,
//                   shimmering amber caustics, rising bubbles, and falling wine droplets splashing into the frontier
//   progress < 0  : indeterminate living golden wine wave across the banner + rhythmic falling wine droplets
static inline half4 renderBanner(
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
    float p = indeterminate ? 1.0f : clamp(progress, 0.0f, 1.0f);

    float3 deepWine = darkMode > 0.5f ? float3(0.68f, 0.36f, 0.07f) : float3(0.72f, 0.37f, 0.05f);
    float3 midWine = darkMode > 0.5f ? float3(0.92f, 0.60f, 0.17f) : float3(0.91f, 0.55f, 0.11f);
    float3 brightWine = darkMode > 0.5f ? float3(1.00f, 0.84f, 0.40f) : float3(0.98f, 0.72f, 0.22f);
    float3 specGold = darkMode > 0.5f ? float3(1.00f, 0.95f, 0.78f) : float3(0.86f, 0.58f, 0.12f);

    float3 accRGB = float3(0.0f);
    float accA = 0.0f;

    // 1. Smoothly sloped liquid pouring front (natural rounded meniscus nose instead of vertical cliff)
    float waveProfile = sin(uv.x * 13.0f - time * 3.8f) * 0.055f + sin(uv.x * 26.0f + time * 5.6f) * 0.025f;
    float surfaceY;
    float backWaveY;
    if (indeterminate) {
        surfaceY = 0.52f + waveProfile * 1.35f;
        backWaveY = 0.47f + sin(uv.x * 11.0f - time * 2.9f + 1.4f) * 0.06f;
    } else {
        // Liquid rides high across [0, p] and curves smoothly down into a natural advancing wave nose at x = p
        float noseWidth = 0.065f;
        float noseT = clamp((uv.x - (p - noseWidth)) / noseWidth, 0.0f, 1.0f);
        float noseDrop = noseT * noseT * (3.0f - 2.0f * noseT); // smoothstep S-curve
        float baseH = 0.22f + waveProfile;
        surfaceY = mix(baseH, 1.04f, noseDrop);
        backWaveY = mix(0.16f + sin(uv.x * 11.0f - time * 3.0f + 1.5f) * 0.045f, 1.04f, smoothstep(p - noseWidth * 1.15f, p + 0.01f, uv.x));
    }

    // Back translucent wave layer
    float backMask = smoothstep(backWaveY - aa, backWaveY + aa, uv.y);
    if (backMask > 0.001f && (indeterminate || p > 0.005f)) {
        compositeOver(accRGB, accA, deepWine, (darkMode > 0.5f ? 0.24f : 0.18f) * backMask);
    }

    // Front volumetric wine wave with flowing caustics & shimmering highlight sweep
    float frontMask = smoothstep(surfaceY - aa, surfaceY + aa, uv.y);
    if (frontMask > 0.001f && (indeterminate || p > 0.005f)) {
        float depth = clamp((uv.y - surfaceY) / max(1.0f - surfaceY, 0.12f), 0.0f, 1.0f);
        float c1 = sin(uv.x * 24.0f + uv.y * 7.0f - time * 3.2f);
        float c2 = sin(uv.x * 15.0f - uv.y * 11.0f + time * 2.3f);
        float caustic = pow(clamp(0.5f + 0.5f * sin(c1 + c2), 0.0f, 1.0f), 3.0f);

        // Travelling golden gleam sweeping left-to-right along the download progress fill
        float sweepX = fract(time * 0.42f) * 1.3f - 0.15f;
        float sweep = exp(-pow((uv.x - sweepX) * 6.5f, 2.0f)) * 0.22f;

        float3 col = mix(brightWine, midWine, smoothstep(0.0f, 0.45f, depth));
        col = mix(col, deepWine, smoothstep(0.45f, 1.0f, depth));
        col += specGold * (caustic * 0.26f + sweep);

        float a = (darkMode > 0.5f ? mix(0.36f, 0.54f, depth) : mix(0.28f, 0.46f, depth)) * frontMask;
        compositeOver(accRGB, accA, col, a);

        // Crisp glossy rising bubbles inside the wine wave
        for (int b = 0; b < 6; b++) {
            float fb = float(b);
            float maxX = indeterminate ? 0.94f : max(p - 0.03f, 0.04f);
            float bNormX = (0.06f + 0.88f * hash11(fb * 13.7f + 2.3f)) * maxX;
            float bPhase = fract(time * (0.35f + 0.18f * hash11(fb * 5.9f)) + hash11(fb * 9.1f));
            float by = 1.0f - bPhase * 0.68f;
            float r = 0.038f + 0.022f * hash11(fb * 3.7f);
            if (by > surfaceY + r * 1.8f) {
                float2 bLocal = pAspect - float2(bNormX * aspect + sin(time * 3.0f + fb) * 0.05f, by);
                float bd = length(bLocal) - r;
                float bMask = smoothstep(aa, -aa, bd);
                if (bMask > 0.001f) {
                    float ring = smoothstep(r * 0.55f, r * 0.95f, length(bLocal));
                    float glint = smoothstep(aa, -aa, length(bLocal - float2(-r * 0.30f, -r * 0.30f)) - r * 0.28f);
                    compositeOver(accRGB, accA, specGold, (ring * 0.55f + glint * 0.88f) * bMask * 0.78f);
                }
            }
        }
    }

    // Crisp luminous meniscus rim following the entire curved wine wave & advancing nose
    if (indeterminate || p > 0.005f) {
        float crestDist = abs(uv.y - surfaceY);
        float crest = smoothstep(aa * 1.9f, 0.0f, crestDist) * smoothstep(1.01f, 0.96f, surfaceY);
        if (crest > 0.005f) {
            compositeOver(accRGB, accA, specGold, crest * (darkMode > 0.5f ? 0.90f : 0.82f));
        }
    }

    // 2. Crisp falling wine droplets ("酒滴") dripping onto the wine surface (always landing on liquid!)
    int dropSlots = indeterminate ? 4 : 3;
    for (int i = 0; i < dropSlots; i++) {
        float fi = float(i);
        float rate = 0.88f + 0.20f * hash11(fi * 7.3f + 1.1f);
        float raw = time * rate + fi * 0.33f;
        float age = fract(raw);
        float cycleId = floor(raw);

        float dropNormX;
        if (indeterminate) {
            dropNormX = 0.14f + 0.72f * ((fi + 0.5f) / float(dropSlots)) + (hash11(cycleId * 5.7f + fi) - 0.5f) * 0.06f;
        } else {
            // Drip directly onto the advancing frontier and trailing wave (never onto empty air ahead of `p`)
            float backOffset = (i == 0) ? 0.025f : ((i == 1) ? 0.11f : 0.24f);
            float target = p - backOffset;
            if (target < 0.04f && i > 0) {
                continue;
            }
            dropNormX = clamp(target, 0.05f, max(p - 0.015f, 0.05f));
        }

        float dropX = dropNormX * aspect;
        float dropWave = sin(dropNormX * 13.0f - time * 3.8f) * 0.055f + sin(dropNormX * 26.0f + time * 5.6f) * 0.025f;
        float dropSurfaceY = indeterminate ? (0.52f + dropWave * 1.35f) : (0.26f + dropWave);
        float r = (i == 0) ? 0.098f : 0.078f;

        if (age < 0.66f) {
            float u = age / 0.66f;
            float dropY = mix(-0.04f, dropSurfaceY + 0.02f, u * u);
            float fade = smoothstep(0.0f, 0.12f, u) * (1.0f - smoothstep(0.90f, 1.0f, u));
            drawWineDroplet(
                accRGB, accA,
                pAspect,
                float2(dropX, dropY),
                r,
                1.95f + 0.35f * u,
                time * 12.0f + fi * 2.0f,
                aa,
                fade * 0.94f,
                darkMode
            );
        } else {
            float su = (age - 0.66f) / 0.34f;
            float sFade = smoothstep(0.0f, 0.12f, su) * (1.0f - smoothstep(0.55f, 1.0f, su));
            for (int s = 0; s < 2; s++) {
                float side = (s == 0) ? -1.0f : 1.0f;
                float ox = dropX + side * (0.18f * su);
                float oy = dropSurfaceY - 0.34f * su + 0.48f * su * su;
                drawSplashOrb(accRGB, accA, pAspect, float2(ox, oy), r * 0.34f * (1.0f - 0.35f * su), aa, sFade, darkMode);
            }
        }
    }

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
    if (u.mode > 1.5f) {
        return renderBanner(in.position.xy, u.size, u.time, u.progress, u.darkMode);
    }
    if (u.mode > 0.5f) {
        return renderCardForeground(in.position.xy, u.size, u.time, u.progress, u.darkMode);
    }
    return renderCardBackground(in.position.xy, u.size, u.time, u.progress, u.darkMode);
}
