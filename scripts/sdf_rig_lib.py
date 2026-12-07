#!/usr/bin/env python3
"""
纯 NumPy SDF 建模、水密 Surface Nets 提取、骨骼蒙皮与 glTF 2.0 (.glb) 导出库（零第三方 3D 库依赖）。
用于生成 KeyPet 开源原创吉祥物、起步饰品及参数化角色中低模。
"""
import json
import math
import struct
import numpy as np


def smin_poly(a, b, k):
    k_arr = np.maximum(k, 1e-6)
    h = np.clip(0.5 + 0.5 * (b - a) / k_arr, 0.0, 1.0)
    return b * (1.0 - h) + a * h - k_arr * h * (1.0 - h)


def smax_poly(a, b, k):
    return -smin_poly(-a, -b, k)


def smoothstep(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def srgb_to_linear(c):
    c = np.clip(c, 0.0, 1.0)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def sd_sphere(px, py, pz, center, r):
    return np.sqrt((px - center[0])**2 + (py - center[1])**2 + (pz - center[2])**2 + 1e-10) - r


def sd_ellipsoid(px, py, pz, center, radii):
    cx, cy, cz = center
    rx, ry, rz = radii
    qx, qy, qz = (px - cx) / rx, (py - cy) / ry, (pz - cz) / rz
    k0 = np.sqrt(qx*qx + qy*qy + qz*qz + 1e-10)
    k1 = np.sqrt((qx/rx)**2 + (qy/ry)**2 + (qz/rz)**2 + 1e-10)
    return k0 * (k0 - 1.0) / np.maximum(k1, 1e-6)


def sd_capsule(px, py, pz, a, b, ra, rb=None):
    ax, ay, az = a
    bx, by, bz = b
    abx, aby, abz = bx - ax, by - ay, bz - az
    apx, apy, apz = px - ax, py - ay, pz - az
    ab2 = abx*abx + aby*aby + abz*abz
    t = np.clip((apx*abx + apy*aby + apz*abz) / max(ab2, 1e-9), 0.0, 1.0)
    dx, dy, dz = px - (ax + t*abx), py - (ay + t*aby), pz - (az + t*abz)
    r = ra if rb is None else (ra + t * (rb - ra))
    return np.sqrt(dx*dx + dy*dy + dz*dz + 1e-10) - r


def sd_bezier_tube(px, py, pz, p0, p1, p2, r0, r1, r2):
    x0, y0, z0 = p0
    x1, y1, z1 = p1
    x2, y2, z2 = p2
    best_t = np.zeros_like(px, dtype=np.float32)
    best_d2 = np.full_like(px, 1e9, dtype=np.float32)
    for k in range(7):
        t = k / 6.0
        mt = 1.0 - t
        bx = mt*mt*x0 + 2*mt*t*x1 + t*t*x2
        by = mt*mt*y0 + 2*mt*t*y1 + t*t*y2
        bz = mt*mt*z0 + 2*mt*t*z1 + t*t*z2
        d2 = (px - bx)**2 + (py - by)**2 + (pz - bz)**2
        m = d2 < best_d2
        best_d2 = np.where(m, d2, best_d2)
        best_t = np.where(m, t, best_t)
    t = best_t
    ax_c, ay_c, az_c = x0 - 2*x1 + x2, y0 - 2*y1 + y2, z0 - 2*z1 + z2
    bx_c, by_c, bz_c = 2*(x1 - x0), 2*(y1 - y0), 2*(z1 - z0)
    for _ in range(4):
        mt = 1.0 - t
        cx = mt*mt*x0 + 2*mt*t*x1 + t*t*x2
        cy = mt*mt*y0 + 2*mt*t*y1 + t*t*y2
        cz = mt*mt*z0 + 2*mt*t*z1 + t*t*z2
        dx, dy, dz = cx - px, cy - py, cz - pz
        tx, ty, tz = 2*ax_c*t + bx_c, 2*ay_c*t + by_c, 2*az_c*t + bz_c
        fp = dx*tx + dy*ty + dz*tz
        fpp = (tx*tx + ty*ty + tz*tz) + 2*(dx*ax_c + dy*ay_c + dz*az_c)
        step = np.where(fpp > 1e-6, fp / np.maximum(fpp, 1e-6), 0.0)
        t = np.clip(t - np.clip(step, -0.22, 0.22), 0.0, 1.0)
    mt = 1.0 - t
    cx = mt*mt*x0 + 2*mt*t*x1 + t*t*x2
    cy = mt*mt*y0 + 2*mt*t*y1 + t*t*y2
    cz = mt*mt*z0 + 2*mt*t*z1 + t*t*z2
    r = mt*mt*r0 + 2*mt*t*r1 + t*t*r2
    return np.sqrt((px - cx)**2 + (py - cy)**2 + (pz - cz)**2 + 1e-10) - r


def signed_volume(verts, faces):
    v0 = verts[faces[:, 0]]
    v1 = verts[faces[:, 1]]
    v2 = verts[faces[:, 2]]
    return float(np.sum(np.einsum('ij,ij->i', v0, np.cross(v1, v2))) / 6.0)


def keep_largest_component(verts, faces):
    n = len(verts)
    parent = np.arange(n, dtype=np.int32)
    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x
    for a, b, c in faces:
        ra, rb, rc = find(int(a)), find(int(b)), find(int(c))
        if ra != rb: parent[rb] = ra
        if ra != rc: parent[rc] = ra
    roots = np.array([find(i) for i in range(n)], dtype=np.int32)
    f_roots = roots[faces[:, 0]]
    vals, counts = np.unique(f_roots, return_counts=True)
    if len(vals) <= 1:
        return verts, faces
    best = vals[np.argmax(counts)]
    keep_f = faces[f_roots == best]
    used_v = np.unique(keep_f)
    remap = np.full(n, -1, dtype=np.int32)
    remap[used_v] = np.arange(len(used_v), dtype=np.int32)
    return verts[used_v], remap[keep_f]


def compute_vertex_normals(verts, faces):
    v0, v1, v2 = verts[faces[:, 0]], verts[faces[:, 1]], verts[faces[:, 2]]
    fn = np.cross(v1 - v0, v2 - v0)
    vn = np.zeros_like(verts, dtype=np.float32)
    np.add.at(vn, faces[:, 0], fn)
    np.add.at(vn, faces[:, 1], fn)
    np.add.at(vn, faces[:, 2], fn)
    lens = np.linalg.norm(vn, axis=1, keepdims=True)
    return vn / np.maximum(lens, 1e-8)


def extract_surface_nets(sdf_fn, bounds_min, bounds_max, pitch=0.012, n_outer=5, fair_w=0.48, floor_y=None):
    """纯 NumPy 水密 Surface Nets + Newton SDF 零等值面投影 + 切向拉普拉斯光顺。"""
    xs = np.arange(bounds_min[0], bounds_max[0] + pitch, pitch, dtype=np.float32)
    ys = np.arange(bounds_min[1], bounds_max[1] + pitch, pitch, dtype=np.float32)
    zs = np.arange(bounds_min[2], bounds_max[2] + pitch, pitch, dtype=np.float32)
    nx, ny, nz = len(xs), len(ys), len(zs)
    F = np.empty((nx, ny, nz), dtype=np.float32)
    Xs, Zs = np.meshgrid(xs, zs, indexing='ij')
    for j in range(ny):
        F[:, j, :] = sdf_fn(Xs, np.full_like(Xs, ys[j]), Zs)

    inside = F <= 0.0
    inside[0, :, :] = False; inside[-1, :, :] = False
    inside[:, 0, :] = False; inside[:, -1, :] = False
    inside[:, :, 0] = False; inside[:, :, -1] = False

    cnt = (
        inside[:-1, :-1, :-1].astype(np.uint8) + inside[1:, :-1, :-1] +
        inside[:-1, 1:, :-1] + inside[1:, 1:, :-1] +
        inside[:-1, :-1, 1:] + inside[1:, :-1, 1:] +
        inside[:-1, 1:, 1:] + inside[1:, 1:, 1:]
    )
    active = (cnt > 0) & (cnt < 8)
    ijk = np.argwhere(active)
    nv = len(ijk)
    cid = np.full((nx - 1, ny - 1, nz - 1), -1, dtype=np.int32)
    cid[active] = np.arange(nv, dtype=np.int32)

    verts = np.empty((nv, 3), dtype=np.float32)
    verts[:, 0] = xs[ijk[:, 0]] + 0.5 * pitch
    verts[:, 1] = ys[ijk[:, 1]] + 0.5 * pitch
    verts[:, 2] = zs[ijk[:, 2]] + 0.5 * pitch

    flist = []
    # X edges
    s0, s1 = inside[:-1, 1:-1, 1:-1], inside[1:, 1:-1, 1:-1]
    ex = s0 != s1
    ei, ej, ek = np.where(ex); ej += 1; ek += 1
    v00, v10, v11, v01 = cid[ei, ej-1, ek-1], cid[ei, ej, ek-1], cid[ei, ej, ek], cid[ei, ej-1, ek]
    fl = s0[ex]
    flist.append(np.where(fl[:, None], np.stack([v00, v10, v11], 1), np.stack([v00, v11, v10], 1)))
    flist.append(np.where(fl[:, None], np.stack([v00, v11, v01], 1), np.stack([v00, v01, v11], 1)))
    # Y edges
    s0, s1 = inside[1:-1, :-1, 1:-1], inside[1:-1, 1:, 1:-1]
    ey = s0 != s1
    ei, ej, ek = np.where(ey); ei += 1; ek += 1
    v00, v01, v11, v10 = cid[ei-1, ej, ek-1], cid[ei-1, ej, ek], cid[ei, ej, ek], cid[ei, ej, ek-1]
    fl = s0[ey]
    flist.append(np.where(fl[:, None], np.stack([v00, v01, v11], 1), np.stack([v00, v11, v01], 1)))
    flist.append(np.where(fl[:, None], np.stack([v00, v11, v10], 1), np.stack([v00, v10, v11], 1)))
    # Z edges
    s0, s1 = inside[1:-1, 1:-1, :-1], inside[1:-1, 1:-1, 1:]
    ez = s0 != s1
    ei, ej, ek = np.where(ez); ei += 1; ej += 1
    v00, v10, v11, v01 = cid[ei-1, ej-1, ek], cid[ei, ej-1, ek], cid[ei, ej, ek], cid[ei-1, ej, ek]
    fl = s0[ez]
    flist.append(np.where(fl[:, None], np.stack([v00, v10, v11], 1), np.stack([v00, v11, v10], 1)))
    flist.append(np.where(fl[:, None], np.stack([v00, v11, v01], 1), np.stack([v00, v01, v11], 1)))
    faces = np.vstack(flist).astype(np.int32)

    def grad_val(pts, eps=0.0012):
        px, py, pz = pts[:, 0], pts[:, 1], pts[:, 2]
        f0 = sdf_fn(px, py, pz)
        gx = (sdf_fn(px + eps, py, pz) - sdf_fn(px - eps, py, pz)) / (2 * eps)
        gy = (sdf_fn(px, py + eps, pz) - sdf_fn(px, py - eps, pz)) / (2 * eps)
        gz = (sdf_fn(px, py, pz + eps) - sdf_fn(px, py, pz - eps)) / (2 * eps)
        return f0, np.stack([gx, gy, gz], axis=1)

    edges = np.vstack([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]])
    deg = np.maximum(np.bincount(edges[:, 0], minlength=nv).astype(np.float32), 1.0)
    step_cap = pitch * 0.72
    for _ in range(n_outer):
        for _ in range(2):
            f0, g = grad_val(verts)
            g2 = np.sum(g * g, axis=1, keepdims=True) + 1e-8
            verts -= np.clip((f0[:, None] / g2) * g, -step_cap, step_cap)
        _, g = grad_val(verts)
        nrm = g / (np.linalg.norm(g, axis=1, keepdims=True) + 1e-8)
        nsum = np.zeros_like(verts)
        np.add.at(nsum, edges[:, 0], verts[edges[:, 1]])
        diff = (nsum / deg[:, None]) - verts
        verts += fair_w * (diff - np.sum(diff * nrm, axis=1, keepdims=True) * nrm)
    for _ in range(2):
        f0, g = grad_val(verts, eps=0.0008)
        g2 = np.sum(g * g, axis=1, keepdims=True) + 1e-8
        verts -= np.clip((f0[:, None] / g2) * g, -step_cap * 0.5, step_cap * 0.5)

    if floor_y is not None:
        verts[:, 1] = np.where(verts[:, 1] < floor_y + 0.0008, floor_y, verts[:, 1])

    verts, faces = keep_largest_component(verts, faces)
    if signed_volume(verts, faces) < 0:
        faces = faces[:, [0, 2, 1]].copy()
    _, g_all = grad_val(verts, eps=0.0009)
    normals = g_all / (np.linalg.norm(g_all, axis=1, keepdims=True) + 1e-8)
    # 轻微法线平滑
    e2 = np.vstack([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]])
    d2 = np.maximum(np.bincount(e2[:, 0], minlength=len(verts)).astype(np.float32), 1.0)
    for _ in range(2):
        ns = np.zeros_like(normals)
        np.add.at(ns, e2[:, 0], normals[e2[:, 1]])
        normals = 0.72 * normals + 0.28 * (ns / d2[:, None])
        normals /= (np.linalg.norm(normals, axis=1, keepdims=True) + 1e-8)
    return verts.astype(np.float32), faces.astype(np.int32), normals.astype(np.float32)


