#!/usr/bin/env node
// 零依赖 KeyPet .nwskel v2 (NWH8) 离线角色烘焙器与单角色硬性能预算门禁。
// 仅使用 Node 内置 fs / path / zlib / crypto；支持任意 1..=64 骨骼、0..=8 Morph、
// 1..=8 多子网格多材质合并单 VB/IB（单次 draw call）、COLOR_0 顶点色与 <=1024x1024 PNG 贴图、
// 16/32 位索引、逐片段稀疏轨道、SHA-256 与可选 Ed25519 清单签名。

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';

function parseArgs(argv) {
  const args = { _: [], profile: 'standard', maxTris: 40000, maxVerts: 30000, maxJoints: 64, maxMorphs: 8, maxMorphVerts: 4000, maxTex: 1024, maxAnimBytes: 2 * 1024 * 1024, maxPackBytes: 8 * 1024 * 1024, allowLegacyBudget: false, texSize: 512, texFormat: 'rgba8', sampleHz: 30.0, legacyUvEyes: false, signKey: null, updateManifest: null, auditOut: null };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--profile') args.profile = String(argv[++i]);
    else if (a === '--max-tris') args.maxTris = Number(argv[++i]);
    else if (a === '--max-verts') args.maxVerts = Number(argv[++i]);
    else if (a === '--max-morph-verts') args.maxMorphVerts = Number(argv[++i]);
    else if (a === '--max-pack-bytes') args.maxPackBytes = Number(argv[++i]);
    else if (a === '--tex-size') args.texSize = Number(argv[++i]);
    else if (a === '--tex-format') args.texFormat = String(argv[++i]).toLowerCase();
    else if (a === '--sample-hz') args.sampleHz = Number(argv[++i]);
    else if (a === '--legacy-uv-eyes') args.legacyUvEyes = true;
    else if (a === '--allow-legacy-budget') args.allowLegacyBudget = true;
    else if (a === '--manifest') args.updateManifest = path.resolve(argv[++i]);
    else if (a === '--audit') args.auditOut = path.resolve(argv[++i]);
    else if (a === '--sign-key') args.signKey = path.resolve(argv[++i]);
    else if (a.startsWith('--')) throw new Error(`Unknown option: ${a}`);
    else args._.push(a);
  }
  if (args._.length < 2) {
    console.error('Usage: bake-character.mjs <input.glb> <output.nwskel> [--profile standard|hifi] [--manifest manifest.json] [--audit audit.json] [--tex-size 512] [--tex-format rgba8|astc4x4] [--max-pack-bytes N] [--legacy-uv-eyes] [--allow-legacy-budget] [--sign-key ed25519.pem]');
    process.exit(2);
  }
  if (args.profile === 'hifi') {
    args.maxTris = Math.max(args.maxTris, 120000);
    args.maxVerts = Math.max(args.maxVerts, 80000);
    args.maxMorphVerts = Math.max(args.maxMorphVerts, 24000);
    args.maxTex = Math.max(args.maxTex, 2048);
    args.maxAnimBytes = Math.max(args.maxAnimBytes, 8 * 1024 * 1024);
    args.maxPackBytes = Math.max(args.maxPackBytes, 48 * 1024 * 1024);
  } else if (args.profile !== 'standard') {
    throw new Error(`Unknown profile: ${args.profile} (expected standard or hifi)`);
  }
  if (args.texFormat !== 'rgba8' && args.texFormat !== 'astc4x4') {
    throw new Error(`Unknown --tex-format: ${args.texFormat} (expected rgba8 or astc4x4)`);
  }
  if (args.texFormat === 'astc4x4') {
    // ASTC 4x4 (8 bpp) 相对 RGBA8 (32 bpp) 体积缩小 4 倍：2048x2048 仅占 5.33 MB，与 1024x1024 RGBA8 持平
    args.maxTex = Math.max(args.maxTex, 2048);
  }
  if (args.allowLegacyBudget) {
    args.maxTris = Math.max(args.maxTris, 60000);
    args.maxVerts = Math.max(args.maxVerts, 36000);
    args.maxMorphVerts = Math.max(args.maxMorphVerts, 12000);
  }
  return args;
}

const opts = parseArgs(process.argv.slice(2));
const glbPath = path.resolve(opts._[0]);
const outPath = path.resolve(opts._[1]);
const t0 = performance.now();

// ---------------- 1. 解析 GLB 容器 ----------------
const glbBuf = fs.readFileSync(glbPath);
if (glbBuf.length < 28 || glbBuf.toString('ascii', 0, 4) !== 'glTF') {
  throw new Error(`Invalid GLB header: ${glbPath}`);
}
if (glbBuf.readUInt32LE(4) !== 2) {
  throw new Error(`Unsupported glTF version: ${glbBuf.readUInt32LE(4)}`);
}
const jsonLen = glbBuf.readUInt32LE(12);
if (glbBuf.readUInt32LE(16) !== 0x4e4f534a) throw new Error('First GLB chunk must be JSON');
const gltf = JSON.parse(glbBuf.toString('utf8', 20, 20 + jsonLen));
const binHeaderOff = 20 + jsonLen;
const binLen = glbBuf.readUInt32LE(binHeaderOff);
if (glbBuf.readUInt32LE(binHeaderOff + 4) !== 0x004e4942) throw new Error('Second GLB chunk must be BIN');
const binOff = binHeaderOff + 8;
if (binOff + binLen > glbBuf.length) throw new Error('Truncated BIN chunk in GLB');

const COMP_COUNTS = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT4: 16 };

function readAccessor(accIdx) {
  const acc = gltf.accessors[accIdx];
  const comps = COMP_COUNTS[acc.type];
  const total = acc.count * comps;
  const bv = acc.bufferView !== undefined ? gltf.bufferViews[acc.bufferView] : null;
  const baseOff = bv ? binOff + (bv.byteOffset || 0) + (acc.byteOffset || 0) : -1;
  const stride = bv && bv.byteStride ? bv.byteStride : 0;

  let out;
  if (acc.componentType === 5126) out = new Float32Array(total);
  else if (acc.componentType === 5123) out = new Uint16Array(total);
  else if (acc.componentType === 5121) out = new Uint8Array(total);
  else if (acc.componentType === 5125) out = new Uint32Array(total);
  else if (acc.componentType === 5122) out = new Int16Array(total);
  else throw new Error(`Unsupported componentType ${acc.componentType}`);

  const compBytes = out.BYTES_PER_ELEMENT;
  if (bv) {
    const elemStride = stride || comps * compBytes;
    for (let i = 0; i < acc.count; i++) {
      const eo = baseOff + i * elemStride;
      for (let c = 0; c < comps; c++) {
        const bo = eo + c * compBytes;
        let v;
        if (acc.componentType === 5126) v = glbBuf.readFloatLE(bo);
        else if (acc.componentType === 5123) v = glbBuf.readUInt16LE(bo);
        else if (acc.componentType === 5121) v = glbBuf[bo];
        else if (acc.componentType === 5122) v = glbBuf.readInt16LE(bo);
        else v = glbBuf.readUInt32LE(bo);
        out[i * comps + c] = v;
      }
    }
  }
  return { acc, comps, data: out };
}

function readSparseVec3(accIdx) {
  const acc = gltf.accessors[accIdx];
  if (!acc.sparse) {
    const full = readAccessor(accIdx).data;
    const indices = [];
    const values = [];
    for (let i = 0; i < acc.count; i++) {
      const x = full[i * 3], y = full[i * 3 + 1], z = full[i * 3 + 2];
      if (Math.abs(x) > 1e-7 || Math.abs(y) > 1e-7 || Math.abs(z) > 1e-7) {
        indices.push(i);
        values.push(x, y, z);
      }
    }
    return { indices: new Uint32Array(indices), values: new Float32Array(values) };
  }
  const sp = acc.sparse;
  const idxBv = gltf.bufferViews[sp.indices.bufferView];
  const idxOff = binOff + (idxBv.byteOffset || 0) + (sp.indices.byteOffset || 0);
  const valBv = gltf.bufferViews[sp.values.bufferView];
  const valOff = binOff + (valBv.byteOffset || 0) + (sp.values.byteOffset || 0);
  const indices = new Uint32Array(sp.count);
  for (let i = 0; i < sp.count; i++) {
    if (sp.indices.componentType === 5123) indices[i] = glbBuf.readUInt16LE(idxOff + i * 2);
    else if (sp.indices.componentType === 5125) indices[i] = glbBuf.readUInt32LE(idxOff + i * 4);
    else if (sp.indices.componentType === 5121) indices[i] = glbBuf[idxOff + i];
    else throw new Error(`Unsupported sparse index type ${sp.indices.componentType}`);
  }
  const values = new Float32Array(sp.count * 3);
  for (let i = 0; i < sp.count * 3; i++) values[i] = glbBuf.readFloatLE(valOff + i * 4);
  return { indices, values };
}

