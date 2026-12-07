#!/usr/bin/env node
// 零依赖 GLB / VRM 角色模型快速体检 CLI（支持标准 glTF 2.0、VRM 0.x 与 VRM 1.0）。
// 用途：收到外部建模后 <0.2s 输出面数、顶点属性、材质/贴图分辨率、骨骼/人形映射建议、
// Morph/表情、SpringBone 物理链、动画片段与 standard/hifi 预算达标结论。

import fs from 'node:fs';
import path from 'node:path';

function parseImageSize(buf) {
  if (!buf || buf.length < 24) return null;
  // PNG
  if (buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) {
    return { format: 'png', width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
  }
  // JPEG
  if (buf[0] === 0xff && buf[1] === 0xd8) {
    let i = 2;
    while (i + 9 < buf.length) {
      if (buf[i] !== 0xff) { i++; continue; }
      const marker = buf[i + 1];
      if (marker === 0xd9 || marker === 0xda) break;
      const len = buf.readUInt16BE(i + 2);
      if (marker >= 0xc0 && marker <= 0xc3 && i + 8 < buf.length) {
        return { format: 'jpeg', height: buf.readUInt16BE(i + 5), width: buf.readUInt16BE(i + 7) };
      }
      i += 2 + Math.max(2, len);
    }
    return { format: 'jpeg', width: null, height: null };
  }
  // WebP
  if (buf.toString('ascii', 0, 4) === 'RIFF' && buf.toString('ascii', 8, 12) === 'WEBP') {
    return { format: 'webp', width: null, height: null };
  }
  return { format: 'unknown', width: null, height: null };
}

function guessRoleBones(jointNames, vrmMeta) {
  const map = {};
  if (vrmMeta && vrmMeta.humanBones && Object.keys(vrmMeta.humanBones).length > 0) {
    const hb = vrmMeta.humanBones;
    const pairs = [
      ['hips', ['hips']],
      ['spine', ['spine']],
      ['chest', ['upperChest', 'chest']],
      ['neck', ['neck']],
      ['head', ['head']],
      ['upperArmL', ['leftUpperArm']],
      ['lowerArmL', ['leftLowerArm']],
      ['handL', ['leftHand']],
      ['upperArmR', ['rightUpperArm']],
      ['lowerArmR', ['rightLowerArm']],
      ['handR', ['rightHand']],
      ['eyeL', ['leftEye']],
      ['eyeR', ['rightEye']],
    ];
    for (const [role, cands] of pairs) {
      for (const c of cands) {
        if (hb[c]) { map[role] = hb[c]; break; }
      }
    }
    return map;
  }
  const patterns = {
    hips: /^(mixamorig:?)?(hips|pelvis|j_bip_c_hips|センター|下半身)$/i,
    spine: /^(mixamorig:?)?(spine|spine1|j_bip_c_spine|上半身)$/i,
    chest: /^(mixamorig:?)?(chest|upper_?chest|spine2|j_bip_c_upperchest|j_bip_c_chest|上半身2)$/i,
    neck: /^(mixamorig:?)?(neck|j_bip_c_neck|首)$/i,
    head: /^(mixamorig:?)?(head|j_bip_c_head|頭)$/i,
    upperArmL: /(^|[_:.])(upper_?arm_?l|left_?upper_?arm|leftarm|l_upperarm|j_bip_l_upperarm|左腕)$/i,
    lowerArmL: /(^|[_:.])(lower_?arm_?l|fore_?arm_?l|left_?lower_?arm|leftforearm|l_lowerarm|j_bip_l_lowerarm|左ひじ)$/i,
    handL: /(^|[_:.])(hand_?l|left_?hand|l_hand|j_bip_l_hand|左手首)$/i,
    upperArmR: /(^|[_:.])(upper_?arm_?r|right_?upper_?arm|rightarm|r_upperarm|j_bip_r_upperarm|右腕)$/i,
    lowerArmR: /(^|[_:.])(lower_?arm_?r|fore_?arm_?r|right_?lower_?arm|rightforearm|r_lowerarm|j_bip_r_lowerarm|右ひじ)$/i,
    handR: /(^|[_:.])(hand_?r|right_?hand|r_hand|j_bip_r_hand|右手首)$/i,
    eyeL: /(^|[_:.])(eye_?l|left_?eye|j_adj_l_faceeye|左目)$/i,
    eyeR: /(^|[_:.])(eye_?r|right_?eye|j_adj_r_faceeye|右目)$/i,
  };
  for (const jn of jointNames) {
    for (const [role, re] of Object.entries(patterns)) {
      if (!map[role] && re.test(jn)) map[role] = jn;
    }
  }
  return map;
}

function main() {
  const argv = process.argv.slice(2);
  const asJson = argv.includes('--json');
  const target = argv.find((a) => !a.startsWith('--'));
  if (!target) {
    console.error('Usage: inspect-model.mjs <model.glb|model.vrm> [--json]');
    process.exit(2);
  }
  const absPath = path.resolve(target);
  const buf = fs.readFileSync(absPath);
  if (buf.length < 28 || buf.toString('ascii', 0, 4) !== 'glTF') {
    console.error(`Invalid GLB/VRM header: ${absPath}`);
    process.exit(1);
  }
  const version = buf.readUInt32LE(4);
  const jsonLen = buf.readUInt32LE(12);
  if (buf.readUInt32LE(16) !== 0x4e4f534a) {
    console.error('First chunk is not JSON');
    process.exit(1);
  }
  const gltf = JSON.parse(buf.toString('utf8', 20, 20 + jsonLen));
  const binHdrOff = 20 + jsonLen;
  const hasBin = binHdrOff + 8 <= buf.length && buf.readUInt32LE(binHdrOff + 4) === 0x004e4942;
  const binOff = binHdrOff + 8;

  const nodes = gltf.nodes || [];
  const meshes = gltf.meshes || [];
  const materials = gltf.materials || [];
  const images = gltf.images || [];
  const skins = gltf.skins || [];
  const anims = gltf.animations || [];
  const accessors = gltf.accessors || [];
  const bufferViews = gltf.bufferViews || [];

  let totalVerts = 0;
  let totalTris = 0;
  let totalPrimitives = 0;
  const attrSet = new Set();
  const morphNameSet = new Set();
  let maxTargetsPerPrim = 0;
  const bMin = [Infinity, Infinity, Infinity];
  const bMax = [-Infinity, -Infinity, -Infinity];

  for (const m of meshes) {
    const extrasNames = m.extras && Array.isArray(m.extras.targetNames) ? m.extras.targetNames : [];
    for (const tn of extrasNames) morphNameSet.add(String(tn));
    for (const pr of m.primitives || []) {
      totalPrimitives++;
      const attrs = pr.attributes || {};
      for (const k of Object.keys(attrs)) attrSet.add(k);
      if (attrs.POSITION !== undefined) {
        const acc = accessors[attrs.POSITION];
        totalVerts += acc.count || 0;
        if (Array.isArray(acc.min) && Array.isArray(acc.max)) {
          for (let c = 0; c < 3; c++) {
            if (acc.min[c] < bMin[c]) bMin[c] = acc.min[c];
            if (acc.max[c] > bMax[c]) bMax[c] = acc.max[c];
          }
        }
      }
      if (pr.indices !== undefined) {
        totalTris += Math.floor((accessors[pr.indices].count || 0) / 3);
      } else if (attrs.POSITION !== undefined) {
        totalTris += Math.floor((accessors[attrs.POSITION].count || 0) / 3);
      }
      if (Array.isArray(pr.targets)) {
        maxTargetsPerPrim = Math.max(maxTargetsPerPrim, pr.targets.length);
        const pNames = pr.extras && Array.isArray(pr.extras.targetNames) ? pr.extras.targetNames : [];
        for (const tn of pNames) morphNameSet.add(String(tn));
      }
    }
  }

  // 解析 VRM 0.x / VRM 1.0 扩展信息
  const exts = gltf.extensions || {};
  let vrmMeta = null;
  if (exts.VRMC_vrm) {
    const v = exts.VRMC_vrm;
    const hb = {};
    const rawHb = (v.humanoid && v.humanoid.humanBones) || {};
    for (const [k, obj] of Object.entries(rawHb)) {
      if (obj && typeof obj.node === 'number' && nodes[obj.node]) hb[k] = nodes[obj.node].name || `node_${obj.node}`;
    }
    const sp = exts.VRMC_springBone;
    vrmMeta = {
      spec: 'VRM 1.0',
      title: v.meta && v.meta.name ? v.meta.name : null,
      authors: v.meta && v.meta.authors ? v.meta.authors : [],
      license: v.meta && v.meta.licenseUrl ? v.meta.licenseUrl : null,
      commercial: v.meta ? v.meta.commercialUsage : null,
      humanBones: hb,
      expressions: v.expressions && v.expressions.preset ? Object.keys(v.expressions.preset) : [],
      springChains: sp && Array.isArray(sp.springs) ? sp.springs.length : 0,
    };
  } else if (exts.VRM) {
    const v = exts.VRM;
    const hb = {};
    for (const item of (v.humanoid && v.humanoid.humanBones) || []) {
      if (item && item.bone && typeof item.node === 'number' && nodes[item.node]) {
        hb[item.bone] = nodes[item.node].name || `node_${item.node}`;
      }
    }
    const bgs = (v.blendShapeMaster && v.blendShapeMaster.blendShapeGroups) || [];
    const sgs = (v.secondaryAnimation && v.secondaryAnimation.boneGroups) || [];
    vrmMeta = {
      spec: 'VRM 0.x',
      title: v.meta && v.meta.title ? v.meta.title : null,
      authors: v.meta && v.meta.author ? [v.meta.author] : [],
      license: v.meta && v.meta.licenseName ? v.meta.licenseName : null,
      commercial: v.meta ? v.meta.commercialUssageName : null,
      humanBones: hb,
      expressions: bgs.map((g) => g.presetName || g.name).filter(Boolean),
      springChains: sgs.length,
    };
  }

  const imgInfos = images.map((im, idx) => {
    let raw = null;
    if (hasBin && im.bufferView !== undefined) {
      const bv = bufferViews[im.bufferView];
      const off = binOff + (bv.byteOffset || 0);
      raw = buf.subarray(off, off + (bv.byteLength || 0));
    }
    const sz = parseImageSize(raw);
    return {
      index: idx,
      name: im.name || `image_${idx}`,
      mimeType: im.mimeType || (sz ? `image/${sz.format}` : 'unknown'),
      bytes: raw ? raw.length : 0,
      width: sz ? sz.width : null,
      height: sz ? sz.height : null,
    };
  });
  const totalImgBytes = imgInfos.reduce((s, x) => s + x.bytes, 0);
  const maxImgDim = imgInfos.reduce((m, x) => Math.max(m, x.width || 0, x.height || 0), 0);

  const jointSet = new Set();
  for (const sk of skins) {
    for (const jn of sk.joints || []) jointSet.add(jn);
  }
  const jointNames = [...jointSet].map((ni) => (nodes[ni] && nodes[ni].name) || `node_${ni}`);
  const fingerBones = jointNames.filter((n) => /(thumb|index|middle|ring|little|pinky|親指|人差|中指|薬指|小指)/i.test(n));
  const roleMap = guessRoleBones(jointNames, vrmMeta);
  const hasDeskIkRoles = ['upperArmL', 'lowerArmL', 'handL', 'upperArmR', 'lowerArmR', 'handR'].every((k) => Boolean(roleMap[k]));

  const matInfos = materials.map((m, i) => ({
    index: i,
    name: m.name || `mat_${i}`,
    alphaMode: m.alphaMode || 'OPAQUE',
    doubleSided: Boolean(m.doubleSided),
    unlit: Boolean(m.extensions && m.extensions.KHR_materials_unlit),
    mtoon: Boolean(m.extensions && m.extensions.VRMC_materials_mtoon),
    hasBaseTex: Boolean(m.pbrMetallicRoughness && m.pbrMetallicRoughness.baseColorTexture),
    hasNormalTex: Boolean(m.normalTexture),
  }));

  // 预算判定与接入建议
  const stdIssues = [];
  const hifiIssues = [];
  if (totalTris > 40000) stdIssues.push(`tris ${totalTris} > 40000`);
  if (totalVerts > 30000) stdIssues.push(`verts ${totalVerts} > 30000`);
  if (jointNames.length > 64) { stdIssues.push(`joints ${jointNames.length} > 64`); hifiIssues.push(`joints ${jointNames.length} > 64 (needs bone pruning/retarget)`); }
  if (materials.length > 8) { stdIssues.push(`materials ${materials.length} > 8`); hifiIssues.push(`materials ${materials.length} > 8 (needs atlas merge)`); }
  if (maxImgDim > 1024) stdIssues.push(`maxTex ${maxImgDim} > 1024`);
  if (totalTris > 120000) hifiIssues.push(`tris ${totalTris} > 120000`);
  if (totalVerts > 80000) hifiIssues.push(`verts ${totalVerts} > 80000`);
  if (maxImgDim > 2048) hifiIssues.push(`maxTex ${maxImgDim} > 2048`);

  const flags = [];
  if (jointNames.length === 0) flags.push('STATIC_UNRIGGED');
  else if (!hasDeskIkRoles) flags.push('INCOMPLETE_ARM_ROLES');
  if (imgInfos.length === 0 && !attrSet.has('COLOR_0')) flags.push('NO_TEXTURE_NO_VCOL');
  if (!attrSet.has('TEXCOORD_0') && imgInfos.length === 0) flags.push('NO_UV');
  if (maxTargetsPerPrim === 0) flags.push('NO_MORPH_TARGETS');
  if (anims.length === 0) flags.push('NO_ANIMATION_CLIPS');
  if (images.length > 1) flags.push('MULTI_TEXTURE_ATLAS_NEEDED');
  if (stdIssues.length > 0 && hifiIssues.length === 0) flags.push('USE_HIFI_PROFILE');
  if (hifiIssues.length > 0) flags.push('EXCEEDS_NWH8_V2_CAP');

  const report = {
    file: path.basename(absPath),
    bytes: buf.length,
    gltfVersion: version,
    generator: (gltf.asset && gltf.asset.generator) || null,
    vrm: vrmMeta,
    geometry: {
      meshes: meshes.length,
      primitives: totalPrimitives,
      vertices: totalVerts,
      triangles: totalTris,
      attributes: [...attrSet].sort(),
      boundsMin: bMin.map((x) => (Number.isFinite(x) ? Number(x.toFixed(4)) : null)),
      boundsMax: bMax.map((x) => (Number.isFinite(x) ? Number(x.toFixed(4)) : null)),
    },
    materials: matInfos,
    images: { count: imgInfos.length, totalBytes: totalImgBytes, maxDim: maxImgDim, items: imgInfos },
    skeleton: {
      skins: skins.length,
      jointCount: jointNames.length,
      fingerBoneCount: fingerBones.length,
      hasDeskIkRoles,
      suggestedRoleBones: roleMap,
    },
    morphs: { maxTargetsPerPrim, uniqueNames: morphNameSet.size, sampleNames: [...morphNameSet].slice(0, 20) },
    animations: { count: anims.length, names: anims.map((a, i) => a.name || `clip_${i}`) },
    budgets: {
      standardPassed: stdIssues.length === 0,
      standardIssues: stdIssues,
      hifiPassed: hifiIssues.length === 0,
      hifiIssues: hifiIssues,
    },
    flags,
  };

  if (asJson) {
    console.log(JSON.stringify(report, null, 2));
    return;
  }

  console.log(`MODEL_INSPECT ${report.file} (${(report.bytes / 1024).toFixed(1)} KB, glTF v${version}, gen=${report.generator || 'n/a'})`);
  if (vrmMeta) {
    console.log(`  VRM: ${vrmMeta.spec} title=${vrmMeta.title || 'n/a'} authors=${vrmMeta.authors.join(',') || 'n/a'} license=${vrmMeta.license || 'n/a'} commercial=${vrmMeta.commercial || 'n/a'} springs=${vrmMeta.springChains}`);
  }
  console.log(`  GEO: meshes=${meshes.length} prims=${totalPrimitives} verts=${totalVerts} tris=${totalTris} attrs=[${report.geometry.attributes.join(',')}]`);
  console.log(`  BOX: min=${JSON.stringify(report.geometry.boundsMin)} max=${JSON.stringify(report.geometry.boundsMax)}`);
  console.log(`  MAT: count=${materials.length} mtoon=${matInfos.filter((m) => m.mtoon).length} unlit=${matInfos.filter((m) => m.unlit).length} imgs=${imgInfos.length} (${(totalImgBytes / 1024).toFixed(1)} KB, maxDim=${maxImgDim})`);
  for (const im of imgInfos.slice(0, 8)) {
    console.log(`    img[${im.index}] ${im.name}: ${im.mimeType} ${im.width ?? '?'}x${im.height ?? '?'} (${(im.bytes / 1024).toFixed(1)} KB)`);
  }
  console.log(`  SKEL: skins=${skins.length} joints=${jointNames.length} fingers=${fingerBones.length} deskIK=${hasDeskIkRoles}`);
  if (Object.keys(roleMap).length > 0) {
    console.log(`    roles=${JSON.stringify(roleMap)}`);
  }
  console.log(`  MORPH: maxPerPrim=${maxTargetsPerPrim} named=${morphNameSet.size} sample=[${report.morphs.sampleNames.slice(0, 10).join(', ')}]`);
  console.log(`  ANIM: count=${anims.length} names=[${report.animations.names.slice(0, 12).join(', ')}]`);
  console.log(`  BUDGET_STANDARD: ${stdIssues.length === 0 ? 'PASS' : 'FAIL (' + stdIssues.join('; ') + ')'}`);
  console.log(`  BUDGET_HIFI:     ${hifiIssues.length === 0 ? 'PASS' : 'FAIL (' + hifiIssues.join('; ') + ')'}`);
  console.log(`  FLAGS: ${flags.length === 0 ? 'READY' : flags.join(', ')}`);
}

main();