def make_uv_ellipsoid(rx, ry, rz, rings=16, segs=24):
    verts, norms = [], []
    verts.append([0.0, ry, 0.0]); norms.append([0.0, 1.0, 0.0])
    for r in range(1, rings):
        phi = math.pi * r / rings
        sp, cp = math.sin(phi), math.cos(phi)
        for s in range(segs):
            th = 2.0 * math.pi * s / segs
            x, y, z = sp * math.cos(th), cp, sp * math.sin(th)
            verts.append([x * rx, y * ry, z * rz])
            nx, ny, nz = x / rx, y / ry, z / rz
            nl = math.sqrt(nx*nx + ny*ny + nz*nz) + 1e-8
            norms.append([nx/nl, ny/nl, nz/nl])
    bot_idx = len(verts)
    verts.append([0.0, -ry, 0.0]); norms.append([0.0, -1.0, 0.0])
    faces = []
    for s in range(segs):
        sn = (s + 1) % segs
        faces.append([0, 1 + sn, 1 + s])
    for r in range(rings - 2):
        r0 = 1 + r * segs
        r1 = r0 + segs
        for s in range(segs):
            sn = (s + 1) % segs
            faces.append([r0 + s, r0 + sn, r1 + sn])
            faces.append([r0 + s, r1 + sn, r1 + s])
    last = 1 + (rings - 2) * segs
    for s in range(segs):
        sn = (s + 1) % segs
        faces.append([bot_idx, last + s, last + sn])
    v = np.array(verts, dtype=np.float32)
    f = np.array(faces, dtype=np.int32)
    n = np.array(norms, dtype=np.float32)
    if signed_volume(v, f) < 0:
        f = f[:, [0, 2, 1]].copy()
    return v, f, n