function linearToSrgb(c) {
  const x = Math.max(0, Math.min(1, c));
  return x <= 0.0031308 ? x * 12.92 : 1.055 * Math.pow(x, 1 / 2.4) - 0.055;
}

function mat4Identity() {
  return [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1];
}

function mat4FromTRS(t, q, s) {
  const [x, y, z, w] = q;
  const x2 = x + x, y2 = y + y, z2 = z + z;
  const xx = x * x2, xy = x * y2, xz = x * z2;
  const yy = y * y2, yz = y * z2, zz = z * z2;
  const wx = w * x2, wy = w * y2, wz = w * z2;
  return [
    (1 - (yy + zz)) * s[0], (xy + wz) * s[0],       (xz - wy) * s[0],       0,
    (xy - wz) * s[1],       (1 - (xx + zz)) * s[1], (yz + wx) * s[1],       0,
    (xz + wy) * s[2],       (yz - wx) * s[2],       (1 - (xx + yy)) * s[2], 0,
    t[0],                   t[1],                   t[2],                   1,
  ];
}

function mat4Mul(a, b) {
  const o = new Array(16);
  for (let col = 0; col < 4; col++) {
    const b0 = b[col*4], b1 = b[col*4+1], b2 = b[col*4+2], b3 = b[col*4+3];
    o[col*4]   = a[0]*b0 + a[4]*b1 + a[8]*b2  + a[12]*b3;
    o[col*4+1] = a[1]*b0 + a[5]*b1 + a[9]*b2  + a[13]*b3;
    o[col*4+2] = a[2]*b0 + a[6]*b1 + a[10]*b2 + a[14]*b3;
    o[col*4+3] = a[3]*b0 + a[7]*b1 + a[11]*b2 + a[15]*b3;
  }
  return o;
}

function quatNorm(q) {
  const l = Math.hypot(q[0], q[1], q[2], q[3]) || 1;
  return [q[0]/l, q[1]/l, q[2]/l, q[3]/l];
}

function quatSlerp(a, b, t) {
  let bx = b[0], by = b[1], bz = b[2], bw = b[3];
  let dot = a[0]*bx + a[1]*by + a[2]*bz + a[3]*bw;
  if (dot < 0) { dot = -dot; bx = -bx; by = -by; bz = -bz; bw = -bw; }
  if (dot > 0.9995) return quatNorm([a[0]+(bx-a[0])*t, a[1]+(by-a[1])*t, a[2]+(bz-a[2])*t, a[3]+(bw-a[3])*t]);
  const theta0 = Math.acos(Math.min(1, Math.max(-1, dot)));
  const theta = theta0 * t;
  const s0 = Math.cos(theta) - dot * Math.sin(theta) / Math.sin(theta0);
  const s1 = Math.sin(theta) / Math.sin(theta0);
  return quatNorm([a[0]*s0+bx*s1, a[1]*s0+by*s1, a[2]*s0+bz*s1, a[3]*s0+bw*s1]);
}

function fnv1a64(str) {
  let h = 0xcbf29ce484222325n;
  const prime = 0x100000001b3n;
  const mask = 0xffffffffffffffffn;
  for (let i = 0; i < str.length; i++) {
    h ^= BigInt(str.charCodeAt(i) & 0xff);
    h = (h * prime) & mask;
  }
  return h;
}

function writeCString(buf, off, maxLen, str) {
  const bytes = Buffer.from(str || '', 'utf8');
  const len = Math.min(bytes.length, maxLen - 1);
  bytes.copy(buf, off, 0, len);
  buf.fill(0, off + len, off + maxLen);
}

// ---------------- 2. 提取骨骼（支持无骨骼自动生成 1 根 Root，支持任意拓扑重排） ----------------
let joints = [];
const nodeToJoint = new Map();
const jointByName = new Map();
const origJointIdxToSorted = new Map();

if (gltf.skins && gltf.skins.length > 0) {
  const skin = gltf.skins[0];
  const rawNodes = skin.joints;
  const rawCount = rawNodes.length;
  const ibmData = skin.inverseBindMatrices !== undefined ? readAccessor(skin.inverseBindMatrices).data : null;
  const rawNodeToIdx = new Map();
  rawNodes.forEach((ni, idx) => rawNodeToIdx.set(ni, idx));
  const rawParent = new Int32Array(rawCount).fill(-1);
  for (let j = 0; j < rawCount; j++) {
    const node = gltf.nodes[rawNodes[j]];
    for (const ch of node.children || []) {
      if (rawNodeToIdx.has(ch)) rawParent[rawNodeToIdx.get(ch)] = j;
    }
  }
  // 拓扑排序（父骨骼索引严格小于子骨骼）
  const visited = new Uint8Array(rawCount);
  const order = [];
  function dfs(j) {
    if (visited[j]) return;
    if (rawParent[j] >= 0) dfs(rawParent[j]);
    visited[j] = 1;
    order.push(j);
  }
  for (let j = 0; j < rawCount; j++) dfs(j);
  order.forEach((origJ, sortedJ) => origJointIdxToSorted.set(origJ, sortedJ));

  for (let sj = 0; sj < rawCount; sj++) {
    const oj = order[sj];
    const nodeIdx = rawNodes[oj];
    const node = gltf.nodes[nodeIdx];
    const name = node.name || `Joint_${sj}`;
    const parent = rawParent[oj] >= 0 ? origJointIdxToSorted.get(rawParent[oj]) : -1;
    const t = node.translation ? [...node.translation] : [0, 0, 0];
    const r = node.rotation ? quatNorm([...node.rotation]) : [0, 0, 0, 1];
    const s = node.scale ? [...node.scale] : [1, 1, 1];
    const ibm = ibmData ? Array.from(ibmData.subarray(oj * 16, oj * 16 + 16)) : mat4Identity();
    joints.push({ name, parent, t, r, s, ibm });
    nodeToJoint.set(nodeIdx, sj);
    jointByName.set(name, sj);
  }
} else {
  joints.push({ name: 'Root', parent: -1, t: [0,0,0], r: [0,0,0,1], s: [1,1,1], ibm: mat4Identity() });
  jointByName.set('Root', 0);
}

const jointCount = joints.length;
const skelSig = joints.map((j) => `${j.name}:${j.parent}`).join('|');
const skeletonHash = fnv1a64(skelSig);

// ---------------- 3. 提取材质与合并全部多子网格为单 VB/IB（单次 draw call） ----------------
const gltfMats = gltf.materials && gltf.materials.length > 0 ? gltf.materials : [{ name: 'DefaultMat', pbrMetallicRoughness: { baseColorFactor: [1,1,1,1], roughnessFactor: 0.78 } }];
const usedMatMap = new Map();
const materials = [];
let primaryTextureImageIdx = -1;

function inferMatFlags(matName, meshName, hasTex, hasVCol) {
  const n = `${matName || ''} ${meshName || ''}`.toLowerCase();
  let f = 0;
  if (hasTex) f |= 1;
  if (hasVCol) f |= 2;
  const isPupil = n.includes('pupil') || n.includes('iris_dark') || n.includes('eyeball_black');
  const isSclera = n.includes('sclera') || (n.includes('eye') && !isPupil);
  const isMouth = n.includes('mouth') || n.includes('seam') || n.includes('lip_inner');
  if (isSclera) f |= 8;
  if (isPupil) f |= 16 | 64; // 黑瞳关闭描边，避免黑边糊眼白
  if (isMouth) f |= 32 | 64; // 嘴缝关闭描边
  if (!isSclera && !isPupil && !isMouth && (n.includes('skin') || n.includes('body') || n.includes('vinyl') || n.includes('fur') || n.includes('coat') || n.includes('default'))) {
    f |= 4; // 可选配色轻染通道
  }
  if (opts.legacyUvEyes && hasTex && !isPupil && !isSclera && !isMouth) {
    f |= 128;
  }
  return f;
}

