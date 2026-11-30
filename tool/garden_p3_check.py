#!/usr/bin/env python3
"""庭院 P3 无头验收探针：3D 选择/移动 + 三新类型网格 + 混铺 z 阶梯 + 延迟实测。

套路同 tool/open_slice_check.py（http.server + headless Chromium）：
  · 用 Dart 生成的真实 gardenMeshes 载荷（同 parseOBJ 管线）；
  · 真鼠标事件点选/拖动庭院件，断言 postMessage 回 Dart 的 gardenSelected/gardenMoved；
  · debugGardenBoxes 验子区域 z 阶梯（0.002m）；
  · 测量 pointerup → setPlan 回推后重绘 的端到端耗时（报中位数，不吹性能）。

用法：
  dart run tool/garden_p3_payload.dart /tmp/p3.json
  python3 tool/garden_p3_check.py /tmp/p3.json
退出码 0 = 全绿；失败打印 failed 列表。
"""
import json
import sys
import threading
import time
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent / "assets" / "web"
failed = []
notes = []


def check(name, cond, detail=""):
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} {detail}")
        failed.append(name)


def main():
    payload_path = sys.argv[1] if len(sys.argv) > 1 else "/tmp/p3.json"
    data = json.loads(Path(payload_path).read_text())
    plan = data["plan"]
    plan["gardenMeshes"] = data["gardenMeshes"]
    vcounts = data["vertexCounts"]

    handler = partial(SimpleHTTPRequestHandler, directory=str(ROOT))
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    with sync_playwright() as p:
        browser = p.chromium.launch(args=["--no-sandbox"])
        page = browser.new_page(viewport={"width": 1280, "height": 800})
        errors = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        page.add_init_script(
            """
            window.__msgs = [];
            window.__tUp = 0;
            window.dart = {postMessage: function (m) {
              window.__msgs.push({m: m, t: performance.now()});
            }};
            window.addEventListener('pointerup', function () {
              window.__tUp = performance.now();
            }, true);
            """
        )
        page.goto(f"http://127.0.0.1:{port}/viewer.html")
        page.wait_for_function("() => !!(window.jiajia && window.jiajia.setPlan)")
        page.evaluate("(p) => window.jiajia.setPlan(JSON.stringify(p), 'zh')", plan)
        page.wait_for_timeout(400)

        check("page errors = 0", not errors, str(errors[:3]))

        dbg = page.evaluate("() => window.jiajia.debugGarden()")
        check("混铺 areas 计数", dbg and dbg.get("areas") == 2, str(dbg))
        check("3 件庭院物品都建了图元", dbg and dbg.get("items") == 3, str(dbg))

        items = page.evaluate("() => window.jiajia.debugGardenItems()")
        by_id = {i["id"]: i for i in items}
        for iid, limit in (("g1", 800), ("g2", 800), ("g3", 800)):
            it = by_id.get(iid)
            check(f"{iid} 顶点 <800（实跑 parseOBJ）",
                  it is not None and it["verts"] < limit,
                  str(it))
        # 三型都吃到参数化网格（mesh key 非空）
        check("三型 mesh key 非空",
              all(by_id[i].get("mesh") for i in ("g1", "g2", "g3")),
              str({k: v.get("mesh") for k, v in by_id.items()}))

        # 混铺 z 阶梯：主地面 top=0.022，子块 0.024 / 0.026
        boxes = page.evaluate("() => window.jiajia.debugGardenBoxes()")
        grounds = [b for b in boxes if b["kind"] == "garden-ground"]
        tops = sorted(round(b["max"][1], 4) for b in grounds)
        notes.append(f"ground tops = {tops}")
        check("地面块数 = 主 1 + 子 2", len(grounds) == 3, str(tops))
        check("z 阶梯 0.002m（主/子1/子2）", len(tops) == 3 and
              abs(tops[0] - 0.022) < 1e-3 and
              abs(tops[1] - 0.024) < 1e-3 and
              abs(tops[2] - 0.026) < 1e-3, str(tops))

        # ---- 点选 ----
        scr = page.evaluate("(id) => window.jiajia.debugGardenScreen(id)", "g1")
        check("g1 有屏幕投影", scr is not None, str(scr))
        page.mouse.move(scr["x"], scr["y"])
        page.mouse.down()
        page.mouse.up()
        page.wait_for_timeout(150)
        sel = page.evaluate("() => window.jiajia.debugGardenSel()")
        check("点选 g1", sel and sel.get("id") == "g1", str(sel))
        check("高亮网格数 > 0（emissive tint）", sel and sel.get("hiMeshes", 0) > 0,
              str(sel))
        msgs = page.evaluate("() => window.__msgs.map(x => JSON.parse(x.m))")
        check("postMessage gardenSelected（含 itemType）",
              any(m.get("type") == "gardenSelected" and m.get("itemType") == "water"
                  for m in msgs), str(msgs))

        # ---- 拖动（100mm 吸附 + 主区域夹）----
        latency = []
        js_lat = []
        moved_msg = None
        for k in range(5):
            scr = page.evaluate("(id) => window.jiajia.debugGardenScreen(id)", "g1")
            if scr is None:
                check("拖动前有投影", False, "no screen pos")
                break
            page.evaluate("() => { window.__msgs = []; }")
            page.mouse.move(scr["x"], scr["y"])
            page.mouse.down()
            page.mouse.move(scr["x"] + 60 + 10 * k, scr["y"] + 25, steps=10)
            page.mouse.up()
            page.wait_for_timeout(60)
            msgs = page.evaluate("() => window.__msgs.map(x => JSON.parse(x.m))")
            moved = [m for m in msgs if m.get("type") == "gardenMoved"]
            check(f"拖动 #{k} 回 gardenMoved", len(moved) == 1, str(msgs))
            if not moved:
                break
            moved_msg = moved[0]
            check("落点 100mm 吸附", moved_msg["x"] % 100 == 0 and
                  moved_msg["y"] % 100 == 0, str(moved_msg))
            # 回推（模拟 Dart 写回后 _pushPlan）：JS 侧 rebuild+paint 耗时
            plan["gardenItems"] = [
                {**it, "x": moved_msg["x"], "y": moved_msg["y"]}
                if it["id"] == "g1" else it
                for it in plan["gardenItems"]
            ]
            t0 = page.evaluate("() => window.__tUp")
            js_ms = page.evaluate(
                """(p) => {
                  const t0 = performance.now();
                  window.jiajia.setPlan(JSON.stringify(p));
                  return new Promise(r => requestAnimationFrame(() =>
                    requestAnimationFrame(() => r(performance.now() - t0))));
                }""",
                plan,
            )
            js_lat.append(round(js_ms, 2))
            t1 = page.evaluate("() => performance.now()")
            latency.append(round(t1 - t0, 2))
            # 重建后选中保持
            sel = page.evaluate("() => window.jiajia.debugGardenSel()")
            check(f"回推后选中保持 #{k}", sel and sel.get("id") == "g1", str(sel))

        if moved_msg:
            area = plan["garden"]["area"]
            hx, hz = 1000, 750  # 水景 AABB 半尺寸
            check("落点在主区域内（含占地）",
                  area["x"] + hx - 100 <= moved_msg["x"] <= area["x"] + area["w"] - hx + 100
                  and area["y"] + hz - 100 <= moved_msg["y"] <= area["y"] + area["h"] - hz + 100,
                  str(moved_msg))

        # 拖出区域外 → 夹回
        scr = page.evaluate("(id) => window.jiajia.debugGardenScreen(id)", "g1")
        page.evaluate("() => { window.__msgs = []; }")
        page.mouse.move(scr["x"], scr["y"])
        page.mouse.down()
        page.mouse.move(1260, 790, steps=12)
        page.mouse.up()
        page.wait_for_timeout(60)
        msgs = page.evaluate("() => window.__msgs.map(x => JSON.parse(x.m))")
        moved2 = [m for m in msgs if m.get("type") == "gardenMoved"]
        check("拖出区域仍发 gardenMoved", len(moved2) == 1, str(msgs))
        if moved2:
            m2 = moved2[0]
            area = plan["garden"]["area"]
            inside = (area["x"] + 900 <= m2["x"] <= area["x"] + area["w"] - 900
                      and area["y"] + 650 <= m2["y"] <= area["y"] + area["h"] - 650)
            check("拖出区域被夹回（占地 AABB）", inside, str(m2))

        # ---- 空白点击取消选中 ----
        page.mouse.move(20, 760)
        page.mouse.down()
        page.mouse.up()
        page.wait_for_timeout(120)
        sel = page.evaluate("() => window.jiajia.debugGardenSel()")
        check("空白点击取消选中", sel and not sel.get("id"), str(sel))

        # ---- 第一视角不抢手势（选中拖动关闭）----
        page.evaluate("() => window.jiajia.setMode('first')")
        page.wait_for_timeout(200)
        scr = page.evaluate("(id) => window.jiajia.debugGardenScreen(id)", "g1")
        if scr:
            page.mouse.move(scr["x"], scr["y"])
            page.mouse.down()
            page.mouse.up()
            page.wait_for_timeout(100)
            sel = page.evaluate("() => window.jiajia.debugGardenSel()")
            check("first 视角点选不生效", sel and not sel.get("id"), str(sel))

        if latency:
            notes.append(f"拖拽 end-to-end 延迟（pointerup→回推重绘，含自动化开销）ms = {latency}")
            notes.append(f"中位数 = {sorted(latency)[len(latency)//2]}ms")
            notes.append(f"JS 侧 setPlan→rebuild+2×rAF（无 Python 开销）ms = {js_lat}")
            notes.append(f"JS 侧中位数 = {sorted(js_lat)[len(js_lat)//2]}ms")
        browser.close()
    srv.shutdown()

    print("\n".join(notes))
    if failed:
        print("\nFAILED:", failed)
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