def make_tube_along_curve(spine, r_depth, r_vert, n_ring=12, cap=True):
    """沿 3D 曲线生成闭合正体积椭圆截面管。"""
    n_sp = len(spine)
    pts = []
    if cap:
        t0 = spine[1] - spine[0]; t0 /= (np.linalg.norm(t0) + 1e-8)
        pts.append(spine[0] - t0 * 0.0008)
    for i in range(n_sp):
        tang = (spine[1] - spine[0]) if i == 0 else ((spine[-1] - spine[-2]) if i == n_sp - 1 else (spine[i+1] - spine[i-1]))
        tang /= (np.linalg.norm(tang) + 1e-8)
        up = np.array([0.0, 1.0, 0.0], dtype=np.float32)
        if abs(float(np.dot(tang, up))) > 0.94:
            up = np.array([0.0, 0.0, 1.0], dtype=np.float32)
        b1 = np.cross(tang, up); b1 /= (np.linalg.norm(b1) + 1e-8)
        b2 = np.cross(b1, tang); b2 /= (np.linalg.norm(b2) + 1e-8)
        rd = r_depth[i] if hasattr(r_depth, '__len__') else r_depth
        rv = r_vert[i] if hasattr(r_vert, '__len__') else r_vert
        for k in range(n_ring):
            ang = 2.0 * math.pi * k / n_ring
            pts.append(spine[i] + math.cos(ang) * rd * b1 + math.sin(ang) * rv * b2)
    base = 1 if cap else 0
    end_idx = len(pts)
    if cap:
        tn = spine[-1] - spine[-2]; tn /= (np.linalg.norm(tn) + 1e-8)
        pts.append(spine[-1] + tn * 0.0008)
    faces = []
    if cap:
        for k in range(n_ring):
            faces.append([0, 1 + (k + 1) % n_ring, 1 + k])
    for i in range(n_sp - 1):
        r0, r1 = base + i * n_ring, base + (i + 1) * n_ring
        for k in range(n_ring):
            kn = (k + 1) % n_ring
            faces.append([r0 + k, r0 + kn, r1 + kn])
            faces.append([r0 + k, r1 + kn, r1 + k])
    if cap:
        last = base + (n_sp - 1) * n_ring
        for k in range(n_ring):
            faces.append([end_idx, last + k, last + (k + 1) % n_ring])
    v = np.array(pts, dtype=np.float32)
    f = np.array(faces, dtype=np.int32)
    if cap and signed_volume(v, f) < 0:
        f = f[:, [0, 2, 1]].copy()
    n = compute_vertex_normals(v, f)
    return v, f, n


