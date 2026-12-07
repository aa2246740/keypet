#!/usr/bin/env python3
"""生成 4 款 KeyPet 起步 3D 挂点饰品 .glb：复古耳机、圆框黄铜眼镜、珊瑚领结、陶瓷咖啡杯。"""
import math
import os
import sys
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sdf_rig_lib import make_uv_ellipsoid, make_cylinder, make_torus, export_rigged_glb


def rot_x(v, n, deg):
    r = math.radians(deg); c, s = math.cos(r), math.sin(r)
    R = np.array([[1,0,0],[0,c,-s],[0,s,c]], dtype=np.float32)
    return v @ R.T, n @ R.T

def rot_z(v, n, deg):
    r = math.radians(deg); c, s = math.cos(r), math.sin(r)
    R = np.array([[c,-s,0],[s,c,0],[0,0,1]], dtype=np.float32)
    return v @ R.T, n @ R.T

def merge(parts):
    vs, fs, ns = [], [], []
    off = 0
    for v, f, n in parts:
        vs.append(v); fs.append(f + off); ns.append(n); off += len(v)
    return np.vstack(vs), np.vstack(fs), np.vstack(ns)


def build_headphones(out):
    bv, bf, bn = make_torus(0.145, 0.014, major_segs=28, minor_segs=10, arc_rad=math.pi * 1.06, start_rad=-0.03 * math.pi)
    bv[:, 1] -= 0.055
    # 珊瑚橘耳罩
    cvL, cfL, cnL = make_uv_ellipsoid(0.034, 0.056, 0.054, rings=10, segs=16)
    cvR = cvL.copy(); cnR = cnL.copy()
    cvL[:, 0] += 0.148; cvL[:, 1] -= 0.068
    cvR[:, 0] -= 0.148; cvR[:, 1] -= 0.068
    cv, cf, cn = merge([(cvL, cfL, cnL), (cvR, cfL, cnR)])
    # 深灰耳垫
    pvL, pfL, pnL = make_uv_ellipsoid(0.022, 0.050, 0.048, rings=10, segs=16)
    pvR = pvL.copy(); pnR = pnL.copy()
    pvL[:, 0] += 0.126; pvL[:, 1] -= 0.068
    pvR[:, 0] -= 0.126; pvR[:, 1] -= 0.068
    pv, pf, pn = merge([(pvL, pfL, pnL), (pvR, pfL, pnR)])
    export_rigged_glb(out, [
        {"name": "Band", "mat_name": "HP_Silver", "verts": bv, "faces": bf, "normals": bn, "base_factor_srgb": [0.84, 0.86, 0.89, 1], "roughness": 0.28},
        {"name": "Cups", "mat_name": "HP_Coral", "verts": cv, "faces": cf, "normals": cn, "base_factor_srgb": [0.95, 0.45, 0.30, 1], "roughness": 0.40},
        {"name": "Pads", "mat_name": "HP_Foam", "verts": pv, "faces": pf, "normals": pn, "base_factor_srgb": [0.16, 0.17, 0.20, 1], "roughness": 0.85},
    ])


def build_glasses(out):
    rL, fL, nL = make_torus(0.044, 0.0055, major_segs=24, minor_segs=8)
    rR = rL.copy(); nR = nL.copy()
    rL[:, 0] += 0.064; rR[:, 0] -= 0.064
    br, fb, nb = make_torus(0.022, 0.0045, major_segs=10, minor_segs=6, arc_rad=math.pi * 0.85, start_rad=0.075 * math.pi)
    br[:, 1] -= 0.006
    tL, ft, nt = make_cylinder(0.004, 0.004, 0.095, segs=8)
    tL, nt = rot_x(tL, nt, -90)
    tR = tL.copy(); ntR = nt.copy()
    tL[:, 0] += 0.106; tR[:, 0] -= 0.106
    gv, gf, gn = merge([(rL, fL, nL), (rR, fL, nR), (br, fb, nb), (tL, ft, nt), (tR, ft, ntR)])
    export_rigged_glb(out, [
        {"name": "Frame", "mat_name": "BrassFrame", "verts": gv, "faces": gf, "normals": gn, "base_factor_srgb": [0.85, 0.68, 0.32, 1], "roughness": 0.24},
    ])


def build_bowtie(out):
    wL, fL, nL = make_uv_ellipsoid(0.056, 0.032, 0.018, rings=10, segs=14)
    wL, nL = rot_z(wL, nL, 12); wL[:, 0] += 0.046
    wR, fR, nR = make_uv_ellipsoid(0.056, 0.032, 0.018, rings=10, segs=14)
    wR, nR = rot_z(wR, nR, -12); wR[:, 0] -= 0.046
    kn, fk, nk = make_uv_ellipsoid(0.021, 0.022, 0.021, rings=8, segs=12)
    wv, wf, wn = merge([(wL, fL, nL), (wR, fR, nR)])
    export_rigged_glb(out, [
        {"name": "Wings", "mat_name": "TieCoral", "verts": wv, "faces": wf, "normals": wn, "base_factor_srgb": [0.92, 0.34, 0.34, 1], "roughness": 0.68},
        {"name": "Knot", "mat_name": "TieDeep", "verts": kn, "faces": fk, "normals": nk, "base_factor_srgb": [0.76, 0.24, 0.26, 1], "roughness": 0.62},
    ])


def build_coffee_mug(out):
    body_v, body_f, body_n = make_cylinder(0.046, 0.049, 0.095, segs=22, hollow_top=True, wall=0.007)
    h_v, h_f, h_n = make_torus(0.028, 0.0065, major_segs=16, minor_segs=8, arc_rad=math.pi * 1.15, start_rad=-math.pi * 0.575)
    h_v[:, 0] += 0.045; h_v[:, 1] += 0.049
    mv, mf, mn = merge([(body_v, body_f, body_n), (h_v, h_f, h_n)])
    cof_v, cof_f, cof_n = make_cylinder(0.041, 0.041, 0.006, segs=18)
    cof_v[:, 1] += 0.078
    export_rigged_glb(out, [
        {"name": "Ceramic", "mat_name": "MugCream", "verts": mv, "faces": mf, "normals": mn, "base_factor_srgb": [0.96, 0.94, 0.89, 1], "roughness": 0.34},
        {"name": "Espresso", "mat_name": "CoffeeDark", "verts": cof_v, "faces": cof_f, "normals": cof_n, "base_factor_srgb": [0.22, 0.12, 0.07, 1], "roughness": 0.14},
    ])


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "/tmp/keypet_props"
    os.makedirs(out_dir, exist_ok=True)
    build_headphones(os.path.join(out_dir, "retro-headphones.glb"))
    build_glasses(os.path.join(out_dir, "round-glasses.glb"))
    build_bowtie(os.path.join(out_dir, "coral-bowtie.glb"))
    build_coffee_mug(os.path.join(out_dir, "coffee-mug.glb"))
    print("BUILT 4 starter prop GLBs in", out_dir)