function getOrAddMaterial(matIdx, meshName, hasVCol) {
  const rawIdx = matIdx !== undefined ? matIdx : 0;
  const key = `${rawIdx}:${hasVCol ? 1 : 0}`;
  if (usedMatMap.has(key)) return usedMatMap.get(key);
  const gm = gltfMats[rawIdx] || gltfMats[0];
  const pbr = gm.pbrMetallicRoughness || {};
  let hasTex = false;
  if (pbr.baseColorTexture !== undefined) {
    const tex = gltf.textures[pbr.baseColorTexture.index];
    if (tex && tex.source !== undefined) {
      if (primaryTextureImageIdx === -1) primaryTextureImageIdx = tex.source;
      else if (primaryTextureImageIdx !== tex.source) {
        throw new Error(`Budget violation: multiple distinct baseColor images (${primaryTextureImageIdx} vs ${tex.source}); pack into <= 1 atlas`);
      }
      hasTex = true;
    }
  }
  const bf = pbr.baseColorFactor || [1, 1, 1, 1];
  const baseFactorSrgb = [linearToSrgb(bf[0]), linearToSrgb(bf[1]), linearToSrgb(bf[2]), bf[3] ?? 1];
  const roughness = typeof pbr.roughnessFactor === 'number' ? Math.max(0.04, Math.min(1.0, pbr.roughnessFactor)) : 0.78;
  const flags = inferMatFlags(gm.name, meshName, hasTex, hasVCol);
  const outIdx = materials.length;
  materials.push({ name: gm.name || `Mat_${outIdx}`, baseFactor: baseFactorSrgb, roughness, flags });
  usedMatMap.set(key, outIdx);
  return outIdx;
}

// 统一收集 Morph 目标名称集合（跨多子网格按名称对齐）
const morphNameOrder = [];
const morphNameToGlobal = new Map();
for (const m of gltf.meshes || []) {
  const tNames = m.extras?.targetNames || [];
  const p0Targets = m.primitives[0]?.targets || [];
  for (let ti = 0; ti < p0Targets.length; ti++) {
    const nm = tNames[ti] || `Morph_${ti}`;
    if (!morphNameToGlobal.has(nm)) {
      morphNameToGlobal.set(nm, morphNameOrder.length);
      morphNameOrder.push(nm);
    }
  }
}
const morphTargetCount = morphNameOrder.length;

// 遍历全部 mesh 节点并合并
const rawPos = [];
const rawNrm = [];
const rawUv = [];
const rawCol = [];
const rawJoints = [];
const rawWeights = [];
const rawMatIdx = [];
const rawIndices = [];
const globalMorphMaps = Array.from({ length: morphTargetCount }, () => new Map());
let anyVertexColor = false;
let anySkinning = gltf.skins && gltf.skins.length > 0;

// 构建节点世界变换（仅对非蒙皮静态子网格生效；蒙皮网格按 glTF 规范忽略节点父变换）
const nodeParent = new Int32Array((gltf.nodes || []).length).fill(-1);
(gltf.nodes || []).forEach((n, ni) => {
  for (const ch of n.children || []) nodeParent[ch] = ni;
});
function getNodeWorldMat(ni) {
  const n = gltf.nodes[ni];
  const local = n.matrix ? [...n.matrix] : mat4FromTRS(
    n.translation || [0,0,0],
    quatNorm(n.rotation || [0,0,0,1]),
    n.scale || [1,1,1]
  );
  if (nodeParent[ni] >= 0) return mat4Mul(getNodeWorldMat(nodeParent[ni]), local);
  return local;
}

const meshEntries = [];
const visitedMeshes = new Set();
(gltf.nodes || []).forEach((n, ni) => {
  if (n.mesh !== undefined) {
    visitedMeshes.add(n.mesh);
    meshEntries.push({ meshIdx: n.mesh, nodeIdx: ni, skinned: n.skin !== undefined });
  }
});
(gltf.meshes || []).forEach((_, mi) => {
  if (!visitedMeshes.has(mi)) meshEntries.push({ meshIdx: mi, nodeIdx: -1, skinned: false });
});

let vertexCursor = 0;
for (const entry of meshEntries) {
  const mesh = gltf.meshes[entry.meshIdx];
  const tNames = mesh.extras?.targetNames || [];
  const worldM = (!entry.skinned && entry.nodeIdx >= 0) ? getNodeWorldMat(entry.nodeIdx) : mat4Identity();

  for (const prim of mesh.primitives) {
    const posArr = readAccessor(prim.attributes.POSITION).data;
    const vCount = posArr.length / 3;
    const nrmArr = prim.attributes.NORMAL !== undefined ? readAccessor(prim.attributes.NORMAL).data : null;
    const uvArr = prim.attributes.TEXCOORD_0 !== undefined ? readAccessor(prim.attributes.TEXCOORD_0).data : null;
    const colRead = prim.attributes.COLOR_0 !== undefined ? readAccessor(prim.attributes.COLOR_0) : null;
    const jntArr = prim.attributes.JOINTS_0 !== undefined ? readAccessor(prim.attributes.JOINTS_0).data : null;
    const wgtArr = prim.attributes.WEIGHTS_0 !== undefined ? readAccessor(prim.attributes.WEIGHTS_0).data : null;
    const hasVCol = colRead !== null;
    if (hasVCol) anyVertexColor = true;
    const outMat = getOrAddMaterial(prim.material, mesh.name, hasVCol);

    for (let i = 0; i < vCount; i++) {
      const lx = posArr[i*3], ly = posArr[i*3+1], lz = posArr[i*3+2];
      const px = worldM[0]*lx + worldM[4]*ly + worldM[8]*lz + worldM[12];
      const py = worldM[1]*lx + worldM[5]*ly + worldM[9]*lz + worldM[13];
      const pz = worldM[2]*lx + worldM[6]*ly + worldM[10]*lz + worldM[14];
      rawPos.push(px, py, pz);

      let nx = nrmArr ? nrmArr[i*3] : 0;
      let ny = nrmArr ? nrmArr[i*3+1] : 1;
      let nz = nrmArr ? nrmArr[i*3+2] : 0;
      const wnx = worldM[0]*nx + worldM[4]*ny + worldM[8]*nz;
      const wny = worldM[1]*nx + worldM[5]*ny + worldM[9]*nz;
      const wnz = worldM[2]*nx + worldM[6]*ny + worldM[10]*nz;
      const nLen = Math.hypot(wnx, wny, wnz) || 1;
      rawNrm.push(wnx/nLen, wny/nLen, wnz/nLen);

      rawUv.push(uvArr ? uvArr[i*2] : 0.5, uvArr ? uvArr[i*2+1] : 0.5);

      if (colRead) {
        const cc = colRead.comps;
        const ct = colRead.acc.componentType;
        const scale = ct === 5121 ? 1/255 : (ct === 5123 ? 1/65535 : 1);
        const lr = colRead.data[i*cc] * scale;
        const lg = colRead.data[i*cc+1] * scale;
        const lb = colRead.data[i*cc+2] * scale;
        const la = cc >= 4 ? colRead.data[i*cc+3] * scale : 1;
        // glTF COLOR_0 为线性空间 -> 转为 sRGB u8 供着色器与贴图统一管线处理
        rawCol.push(
          Math.round(linearToSrgb(lr) * 255),
          Math.round(linearToSrgb(lg) * 255),
          Math.round(linearToSrgb(lb) * 255),
          Math.round(Math.max(0, Math.min(1, la)) * 255)
        );
      } else {
        rawCol.push(255, 255, 255, 255);
      }

      if (jntArr && wgtArr && anySkinning) {
        const rw = [Math.max(0, wgtArr[i*4]), Math.max(0, wgtArr[i*4+1]), Math.max(0, wgtArr[i*4+2]), Math.max(0, wgtArr[i*4+3])];
        let wSum = rw[0]+rw[1]+rw[2]+rw[3];
        if (wSum <= 1e-8) { rw[0]=1; rw[1]=0; rw[2]=0; rw[3]=0; wSum=1; }
        const scaled = rw.map((w) => (w / wSum) * 255);
        const q = scaled.map((v) => Math.floor(v));
        const rem = 255 - (q[0]+q[1]+q[2]+q[3]);
        const ord = [0,1,2,3].sort((a,b) => (scaled[b]-q[b]) - (scaled[a]-q[a]));
        for (let k = 0; k < rem; k++) q[ord[k]] += 1;
        for (let k = 0; k < 4; k++) {
          const sj = origJointIdxToSorted.has(jntArr[i*4+k]) ? origJointIdxToSorted.get(jntArr[i*4+k]) : 0;
          rawJoints.push(sj);
          rawWeights.push(q[k]);
        }
      } else {
        rawJoints.push(0, 0, 0, 0);
        rawWeights.push(255, 0, 0, 0);
      }
      rawMatIdx.push(outMat);
    }

    if (prim.indices !== undefined) {
      const idxArr = readAccessor(prim.indices).data;
      for (let i = 0; i < idxArr.length; i++) rawIndices.push(vertexCursor + idxArr[i]);
    } else {
      for (let i = 0; i < vCount; i++) rawIndices.push(vertexCursor + i);
    }

    if (prim.targets) {
      for (let ti = 0; ti < prim.targets.length; ti++) {
        const nm = tNames[ti] || `Morph_${ti}`;
        const gIdx = morphNameToGlobal.get(nm);
        if (gIdx === undefined || prim.targets[ti].POSITION === undefined) continue;
        const sp = readSparseVec3(prim.targets[ti].POSITION);
        const map = globalMorphMaps[gIdx];
        for (let k = 0; k < sp.indices.length; k++) {
          map.set(vertexCursor + sp.indices[k], [sp.values[k*3], sp.values[k*3+1], sp.values[k*3+2]]);
        }
      }
    }
    vertexCursor += vCount;
  }
}