def make_cylinder(r_bot, r_top, height, segs=24, hollow_top=False, wall=0.0):
    verts, faces = [], []
    y0, y1 = 0.0, height
    if not hollow_top:
        verts.append([0.0, y0, 0.0])
        verts.append([0.0, y1, 0.0])
        for s in range(segs):
            th = 2.0 * math.pi * s / segs
            verts.append([r_bot * math.cos(th), y0, r_bot * math.sin(th)])
        for s in range(segs):
            th = 2.0 * math.pi * s / segs
            verts.append([r_top * math.cos(th), y1, r_top * math.sin(th)])
        for s in range(segs):
            sn = (s + 1) % segs
            b0, b1 = 2 + s, 2 + sn
            t0, t1 = 2 + segs + s, 2 + segs + sn
            faces.append([0, b0, b1])
            faces.append([1, t1, t0])
            faces.append([b0, t0, t1])
            faces.append([b0, t1, b1])
    else:
        ri_top = max(0.002, r_top - wall)
        y_in = y1 - height * 0.14
        verts.append([0.0, y0, 0.0])
        verts.append([0.0, y_in, 0.0])
        for rad, y in [(r_bot, y0), (r_top, y1), (ri_top, y1), (ri_top, y_in)]:
            for s in range(segs):
                th = 2.0 * math.pi * s / segs
                verts.append([rad * math.cos(th), y, rad * math.sin(th)])
        for s in range(segs):
            sn = (s + 1) % segs
            r0, r1, r2, r3 = 2, 2 + segs, 2 + 2*segs, 2 + 3*segs
            faces.append([0, r0+s, r0+sn])
            faces.append([r0+s, r1+s, r1+sn]); faces.append([r0+s, r1+sn, r0+sn])
            faces.append([r1+s, r2+s, r2+sn]); faces.append([r1+s, r2+sn, r1+sn])
            faces.append([r2+s, r3+s, r3+sn]); faces.append([r2+s, r3+sn, r2+sn])
            faces.append([1, r3+sn, r3+s])
    v = np.array(verts, dtype=np.float32)
    f = np.array(faces, dtype=np.int32)
    if signed_volume(v, f) < 0:
        f = f[:, [0, 2, 1]].copy()
    return v, f, compute_vertex_normals(v, f)


