#!/usr/bin/env python3
"""v0.2.7 用户模型库（kind=lib）「分件上色(mc) + 离地高度(off)」3D 回归探针
（无头 Chromium + 本地 http.server，套路同 tool/beam_lift_check.py）。

断言：
  A1 载荷带 mc ⇒ 逐 usemtl 组上色（10 组 → 10 个 mesh，颜色逐组等于 mc 值）
  A2 无 mc ⇒ 整件主色（10 个 mesh 颜色全等于 c，mat 仍覆盖 10 组）
  A3 mc 部分缺 key ⇒ 缺的组回落主色
  A4 mc 只给 base ⇒ base 用自己的色，其余用主色
  A5 **缓存一致性（本轮核心）**：同一页面连续两次 setPlan，同 id/同 obj/同 v，
     只改 mc（并按 Dart 口径同步改 mcv）⇒ 第二次渲染**必须变成新颜色**
  A6 敏感性验证 1：临时副本去掉缓存键的 mcv 段 ⇒ 复跑 A5 **必须失败**
     （颜色停在旧值 ⇒ 探针恒绿不算数）
  A7 敏感性验证 2：临时副本把逐组取色改回单色 ⇒ 复跑 A1 **必须失败**
  A8 回归：旧载荷（无 v/mc/mcv）⇒ 正常渲染、颜色 = 主色
  L1 离地高度：lib 实模 off=300 ⇒ 底面 y ≈ 0.300；无 off ⇒ ≈ 0
  L2 离地高度：lib 占位盒（库里没这条）off=300 ⇒ 底面 y ≈ 0.300（两分支都补 liftM）

用法：python3 tool/lib_color_check.py [--shot-dir /home/ubuntu/.hermes/cache/scratch]
退出码 0 = 正跑全绿 且 两条敏感性验证都检出回退；1 = 任一不满足。
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.environ.get(
    "JJ_WEB_ROOT",
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                 "assets", "web"))
PORT = 8143
PORT_STALE = 8144
PORT_STALE2 = 8145

# ---------------- 10 个 usemtl 组的 OBJ（每组一个盒子，网格排开） ----------------
GROUPS = ['backsplash', 'base', 'counter', 'drawer', 'firebox',
          'flue', 'grate', 'hood', 'sidelier', 'sidetop']

MAIN_COLOR = 0x8FB7D6

MC_A = {
    'backsplash': 0x8C8C85,
    'base': 0xA6ADB2,
    'counter': 0x141414,
    'drawer': 0xD9B28A,
    'firebox': 0xFF0000,
    'flue': 0x00FF00,
    'grate': 0x0000FF,
    'hood': 0xFFFF00,
    'sidelier': 0xFF00FF,
    'sidetop': 0x00FFFF,
}

MC_B = {
    'backsplash': 0x101010,
    'base': 0x202020,
    'counter': 0x303030,
    'drawer': 0x404040,
    'firebox': 0x505050,
    'flue': 0x606060,
    'grate': 0x707070,
    'hood': 0x808080,
    'sidelier': 0x909090,
    'sidetop': 0xA0A0A0,
}


def build_obj():
    """10 个 usemtl 组，每组一个 0.18m 立方体（顶点索引全局连续）。"""
    lines = []
    vcount = 0
    s = 0.18
    for i, g in enumerate(GROUPS):
        ox = (i % 5) * 0.25
        oy = (i // 5) * 0.25
        lines.append(f"usemtl {g}")
        verts = [
            (ox, oy, 0), (ox + s, oy, 0), (ox + s, oy, s), (ox, oy, s),
            (ox, oy + s, 0), (ox + s, oy + s, 0),
            (ox + s, oy + s, s), (ox, oy + s, s),
        ]
        for v in verts:
            lines.append("v %.4f %.4f %.4f" % v)
        faces = [(1, 2, 6, 5), (2, 3, 7, 6), (3, 4, 8, 7),
                 (4, 1, 5, 8), (5, 6, 7, 8), (1, 2, 3, 4)]
        for f in faces:
            idx = [vcount + n for n in f]
            lines.append("f %d %d %d" % (idx[0], idx[1], idx[2]))
            lines.append("f %d %d %d" % (idx[0], idx[2], idx[3]))
        vcount += 8
    return "\n".join(lines) + "\n"


OBJ = build_obj()

# 库条目：L1 带全量 mc；L2 无 mc；L3 部分 mc；L4 只给 base。
LIBS_MAIN = [
    {"id": "L1", "n": "分色件A", "obj": OBJ, "w": 1.3, "d": 0.6, "h": 0.5,
     "c": MAIN_COLOR, "v": "deadbeef", "mc": MC_A, "mcv": "aaaa1111"},
    {"id": "L2", "n": "单色件", "obj": OBJ, "w": 1.3, "d": 0.6, "h": 0.5,
     "c": MAIN_COLOR, "v": "deadbeef", "mcv": "aaaa2222"},
    {"id": "L3", "n": "部分分色", "obj": OBJ, "w": 1.3, "d": 0.6, "h": 0.5,
     "c": MAIN_COLOR, "v": "deadbeef", "mc": {"base": 0x8C8C85},
     "mcv": "aaaa3333"},
    {"id": "L4", "n": "只给base", "obj": OBJ, "w": 1.3, "d": 0.6, "h": 0.5,
     "c": MAIN_COLOR, "v": "deadbeef", "mc": {"base": 0xFF0000},
     "mcv": "aaaa4444"},
]

PLAN_MAIN = {
    "name": "libcolor", "walls": [], "openings": [],
    "items": [
        {"id": "I1", "kind": "lib", "lib": "L1", "x": 0.0, "y": 0.0, "rot": 0,
         "off": 300},
        {"id": "I2", "kind": "lib", "lib": "L2", "x": 2.0, "y": 0.0, "rot": 0},
        {"id": "I3", "kind": "lib", "lib": "L3", "x": 4.0, "y": 0.0, "rot": 0},
        {"id": "I4", "kind": "lib", "lib": "L4", "x": 6.0, "y": 0.0, "rot": 0},
        # 库里没有的 lib ⇒ 占位盒分支（也必须补 liftM）
        {"id": "P1", "kind": "lib", "lib": "MISSING", "x": 8.0, "y": 0.0,
         "rot": 0, "off": 300},
    ],
    "libs": LIBS_MAIN,
}

# A5：同 id / 同 obj / 同 v，只改 mc（并按 Dart 口径同步改 mcv）。
LIBS_CHANGED = []
for l in LIBS_MAIN:
    d = dict(l)
    if d["id"] == "L1":
        d["mc"] = MC_B
        d["mcv"] = "bbbb2222"
    LIBS_CHANGED.append(d)

PLAN_CHANGED = dict(PLAN_MAIN)
PLAN_CHANGED["libs"] = LIBS_CHANGED

# 截图专用场景：只放一件（放大到 4m 宽）→ 相机框住模型，截图里能看出颜色。
PLAN_SHOT = {
    "name": "libcolorshot", "walls": [], "openings": [],
    "items": [
        {"id": "S1", "kind": "lib", "lib": "S1", "x": 0.0, "y": 0.0, "rot": 0},
    ],
    "libs": [{"id": "S1", "n": "截图件", "obj": OBJ, "w": 4.0, "d": 2.0,
              "h": 1.2, "c": MAIN_COLOR, "v": "deadbeef", "mc": MC_A,
              "mcv": "aaaa1111"}],
}
PLAN_SHOT_CHANGED = {
    "name": "libcolorshot", "walls": [], "openings": [],
    "items": [
        {"id": "S1", "kind": "lib", "lib": "S1", "x": 0.0, "y": 0.0, "rot": 0},
    ],
    "libs": [{"id": "S1", "n": "截图件", "obj": OBJ, "w": 4.0, "d": 2.0,
              "h": 1.2, "c": MAIN_COLOR, "v": "deadbeef", "mc": MC_B,
              "mcv": "bbbb2222"}],
}

# A8：旧载荷（无 v / 无 mc / 无 mcv）。
PLAN_OLD = {
    "name": "libcolorold", "walls": [], "openings": [],
    "items": [
        {"id": "J1", "kind": "lib", "lib": "K1", "x": 0.0, "y": 0.0, "rot": 0},
    ],
    "libs": [{"id": "K1", "n": "旧载荷", "obj": OBJ, "w": 1.3, "d": 0.6,
              "h": 0.5, "c": MAIN_COLOR}],
}


def _serve(web_root, port):
    srv = subprocess.Popen(
        [sys.executable, "-m", "http.server", str(port), "-d", web_root],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)
    return srv


def _materials(pg, item_id):
    return pg.evaluate("id => window.jiajia.debugItemMaterials(id)", item_id)


def _items(pg):
    return {d["id"]: d for d in pg.evaluate("window.jiajia.debugItems()")}


def run_main(web_root, port, shot_dir=""):
    """正跑：A1~A4 / A8 / L1 / L2 / A5。返回 (checks, failed, errs)。"""
    from playwright.sync_api import sync_playwright

    srv = _serve(web_root, port)
    checks, failed, errs = [], [], []
    try:
        with sync_playwright() as p:
            b = p.chromium.launch(args=["--enable-unsafe-swiftshader"])
            pg = b.new_page(viewport={"width": 1000, "height": 700},
                            device_scale_factor=1)
            pg.on("pageerror", lambda e: errs.append(str(e)))
            pg.goto(f"http://127.0.0.1:{port}/viewer.html")
            pg.wait_for_function(
                "() => !!(window.jiajia && window.jiajia.setPlan &&"
                " window.jiajia.debugItems && window.jiajia.debugItemMaterials)")

            # ---------- 第一轮：mc 全量 / 无 mc / 部分 mc / 只给 base ----------
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))", PLAN_MAIN)
            pg.wait_for_timeout(1500)

            mats1 = _materials(pg, "I1")
            by_mat = {m["mat"]: m["hex"] for m in mats1}
            missing = [g for g in GROUPS if g not in by_mat]
            wrong = {g: (by_mat.get(g), MC_A[g]) for g in GROUPS
                     if g in by_mat and by_mat[g] != MC_A[g]}
            ok_a1 = (len(mats1) == len(GROUPS) and not missing and not wrong)
            checks.append({"id": "A1", "what": "载荷带 mc ⇒ 逐 usemtl 组上色",
                           "meshes": len(mats1), "missing": missing,
                           "wrong": wrong, "ok": ok_a1})
            if not ok_a1:
                failed.append(f"A1 失败：meshes={len(mats1)} missing={missing} "
                              f"wrong={wrong}")

            mats2 = _materials(pg, "I2")
            ok_a2 = (len(mats2) == len(GROUPS)
                     and all(m["hex"] == MAIN_COLOR for m in mats2)
                     and all(m["mat"] in GROUPS for m in mats2))
            checks.append({"id": "A2", "what": "无 mc ⇒ 整件主色",
                           "meshes": len(mats2),
                           "hexes": sorted({m["hex"] for m in mats2}),
                           "ok": ok_a2})
            if not ok_a2:
                failed.append(f"A2 失败：meshes={len(mats2)} "
                              f"hexes={sorted({m['hex'] for m in mats2})}")

            mats3 = {m["mat"]: m["hex"] for m in _materials(pg, "I3")}
            ok_a3 = (mats3.get("base") == 0x8C8C85
                     and all(v == MAIN_COLOR for g, v in mats3.items()
                             if g != "base"))
            checks.append({"id": "A3", "what": "mc 缺 key 的组回落主色",
                           "base": mats3.get("base"),
                           "others": sorted({v for g, v in mats3.items()
                                             if g != "base"}),
                           "ok": ok_a3})
            if not ok_a3:
                failed.append(f"A3 失败：{mats3}")

            mats4 = {m["mat"]: m["hex"] for m in _materials(pg, "I4")}
            ok_a4 = (mats4.get("base") == 0xFF0000
                     and all(v == MAIN_COLOR for g, v in mats4.items()
                             if g != "base"))
            checks.append({"id": "A4", "what": "mc 只给 base ⇒ 其余回落主色",
                           "base": mats4.get("base"), "ok": ok_a4})
            if not ok_a4:
                failed.append(f"A4 失败：{mats4}")

            # ---------- 离地高度（off）：实模分支 + 占位盒分支 ----------
            dbg = _items(pg)
            y1 = (dbg.get("I1", {}).get("min") or [0, 0, 0])[1]
            y2 = (dbg.get("I2", {}).get("min") or [0, 0, 0])[1]
            yp = (dbg.get("P1", {}).get("min") or [0, 0, 0])[1]
            ok_l1 = abs(y1 - 0.300) <= 0.01 and abs(y2) <= 0.01
            ok_l2 = abs(yp - 0.300) <= 0.01
            checks.append({"id": "L1", "what": "lib 实模 off=300 ⇒ 底面 0.300；"
                                               "无 off ⇒ 0",
                           "I1_min_y": y1, "I2_min_y": y2, "ok": ok_l1})
            checks.append({"id": "L2", "what": "lib 占位盒 off=300 ⇒ 底面 0.300",
                           "P1_min_y": yp, "ok": ok_l2})
            if not ok_l1:
                failed.append(f"L1 失败：I1 min.y={y1}（应 0.3）、I2 min.y={y2}"
                              "（应 0）")
            if not ok_l2:
                failed.append(f"L2 失败：P1（占位盒）min.y={yp}（应 0.3）")

            # ---------- A5：同页面改 mc（mcv 同步变）⇒ 颜色必须立刻变 ----------
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))",
                        PLAN_CHANGED)
            pg.wait_for_timeout(1500)
            matsB = {m["mat"]: m["hex"] for m in _materials(pg, "I1")}
            wrong_b = {g: (matsB.get(g), MC_B[g]) for g in GROUPS
                       if matsB.get(g) != MC_B[g]}
            ok_a5 = not wrong_b
            checks.append({"id": "A5", "what": "改 mc（mcv 变）⇒ 3D 立刻换色",
                           "wrong": wrong_b, "ok": ok_a5})
            if not ok_a5:
                failed.append(f"A5 失败：改色后颜色没变 wrong={wrong_b}")

            # ---------- 截图（父 agent 做 vision 复核）：A=分色 A / B=分色 B ----------
            if shot_dir:
                os.makedirs(shot_dir, exist_ok=True)
                pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))",
                            PLAN_SHOT)
                pg.wait_for_timeout(1200)
                pg.evaluate("window.jiajia.setMode('orbit')")
                pg.wait_for_timeout(600)
                pg.screenshot(path=os.path.join(shot_dir, "lib_color_A.png"))
                pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))",
                            PLAN_SHOT_CHANGED)
                pg.wait_for_timeout(1200)
                pg.evaluate("window.jiajia.setMode('orbit')")
                pg.wait_for_timeout(600)
                pg.screenshot(path=os.path.join(shot_dir, "lib_color_B.png"))

            # ---------- A8：旧载荷（无 v/mc/mcv）回归 ----------
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))", PLAN_OLD)
            pg.wait_for_timeout(1200)
            mats_old = _materials(pg, "J1")
            ok_a8 = (len(mats_old) == len(GROUPS)
                     and all(m["hex"] == MAIN_COLOR for m in mats_old))
            checks.append({"id": "A8", "what": "旧载荷（无 v/mc/mcv）⇒ 主色渲染",
                           "meshes": len(mats_old), "ok": ok_a8})
            if not ok_a8:
                failed.append(f"A8 失败：{mats_old}")

            b.close()
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except Exception:
            srv.kill()
    return checks, failed, errs


def run_a5_only(web_root, port):
    """敏感性验证专用：只跑 A5（改 mc ⇒ 必须换色）。"""
    from playwright.sync_api import sync_playwright

    srv = _serve(web_root, port)
    changed, errs = {}, []
    try:
        with sync_playwright() as p:
            b = p.chromium.launch(args=["--enable-unsafe-swiftshader"])
            pg = b.new_page(viewport={"width": 1000, "height": 700},
                            device_scale_factor=1)
            pg.on("pageerror", lambda e: errs.append(str(e)))
            pg.goto(f"http://127.0.0.1:{port}/viewer.html")
            pg.wait_for_function(
                "() => !!(window.jiajia && window.jiajia.setPlan &&"
                " window.jiajia.debugItemMaterials)")
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))", PLAN_MAIN)
            pg.wait_for_timeout(1200)
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))",
                        PLAN_CHANGED)
            pg.wait_for_timeout(1200)
            mats = {m["mat"]: m["hex"] for m in _materials(pg, "I1")}
            changed = {g: (mats.get(g), MC_B[g]) for g in GROUPS
                       if mats.get(g) != MC_B[g]}
            b.close()
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except Exception:
            srv.kill()
    return changed, errs


def run_a1_only(web_root, port):
    """敏感性验证专用：只跑 A1（逐组上色 ⇒ 10 组各归各色）。"""
    from playwright.sync_api import sync_playwright

    srv = _serve(web_root, port)
    mats, errs = [], []
    try:
        with sync_playwright() as p:
            b = p.chromium.launch(args=["--enable-unsafe-swiftshader"])
            pg = b.new_page(viewport={"width": 1000, "height": 700},
                            device_scale_factor=1)
            pg.on("pageerror", lambda e: errs.append(str(e)))
            pg.goto(f"http://127.0.0.1:{port}/viewer.html")
            pg.wait_for_function(
                "() => !!(window.jiajia && window.jiajia.setPlan &&"
                " window.jiajia.debugItemMaterials)")
            pg.evaluate("pl => window.jiajia.setPlan(JSON.stringify(pl))", PLAN_MAIN)
            pg.wait_for_timeout(1200)
            mats = _materials(pg, "I1")
            b.close()
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except Exception:
            srv.kill()
    return mats, errs


NEW_KEY = ("var key = lib.id + '|' + lib.w + '|' + lib.d + '|' + lib.h + '|' + "
           "(lib.v || '') +\n              (lib.mcv ? '|' + lib.mcv : '');")
OLD_KEY = ("var key = lib.id + '|' + lib.w + '|' + lib.d + '|' + lib.h + '|' + "
           "(lib.v || '');")
NEW_COLOR = ("var mcol = (lmc[matName] != null) ? "
             "parseHexColor(lmc[matName], color) : color;")
OLD_COLOR = "var mcol = color;"


def make_copy(patch_from, patch_to, tag):
    """把 web 根复制到临时目录，并把指定片段改回旧写法。"""
    tmp = tempfile.mkdtemp(prefix=f"jj_{tag}_")
    dst = os.path.join(tmp, "web")
    shutil.copytree(ROOT, dst)
    p = os.path.join(dst, "viewer.js")
    src = open(p, encoding="utf-8").read()
    if patch_from not in src:
        raise SystemExit(f"viewer.js 未找到预期片段：{patch_from!r}")
    open(p, "w", encoding="utf-8").write(src.replace(patch_from, patch_to, 1))
    return tmp, dst


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shot-dir",
                    default="/home/ubuntu/.hermes/cache/scratch")
    args = ap.parse_args()

    out: dict[str, object] = {"probe": "lib_color_check", "root": ROOT}

    # ---- 正跑：仓库当前代码必须全绿 ----
    checks, failed, errs = run_main(ROOT, PORT, args.shot_dir)
    out["checks"] = checks
    out["pageerrors"] = errs
    out["failed"] = failed
    out["ok"] = not failed and not errs
    if errs:
        failed.append(f"页面报错：{errs}")

    # ---- 敏感性验证 1：去掉缓存键的 mcv 段 ⇒ A5 必须失败 ----
    tmp1, stale1 = make_copy(NEW_KEY, OLD_KEY, "lib_stale_mcv")
    try:
        wrong, s_errs = run_a5_only(stale1, PORT_STALE)
        detected = bool(wrong)  # 颜色没变 ⇒ 探针检出回退
        out["sensitivity_no_mcv"] = {
            "wrong_after_recolor": wrong,
            "pageerrors": s_errs,
            "detected": detected,
        }
        if not detected:
            failed.append("敏感性验证失败：去掉 mcv 段后改色仍然生效（探针恒绿）")
            out["ok"] = False
    finally:
        shutil.rmtree(tmp1, ignore_errors=True)

    # ---- 敏感性验证 2：去掉逐组取色（改回单色）⇒ A1 必须失败 ----
    tmp2, stale2 = make_copy(NEW_COLOR, OLD_COLOR, "lib_stale_color")
    try:
        mats, s_errs = run_a1_only(stale2, PORT_STALE2)
        hexes = sorted({m["hex"] for m in mats})
        detected = len(mats) == len(GROUPS) and len(hexes) == 1
        out["sensitivity_single_color"] = {
            "meshes": len(mats),
            "distinct_hexes": hexes,
            "pageerrors": s_errs,
            "detected": detected,
        }
        if not detected:
            failed.append("敏感性验证失败：改回单色后 A1 仍通过（探针恒绿）")
            out["ok"] = False
    finally:
        shutil.rmtree(tmp2, ignore_errors=True)

    out["failed"] = failed
    out["ok"] = not failed and not errs
    print(json.dumps(out, ensure_ascii=False, indent=1))
    return 0 if out["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