const vertexCount = vertexCursor;
const indexCount = rawIndices.length;
const triCount = Math.floor(indexCount / 3);
const useIndex32 = vertexCount > 65535;

// 重排受 Morph 影响的顶点至 [0 ..< morphAffectedCount]
const affectedSet = new Set();
for (const mp of globalMorphMaps) {
  for (const vi of mp.keys()) affectedSet.add(vi);
}
const affectedList = Array.from(affectedSet).sort((a, b) => a - b);
const morphAffectedCount = affectedList.length;

const oldToNew = new Int32Array(vertexCount).fill(-1);
const newToOld = new Int32Array(vertexCount);
let wIdx = 0;
for (const oi of affectedList) { oldToNew[oi] = wIdx; newToOld[wIdx] = oi; wIdx++; }
for (let oi = 0; oi < vertexCount; oi++) { if (oldToNew[oi] === -1) { oldToNew[oi] = wIdx; newToOld[wIdx] = oi; wIdx++; } }

const pos = new Float32Array(vertexCount * 3);
const nrm = new Float32Array(vertexCount * 3);
const uv = new Float32Array(vertexCount * 2);
const colU8 = new Uint8Array(vertexCount * 4);
const jointsU8 = new Uint8Array(vertexCount * 4);
const weightsU8 = new Uint8Array(vertexCount * 4);
const matIdxU8 = new Uint8Array(vertexCount);
const boundsMin = [Infinity, Infinity, Infinity];
const boundsMax = [-Infinity, -Infinity, -Infinity];

for (let ni = 0; ni < vertexCount; ni++) {
  const oi = newToOld[ni];
  const px = rawPos[oi*3], py = rawPos[oi*3+1], pz = rawPos[oi*3+2];
  pos[ni*3]=px; pos[ni*3+1]=py; pos[ni*3+2]=pz;
  if (px<boundsMin[0]) boundsMin[0]=px; if (px>boundsMax[0]) boundsMax[0]=px;
  if (py<boundsMin[1]) boundsMin[1]=py; if (py>boundsMax[1]) boundsMax[1]=py;
  if (pz<boundsMin[2]) boundsMin[2]=pz; if (pz>boundsMax[2]) boundsMax[2]=pz;
  nrm[ni*3]=rawNrm[oi*3]; nrm[ni*3+1]=rawNrm[oi*3+1]; nrm[ni*3+2]=rawNrm[oi*3+2];
  uv[ni*2]=rawUv[oi*2]; uv[ni*2+1]=rawUv[oi*2+1];
  for (let k=0;k<4;k++) {
    colU8[ni*4+k]=rawCol[oi*4+k];
    jointsU8[ni*4+k]=rawJoints[oi*4+k];
    weightsU8[ni*4+k]=rawWeights[oi*4+k];
  }
  matIdxU8[ni]=rawMatIdx[oi];
}

const indices = useIndex32 ? new Uint32Array(indexCount) : new Uint16Array(indexCount);
for (let i = 0; i < indexCount; i++) indices[i] = oldToNew[rawIndices[i]];

// ---------------- 4. 离线重算 Morph 平滑面积加权法线增量 ----------------
const morphPosDeltas = Array.from({ length: morphTargetCount }, () => new Float32Array(morphAffectedCount * 3));
const morphNrmDeltas = Array.from({ length: morphTargetCount }, () => new Float32Array(morphAffectedCount * 3));
const morphPosScale = new Float32Array(morphTargetCount);
const morphNrmScale = new Float32Array(morphTargetCount);

if (morphTargetCount > 0 && morphAffectedCount > 0) {
  const posBuckets = new Map();
  for (let i = 0; i < vertexCount; i++) {
    const key = `${Math.round(pos[i*3]*1e5)},${Math.round(pos[i*3+1]*1e5)},${Math.round(pos[i*3+2]*1e5)}`;
    let list = posBuckets.get(key);
    if (!list) { list = []; posBuckets.set(key, list); }
    list.push(i);
  }
  const weldPeers = new Array(vertexCount);
  for (const list of posBuckets.values()) {
    if (list.length === 1) weldPeers[list[0]] = list;
    else {
      for (const vi of list) {
        const nax=nrm[vi*3], nay=nrm[vi*3+1], naz=nrm[vi*3+2];
        const peers = [];
        for (const vj of list) {
          if (nax*nrm[vj*3]+nay*nrm[vj*3+1]+naz*nrm[vj*3+2] > 0.72) peers.push(vj);
        }
        weldPeers[vi] = peers.length ? peers : [vi];
      }
    }
  }
  function computeSmoothNormals(pArr) {
    const acc = new Float32Array(vertexCount * 3);
    for (let i = 0; i < indexCount; i += 3) {
      const i0=indices[i], i1=indices[i+1], i2=indices[i+2];
      const ax=pArr[i0*3], ay=pArr[i0*3+1], az=pArr[i0*3+2];
      const e1x=pArr[i1*3]-ax, e1y=pArr[i1*3+1]-ay, e1z=pArr[i1*3+2]-az;
      const e2x=pArr[i2*3]-ax, e2y=pArr[i2*3+1]-ay, e2z=pArr[i2*3+2]-az;
      const cx=e1y*e2z-e1z*e2y, cy=e1z*e2x-e1x*e2z, cz=e1x*e2y-e1y*e2x;
      acc[i0*3]+=cx; acc[i0*3+1]+=cy; acc[i0*3+2]+=cz;
      acc[i1*3]+=cx; acc[i1*3+1]+=cy; acc[i1*3+2]+=cz;
      acc[i2*3]+=cx; acc[i2*3+1]+=cy; acc[i2*3+2]+=cz;
    }
    const out = new Float32Array(vertexCount * 3);
    for (let i = 0; i < vertexCount; i++) {
      let sx=0, sy=0, sz=0;
      for (const vj of weldPeers[i]) { sx+=acc[vj*3]; sy+=acc[vj*3+1]; sz+=acc[vj*3+2]; }
      const len = Math.hypot(sx, sy, sz);
      if (len > 1e-10) { out[i*3]=sx/len; out[i*3+1]=sy/len; out[i*3+2]=sz/len; }
      else { out[i*3]=nrm[i*3]; out[i*3+1]=nrm[i*3+1]; out[i*3+2]=nrm[i*3+2]; }
    }
    return out;
  }
  const baseSmooth = computeSmoothNormals(pos);
  const scratch = new Float32Array(vertexCount * 3);
  for (let t = 0; t < morphTargetCount; t++) {
    scratch.set(pos);
    let maxP = 1e-5;
    for (const [oi, [dx, dy, dz]] of globalMorphMaps[t].entries()) {
      const ni = oldToNew[oi];
      morphPosDeltas[t][ni*3]=dx; morphPosDeltas[t][ni*3+1]=dy; morphPosDeltas[t][ni*3+2]=dz;
      scratch[ni*3]+=dx; scratch[ni*3+1]+=dy; scratch[ni*3+2]+=dz;
      maxP = Math.max(maxP, Math.abs(dx), Math.abs(dy), Math.abs(dz));
    }
    const ms = computeSmoothNormals(scratch);
    let maxN = 1e-5;
    for (let ni = 0; ni < morphAffectedCount; ni++) {
      const dnx=ms[ni*3]-baseSmooth[ni*3], dny=ms[ni*3+1]-baseSmooth[ni*3+1], dnz=ms[ni*3+2]-baseSmooth[ni*3+2];
      morphNrmDeltas[t][ni*3]=dnx; morphNrmDeltas[t][ni*3+1]=dny; morphNrmDeltas[t][ni*3+2]=dnz;
      maxN = Math.max(maxN, Math.abs(dnx), Math.abs(dny), Math.abs(dnz));
    }
    morphPosScale[t] = maxP;
    morphNrmScale[t] = maxN;
  }
}