def make_torus(major_r, minor_r, major_segs=32, minor_segs=14, arc_rad=2.0 * math.pi, start_rad=0.0):
    closed = abs(arc_rad - 2.0 * math.pi) < 1e-4
    steps = major_segs if closed else (major_segs + 1)
    verts, faces = [], []
    for i in range(steps):
        u = start_rad + arc_rad * (i / major_segs)
        cu, su = math.cos(u), math.sin(u)
        for j in range(minor_segs):
            v_ang = 2.0 * math.pi * j / minor_segs
            cv, sv = math.cos(v_ang), math.sin(v_ang)
            r = major_r + minor_r * cv
            verts.append([r * cu, r * su, minor_r * sv])
    for i in range(major_segs):
        inext = (i + 1) % major_segs if closed else (i + 1)
        for j in range(minor_segs):
            jn = (j + 1) % minor_segs
            a, b = i * minor_segs + j, inext * minor_segs + j
            c, d = inext * minor_segs + jn, i * minor_segs + jn
            faces.append([a, b, c]); faces.append([a, c, d])
    if not closed:
        c0 = len(verts); verts.append([major_r * math.cos(start_rad), major_r * math.sin(start_rad), 0.0])
        e_ang = start_rad + arc_rad
        c1 = len(verts); verts.append([major_r * math.cos(e_ang), major_r * math.sin(e_ang), 0.0])
        for j in range(minor_segs):
            jn = (j + 1) % minor_segs
            faces.append([c0, jn, j])
            base = major_segs * minor_segs
            faces.append([c1, base + j, base + jn])
    v = np.array(verts, dtype=np.float32)
    f = np.array(faces, dtype=np.int32)
    if signed_volume(v, f) < 0:
        f = f[:, [0, 2, 1]].copy()
    return v, f, compute_vertex_normals(v, f)


