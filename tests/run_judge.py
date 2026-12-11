#!/usr/bin/env python3
"""KeyPet 离线确定性行为与打包卫生裁判（输出 COLLECTED / PASS 契约）。"""
import json
import os
import pathlib
import struct
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
APP = ROOT / "build" / "KeyPet.app"
BIN = APP / "Contents" / "MacOS" / "KeyPet"

BUNDLED_PACKS = [
    "claude-chibi",
    "deepseek-whalechan",
    "gemini-starcat",
    "glm-fennec",
    "naiwa-v7-classic",
]

CASES = [
    "bundle_build_and_ip_hygiene",
    "v2_loader_and_sha256_integrity",
    "arbitrary_skeleton_hotswap_and_props",
    "desk_typer_120hz_settle_and_ambient_interrupt",
    "ambient_driver_zero_ik_and_settle",
    "privacy_multilingual_and_180_turn",
    "vtuber_acting_library_10_routines_and_settle",
    "pixel_hit_union_and_bgra_render",
    "agent_socket_protocol_whitelist",
    "hud_atlas_overflow_reset_and_ring_pool",
    "settings_defaults_and_compat",
    "runtime_diagnostics_privacy_schema",
    "record_demo_and_golden_diff_pipeline",
    "bundled_naiwa_v7_3d_settle",
    "budget_gate_rejects_oversized_raw_glb",
    "rig_edge_case_collision_sweep",
]


def check_hygiene():
    assert BIN.exists(), f"Missing binary {BIN}"
    res = APP / "Contents" / "Resources"
    for doc in ("LICENSE", "LICENSE-ASSETS.md", "THIRD_PARTY_NOTICES.md", "NOTICE"):
        assert (res / doc).exists(), f"Missing {doc}"

    # 白名单校验公开仓 docs / scripts，防止无关或私有文件混入
    docs_files = sorted(p.name for p in (ROOT / "docs").iterdir() if p.is_file() and not p.name.startswith("."))
    assert docs_files == ["PACK_SPEC.md"], f"Unexpected docs files: {docs_files}"
    script_files = sorted(p.name for p in (ROOT / "scripts").iterdir() if p.is_file() and not p.name.startswith("."))
    expected_scripts = [
        "bake-character.mjs",
        "bake-prop.mjs",
        "build-starter-props.py",
        "inspect-model.mjs",
        "package-release.sh",
        "sdf_rig_lib.py",
    ]
    assert script_files == expected_scripts, f"Unexpected scripts files: {script_files}"

    found = sorted(p.name for p in (res / "characters").iterdir() if p.is_dir() and p.name.endswith(".keypet"))
    expected = sorted(f"{cid}.keypet" for cid in BUNDLED_PACKS)
    assert found == expected, f"Bundled packs mismatch: got {found}, expected {expected}"

    for prop in ["retro-headphones.nwprop", "round-glasses.nwprop", "coral-bowtie.nwprop", "coffee-mug.nwprop"]:
        assert (res / "props" / prop).exists(), f"Missing starter prop {prop}"

    for cid in BUNDLED_PACKS:
        pdir = ROOT / "assets" / "characters" / f"{cid}.keypet"
        assert (res / "characters" / f"{cid}.keypet" / "model.nwskel").exists(), f"Missing {cid} model.nwskel"
        au = json.loads((pdir / "audit.json").read_text(encoding="utf-8"))
        assert au["passed"] is True, f"Audit failed for {cid}: {au['violations']}"