// ---------------- 5. 可选 PNG 解码 + 完整 mipmap 链 ----------------
function decodePNG(pngBuf) {
  const sig = [137,80,78,71,13,10,26,10];
  for (let i=0;i<8;i++) if (pngBuf[i]!==sig[i]) throw new Error('Only uncompressed/standard 8-bit PNG baseColor textures are supported');
  let off=8, width=0, height=0, bitDepth=0, colorType=0, interlace=0;
  const idat = [];
  while (off + 8 <= pngBuf.length) {
    const len = pngBuf.readUInt32BE(off);
    const type = pngBuf.toString('ascii', off+4, off+8);
    const data = pngBuf.subarray(off+8, off+8+len);
    if (type==='IHDR') { width=data.readUInt32BE(0); height=data.readUInt32BE(4); bitDepth=data[8]; colorType=data[9]; interlace=data[12]; }
    else if (type==='IDAT') idat.push(data);
    else if (type==='IEND') break;
    off += 12 + len;
  }
  if (bitDepth!==8 || (colorType!==2 && colorType!==6) || interlace!==0) {
    throw new Error(`Unsupported PNG format: bitDepth=${bitDepth} colorType=${colorType} interlace=${interlace}`);
  }
  const bpp = colorType===2 ? 3 : 4;
  const stride = width * bpp;
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const rgba = new Uint8Array(width * height * 4);
  const prev = new Uint8Array(stride);
  const cur = new Uint8Array(stride);
  for (let y=0;y<height;y++) {
    const ro = y*(stride+1), filt = raw[ro];
    for (let x=0;x<stride;x++) {
      let v = raw[ro+1+x];
      const a = x>=bpp ? cur[x-bpp] : 0, b = prev[x], c = x>=bpp ? prev[x-bpp] : 0;
      if (filt===1) v=(v+a)&255;
      else if (filt===2) v=(v+b)&255;
      else if (filt===3) v=(v+((a+b)>>1))&255;
      else if (filt===4) {
        const p=a+b-c, pa=Math.abs(p-a), pb=Math.abs(p-b), pc=Math.abs(p-c);
        v=(v+((pa<=pb&&pa<=pc)?a:(pb<=pc?b:c)))&255;
      }
      cur[x]=v;
    }
    for (let x=0;x<width;x++) {
      const d=(y*width+x)*4;
      rgba[d]=cur[x*bpp]; rgba[d+1]=cur[x*bpp+1]; rgba[d+2]=cur[x*bpp+2]; rgba[d+3]=bpp===4?cur[x*bpp+3]:255;
    }
    prev.set(cur);
  }
  return { width, height, rgba };
}

function boxDownsample2x(src, sw, sh) {
  const dw = Math.max(1, sw >> 1), dh = Math.max(1, sh >> 1);
  const dst = new Uint8Array(dw * dh * 4);
  for (let y=0;y<dh;y++) {
    const sy0=Math.min(sh-1,y*2), sy1=Math.min(sh-1,y*2+1);
    for (let x=0;x<dw;x++) {
      const sx0=Math.min(sw-1,x*2), sx1=Math.min(sw-1,x*2+1);
      const o00=(sy0*sw+sx0)*4, o10=(sy0*sw+sx1)*4, o01=(sy1*sw+sx0)*4, o11=(sy1*sw+sx1)*4, d=(y*dw+x)*4;
      const a00=src[o00+3], a10=src[o10+3], a01=src[o01+3], a11=src[o11+3];
      const aSum = a00 + a10 + a01 + a11;
      dst[d+3] = (aSum + 2) >> 2;
      if (aSum > 0 && aSum < 1020) {
        // Alpha 加权 RGB 降采样，防止透明边缘在 mipmap 中渗入白边或黑边
        for (let c=0;c<3;c++) {
          dst[d+c] = Math.round((src[o00+c]*a00 + src[o10+c]*a10 + src[o01+c]*a01 + src[o11+c]*a11) / aSum);
        }
      } else {
        for (let c=0;c<3;c++) dst[d+c]=(src[o00+c]+src[o10+c]+src[o01+c]+src[o11+c]+2)>>2;
      }
    }
  }
  return { width: dw, height: dh, rgba: dst };
}

function encodePngRGBA(rgba, w, h) {
  const crcTable = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    crcTable[n] = c >>> 0;
  }
  const crc32 = (buf) => {
    let c = 0xffffffff;
    for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
  const chunk = (type, data) => {
    const out = Buffer.alloc(12 + data.length);
    out.writeUInt32BE(data.length, 0);
    out.write(type, 4, 4, 'ascii');
    data.copy(out, 8);
    out.writeUInt32BE(crc32(out.subarray(4, 8 + data.length)), 8 + data.length);
    return out;
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 6;
  const raw = Buffer.alloc((w * 4 + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w * 4 + 1)] = 0;
    Buffer.from(rgba.buffer, rgba.byteOffset + y * w * 4, w * 4).copy(raw, y * (w * 4 + 1) + 1);
  }
  const idat = zlib.deflateSync(raw, { level: 1 });
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', idat), chunk('IEND', Buffer.alloc(0))]);
}

function resolveAstcenc() {
  const cands = [process.env.KEYPET_ASTCENC, 'astcenc', 'astcenc-neon'].filter(Boolean);
  for (const c of cands) {
    try {
      execFileSync(c, ['-help'], { stdio: 'ignore' });
      return c;
    } catch {}
  }
  throw new Error('astcenc not found (set KEYPET_ASTCENC=/path/to/astcenc)');
}

let texWidth = 0, texHeight = 0, texMipLevels = 0, texTotalBytes = 0;
let texHasTransparent = false;
const isAstc4x4 = (opts.texFormat === 'astc4x4');
let decodedSourceTex = null;
const mipLevels = [];
if (primaryTextureImageIdx >= 0) {
  const img = gltf.images[primaryTextureImageIdx];
  const bv = gltf.bufferViews[img.bufferView];
  const sl = glbBuf.subarray(binOff + (bv.byteOffset||0), binOff + (bv.byteOffset||0) + bv.byteLength);
  decodedSourceTex = decodePNG(sl);
  if ((decodedSourceTex.width & (decodedSourceTex.width - 1)) !== 0 || (decodedSourceTex.height & (decodedSourceTex.height - 1)) !== 0) {
    throw new Error(`Texture dimensions must be power-of-two, got ${decodedSourceTex.width}x${decodedSourceTex.height}`);
  }
  let cur = decodedSourceTex;
  const targetMax = Math.min(opts.texSize, opts.maxTex);
  while (cur.width > targetMax || cur.height > targetMax) cur = boxDownsample2x(cur.rgba, cur.width, cur.height);
  const mip0 = cur;
  const totalPx = mip0.width * mip0.height;
  const step = Math.max(1, Math.floor(totalPx / 8192));
  for (let pi = 0; pi < totalPx; pi += step) {
    if (mip0.rgba[pi * 4 + 3] < 200) { texHasTransparent = true; break; }
  }
  mipLevels.push(cur);
  while (cur.width > 1 || cur.height > 1) { cur = boxDownsample2x(cur.rgba, cur.width, cur.height); mipLevels.push(cur); }
  texWidth = mipLevels[0].width;
  texHeight = mipLevels[0].height;
  texMipLevels = mipLevels.length;
  if (isAstc4x4) {
    const astcBin = resolveAstcenc();
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'kp-astc-'));
    try {
      for (let li = 0; li < mipLevels.length; li++) {
        const m = mipLevels[li];
        const pngP = path.join(tmpDir, `m${li}.png`);
        const astcP = path.join(tmpDir, `m${li}.astc`);
        fs.writeFileSync(pngP, encodePngRGBA(m.rgba, m.width, m.height));
        const encArgs = ['-cl', pngP, astcP, '4x4', li <= 2 ? '-thorough' : '-medium', '-silent'];
        // 禁止传 -a 1：alpha=0 权重归零会让 ASTC 在 4x4 边界块写入任意暗色 RGB 端点，破坏预扩边并在三线性采样下产生 1px 暗点
        execFileSync(astcBin, encArgs, { stdio: 'inherit' });
        const rawAstc = fs.readFileSync(astcP);
        const expLen = Math.ceil(m.width / 4) * Math.ceil(m.height / 4) * 16;
        if (rawAstc.byteLength !== 16 + expLen) {
          throw new Error(`ASTC mip${li} size mismatch: got ${rawAstc.byteLength - 16}, expected ${expLen}`);
        }
        m.payload = rawAstc.subarray(16);
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
    texTotalBytes = mipLevels.reduce((s, m) => s + m.payload.byteLength, 0);
  } else {
    for (const m of mipLevels) m.payload = Buffer.from(m.rgba.buffer, m.rgba.byteOffset, m.rgba.byteLength);
    texTotalBytes = mipLevels.reduce((s, m) => s + m.payload.byteLength, 0);
  }
}