def quat_from_axis_angle(axis, rad):
    ax = np.array(axis, dtype=np.float64)
    ax /= (np.linalg.norm(ax) + 1e-12)
    s = math.sin(rad * 0.5)
    return np.array([ax[0]*s, ax[1]*s, ax[2]*s, math.cos(rad * 0.5)], dtype=np.float32)


def quat_mul(a, b):
    ax, ay, az, aw = a
    bx, by, bz, bw = b
    return np.array([
        aw*bx + ax*bw + ay*bz - az*by,
        aw*by - ax*bz + ay*bw + az*bx,
        aw*bz + ax*by - ay*bx + az*bw,
        aw*bw - ax*bx - ay*by - az*bz,
    ], dtype=np.float32)


def quat_euler_xyz(rx_deg=0.0, ry_deg=0.0, rz_deg=0.0):
    qx = quat_from_axis_angle([1,0,0], math.radians(rx_deg))
    qy = quat_from_axis_angle([0,1,0], math.radians(ry_deg))
    qz = quat_from_axis_angle([0,0,1], math.radians(rz_deg))
    q = quat_mul(qz, quat_mul(qy, qx))
    return q / (np.linalg.norm(q) + 1e-8)


def normalize_skin_weights(indices_4, weights_4):
    w = np.maximum(weights_4.astype(np.float32), 0.0)
    s = np.sum(w, axis=1, keepdims=True)
    zero = (s[:, 0] <= 1e-8)
    w[zero] = [1.0, 0.0, 0.0, 0.0]
    indices_4[zero] = [0, 0, 0, 0]
    s = np.sum(w, axis=1, keepdims=True)
    return indices_4.astype(np.uint8), (w / s).astype(np.float32)


def assign_top4_weights(weight_dict, n_verts):
    """weight_dict: {joint_idx: float32[n_verts]} -> (joints u8[n,4], weights f32[n,4])"""
    keys = sorted(weight_dict.keys())
    mat = np.stack([np.maximum(weight_dict[k].astype(np.float32), 0.0) for k in keys], axis=1)
    k_arr = np.array(keys, dtype=np.int32)
    if mat.shape[1] <= 4:
        j_out = np.zeros((n_verts, 4), dtype=np.uint8)
        w_out = np.zeros((n_verts, 4), dtype=np.float32)
        for c in range(mat.shape[1]):
            j_out[:, c] = k_arr[c]
            w_out[:, c] = mat[:, c]
        return normalize_skin_weights(j_out, w_out)
    top_idx = np.argpartition(-mat, 4, axis=1)[:, :4]
    row = np.arange(n_verts)[:, None]
    top_w = mat[row, top_idx]
    ord_in = np.argsort(-top_w, axis=1)
    j_out = k_arr[top_idx[row, ord_in]].astype(np.uint8)
    w_out = top_w[row, ord_in].astype(np.float32)
    return normalize_skin_weights(j_out, w_out)