def _write_oversized_dummy_glb(path: pathlib.Path, tri_count: int = 45000):
    """合成一个超过 standard G4 预算门禁（40,000 面）的最小合法 glTF 2.0 .glb。"""
    vert_bytes = struct.pack("<9f", 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0)
    idx_count = tri_count * 3
    idx_bytes = (struct.pack("<3H", 0, 1, 2)) * tri_count
    bin_buf = bytearray(vert_bytes)
    while len(bin_buf) % 4:
        bin_buf.append(0)
    idx_off = len(bin_buf)
    bin_buf.extend(idx_bytes)
    while len(bin_buf) % 4:
        bin_buf.append(0)
    gltf = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"name": "Root", "mesh": 0}],
        "meshes": [{
            "name": "Oversized",
            "primitives": [{"attributes": {"POSITION": 0}, "indices": 1}],
        }],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]},
            {"bufferView": 1, "componentType": 5123, "count": idx_count, "type": "SCALAR"},
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": len(vert_bytes), "target": 34962},
            {"buffer": 0, "byteOffset": idx_off, "byteLength": len(idx_bytes), "target": 34963},
        ],
        "buffers": [{"byteLength": len(bin_buf)}],
    }
    jb = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    while len(jb) % 4:
        jb += b" "
    total = 12 + 8 + len(jb) + 8 + len(bin_buf)
    with open(path, "wb") as f:
        f.write(struct.pack("<4sII", b"glTF", 2, total))
        f.write(struct.pack("<II", len(jb), 0x4E4F534A))
        f.write(jb)
        f.write(struct.pack("<II", len(bin_buf), 0x004E4942))
        f.write(bin_buf)


def check_budget_gate():
    # 离线确定性合成 45,000 面模型，验证 G4 standard 预算门禁硬拒绝
    with tempfile.TemporaryDirectory(prefix="keypet_budget_") as td:
        td_p = pathlib.Path(td)
        raw_glb = td_p / "oversized.glb"
        out_nw = td_p / "should_reject.nwskel"
        _write_oversized_dummy_glb(raw_glb, tri_count=45000)
        r = subprocess.run(
            ["node", str(ROOT / "scripts" / "bake-character.mjs"), str(raw_glb), str(out_nw)],
            capture_output=True, text=True,
        )
        assert r.returncode == 1 and "BUDGET GATE FAILED" in r.stderr, (
            f"Expected budget rejection, got rc={r.returncode}, stderr={r.stderr[:240]}"
        )


def check_rig_edge_cases():
    # 对全部内置角色包及本机外部角色包执行 68 键 + 极端多键和弦(A+Win+Ctrl) + LV.3 + 全动画帧穿模扫描
    packs = [ROOT / "assets" / "characters" / f"{cid}.keypet" for cid in BUNDLED_PACKS]
    ext_dir = pathlib.Path.home() / "Library" / "Application Support" / "keypet" / "characters"
    if ext_dir.is_dir():
        for p in sorted(ext_dir.iterdir()):
            if p.is_dir() and p.name.endswith(".keypet") and (p / "manifest.json").exists():
                packs.append(p)
    for pk in packs:
        r = subprocess.run([str(BIN), "--validate-rig", str(pk)], capture_output=True, text=True)
        if r.returncode != 0:
            raise AssertionError(f"Rig validation failed for {pk.name}:\n{r.stdout}{r.stderr}")


def main():
    only = os.environ.get("KEYPET_CASE")
    if not os.environ.get("KEYPET_SKIP_BUILD"):
        subprocess.run(["bash", str(ROOT / "build.sh")], check=True)
    selected = [c for c in CASES if not only or c == only]
    print(f"COLLECTED {len(selected)}", flush=True)
    for c in selected:
        if c == "bundle_build_and_ip_hygiene":
            check_hygiene()
            print(f"PASS tests/run_judge.py::{c}", flush=True)
        elif c == "budget_gate_rejects_oversized_raw_glb":
            check_budget_gate()
            print(f"PASS tests/run_judge.py::{c}", flush=True)
        elif c == "rig_edge_case_collision_sweep":
            check_rig_edge_cases()
            print(f"PASS tests/run_judge.py::{c}", flush=True)
        else:
            r = subprocess.run([str(BIN), "--verify", "--case", c], capture_output=True, text=True)
            if r.returncode != 0:
                sys.stderr.write(r.stdout + r.stderr)
                sys.exit(1)
            print(f"PASS tests/run_judge.py::{c}", flush=True)


if __name__ == "__main__":
    main()
