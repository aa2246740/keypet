import Foundation

// KeyPet 纯原生 Metal 着色器（NWH8 v2 任意骨架多材质单 draw call + NWP1 挂点饰品 + 键盘 + 阴影 + 光环 + 纯 GPU 2D HUD）
let KEYPET_METAL_SHADER_SOURCE: String = """
#include <metal_stdlib>
using namespace metal;

struct SimpleVertex {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
};

struct KeycapVertex {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
    float isTop;
};

struct KeycapInstance {
    float4x4 modelMatrix;
    float4 uvRect;
    float4 sideColor;
    float4 emissive;
};

struct FrameUniforms {
    float4x4 viewProj;
    float4 cameraPos;
    float4 keyDir;
    float4 fillDir;
    float4 rimDir;
    float time;
    float _pad0;
    float _pad1;
    float _pad2;
};

struct SimpleUniforms {
    float4x4 modelMatrix;
    float4 baseColor;
    float4 emissive;
    float roughness;
    float unlit;
    float opacity;
    float _pad;
};

struct KeycapGroupUniforms {
    float4x4 kbModelMatrix;
    float4 keyDir;
    float4 fillDir;
};

struct AuraUniforms {
    float4x4 modelMatrix;
    float time;
    float intensity;
    float tier;
    float _pad;
};

inline float3x3 upper3x3(float4x4 m) {
    return float3x3(m[0].xyz, m[1].xyz, m[2].xyz);
}

// ---------------- 1. 通用简单几何（桌垫 / 键盘壳 / 3D 鼠标 / 提示小旗） ----------------
struct SimpleOut {
    float4 position [[position]];
    float3 normalW;
    float3 posW;
    float2 uv;
};

vertex SimpleOut kp_simple_vert(
    uint vid [[vertex_id]],
    const device SimpleVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant SimpleUniforms &u [[buffer(2)]]
) {
    SimpleVertex v = verts[vid];
    float4 wp = u.modelMatrix * float4(v.px, v.py, v.pz, 1.0);
    SimpleOut out;
    out.position = frame.viewProj * wp;
    out.posW = wp.xyz;
    out.normalW = normalize(upper3x3(u.modelMatrix) * float3(v.nx, v.ny, v.nz));
    out.uv = float2(v.u, v.v);
    return out;
}

fragment float4 kp_simple_frag(
    SimpleOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant SimpleUniforms &u [[buffer(2)]]
) {
    float3 base = u.baseColor.xyz;
    if (u.unlit > 0.5) {
        float a = clamp(u.opacity, 0.0, 1.0);
        return float4(base * a, a);
    }
    float3 N = normalize(in.normalW);
    float3 V = normalize(frame.cameraPos.xyz - in.posW);
    float ndl = max(dot(N, frame.keyDir.xyz), 0.0);
    float fill = max(dot(N, frame.fillDir.xyz), 0.0);
    float sky = N.y * 0.5 + 0.5;
    float3 lit = base * (0.48 + 0.44 * ndl + 0.14 * fill + 0.10 * sky);
    float3 H = normalize(frame.keyDir.xyz + V);
    float sm = 1.0 - clamp(u.roughness, 0.04, 1.0);
    float shin = mix(10.0, 42.0, sm);
    float spec = pow(max(dot(N, H), 0.0), shin) * (sm * sm) * 0.11;
    lit += float3(1.0, 0.99, 0.96) * spec + u.emissive.xyz;
    float a = clamp(u.opacity, 0.0, 1.0);
    return float4(clamp(lit, 0.0, 1.0) * a, a);
}

// ---------------- 2. 柔化接地阴影 ----------------
vertex SimpleOut kp_shadow_vert(
    uint vid [[vertex_id]],
    const device SimpleVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant SimpleUniforms &u [[buffer(2)]]
) {
    SimpleVertex v = verts[vid];
    float4 wp = u.modelMatrix * float4(v.px, v.py, v.pz, 1.0);
    SimpleOut out;
    out.position = frame.viewProj * wp;
    out.posW = wp.xyz;
    out.normalW = float3(0, 1, 0);
    out.uv = float2(v.u, v.v);
    return out;
}

fragment float4 kp_shadow_frag(
    SimpleOut in [[stage_in]],
    constant SimpleUniforms &u [[buffer(2)]]
) {
    float2 p = in.uv * 2.0 - 1.0;
    float r = length(p);
    if (r >= 1.0) discard_fragment();
    float a = pow(1.0 - r * r, 2.2) * u.opacity;
    if (a < 0.002) discard_fragment();
    return float4(u.baseColor.xyz * a, a);
}

// ---------------- 3. 实例化 65% 机械键盘键帽 ----------------
struct KeycapOut {
    float4 position [[position]];
    float3 normalW;
    float2 uv;
    float isTop;
    float3 sideColor;
    float4 emissive;
};

vertex KeycapOut kp_keycap_vert(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device KeycapVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant KeycapGroupUniforms &grp [[buffer(2)]],
    const device KeycapInstance *insts [[buffer(3)]]
) {
    KeycapVertex v = verts[vid];
    KeycapInstance inst = insts[iid];
    float4x4 wm = grp.kbModelMatrix * inst.modelMatrix;
    float4 wp = wm * float4(v.px, v.py, v.pz, 1.0);
    float3x3 m3 = upper3x3(wm);
    float3 nX = m3[0], nY = m3[1], nZ = m3[2];
    float3 invSq = float3(
        1.0 / max(dot(nX, nX), 1e-6),
        1.0 / max(dot(nY, nY), 1e-6),
        1.0 / max(dot(nZ, nZ), 1e-6)
    );
    KeycapOut out;
    out.position = frame.viewProj * wp;
    out.normalW = normalize(m3 * (float3(v.nx, v.ny, v.nz) * invSq));
    out.uv = inst.uvRect.xy + float2(v.u, v.v) * inst.uvRect.zw;
    out.isTop = v.isTop;
    out.sideColor = inst.sideColor.xyz;
    out.emissive = inst.emissive;
    return out;
}

fragment float4 kp_keycap_frag(
    KeycapOut in [[stage_in]],
    constant KeycapGroupUniforms &grp [[buffer(2)]],
    texture2d<float> atlasTex [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float3 N = normalize(in.normalW);
    float ndl = max(dot(N, grp.keyDir.xyz), 0.0);
    float fill = max(dot(N, grp.fillDir.xyz), 0.0);
    float3 base = (in.isTop > 0.5) ? atlasTex.sample(samp, in.uv).rgb : in.sideColor;
    float3 lit = base * (0.62 + 0.44 * ndl + 0.16 * fill * float3(1.0, 0.99, 0.94));
    if (in.isTop > 0.5 && in.emissive.a > 0.001) {
        lit += in.emissive.rgb * in.emissive.a;
    }
    return float4(clamp(lit, 0.0, 1.0), 1.0);
}

// ---------------- 4. 三层暗核紫焰觉醒特效（背焰 / 脚底魔法阵冲击波 / 前景火舌） ----------------
struct AuraOut {
    float4 position [[position]];
    float2 uv;
};

vertex AuraOut kp_aura_vert(
    uint vid [[vertex_id]],
    const device SimpleVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant AuraUniforms &u [[buffer(2)]]
) {
    SimpleVertex v = verts[vid];
    AuraOut out;
    out.position = frame.viewProj * (u.modelMatrix * float4(v.px, v.py, v.pz, 1.0));
    out.uv = float2(v.u, v.v);
    return out;
}

inline float kp_hash11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

inline float kp_noise1D(float x) {
    float i = floor(x);
    float f = fract(x);
    f = f * f * (3.0 - 2.0 * f);
    return mix(kp_hash11(i), kp_hash11(i + 1.0), f);
}

fragment float4 kp_aura_plume_frag(
    AuraOut in [[stage_in]],
    constant AuraUniforms &u [[buffer(2)]]
) {
    if (u.intensity < 0.02) discard_fragment();
    float2 p = float2((in.uv.x - 0.5) * 2.0, in.uv.y);
    if (p.y < 0.02 || p.y > 0.94) discard_fragment();

    float upwardSway = 0.048 * sin(p.y * 8.5 - u.time * 7.2 + p.x * 2.1) * smoothstep(0.10, 0.70, p.y);
    float taperX = (p.x + upwardSway) / mix(0.92, 0.52, smoothstep(0.08, 0.84, p.y));
    float hEnv = 1.0 - smoothstep(0.58, 0.98, abs(taperX));
    if (hEnv < 0.01) discard_fragment();

    float colCoord1 = taperX * 6.4 + 0.35 * sin(p.y * 5.0 - u.time * 5.5);
    float colCoord2 = taperX * 13.5 - 0.28 * cos(p.y * 7.5 - u.time * 8.0) + 3.7;
    float spire1 = pow(1.0 - abs(kp_noise1D(colCoord1 + sin(u.time * 1.7) * 0.4) * 2.0 - 1.0), 1.25);
    float spire2 = pow(1.0 - abs(kp_noise1D(colCoord2 - u.time * 1.3) * 2.0 - 1.0), 1.55);

    float asymBias = 0.065 * sin(taperX * 3.7 + 0.9) + 0.045 * cos(taperX * 5.3 - 0.5);
    float sh = (abs(taperX) - 0.24) / 0.32;
    float shoulderFlare = 0.34 + 0.18 * exp(-(sh * sh)) + asymBias;
    float maxFlameY = (shoulderFlare + 0.22 * spire1 + 0.11 * spire2) * hEnv * u.intensity;

    float f = maxFlameY - p.y;
    float bottomFade = smoothstep(0.02, 0.12, p.y);
    float fw = max(fwidth(f), 0.010);

    float outerFlame = smoothstep(-fw, fw, f) * bottomFade;
    float midFlame = smoothstep(0.055 - fw, 0.055 + fw, f) * bottomFade;
    float darkCore = smoothstep(0.135 - fw, 0.135 + fw, f) * bottomFade;
    float neonGlow = smoothstep(-0.065, 0.02, f) * 0.42 * bottomFade * hEnv * u.intensity;

    float3 colNeonOuter = float3(0.88, 0.26, 0.98);
    float3 colRoyalMid  = float3(0.56, 0.12, 0.92);
    float3 colAbyssCore = mix(float3(0.11, 0.03, 0.21), float3(0.24, 0.06, 0.42), spire2 * 0.65);

    float3 col = mix(colNeonOuter, colRoyalMid, midFlame);
    col = mix(col, colAbyssCore, darkCore);
    float inkEdge = outerFlame * (1.0 - smoothstep(0.0, 0.022, f));
    col = mix(col, float3(0.09, 0.02, 0.18), inkEdge * 0.92);

    float3 finalRgb = mix(float3(0.76, 0.22, 0.98), col, outerFlame);
    float alpha = clamp(max(neonGlow, outerFlame * 0.96) * smoothstep(0.0, 0.2, u.intensity), 0.0, 0.97);
    if (alpha < 0.01) discard_fragment();
    return float4(finalRgb * alpha, alpha);
}

fragment float4 kp_aura_front_frag(
    AuraOut in [[stage_in]],
    constant AuraUniforms &u [[buffer(2)]]
) {
    if (u.intensity < 0.05) discard_fragment();
    float2 p = float2((in.uv.x - 0.5) * 2.0, in.uv.y);
    float hMask = 1.0 - smoothstep(0.62, 0.98, abs(p.x));

    float sway = 0.025 * sin(p.y * 9.0 - u.time * 7.5);
    float s1 = pow(1.0 - abs(kp_noise1D((p.x + sway) * 8.5 + 1.2) * 2.0 - 1.0), 1.35);
    float s2 = pow(1.0 - abs(kp_noise1D((p.x - sway) * 17.0 - u.time * 2.2) * 2.0 - 1.0), 1.80);
    float centerDip = mix(0.62, 1.0, smoothstep(0.08, 0.42, abs(p.x)));
    float maxH = (0.22 + 0.52 * s1 + 0.22 * s2) * centerDip * hMask * u.intensity;

    float f = maxH - p.y;
    float bMask = smoothstep(0.0, 0.10, p.y);
    float fw = max(fwidth(f), 0.016);
    float outer = smoothstep(-fw, fw, f) * bMask;
    float darkIn = smoothstep(0.14 - fw, 0.14 + fw, f) * bMask;

    float streakX = pow(1.0 - abs(kp_noise1D(p.x * 22.0 + 5.1) * 2.0 - 1.0), 4.0);
    float streakY = smoothstep(0.15, 0.45, p.y) * (1.0 - smoothstep(0.55, 0.95, p.y))
                  * (0.5 + 0.5 * sin(p.y * 12.0 - u.time * 9.0));
    float soulStreak = streakX * streakY * (1.0 - smoothstep(0.0, 0.42, abs(p.x))) * 0.48 * u.intensity;

    if (outer < 0.01 && soulStreak < 0.02) discard_fragment();

    float3 flameCol = mix(float3(0.86, 0.25, 0.98), float3(0.14, 0.03, 0.26), darkIn);
    float ink = outer * (1.0 - smoothstep(0.0, 0.038, f));
    flameCol = mix(flameCol, float3(0.08, 0.02, 0.16), ink * 0.88);

    float alpha = clamp(max(outer * 0.88, soulStreak), 0.0, 0.90);
    float3 outCol = outer > 0.05 ? flameCol : float3(0.28, 0.06, 0.48);
    return float4(outCol * alpha, alpha);
}

fragment float4 kp_aura_floor_frag(
    AuraOut in [[stage_in]],
    constant AuraUniforms &u [[buffer(2)]]
) {
    if (u.intensity < 0.05) discard_fragment();
    float2 p = (in.uv - 0.5) * 2.0;
    float r = length(p);
    if (r > 0.98 || r < 0.20) discard_fragment();

    float ang = atan2(p.y, p.x);
    float w1 = fract(u.time * 0.95);
    float r1 = mix(0.26, 0.95, w1);
    float ring1 = (1.0 - smoothstep(0.0, 0.026, abs(r - r1))) * (1.0 - w1);

    float w2 = fract(u.time * 0.95 + 0.5);
    float r2 = mix(0.26, 0.95, w2);
    float ring2 = (1.0 - smoothstep(0.0, 0.022, abs(r - r2))) * (1.0 - w2);

    float dash = step(0.32, fract((ang / 6.2831853) * 18.0 - u.time * 0.75));
    float innerHalo = (1.0 - smoothstep(0.0, 0.015, abs(r - 0.58))) * dash * 0.85;

    float total = (ring1 + ring2 * 0.85 + innerHalo) * u.intensity;
    float3 col = mix(float3(0.54, 0.16, 0.92), float3(0.88, 0.35, 0.98), smoothstep(0.35, 0.85, r));
    float alpha = clamp(total * 0.78, 0.0, 0.82);
    if (alpha < 0.01) discard_fragment();
    return float4(col * alpha, alpha);
}

// ---------------- 5. 纯 GPU 2D HUD 几何与精灵 ----------------
struct HudGeoVertex {
    float2 posPx;
    float2 uv;
    float4 color;
    float mode;
    float param;
    float _p0;
    float _p1;
};

struct HudGeoOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    float mode;
    float param;
};

vertex HudGeoOut kp_hud_geo_vert(
    uint vid [[vertex_id]],
    const device HudGeoVertex *verts [[buffer(0)]],
    constant float2 &viewportPx [[buffer(1)]]
) {
    HudGeoVertex v = verts[vid];
    float2 ndc = float2((v.posPx.x / viewportPx.x) * 2.0 - 1.0, 1.0 - (v.posPx.y / viewportPx.y) * 2.0);
    HudGeoOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.uv = v.uv; out.color = v.color; out.mode = v.mode; out.param = v.param;
    return out;
}

fragment float4 kp_hud_geo_frag(HudGeoOut in [[stage_in]]) {
    float a = in.color.a;
    if (in.mode > 1.5) {
        float r = length(in.uv);
        if (r > 1.02 || r < in.param - 0.16) discard_fragment();
        float aa = max(fwidth(r), 0.05);
        a *= smoothstep(in.param - aa, in.param + aa * 0.5, r) * (1.0 - smoothstep(1.0 - aa, 1.0 + aa * 0.5, r));
    } else if (in.mode > 0.5) {
        float r = length(in.uv);
        if (r > 1.0) discard_fragment();
        a *= (1.0 - smoothstep(0.55, 1.0, r));
    }
    if (a < 0.002) discard_fragment();
    return float4(in.color.rgb * a, a);
}

struct HudSpriteInstance {
    float4 rectPx;
    float4 uvRect;
    float alpha;
    float _p0; float _p1; float _p2;
};

struct HudSpriteOut {
    float4 position [[position]];
    float2 uv;
    float alpha;
};

vertex HudSpriteOut kp_hud_sprite_vert(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant float2 &viewportPx [[buffer(1)]],
    const device HudSpriteInstance *insts [[buffer(2)]]
) {
    const float2 c[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
    const float2 u[4] = { float2(0,0), float2(1,0), float2(0,1), float2(1,1) };
    HudSpriteInstance inst = insts[iid];
    float2 p = inst.rectPx.xy + c[vid] * inst.rectPx.zw;
    HudSpriteOut out;
    out.position = float4((p.x / viewportPx.x) * 2.0 - 1.0, 1.0 - (p.y / viewportPx.y) * 2.0, 0.0, 1.0);
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, u[vid]);
    out.alpha = inst.alpha;
    return out;
}

fragment float4 kp_hud_sprite_frag(
    HudSpriteOut in [[stage_in]],
    texture2d<float> atlasTex [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float4 c = atlasTex.sample(samp, in.uv) * in.alpha;
    if (c.a < 0.002) discard_fragment();
    return c;
}

// ---------------- 6. NWH8 v2 任意骨架多材质单 draw call 角色着色器 ----------------
struct KeyPetVertex {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
    uchar4 color;
    uchar4 joints;
    uchar4 weights;
    uchar4 matPad;
};

struct KeyPetMorphDelta {
    short dx, dy, dz;
    short dnx, dny, dnz;
};

struct KeyPetMaterialGPU {
    float4 baseFactor;
    float4 params; // (roughness, flags, 0, 0)
};

struct KeyPetUniforms {
    float4x4 modelMatrix;
    float4 shadowTint;
    float4 outlineColor;
    float4 morphWeights0;
    float4 morphWeights1;
    float4 morphMeta;       // (morphCount, affectedCount, isCel, awakenGlow)
    float4 morphPosScale0;
    float4 morphPosScale1;
    float4 morphNrmScale0;
    float4 morphNrmScale1;
    float4 outlineAndEye;   // (outlineThickness, eyeProceduralMix, fierceSlant, sparkle)
    float4 eyeLeftParams;
    float4 eyeRightParams;
    float4 irisInner;       // (r, g, b, hasLegacyUvEye)
    float4 irisOuter;       // (r, g, b, materialCount)
    float4 gazeAndPalette;  // (gazeX, gazeY, tintMode, 0)
    float4 skinLidColor;
    float4 deskClipPlane;   // 坐姿桌垫前下沿视线裁切面 (nx, ny, nz, d)
    KeyPetMaterialGPU mats[8];
};

struct KeyPetOut {
    float4 position [[position]];
    float3 normalW;
    float3 posW;
    float2 uv;
    float3 vcol;
    uint matIdx [[flat]];
};

inline void evalKeyPetMorphAndSkin(
    uint vid,
    KeyPetVertex v,
    const device KeyPetMorphDelta *morphs,
    const device float4x4 *skinMats,
    constant KeyPetUniforms &u,
    thread float3 &outPos,
    thread float3 &outNrm
) {
    float3 pos = float3(v.px, v.py, v.pz);
    float3 nrm = float3(v.nx, v.ny, v.nz);
    uint mCount = uint(u.morphMeta.x + 0.5);
    uint affCount = uint(u.morphMeta.y + 0.5);
    if (mCount > 0u && vid < affCount) {
        float w[8] = {
            u.morphWeights0.x, u.morphWeights0.y, u.morphWeights0.z, u.morphWeights0.w,
            u.morphWeights1.x, u.morphWeights1.y, u.morphWeights1.z, u.morphWeights1.w
        };
        float ps[8] = {
            u.morphPosScale0.x, u.morphPosScale0.y, u.morphPosScale0.z, u.morphPosScale0.w,
            u.morphPosScale1.x, u.morphPosScale1.y, u.morphPosScale1.z, u.morphPosScale1.w
        };
        float ns[8] = {
            u.morphNrmScale0.x, u.morphNrmScale0.y, u.morphNrmScale0.z, u.morphNrmScale0.w,
            u.morphNrmScale1.x, u.morphNrmScale1.y, u.morphNrmScale1.z, u.morphNrmScale1.w
        };
        uint baseIdx = vid * mCount;
        for (uint t = 0u; t < mCount && t < 8u; ++t) {
            float wt = w[t];
            if (wt > 1e-4) {
                KeyPetMorphDelta d = morphs[baseIdx + t];
                float pm = wt * ps[t] * (1.0 / 32767.0);
                float nm = wt * ns[t] * (1.0 / 32767.0);
                pos += float3(float(d.dx), float(d.dy), float(d.dz)) * pm;
                nrm += float3(float(d.dnx), float(d.dny), float(d.dnz)) * nm;
            }
        }
        float nl = length(nrm);
        nrm = nl > 1e-6 ? (nrm / nl) : float3(0, 1, 0);
    }

    float4 fw = float4(v.weights) * (1.0 / 255.0);
    float4x4 sm = skinMats[v.joints.x] * fw.x
                + skinMats[v.joints.y] * fw.y
                + skinMats[v.joints.z] * fw.z
                + skinMats[v.joints.w] * fw.w;
    outPos = (sm * float4(pos, 1.0)).xyz;
    float3x3 sm3 = upper3x3(sm);
    float3 invSq = float3(
        1.0 / max(dot(sm3[0], sm3[0]), 1e-6),
        1.0 / max(dot(sm3[1], sm3[1]), 1e-6),
        1.0 / max(dot(sm3[2], sm3[2]), 1e-6)
    );
    outNrm = normalize(sm3 * (nrm * invSq));
}

vertex KeyPetOut kp_hero_vert(
    uint vid [[vertex_id]],
    const device KeyPetVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant KeyPetUniforms &u [[buffer(2)]],
    const device KeyPetMorphDelta *morphs [[buffer(3)]],
    const device float4x4 *skinMats [[buffer(4)]]
) {
    KeyPetVertex v = verts[vid];
    float3 sp, sn;
    evalKeyPetMorphAndSkin(vid, v, morphs, skinMats, u, sp, sn);
    float4 wp = u.modelMatrix * float4(sp, 1.0);
    KeyPetOut out;
    out.position = frame.viewProj * wp;
    out.posW = wp.xyz;
    out.normalW = normalize(upper3x3(u.modelMatrix) * sn);
    out.uv = float2(v.u, v.v);
    out.vcol = float3(v.color.rgb) * (1.0 / 255.0);
    out.matIdx = min(uint(v.matPad.x), 7u);
    return out;
}

fragment float4 kp_hero_frag(
    KeyPetOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant KeyPetUniforms &u [[buffer(2)]],
    texture2d<float> baseTex [[texture(0)]],
    sampler mipSamp [[sampler(0)]]
) {
    if (dot(in.posW, u.deskClipPlane.xyz) + u.deskClipPlane.w < 0.0) discard_fragment();
    KeyPetMaterialGPU mat = u.mats[in.matIdx];
    float roughness = clamp(mat.params.x, 0.04, 1.0);
    uint mFlags = uint(mat.params.y + 0.5);

    float2 uvDeriv = fwidth(in.uv);
    float uvFw = max(uvDeriv.x, uvDeriv.y);

    float3 N = normalize(in.normalW);
    float3 V = normalize(frame.cameraPos.xyz - in.posW);
    float3 baseCol = mat.baseFactor.rgb;
    float texAlpha = 1.0;
    if ((mFlags & 1u) != 0u) {
        // 2.5D 立绘卡纸使用轻微负 mip bias，避免 Retina 屏幕 1:1 附近过早混入模糊低级 mip
        float4 ts = (u.gazeAndPalette.w > 0.5)
            ? baseTex.sample(mipSamp, in.uv, metal::bias(-0.35))
            : baseTex.sample(mipSamp, in.uv);
        baseCol *= ts.rgb;
        texAlpha = ts.a;
    }
    if (texAlpha < 0.45) discard_fragment();
    if ((mFlags & 2u) != 0u) baseCol *= in.vcol;

    // 温和换色（仅对标记 tintableSkin 的皮肤材质生效）
    float tintMode = u.gazeAndPalette.z;
    if (tintMode > 0.5 && (mFlags & 4u) != 0u) {
        float luma = dot(baseCol, float3(0.299, 0.587, 0.114));
        float sat = max(baseCol.r, max(baseCol.g, baseCol.b)) - min(baseCol.r, min(baseCol.g, baseCol.b));
        float yellowW = clamp((baseCol.r - baseCol.b) * 1.45, 0.0, 1.0) * smoothstep(0.32, 0.72, baseCol.g);
        float lightBodyW = smoothstep(0.68, 0.90, luma) * (1.0 - smoothstep(0.18, 0.40, sat));
        float wMask = max(yellowW, lightBodyW * 0.75);
        if (tintMode < 1.5) {
            // 冰蓝
            baseCol = mix(baseCol, float3(0.82, 0.92, 0.99) * (0.58 + 0.44 * luma), wMask * 0.88);
        } else if (tintMode < 2.5) {
            // 抹茶青瓷
            baseCol = mix(baseCol, float3(0.70, 0.90, 0.48) * (0.60 + 0.42 * luma), wMask * 0.86);
        } else {
            // 樱雾粉白
            baseCol = mix(baseCol, float3(0.99, 0.86, 0.89) * (0.64 + 0.38 * luma), wMask * 0.84);
        }
    }

    // 兼容旧版 UV 眼岛（仅当模型带 legacyUvEye 标志时启用）
    if ((mFlags & 128u) != 0u && u.irisInner.w > 0.5) {
        float2 dL = in.uv - u.eyeLeftParams.xy;
        float2 dR = in.uv - u.eyeRightParams.xy;
        bool inL = length(dL) <= u.eyeLeftParams.z * 1.02;
        bool inR = length(dR) <= u.eyeRightParams.z * 1.02;
        if (inL || inR) {
            float4 ep = inL ? u.eyeLeftParams : u.eyeRightParams;
            float2 d = inL ? dL : dR;
            float invR = 1.0 / max(ep.z, 1e-4);
            float2 euv = float2(d.x * invR, -d.y * invR);
            float eyeFw = max(uvFw * invR, 0.018);
            float2 gOff = u.gazeAndPalette.xy * 0.22 * clamp(u.outlineAndEye.y, 0.0, 1.0);
            float2 bias = float2(-ep.w * 0.07, -0.02);
            float r = length(euv - (bias + gOff));
            float fierceSlant = clamp(u.outlineAndEye.z, 0.0, 1.0);
            float sparkle = clamp(u.outlineAndEye.w, 0.0, 1.0);
            float3 ec = mix(u.irisOuter.xyz, u.irisInner.xyz, 1.0 - smoothstep(0.32, 0.78, r));
            ec *= mix(0.90, 1.05, smoothstep(0.65, -0.35, euv.y));
            float pR = mix(0.29, 0.24, fierceSlant * 0.45);
            float pMask = 1.0 - smoothstep(pR - eyeFw, pR + eyeFw, r);
            ec = mix(ec, float3(0.032, 0.035, 0.042), pMask);
            float2 hlSoft = euv - (bias + float2(-0.15, 0.20));
            float softBox = exp(-dot(hlSoft, hlSoft) * 18.0) * 0.24;
            float c1 = (1.0 - smoothstep(0.055, 0.095, length(euv - (bias + gOff*0.55 + float2(-0.11, 0.17))))) * (0.45 + 0.55 * sparkle);
            float c2 = (1.0 - smoothstep(0.030, 0.058, length(euv - (bias + gOff*0.45 + float2(0.14, -0.14))))) * 0.35;
            ec += float3(1.0, 0.995, 0.98) * (softBox + c1 * 0.88 + c2);
            // 连击怒眼斜切上眼睑（向鼻梁内倾呈 V 字）
            if (fierceSlant > 0.01) {
                float slantLine = mix(0.88, 0.14, fierceSlant) + (euv.x * ep.w) * 0.48 * fierceSlant;
                float lidMask = smoothstep(slantLine - eyeFw, slantLine + eyeFw, euv.y);
                float crease = 1.0 - smoothstep(0.0, 0.042, abs(euv.y - slantLine));
                float3 lidCol = mix(u.skinLidColor.xyz * 0.99, u.outlineColor.xyz * 0.72, crease * 0.78);
                ec = mix(ec, lidCol, lidMask);
            }
            baseCol = mix(ec, baseCol, smoothstep(0.79, 0.92, length(euv)));
        }
    }

    float ndl = dot(N, frame.keyDir.xyz);
    float fill = dot(N, frame.fillDir.xyz) * 0.5 + 0.5;
    float sky = N.y * 0.5 + 0.5;
    float isPupil = ((mFlags & 16u) != 0u) ? 1.0 : 0.0;
    float isSclera = ((mFlags & 8u) != 0u) ? 1.0 : 0.0;

    float flatPaper = (u.gazeAndPalette.w > 0.5) ? 1.0 : 0.0;
    float3 outCol;
    if (flatPaper > 0.5) {
        // 2.5D 卡纸剪纸模式：严格保留纯平哑光卡纸色、烘焙层间微投影与真实纤维纹（侧切边暗度由几何顶点色承载，不随骨骼旋转变色）
        float studioGrad = 0.975 + 0.030 * sky;
        outCol = baseCol * studioGrad;
    } else if (isPupil > 0.5) {
        // 独立 3D 几何高光黑瞳：解析缎面主次高光 + 清晰眼神光（侧视/转身视差 100% 真实）
        float3 H1 = normalize(normalize(float3(-0.34, 0.52, 0.78)) + V);
        float3 H2 = normalize(normalize(float3( 0.42,-0.32, 0.85)) + V);
        float shin = mix(110.0, 28.0, roughness);
        float mainSpec = smoothstep(0.94, 0.985, dot(N, H1)) * (0.76 + 0.24 * u.outlineAndEye.w);
        float softSpec = pow(max(dot(N, H1), 0.0), shin) * 0.42;
        float subSpec  = smoothstep(0.975, 0.994, dot(N, H2)) * 0.36;
        outCol = baseCol * (0.70 + 0.30 * max(ndl, 0.0)) + float3(1.0, 0.995, 0.98) * (mainSpec + softSpec + subSpec);
    } else {
        float3 baseShadow = ((mFlags & 4u) != 0u) ? float3(0.95, 0.86, 0.68) : float3(0.92, 0.89, 0.84);
        float3 warmTint = mix(baseShadow, u.shadowTint.xyz, 0.38);
        float3 shadeCol = baseCol * (isSclera > 0.5 ? float3(0.86, 0.90, 0.88) : warmTint) * 0.96;
        if (u.morphMeta.z > 0.5) {
            float cf = smoothstep(-0.05, 0.09, ndl + 0.20);
            outCol = mix(shadeCol, baseCol * 1.02, cf);
            float hb = smoothstep(0.74, 0.82, ndl);
            outCol = mix(outCol, min(baseCol * 1.04 + float3(0.015), float3(1.0)), hb * (isSclera > 0.5 ? 0.36 : 0.16));
        } else {
            float wrap = smoothstep(0.02, 0.96, clamp((ndl + 0.78) / 1.78, 0.0, 1.0));
            outCol = mix(shadeCol, baseCol * 1.02, wrap);
            outCol *= mix(0.955, 1.025, sky * 0.55 + fill * 0.45);
            // 哑光软胶/黏土物理粗糙度衰减（非线性 sm^3），避免皮肤出现塑料油斑；仅眼白与低粗糙度饰面保留微光泽
            float3 H = normalize(frame.keyDir.xyz + V);
            float sm = 1.0 - roughness;
            float shin = mix(10.0, 48.0, sm);
            float sAmt = (isSclera > 0.5) ? (sm * sm * 0.14) : (sm * sm * sm * 0.14);
            float spec = pow(max(dot(N, H), 0.0), shin) * sAmt;
            float rimSoft = pow(1.0 - max(dot(N, V), 0.0), 3.0) * (0.38 + 0.62 * sky) * 0.024;
            outCol += float3(1.0, 0.99, 0.94) * (spec + rimSoft);
        }
    }

    float awaken = u.morphMeta.w;
    if (awaken > 0.01) {
        if (flatPaper > 0.5) {
            // 平面卡纸不做 3D 球面菲涅尔强染色（避免 IK 前伸袖面整体泛粉），仅叠加轻度紫焰环境光
            outCol = mix(outCol, outCol * float3(1.01, 0.93, 1.07), awaken * 0.18);
        } else {
            float fr = pow(1.0 - max(dot(N, V), 0.0), 1.85);
            float rb = smoothstep(0.24, 0.68, fr);
            float3 rv = mix(float3(0.85, 0.20, 0.98), float3(0.98, 0.65, 1.00), smoothstep(0.45, 0.85, fr));
            outCol = mix(outCol, outCol * float3(0.96, 0.90, 1.04), awaken * 0.28);
            outCol = mix(outCol, rv, rb * awaken * 0.86);
        }
    }
    return float4(clamp(outCol, 0.0, 1.0), 1.0);
}

struct OutlineOut {
    float4 position [[position]];
    float3 posW;
    float alpha;
};

vertex OutlineOut kp_hero_outline_vert(
    uint vid [[vertex_id]],
    const device KeyPetVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant KeyPetUniforms &u [[buffer(2)]],
    const device KeyPetMorphDelta *morphs [[buffer(3)]],
    const device float4x4 *skinMats [[buffer(4)]]
) {
    KeyPetVertex v = verts[vid];
    uint mi = min(uint(v.matPad.x), 7u);
    uint mFlags = uint(u.mats[mi].params.y + 0.5);
    bool enabled = (u.morphMeta.z > 0.5) && ((mFlags & 64u) == 0u);
    float3 sp, sn;
    evalKeyPetMorphAndSkin(vid, v, morphs, skinMats, u, sp, sn);
    float w = enabled ? u.outlineAndEye.x : 0.0;
    float4 wp = u.modelMatrix * float4(sp + sn * w, 1.0);
    OutlineOut out;
    out.position = frame.viewProj * wp;
    out.posW = wp.xyz;
    out.alpha = enabled ? 0.88 : 0.0;
    return out;
}

fragment float4 kp_hero_outline_frag(
    OutlineOut in [[stage_in]],
    constant KeyPetUniforms &u [[buffer(2)]]
) {
    if (in.alpha < 0.02) discard_fragment();
    if (dot(in.posW, u.deskClipPlane.xyz) + u.deskClipPlane.w < 0.0) discard_fragment();
    return float4(u.outlineColor.xyz * in.alpha, in.alpha);
}

// ---------------- 7. NWP1 刚体挂点饰品着色器 ----------------
struct PropVertex {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
    uchar4 color;
    uchar4 matPad;
};

struct PropUniforms {
    float4x4 modelMatrix;
    float4 shadowTint;
    float4 params; // (isCel, awakenGlow, opacity, 0)
    KeyPetMaterialGPU mats[4];
};

vertex KeyPetOut kp_prop_vert(
    uint vid [[vertex_id]],
    const device PropVertex *verts [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant PropUniforms &u [[buffer(2)]]
) {
    PropVertex v = verts[vid];
    float4 wp = u.modelMatrix * float4(v.px, v.py, v.pz, 1.0);
    KeyPetOut out;
    out.position = frame.viewProj * wp;
    out.posW = wp.xyz;
    out.normalW = normalize(upper3x3(u.modelMatrix) * float3(v.nx, v.ny, v.nz));
    out.uv = float2(v.u, v.v);
    out.vcol = float3(v.color.rgb) * (1.0 / 255.0);
    out.matIdx = min(uint(v.matPad.x), 3u);
    return out;
}

fragment float4 kp_prop_frag(
    KeyPetOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(1)]],
    constant PropUniforms &u [[buffer(2)]]
) {
    KeyPetMaterialGPU mat = u.mats[in.matIdx];
    float r = clamp(mat.params.x, 0.04, 1.0);
    uint mf = uint(mat.params.y + 0.5);
    float3 base = mat.baseFactor.rgb;
    if ((mf & 2u) != 0u) base *= in.vcol;
    float3 N = normalize(in.normalW);
    float3 V = normalize(frame.cameraPos.xyz - in.posW);
    float ndl = max(dot(N, frame.keyDir.xyz), 0.0);
    float fill = max(dot(N, frame.fillDir.xyz), 0.0);
    float sky = N.y * 0.5 + 0.5;
    float3 lit = base * (0.50 + 0.42 * ndl + 0.14 * fill + 0.08 * sky);
    float3 H = normalize(frame.keyDir.xyz + V);
    float sm = 1.0 - r;
    float shin = mix(10.0, 48.0, sm);
    float spec = pow(max(dot(N, H), 0.0), shin) * (sm * sm) * 0.16;
    lit += float3(1.0, 0.99, 0.96) * spec;
    float a = clamp(u.params.z, 0.0, 1.0);
    return float4(clamp(lit, 0.0, 1.0) * a, a);
}
"""