def export_rigged_glb(out_path, submeshes, joints=None, animations=None, generator="KeyPetSDFBuilder/1.0"):
    """
    导出标准 glTF 2.0 (.glb)。
    submeshes: list of dict {
      name, verts(N,3 f32), faces(M,3 i32), normals(N,3 f32),
      color_srgb(N,3 f32, optional), base_factor_srgb([r,g,b,a], optional),
      roughness(float), mat_name(str),
      joints(N,4 u8, optional), weights(N,4 f32, optional),
      morphs: dict {name: delta(N,3 f32)} (optional)
    }
    joints: list of dict { name, parent(int or -1), world_pos([x,y,z]) }
    animations: list of dict { name, times(list f32), rotations({j_idx: [(x,y,z,w),...]}),
                               translations({j_idx: [(x,y,z),...]}), scales({j_idx: [(x,y,z),...]}),
                               weights({mesh_idx: [[w0,w1,...],...]}) }
    """
    bin_chunks = bytearray()
    buffer_views = []
    accessors = []

    def add_bv(raw_bytes, target=None):
        while len(bin_chunks) % 4 != 0:
            bin_chunks.append(0)
        off = len(bin_chunks)
        bin_chunks.extend(raw_bytes)
        bv = {"buffer": 0, "byteOffset": off, "byteLength": len(raw_bytes)}
        if target is not None:
            bv["target"] = target
        idx = len(buffer_views)
        buffer_views.append(bv)
        return idx

    def add_acc(arr, comp_type, acc_type, target=None, normalized=False, with_minmax=False):
        bv = add_bv(arr.tobytes(), target=target)
        acc = {"bufferView": bv, "componentType": comp_type, "count": int(arr.shape[0]), "type": acc_type}
        if normalized:
            acc["normalized"] = True
        if with_minmax and len(arr) > 0:
            if arr.ndim == 1:
                acc["min"] = [float(arr.min())]
                acc["max"] = [float(arr.max())]
            else:
                acc["min"] = [float(x) for x in arr.min(axis=0)]
                acc["max"] = [float(x) for x in arr.max(axis=0)]
        idx = len(accessors)
        accessors.append(acc)
        return idx

    materials = []
    meshes = []
    nodes = []
    scene_nodes = []

    has_skin = joints is not None and len(joints) > 0
    joint_node_indices = []
    if has_skin:
        for j, jb in enumerate(joints):
            p = jb["parent"]
            wp = np.array(jb["world_pos"], dtype=np.float32)
            lp = wp - np.array(joints[p]["world_pos"], dtype=np.float32) if p >= 0 else wp
            nd = {"name": jb["name"], "translation": [float(lp[0]), float(lp[1]), float(lp[2])], "rotation": [0.0, 0.0, 0.0, 1.0], "scale": [1.0, 1.0, 1.0]}
            ni = len(nodes)
            nodes.append(nd)
            joint_node_indices.append(ni)
        for j, jb in enumerate(joints):
            p = jb["parent"]
            if p >= 0:
                nodes[joint_node_indices[p]].setdefault("children", []).append(joint_node_indices[j])
            else:
                scene_nodes.append(joint_node_indices[j])
        # Inverse bind matrices (column-major glTF)
        ibms = np.zeros((len(joints), 16), dtype=np.float32)
        for j, jb in enumerate(joints):
            wp = jb["world_pos"]
            m = np.eye(4, dtype=np.float32)
            m[0, 3], m[1, 3], m[2, 3] = -wp[0], -wp[1], -wp[2]
            ibms[j] = m.T.reshape(-1)
        ibm_acc = add_acc(ibms, 5126, "MAT4")
        skins = [{"joints": joint_node_indices, "inverseBindMatrices": ibm_acc}]
    else:
        skins = []

    mesh_node_indices = []
    for sm in submeshes:
        bf_srgb = sm.get("base_factor_srgb", [1.0, 1.0, 1.0, 1.0])
        bf_lin = [float(srgb_to_linear(bf_srgb[0])), float(srgb_to_linear(bf_srgb[1])), float(srgb_to_linear(bf_srgb[2])), float(bf_srgb[3])]
        mat_i = len(materials)
        materials.append({
            "name": sm.get("mat_name", sm["name"] + "_Mat"),
            "pbrMetallicRoughness": {
                "baseColorFactor": bf_lin,
                "metallicFactor": 0.0,
                "roughnessFactor": float(sm.get("roughness", 0.78)),
            },
        })
        v = np.ascontiguousarray(sm["verts"], dtype=np.float32)
        n = np.ascontiguousarray(sm["normals"], dtype=np.float32)
        f = np.ascontiguousarray(sm["faces"].reshape(-1))
        use_u32 = len(v) > 65535
        idx_arr = f.astype(np.uint32 if use_u32 else np.uint16)
        uv = np.zeros((len(v), 2), dtype=np.float32)
        uv[:, 0] = np.clip((v[:, 0] - v[:, 0].min()) / max(float(np.ptp(v[:, 0])), 1e-5), 0, 1)
        uv[:, 1] = np.clip((v[:, 1] - v[:, 1].min()) / max(float(np.ptp(v[:, 1])), 1e-5), 0, 1)

        attrs = {
            "POSITION": add_acc(v, 5126, "VEC3", target=34962, with_minmax=True),
            "NORMAL": add_acc(n, 5126, "VEC3", target=34962),
            "TEXCOORD_0": add_acc(uv, 5126, "VEC2", target=34962),
        }
        if "color_srgb" in sm and sm["color_srgb"] is not None:
            lin = srgb_to_linear(sm["color_srgb"].astype(np.float32))
            c_u8 = np.empty((len(v), 4), dtype=np.uint8)
            c_u8[:, :3] = np.round(np.clip(lin, 0, 1) * 255).astype(np.uint8)
            c_u8[:, 3] = 255
            attrs["COLOR_0"] = add_acc(c_u8, 5121, "VEC4", target=34962, normalized=True)
        if has_skin:
            j_arr = np.ascontiguousarray(sm["joints"], dtype=np.uint8)
            w_arr = np.ascontiguousarray(sm["weights"], dtype=np.float32)
            attrs["JOINTS_0"] = add_acc(j_arr, 5121, "VEC4", target=34962)
            attrs["WEIGHTS_0"] = add_acc(w_arr, 5126, "VEC4", target=34962)

        prim = {
            "attributes": attrs,
            "indices": add_acc(idx_arr, 5125 if use_u32 else 5123, "SCALAR", target=34963),
            "material": mat_i,
        }
        m_dict = {"name": sm["name"], "primitives": [prim]}
        if sm.get("morphs"):
            t_names = list(sm["morphs"].keys())
            targets = []
            for tn in t_names:
                d = np.ascontiguousarray(sm["morphs"][tn], dtype=np.float32)
                targets.append({"POSITION": add_acc(d, 5126, "VEC3", target=34962, with_minmax=True)})
            prim["targets"] = targets
            m_dict["weights"] = [0.0] * len(t_names)
            m_dict["extras"] = {"targetNames": t_names}
        mi = len(meshes)
        meshes.append(m_dict)
        nd = {"name": sm["name"], "mesh": mi}
        if has_skin:
            nd["skin"] = 0
        mni = len(nodes)
        nodes.append(nd)
        mesh_node_indices.append(mni)
        scene_nodes.append(mni)

    gltf_anims = []
    for anim in (animations or []):
        t_arr = np.ascontiguousarray(anim["times"], dtype=np.float32)
        t_acc = add_acc(t_arr, 5126, "SCALAR", with_minmax=True)
        channels, samplers = [], []
        for j_idx, q_list in (anim.get("rotations") or {}).items():
            qa = np.ascontiguousarray(q_list, dtype=np.float32)
            s_i = len(samplers)
            samplers.append({"input": t_acc, "interpolation": "LINEAR", "output": add_acc(qa, 5126, "VEC4")})
            channels.append({"sampler": s_i, "target": {"node": joint_node_indices[j_idx], "path": "rotation"}})
        for j_idx, v_list in (anim.get("translations") or {}).items():
            va = np.ascontiguousarray(v_list, dtype=np.float32)
            s_i = len(samplers)
            samplers.append({"input": t_acc, "interpolation": "LINEAR", "output": add_acc(va, 5126, "VEC3")})
            channels.append({"sampler": s_i, "target": {"node": joint_node_indices[j_idx], "path": "translation"}})
        for j_idx, s_list in (anim.get("scales") or {}).items():
            sa = np.ascontiguousarray(s_list, dtype=np.float32)
            s_i = len(samplers)
            samplers.append({"input": t_acc, "interpolation": "LINEAR", "output": add_acc(sa, 5126, "VEC3")})
            channels.append({"sampler": s_i, "target": {"node": joint_node_indices[j_idx], "path": "scale"}})
        for m_idx, w_rows in (anim.get("weights") or {}).items():
            wa = np.ascontiguousarray(np.array(w_rows, dtype=np.float32).reshape(-1), dtype=np.float32)
            s_i = len(samplers)
            samplers.append({"input": t_acc, "interpolation": "LINEAR", "output": add_acc(wa, 5126, "SCALAR")})
            channels.append({"sampler": s_i, "target": {"node": mesh_node_indices[m_idx], "path": "weights"}})
        gltf_anims.append({"name": anim["name"], "channels": channels, "samplers": samplers})

    while len(bin_chunks) % 4 != 0:
        bin_chunks.append(0)
    gltf = {
        "asset": {"version": "2.0", "generator": generator},
        "scene": 0,
        "scenes": [{"nodes": scene_nodes}],
        "nodes": nodes,
        "meshes": meshes,
        "materials": materials,
        "buffers": [{"byteLength": len(bin_chunks)}],
        "bufferViews": buffer_views,
        "accessors": accessors,
    }
    if skins:
        gltf["skins"] = skins
    if gltf_anims:
        gltf["animations"] = gltf_anims

    json_bytes = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "
    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_chunks)
    with open(out_path, "wb") as fp:
        fp.write(struct.pack("<4sII", b"glTF", 2, total_len))
        fp.write(struct.pack("<II", len(json_bytes), 0x4E4F534A))
        fp.write(json_bytes)
        fp.write(struct.pack("<II", len(bin_chunks), 0x004E4942))
        fp.write(bin_chunks)
    return total_len