// 可选：兼容旧版 UV 眼岛模式（仅 --legacy-uv-eyes 显式开启，绝不默认盲找）
let legacyEyeMetrics = new Float32Array(12);
let hasLegacyUvEyes = false;
if (opts.legacyUvEyes && decodedSourceTex) {
  const uf = new Int32Array(vertexCount).fill(-1);
  const find = (x) => { while (uf[x]>=0) { if (uf[uf[x]]>=0) uf[x]=uf[uf[x]]; x=uf[x]; } return x; };
  const unite = (a, b) => { a=find(a); b=find(b); if (a!==b) { if (uf[a]>uf[b]) [a,b]=[b,a]; uf[a]+=uf[b]; uf[b]=a; } };
  for (let i=0;i<indexCount;i+=3) { unite(indices[i], indices[i+1]); unite(indices[i+1], indices[i+2]); }
  const stats = new Map();
  for (let i=0;i<vertexCount;i++) {
    const r=find(i); let c=stats.get(r);
    if (!c) { c={count:0,sumX:0,sumY:0,minU:Infinity,maxU:-Infinity,minV:Infinity,maxV:-Infinity}; stats.set(r,c); }
    c.count++; c.sumX+=pos[i*3]; c.sumY+=pos[i*3+1];
    const u=uv[i*2], v=uv[i*2+1];
    if (u<c.minU) c.minU=u; if (u>c.maxU) c.maxU=u; if (v<c.minV) c.minV=v; if (v>c.maxV) c.maxV=v;
  }
  const modelH = Math.max(0.01, boundsMax[1] - boundsMin[1]);
  const cands = Array.from(stats.values()).filter((c) => {
    const relY = (c.sumY / c.count - boundsMin[1]) / modelH;
    const du = c.maxU - c.minU, dv = c.maxV - c.minV;
    return c.count >= 200 && c.count <= 2000 && relY > 0.72 && du > 0.06 && du < 0.28 && dv > 0.06 && dv < 0.28;
  });
  if (cands.length === 2) {
    cands.sort((a,b) => (b.sumX/b.count) - (a.sumX/a.count));
    const eL = { cu: 0.5*(cands[0].minU+cands[0].maxU), cv: 0.5*(cands[0].minV+cands[0].maxV), r: 0.5*Math.max(cands[0].maxU-cands[0].minU, cands[0].maxV-cands[0].minV) };
    const eR = { cu: 0.5*(cands[1].minU+cands[1].maxU), cv: 0.5*(cands[1].minV+cands[1].maxV), r: 0.5*Math.max(cands[1].maxU-cands[1].minU, cands[1].maxV-cands[1].minV) };
    const sampleRing = (r0, r1) => {
      let sr=0,sg=0,sb=0,cnt=0;
      for (const e of [eL, eR]) for (let deg=0;deg<360;deg+=12) for (let st=0;st<3;st++) {
        const rf=r0+(r1-r0)*(st/2), rad=deg*Math.PI/180;
        const x=Math.max(0,Math.min(decodedSourceTex.width-1,Math.round((e.cu+Math.cos(rad)*e.r*rf)*(decodedSourceTex.width-1))));
        const y=Math.max(0,Math.min(decodedSourceTex.height-1,Math.round((e.cv+Math.sin(rad)*e.r*rf)*(decodedSourceTex.height-1))));
        const o=(y*decodedSourceTex.width+x)*4;
        sr+=decodedSourceTex.rgba[o]/255; sg+=decodedSourceTex.rgba[o+1]/255; sb+=decodedSourceTex.rgba[o+2]/255; cnt++;
      }
      return [sr/cnt, sg/cnt, sb/cnt];
    };
    const inner = sampleRing(0.36, 0.48), outer = sampleRing(0.62, 0.74);
    legacyEyeMetrics.set([eL.cu, eL.cv, eL.r, eR.cu, eR.cv, eR.r, ...inner, ...outer]);
    hasLegacyUvEyes = true;
  }
}

// 口腔锚点：若存在 Mouth 材质子网格或 MouthShockO Morph 则自动求重心，否则回落头部前方
const restWorld = new Array(jointCount);
for (let j=0;j<jointCount;j++) {
  const p = joints[j].parent;
  const m = mat4FromTRS(joints[j].t, joints[j].r, joints[j].s);
  restWorld[j] = p>=0 ? mat4Mul(restWorld[p], m) : m;
}
const headIdx = jointByName.get('Head') ?? jointByName.get('head') ?? 0;
const headPos = [restWorld[headIdx][12], restWorld[headIdx][13], restWorld[headIdx][14]];
let mouthAnchor = [0, 0, 0.1];
const mouthMatSet = new Set(materials.map((m, i) => (m.flags & 32) ? i : -1).filter((i) => i >= 0));
if (mouthMatSet.size > 0) {
  let sx=0,sy=0,sz=0,cnt=0;
  for (let i=0;i<vertexCount;i++) if (mouthMatSet.has(matIdxU8[i])) { sx+=pos[i*3]; sy+=pos[i*3+1]; sz+=pos[i*3+2]; cnt++; }
  if (cnt>0) mouthAnchor = [sx/cnt-headPos[0], sy/cnt-headPos[1], sz/cnt-headPos[2]];
} else if (morphNameToGlobal.has('MouthShockO')) {
  const mp = globalMorphMaps[morphNameToGlobal.get('MouthShockO')];
  let sx=0,sy=0,sz=0,cnt=0;
  for (const oi of mp.keys()) { const ni=oldToNew[oi]; sx+=pos[ni*3]; sy+=pos[ni*3+1]; sz+=pos[ni*3+2]; cnt++; }
  if (cnt>0) mouthAnchor = [sx/cnt-headPos[0], sy/cnt-headPos[1], sz/cnt-headPos[2]];
}

// ---------------- 6. 逐片段稀疏轨道采样（30 Hz） ----------------
function sampleTrack(times, values, stride, t, isQuat, interp) {
  const n = times.length;
  if (n===1 || t<=times[0]) { const v=Array.from(values.subarray(0,stride)); return isQuat?quatNorm(v):v; }
  if (t>=times[n-1]) { const v=Array.from(values.subarray((n-1)*stride,n*stride)); return isQuat?quatNorm(v):v; }
  let lo=0, hi=n-1;
  while (lo+1<hi) { const mid=(lo+hi)>>1; if (times[mid]<=t) lo=mid; else hi=mid; }
  const t0=times[lo], t1=times[hi], f=t1>t0?(t-t0)/(t1-t0):0;
  const a=Array.from(values.subarray(lo*stride,(lo+1)*stride));
  if (interp==='STEP') return isQuat?quatNorm(a):a;
  const b=Array.from(values.subarray(hi*stride,(hi+1)*stride));
  if (isQuat) return quatSlerp(a,b,f);
  const out=new Array(stride);
  for (let i=0;i<stride;i++) out[i]=a[i]+(b[i]-a[i])*f;
  return out;
}

const LOOP_HINT = /^(idle|walk|run|.*loop.*|.*dance.*|.*sway.*|.*sleep.*|.*work.*)$/i;
const bakedClips = [];
let totalAnimBytes = 0;

