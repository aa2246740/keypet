#!/usr/bin/env node
// 零依赖 KeyPet .nwprop (NWP1) 离线饰品烘焙器与预算门禁（单饰品 <= 4000 面、<= 4 材质、单次 draw call）。

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const argv = process.argv.slice(2);
if (argv.length < 2) {
  console.error('Usage: bake-prop.mjs <input.glb> <output.nwprop> [--max-tris 4000]');
  process.exit(2);
}
const glbPath = path.resolve(argv[0]);
const outPath = path.resolve(argv[1]);
let maxTris = 4000;
const mtIdx = argv.indexOf('--max-tris');
if (mtIdx >= 0) maxTris = Number(argv[mtIdx + 1]);

const glbBuf = fs.readFileSync(glbPath);
if (glbBuf.length < 28 || glbBuf.toString('ascii', 0, 4) !== 'glTF') throw new Error(`Invalid GLB: ${glbPath}`);
const jsonLen = glbBuf.readUInt32LE(12);
const gltf = JSON.parse(glbBuf.toString('utf8', 20, 20 + jsonLen));
const binOff = 20 + jsonLen + 8;
const COMP = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4 };

function readAcc(idx) {
  const acc = gltf.accessors[idx];
  const comps = COMP[acc.type];
  const bv = gltf.bufferViews[acc.bufferView];
  const base = binOff + (bv.byteOffset || 0) + (acc.byteOffset || 0);
  const stride = bv.byteStride || 0;
  let out;
  if (acc.componentType === 5126) out = new Float32Array(acc.count * comps);
  else if (acc.componentType === 5123) out = new Uint16Array(acc.count * comps);
  else if (acc.componentType === 5121) out = new Uint8Array(acc.count * comps);
  else if (acc.componentType === 5125) out = new Uint32Array(acc.count * comps);
  else throw new Error(`Unsupported componentType ${acc.componentType}`);
  const es = stride || comps * out.BYTES_PER_ELEMENT;
  for (let i = 0; i < acc.count; i++) {
    const eo = base + i * es;
    for (let c = 0; c < comps; c++) {
      const bo = eo + c * out.BYTES_PER_ELEMENT;
      if (acc.componentType === 5126) out[i*comps+c] = glbBuf.readFloatLE(bo);
      else if (acc.componentType === 5123) out[i*comps+c] = glbBuf.readUInt16LE(bo);
      else if (acc.componentType === 5121) out[i*comps+c] = glbBuf[bo];
      else out[i*comps+c] = glbBuf.readUInt32LE(bo);
    }
  }
  return { acc, comps, data: out };
}
const linToSrgb = (c) => { const x=Math.max(0,Math.min(1,c)); return x<=0.0031308?x*12.92:1.055*Math.pow(x,1/2.4)-0.055; };

const gltfMats = gltf.materials?.length ? gltf.materials : [{ name: 'PropMat', pbrMetallicRoughness: { baseColorFactor: [1,1,1,1], roughnessFactor: 0.55 } }];
const materials = [];
const matMap = new Map();
const pos=[], nrm=[], uv=[], col=[], matIdx=[], indices=[];
const bMin=[Infinity,Infinity,Infinity], bMax=[-Infinity,-Infinity,-Infinity];
let vCursor = 0;

for (const m of gltf.meshes || []) {
  for (const pr of m.primitives) {
    const pArr = readAcc(pr.attributes.POSITION).data;
    const nArr = pr.attributes.NORMAL !== undefined ? readAcc(pr.attributes.NORMAL).data : null;
    const uArr = pr.attributes.TEXCOORD_0 !== undefined ? readAcc(pr.attributes.TEXCOORD_0).data : null;
    const cRead = pr.attributes.COLOR_0 !== undefined ? readAcc(pr.attributes.COLOR_0) : null;
    const rawM = pr.material ?? 0;
    const mKey = `${rawM}:${cRead ? 1 : 0}`;
    if (!matMap.has(mKey)) {
      const gm = gltfMats[rawM] || gltfMats[0];
      const pbr = gm.pbrMetallicRoughness || {};
      const bf = pbr.baseColorFactor || [1,1,1,1];
      matMap.set(mKey, materials.length);
      materials.push({
        name: gm.name || `Mat_${materials.length}`,
        baseFactor: [linToSrgb(bf[0]), linToSrgb(bf[1]), linToSrgb(bf[2]), bf[3] ?? 1],
        roughness: typeof pbr.roughnessFactor === 'number' ? Math.max(0.04, Math.min(1.0, pbr.roughnessFactor)) : 0.55,
        flags: cRead ? 2 : 0,
      });
    }
    const om = matMap.get(mKey);
    const vc = pArr.length / 3;
    for (let i = 0; i < vc; i++) {
      const x=pArr[i*3], y=pArr[i*3+1], z=pArr[i*3+2];
      pos.push(x,y,z);
      if (x<bMin[0]) bMin[0]=x; if (x>bMax[0]) bMax[0]=x;
      if (y<bMin[1]) bMin[1]=y; if (y>bMax[1]) bMax[1]=y;
      if (z<bMin[2]) bMin[2]=z; if (z>bMax[2]) bMax[2]=z;
      const nx=nArr?nArr[i*3]:0, ny=nArr?nArr[i*3+1]:1, nz=nArr?nArr[i*3+2]:0;
      const nl=Math.hypot(nx,ny,nz)||1;
      nrm.push(nx/nl, ny/nl, nz/nl);
      uv.push(uArr?uArr[i*2]:0.5, uArr?uArr[i*2+1]:0.5);
      if (cRead) {
        const cc=cRead.comps, sc=cRead.acc.componentType===5121?1/255:(cRead.acc.componentType===5123?1/65535:1);
        col.push(
          Math.round(linToSrgb(cRead.data[i*cc]*sc)*255),
          Math.round(linToSrgb(cRead.data[i*cc+1]*sc)*255),
          Math.round(linToSrgb(cRead.data[i*cc+2]*sc)*255),
          Math.round(Math.max(0,Math.min(1,cc>=4?cRead.data[i*cc+3]*sc:1))*255)
        );
      } else col.push(255,255,255,255);
      matIdx.push(om);
    }
    if (pr.indices !== undefined) {
      const ia = readAcc(pr.indices).data;
      for (let i = 0; i < ia.length; i++) indices.push(vCursor + ia[i]);
    } else {
      for (let i = 0; i < vc; i++) indices.push(vCursor + i);
    }
    vCursor += vc;
  }
}