for (const anim of gltf.animations || []) {
  let duration = 0;
  const rotMap = new Map(), transMap = new Map(), scaleMap = new Map();
  let weightTrack = null;

  for (const ch of anim.channels || []) {
    const sp = anim.samplers[ch.sampler];
    const times = readAccessor(sp.input).data;
    const vals = readAccessor(sp.output);
    const maxT = times[times.length - 1] || 0;
    if (maxT > duration) duration = maxT;
    const interp = sp.interpolation || 'LINEAR';
    if (ch.target.path === 'weights' && morphTargetCount > 0) {
      const meshNode = gltf.nodes[ch.target.node];
      const mesh = meshNode && meshNode.mesh !== undefined ? gltf.meshes[meshNode.mesh] : gltf.meshes[0];
      const localCount = mesh?.primitives?.[0]?.targets?.length || morphTargetCount;
      const localNames = mesh?.extras?.targetNames || [];
      weightTrack = { times, values: vals.data, stride: localCount, localNames, interp };
    } else if (nodeToJoint.has(ch.target.node)) {
      const j = nodeToJoint.get(ch.target.node);
      const entry = { times, values: vals.data, stride: vals.comps, interp };
      if (ch.target.path === 'rotation') rotMap.set(j, entry);
      else if (ch.target.path === 'translation') transMap.set(j, entry);
      else if (ch.target.path === 'scale') scaleMap.set(j, entry);
    }
  }

  const rotJoints = Array.from(rotMap.keys()).sort((a,b)=>a-b);
  const transJoints = Array.from(transMap.keys()).sort((a,b)=>a-b);
  const scaleJoints = Array.from(scaleMap.keys()).sort((a,b)=>a-b);
  const hasMorphTrack = weightTrack !== null && morphTargetCount > 0;
  const morphTrackCount = hasMorphTrack ? morphTargetCount : 0;

  const frameCount = Math.max(2, Math.round(Math.max(duration, 0.05) * opts.sampleHz) + 1);
  const rawStride = rotJoints.length * 8 + transJoints.length * 12 + scaleJoints.length * 12 + morphTrackCount * 2;
  const frameStride = (rawStride + 3) & ~3;
  const trackHeaderLen = ((rotJoints.length + transJoints.length + scaleJoints.length) + 3) & ~3;

  const trackHeaderBuf = Buffer.alloc(trackHeaderLen);
  let tho = 0;
  for (const j of rotJoints) trackHeaderBuf[tho++] = j;
  for (const j of transJoints) trackHeaderBuf[tho++] = j;
  for (const j of scaleJoints) trackHeaderBuf[tho++] = j;

  const framesBuf = Buffer.alloc(frameCount * frameStride);
  const prevQ = new Map();
  for (const j of rotJoints) prevQ.set(j, quatNorm(joints[j].r));

  for (let f = 0; f < frameCount; f++) {
    const t = frameCount > 1 ? (f / (frameCount - 1)) * duration : 0;
    let fo = f * frameStride;
    for (const j of rotJoints) {
      const tr = rotMap.get(j);
      let q = sampleTrack(tr.times, tr.values, 4, t, true, tr.interp);
      const pq = prevQ.get(j);
      if (q[0]*pq[0]+q[1]*pq[1]+q[2]*pq[2]+q[3]*pq[3] < 0) q = [-q[0],-q[1],-q[2],-q[3]];
      prevQ.set(j, q);
      for (let c=0;c<4;c++) {
        framesBuf.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(q[c] * 32767))), fo);
        fo += 2;
      }
    }
    for (const j of transJoints) {
      const tr = transMap.get(j);
      const v = sampleTrack(tr.times, tr.values, 3, t, false, tr.interp);
      framesBuf.writeFloatLE(v[0], fo); framesBuf.writeFloatLE(v[1], fo+4); framesBuf.writeFloatLE(v[2], fo+8);
      fo += 12;
    }
    for (const j of scaleJoints) {
      const tr = scaleMap.get(j);
      const v = sampleTrack(tr.times, tr.values, 3, t, false, tr.interp);
      framesBuf.writeFloatLE(v[0], fo); framesBuf.writeFloatLE(v[1], fo+4); framesBuf.writeFloatLE(v[2], fo+8);
      fo += 12;
    }
    if (hasMorphTrack) {
      const localW = sampleTrack(weightTrack.times, weightTrack.values, weightTrack.stride, t, false, weightTrack.interp);
      const globalW = new Float32Array(morphTargetCount);
      for (let li=0;li<localW.length;li++) {
        const nm = weightTrack.localNames[li] || `Morph_${li}`;
        const gi = morphNameToGlobal.get(nm);
        if (gi !== undefined) globalW[gi] = Math.max(0, Math.min(1, localW[li]));
      }
      for (let gi=0;gi<morphTargetCount;gi++) {
        framesBuf.writeUInt16LE(Math.round(globalW[gi] * 65535), fo);
        fo += 2;
      }
    }
  }

  const name = anim.name || `Clip_${bakedClips.length}`;
  const looping = LOOP_HINT.test(name);
  bakedClips.push({ name, duration, frameRate: opts.sampleHz, frameCount, looping, rotJoints, transJoints, scaleJoints, morphTrackCount, trackHeaderBuf, framesBuf, frameStride });
  totalAnimBytes += trackHeaderBuf.length + framesBuf.length;
}

// ---------------- 7. 硬性能预算门禁（G4） ----------------
const violations = [];
if (triCount > opts.maxTris) violations.push(`tris ${triCount} > ${opts.maxTris}`);
if (vertexCount > opts.maxVerts) violations.push(`verts ${vertexCount} > ${opts.maxVerts}`);
if (jointCount > opts.maxJoints) violations.push(`joints ${jointCount} > ${opts.maxJoints}`);
if (morphTargetCount > opts.maxMorphs) violations.push(`morphs ${morphTargetCount} > ${opts.maxMorphs}`);
if (morphAffectedCount > opts.maxMorphVerts) violations.push(`morphAffectedVerts ${morphAffectedCount} > ${opts.maxMorphVerts}`);
if (materials.length > 8) violations.push(`materials ${materials.length} > 8`);
if (bakedClips.length > 64) violations.push(`clips ${bakedClips.length} > 64`);
if (totalAnimBytes > opts.maxAnimBytes) violations.push(`animBytes ${totalAnimBytes} > ${opts.maxAnimBytes}`);

// ---------------- 8. 组装扁平二进制 NWH8 v2 ----------------
const align4 = (n) => (n + 3) & ~3;
const HEADER_BYTES = 256;
const MAT_STRIDE = 48;
const VERT_STRIDE = 48;
const MORPH_META_STRIDE = 40;
const MORPH_DELTA_STRIDE = 12;
const JOINT_STRIDE = 144;
const CLIP_ENTRY_STRIDE = 80;

let cursor = HEADER_BYTES;
const materialsOffset = cursor; cursor += materials.length * MAT_STRIDE;
const verticesOffset = cursor; cursor += vertexCount * VERT_STRIDE;
const indicesOffset = cursor; cursor += align4(indexCount * (useIndex32 ? 4 : 2));
const morphMetaOffset = cursor; cursor += morphTargetCount * MORPH_META_STRIDE;
const morphDeltasOffset = cursor; cursor += morphAffectedCount * morphTargetCount * MORPH_DELTA_STRIDE;
const jointsOffset = cursor; cursor += jointCount * JOINT_STRIDE;
const clipsOffset = cursor; cursor += bakedClips.length * CLIP_ENTRY_STRIDE;
for (const c of bakedClips) {
  c.trackHeaderOffset = cursor; cursor += c.trackHeaderBuf.length;
  c.framesOffset = cursor; cursor += c.framesBuf.length;
}
const textureOffset = cursor; cursor += align4(texTotalBytes);
const totalFileSize = cursor;

if (totalFileSize > opts.maxPackBytes) violations.push(`fileBytes ${totalFileSize} > ${opts.maxPackBytes}`);

const audit = {
  sourceGlb: path.basename(glbPath),
  outputNwskel: path.basename(outPath),
  format: 'NWH8-v2',
  passed: violations.length === 0,
  violations,
  stats: {
    vertexCount, triCount, indexBits: useIndex32 ? 32 : 16,
    materialCount: materials.length,
    materials: materials.map((m) => ({ name: m.name, roughness: Number(m.roughness.toFixed(3)), flags: m.flags })),
    jointCount, skeletonHashHex: '0x' + skeletonHash.toString(16).padStart(16, '0'),
    morphTargetCount, morphNames: morphNameOrder, morphAffectedCount,
    clipCount: bakedClips.length, clipNames: bakedClips.map((c) => c.name),
    totalAnimBytes, texWidth, texHeight, texMipLevels, texTotalBytes,
    hasVertexColor: anyVertexColor, hasLegacyUvEyes,
    boundsMin: boundsMin.map((v) => Number(v.toFixed(4))),
    boundsMax: boundsMax.map((v) => Number(v.toFixed(4))),
    fileBytes: totalFileSize,
    estimatedGpuResidentBytes: vertexCount * VERT_STRIDE + indexCount * (useIndex32 ? 4 : 2) + morphAffectedCount * morphTargetCount * MORPH_DELTA_STRIDE + texTotalBytes,
  },
  budgets: { maxTris: opts.maxTris, maxVerts: opts.maxVerts, maxJoints: opts.maxJoints, maxMorphs: opts.maxMorphs, maxMorphVerts: opts.maxMorphVerts, maxTex: opts.maxTex, maxAnimBytes: opts.maxAnimBytes, maxPackBytes: opts.maxPackBytes },
};

if (opts.auditOut) {
  fs.mkdirSync(path.dirname(opts.auditOut), { recursive: true });
  fs.writeFileSync(opts.auditOut, JSON.stringify(audit, null, 2) + '\n');
}
if (violations.length > 0) {
  console.error('BUDGET GATE FAILED:', violations.join('; '));
  process.exit(1);
}

const out = Buffer.alloc(totalFileSize);
out.write('NWH8', 0, 'ascii');
out.writeUInt32LE(2, 4);
let hFlags = 0;
if (texTotalBytes > 0) hFlags |= 1;
if (anyVertexColor) hFlags |= 2;
if (useIndex32) hFlags |= 4;
if (hasLegacyUvEyes) hFlags |= 8;
if (morphTargetCount > 0 && morphAffectedCount > 0) hFlags |= 16;
if (texTotalBytes > 0 && isAstc4x4) hFlags |= 32;
if (texTotalBytes > 0 && texHasTransparent) hFlags |= 64;
out.writeUInt32LE(hFlags, 8);
out.writeUInt32LE(vertexCount, 12);
out.writeUInt32LE(indexCount, 16);
out.writeUInt32LE(materials.length, 20);
out.writeUInt32LE(jointCount, 24);
out.writeUInt32LE(morphTargetCount, 28);
out.writeUInt32LE(morphAffectedCount, 32);
out.writeUInt32LE(bakedClips.length, 36);
out.writeUInt32LE(texWidth, 40);
out.writeUInt32LE(texHeight, 44);
out.writeUInt32LE(texMipLevels, 48);
out.writeUInt32LE(texTotalBytes, 52);
for (let i=0;i<3;i++) out.writeFloatLE(boundsMin[i], 56 + i*4);
for (let i=0;i<3;i++) out.writeFloatLE(boundsMax[i], 68 + i*4);
// 默认 locomotion 元数据
const loco = [0.65, 1.45, 0.25, 0.52, 0.80, 0.35];
for (let i=0;i<6;i++) out.writeFloatLE(loco[i], 80 + i*4);
for (let i=0;i<12;i++) out.writeFloatLE(legacyEyeMetrics[i], 104 + i*4);
for (let i=0;i<3;i++) out.writeFloatLE(mouthAnchor[i], 152 + i*4);
out.writeUInt32LE(materialsOffset, 164);
out.writeUInt32LE(verticesOffset, 168);
out.writeUInt32LE(indicesOffset, 172);
out.writeUInt32LE(morphMetaOffset, 176);
out.writeUInt32LE(morphDeltasOffset, 180);
out.writeUInt32LE(jointsOffset, 184);
out.writeUInt32LE(clipsOffset, 188);
out.writeUInt32LE(textureOffset, 192);
out.writeUInt32LE(totalFileSize, 196);
out.writeBigUInt64LE(skeletonHash, 200);
out.write('NWH8', 252, 'ascii');

// 材质表
for (let i=0;i<materials.length;i++) {
  const mo = materialsOffset + i * MAT_STRIDE;
  const m = materials[i];
  writeCString(out, mo, 24, m.name);
  for (let c=0;c<4;c++) out.writeFloatLE(m.baseFactor[c], mo + 24 + c*4);
  out.writeFloatLE(m.roughness, mo + 40);
  out.writeUInt32LE(m.flags, mo + 44);
}

// 顶点表 (48B)
for (let i=0;i<vertexCount;i++) {
  const vo = verticesOffset + i * VERT_STRIDE;
  out.writeFloatLE(pos[i*3], vo); out.writeFloatLE(pos[i*3+1], vo+4); out.writeFloatLE(pos[i*3+2], vo+8);
  out.writeFloatLE(nrm[i*3], vo+12); out.writeFloatLE(nrm[i*3+1], vo+16); out.writeFloatLE(nrm[i*3+2], vo+20);
  out.writeFloatLE(uv[i*2], vo+24); out.writeFloatLE(uv[i*2+1], vo+28);
  out[vo+32]=colU8[i*4]; out[vo+33]=colU8[i*4+1]; out[vo+34]=colU8[i*4+2]; out[vo+35]=colU8[i*4+3];
  out[vo+36]=jointsU8[i*4]; out[vo+37]=jointsU8[i*4+1]; out[vo+38]=jointsU8[i*4+2]; out[vo+39]=jointsU8[i*4+3];
  out[vo+40]=weightsU8[i*4]; out[vo+41]=weightsU8[i*4+1]; out[vo+42]=weightsU8[i*4+2]; out[vo+43]=weightsU8[i*4+3];
  out[vo+44]=matIdxU8[i]; out[vo+45]=0; out[vo+46]=0; out[vo+47]=0;
}

// 索引表
for (let i=0;i<indexCount;i++) {
  if (useIndex32) out.writeUInt32LE(indices[i], indicesOffset + i*4);
  else out.writeUInt16LE(indices[i], indicesOffset + i*2);
}

// Morph 元数据与增量表
for (let t=0;t<morphTargetCount;t++) {
  const mo = morphMetaOffset + t * MORPH_META_STRIDE;
  writeCString(out, mo, 32, morphNameOrder[t]);
  out.writeFloatLE(morphPosScale[t] || 1e-5, mo + 32);
  out.writeFloatLE(morphNrmScale[t] || 1e-5, mo + 36);
}
for (let ni=0;ni<morphAffectedCount;ni++) {
  for (let t=0;t<morphTargetCount;t++) {
    const dOff = morphDeltasOffset + (ni * morphTargetCount + t) * MORPH_DELTA_STRIDE;
    const ps = morphPosScale[t] || 1e-5, ns = morphNrmScale[t] || 1e-5;
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphPosDeltas[t][ni*3]/ps*32767))), dOff);
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphPosDeltas[t][ni*3+1]/ps*32767))), dOff+2);
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphPosDeltas[t][ni*3+2]/ps*32767))), dOff+4);
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphNrmDeltas[t][ni*3]/ns*32767))), dOff+6);
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphNrmDeltas[t][ni*3+1]/ns*32767))), dOff+8);
    out.writeInt16LE(Math.max(-32767, Math.min(32767, Math.round(morphNrmDeltas[t][ni*3+2]/ns*32767))), dOff+10);
  }
}

// 骨骼表 (144B)
for (let j=0;j<jointCount;j++) {
  const jo = jointsOffset + j * JOINT_STRIDE;
  const jb = joints[j];
  writeCString(out, jo, 32, jb.name);
  out.writeInt16LE(jb.parent, jo + 32);
  out.writeUInt16LE(0, jo + 34);
  for (let c=0;c<3;c++) out.writeFloatLE(jb.t[c], jo + 36 + c*4);
  for (let c=0;c<4;c++) out.writeFloatLE(jb.r[c], jo + 48 + c*4);
  for (let c=0;c<3;c++) out.writeFloatLE(jb.s[c], jo + 64 + c*4);
  for (let c=0;c<16;c++) out.writeFloatLE(jb.ibm[c], jo + 76 + c*4);
  out.writeUInt32LE(0, jo + 140);
}

// 动画目录与稀疏帧数据
for (let i=0;i<bakedClips.length;i++) {
  const c = bakedClips[i];
  const co = clipsOffset + i * CLIP_ENTRY_STRIDE;
  writeCString(out, co, 40, c.name);
  out.writeFloatLE(c.duration, co + 40);
  out.writeFloatLE(c.frameRate, co + 44);
  out.writeUInt32LE(c.frameCount, co + 48);
  out.writeUInt32LE(c.looping ? 1 : 0, co + 52);
  out.writeUInt16LE(c.rotJoints.length, co + 56);
  out.writeUInt16LE(c.transJoints.length, co + 58);
  out.writeUInt16LE(c.scaleJoints.length, co + 60);
  out.writeUInt16LE(c.morphTrackCount, co + 62);
  out.writeUInt32LE(c.trackHeaderOffset, co + 64);
  out.writeUInt32LE(c.framesOffset, co + 68);
  out.writeUInt32LE(c.frameStride, co + 72);
  out.writeUInt32LE(0, co + 76);
  c.trackHeaderBuf.copy(out, c.trackHeaderOffset);
  c.framesBuf.copy(out, c.framesOffset);
}

// Mipmap 贴图（RGBA8 或 ASTC 4x4 硬件压缩块）
let to = textureOffset;
for (const m of mipLevels) {
  m.payload.copy(out, to);
  to += m.payload.byteLength;
}

fs.mkdirSync(path.dirname(outPath), { recursive: true });
fs.writeFileSync(outPath, out);
const sha256 = crypto.createHash('sha256').update(out).digest('hex');

if (opts.updateManifest && fs.existsSync(opts.updateManifest)) {
  const mf = JSON.parse(fs.readFileSync(opts.updateManifest, 'utf8'));
  mf.modelFile = path.basename(outPath);
  mf.modelSha256 = sha256;
  mf.skeletonHash = '0x' + skeletonHash.toString(16).padStart(16, '0');
  if (opts.signKey && fs.existsSync(opts.signKey)) {
    const priv = crypto.createPrivateKey(fs.readFileSync(opts.signKey));
    const pub = crypto.createPublicKey(priv).export({ type: 'spki', format: 'der' }).subarray(-32);
    const sig = crypto.sign(null, Buffer.from(`${mf.id}:${mf.version}:${sha256}`, 'utf8'), priv);
    mf.publicKeyEd25519 = pub.toString('base64');
    mf.signatureEd25519 = sig.toString('base64');
  }
  fs.writeFileSync(opts.updateManifest, JSON.stringify(mf, null, 2) + '\n');
}

const dtMs = (performance.now() - t0).toFixed(0);
console.log(`BAKED NWH8 v2: ${path.basename(outPath)} (${(totalFileSize/1024).toFixed(1)} KB, verts=${vertexCount}, tris=${triCount}, mats=${materials.length}, joints=${jointCount}, morphs=${morphTargetCount}/${morphAffectedCount}, clips=${bakedClips.length}, tex=${texWidth}x${texHeight}:${isAstc4x4 ? 'astc4x4' : 'rgba8'}, sha256=${sha256.slice(0,12)}..., ${dtMs}ms)`);