const triCount = Math.floor(indices.length / 3);
if (vCursor === 0 || vCursor > 65535) throw new Error(`Prop vertex count invalid: ${vCursor}`);
if (triCount > maxTris) throw new Error(`Prop budget violation: tris ${triCount} > ${maxTris}`);
if (materials.length > 4) throw new Error(`Prop budget violation: materials ${materials.length} > 4`);

const align4 = (n) => (n + 3) & ~3;
const HEADER = 128, MAT_S = 48, VERT_S = 40;
const matOff = HEADER;
const vertOff = matOff + materials.length * MAT_S;
const idxOff = vertOff + vCursor * VERT_S;
const total = idxOff + align4(indices.length * 2);

const out = Buffer.alloc(total);
out.write('NWP1', 0, 'ascii');
out.writeUInt32LE(1, 4);
out.writeUInt32LE(0, 8);
out.writeUInt32LE(vCursor, 12);
out.writeUInt32LE(indices.length, 16);
out.writeUInt32LE(materials.length, 20);
for (let i=0;i<3;i++) out.writeFloatLE(bMin[i], 24 + i*4);
for (let i=0;i<3;i++) out.writeFloatLE(bMax[i], 36 + i*4);
out.writeUInt32LE(matOff, 48);
out.writeUInt32LE(vertOff, 52);
out.writeUInt32LE(idxOff, 56);
out.writeUInt32LE(total, 60);
out.write('NWP1', 124, 'ascii');

for (let i=0;i<materials.length;i++) {
  const mo = matOff + i * MAT_S, m = materials[i];
  const nb = Buffer.from(m.name, 'utf8'); nb.copy(out, mo, 0, Math.min(nb.length, 23));
  for (let c=0;c<4;c++) out.writeFloatLE(m.baseFactor[c], mo + 24 + c*4);
  out.writeFloatLE(m.roughness, mo + 40);
  out.writeUInt32LE(m.flags, mo + 44);
}
for (let i=0;i<vCursor;i++) {
  const vo = vertOff + i * VERT_S;
  out.writeFloatLE(pos[i*3], vo); out.writeFloatLE(pos[i*3+1], vo+4); out.writeFloatLE(pos[i*3+2], vo+8);
  out.writeFloatLE(nrm[i*3], vo+12); out.writeFloatLE(nrm[i*3+1], vo+16); out.writeFloatLE(nrm[i*3+2], vo+20);
  out.writeFloatLE(uv[i*2], vo+24); out.writeFloatLE(uv[i*2+1], vo+28);
  out[vo+32]=col[i*4]; out[vo+33]=col[i*4+1]; out[vo+34]=col[i*4+2]; out[vo+35]=col[i*4+3];
  out[vo+36]=matIdx[i];
}
for (let i=0;i<indices.length;i++) out.writeUInt16LE(indices[i], idxOff + i*2);

fs.mkdirSync(path.dirname(outPath), { recursive: true });
fs.writeFileSync(outPath, out);
const sha = crypto.createHash('sha256').update(out).digest('hex');
console.log(`BAKED NWP1: ${path.basename(outPath)} (${(total/1024).toFixed(1)} KB, verts=${vCursor}, tris=${triCount}, mats=${materials.length}, sha=${sha.slice(0,10)}...)`);
