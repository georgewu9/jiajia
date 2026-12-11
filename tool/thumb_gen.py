#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""离线预渲染内置 3D 素材的静态缩略图（playwright + three.js，无网络）。

用法（固定）：
    python3 tool/thumb_gen.py

行为：
  · 扫描 lib/features/floorplan/domain/model_items.dart 的 ModelItems.all：
    取 modelId 非空、且该 modelId 在 assets/web/models.js(window.JJ_MODELS)
    或 assets/web/models_ext.js(window.JJ_EXT_MODELS) 中存在并带 'o'（OBJ）的条目；
  · 机位：spec.place == wall → 方位 0° / 俯仰 8°（门窗正视微俯）；
           其余（家具 / 庭院）→ 方位 45° / 俯仰 35.26°（等距）；
  · 输出 assets/models3d/thumb_<modelId>.png（256×256、透明底），幂等：重跑覆盖；
  · 自检：每张 PNG > 1KB 且非透明像素占比 > 2%（页内 canvas 读回 + 纯 python 解 PNG 复核），
    任何一条不达标即以非 0 退出码失败。

不依赖网络；浏览器用 playwright 自带的 chromium_headless_shell。
"""
from __future__ import annotations

import glob
import json
import os
import re
import shutil
import sys
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WEB_DIR = ROOT / "assets" / "web"
OUT_DIR = ROOT / "assets" / "models3d"
ITEMS_DART = ROOT / "lib" / "features" / "floorplan" / "domain" / "model_items.dart"

SIZE = 256
MIN_BYTES = 1024          # 每张 PNG 最小字节数
MIN_OPAQUE_RATIO = 0.02   # 非透明像素占比下限

# ---------------------------------------------------------------- playwright


def _try_import_playwright():
    try:
        from playwright.sync_api import sync_playwright  # noqa: F401
        return True
    except Exception:
        return False


def _candidate_site_packages():
    """当前解释器 + Hermes 工具 python 的 site-packages 候选路径。"""
    cands = []
    prefix = os.path.dirname(os.path.dirname(sys.executable))
    cands += sorted(glob.glob(os.path.join(prefix, "lib", "python3*", "site-packages")))
    cands += sorted(glob.glob("/home/ubuntu/.hermes/tools/python-*/lib/python3*/site-packages"))
    # 去掉重复
    out = []
    for c in cands:
        if c not in out and os.path.isdir(c):
            out.append(c)
    return out


def _hermes_pythons():
    return sorted(glob.glob("/home/ubuntu/.hermes/tools/python-*/bin/python3"))


def ensure_playwright():
    """保证能 import playwright；必要时把 site-packages 加进 sys.path，
    实在不行就换用 Hermes 自带 python 重新执行本脚本。"""
    if _try_import_playwright():
        return
    for path in _candidate_site_packages():
        if path not in sys.path:
            sys.path.insert(0, path)
        if _try_import_playwright():
            return
    # 最后的办法：换解释器重跑（Hermes 自带 python 里装了 playwright）
    env = dict(os.environ)
    env["THUMB_GEN_REEXEC"] = "1"
    if os.environ.get("THUMB_GEN_REEXEC") != "1":
        for py in _hermes_pythons():
            if os.path.abspath(py) == os.path.abspath(sys.executable):
                continue
            try:
                os.execve(py, [py, str(Path(__file__).resolve())] + sys.argv[1:], env)
            except OSError:
                continue
    raise SystemExit(
        "找不到 playwright：请在 Hermes 自带 python 下运行，或先 pip install playwright"
    )


def find_browser_exe():
    """找 playwright 的 chromium_headless_shell（版本号可能与 playwright 不匹配，
    故显式指定可执行文件）。"""
    env = os.environ.get("PW_EXE")
    if env and os.path.isfile(env):
        return env
    pats = [
        os.path.expanduser(
            "~/.cache/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-*"
            "/chrome-headless-shell"
        ),
        os.path.expanduser(
            "~/.cache/ms-playwright/chromium_headless_shell-*/chrome-headless-shell"
        ),
    ]
    for pat in pats:
        hits = sorted(glob.glob(pat))
        if hits:
            return hits[-1]
    return None  # 交给 playwright 自己找


# ---------------------------------------------------------------- 数据解析


def parse_specs():
    """从 model_items.dart 解析 ModelItems.all 的 (id, place, modelId)。"""
    src = ITEMS_DART.read_text(encoding="utf-8")
    blocks = re.findall(r"\n    ModelSpec\((.*?)\n    \),", src, re.S)
    specs = []
    for b in blocks:
        mid = re.search(r"modelId:\s*'([^']*)'", b)
        place = re.search(r"place:\s*ModelPlace\.(\w+)", b)
        sid = re.search(r"\bid:\s*'([^']*)'", b)
        specs.append(
            {
                "id": sid.group(1) if sid else None,
                "place": place.group(1) if place else None,
                "modelId": mid.group(1) if mid else None,
            }
        )
    return specs


def load_js_map(path: Path, var: str):
    txt = path.read_text(encoding="utf-8")
    i = txt.index("window." + var)
    body = txt[txt.index("{", i):].rstrip()
    if body.endswith(";"):
        body = body[:-1]
    return json.loads(body)


def build_render_list():
    models = load_js_map(WEB_DIR / "models.js", "JJ_MODELS")
    ext = load_js_map(WEB_DIR / "models_ext.js", "JJ_EXT_MODELS")
    jobs, seen = [], set()
    for sp in parse_specs():
        mid = sp["modelId"]
        if not mid or mid in seen:
            continue
        src = None
        if isinstance(models.get(mid), dict) and models[mid].get("o"):
            src = models[mid]
        elif isinstance(ext.get(mid), dict) and ext[mid].get("o"):
            src = ext[mid]
        if not src:
            continue
        seen.add(mid)
        jobs.append(
            {
                "modelId": mid,
                "place": sp["place"] or "floor",
                "model": {
                    "o": src["o"],
                    "c": src.get("c", 0xCCCCCC),
                    "mc": src.get("mc") or {},
                },
            }
        )
    return jobs


# ---------------------------------------------------------------- PNG 复核


def png_alpha_stats(path: Path):
    """纯 python 解 PNG（IHDR/IDAT + 反滤波），返回 (总像素, 非透明像素)。"""
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a png: %s" % path)
    pos, idat = 8, bytearray()
    w = h = bitdepth = colortype = interlace = None
    while pos + 8 <= len(data):
        ln = int.from_bytes(data[pos:pos + 4], "big")
        typ = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + ln]
        if typ == b"IHDR":
            w = int.from_bytes(chunk[0:4], "big")
            h = int.from_bytes(chunk[4:8], "big")
            bitdepth = chunk[8]
            colortype = chunk[9]
            interlace = chunk[12]
        elif typ == b"IDAT":
            idat += chunk
        elif typ == b"IEND":
            break
        pos += 12 + ln
    if interlace:
        raise ValueError("interlaced png unsupported: %s" % path)
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[colortype]
    bpp = max(1, channels * bitdepth // 8)
    raw = zlib.decompress(bytes(idat))
    stride = (w * channels * bitdepth + 7) // 8
    prev = bytearray(stride)
    nontrans = 0
    p = 0
    for _ in range(h):
        ft = raw[p]
        p += 1
        line = bytearray(raw[p:p + stride])
        p += stride
        if ft == 1:
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xFF
        elif ft == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pp = a + b - c
                pa, pb, pc = abs(pp - a), abs(pp - b), abs(pp - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 0xFF
        elif ft != 0:
            raise ValueError("bad png filter %d" % ft)
        if colortype == 6 and bitdepth == 8:
            nontrans += sum(1 for a in line[3::4] if a > 0)
        elif colortype == 4 and bitdepth == 8:
            nontrans += sum(1 for a in line[1::2] if a > 0)
        else:  # 无 alpha 通道 → 整幅不透明
            nontrans += w
        prev = line
    return w * h, nontrans


# ---------------------------------------------------------------- 渲染页面

THUMB_HTML = r"""<!DOCTYPE html>
<html><head><meta charset="utf-8"><style>html,body{margin:0;background:transparent}
canvas{display:block}</style></head>
<body>
<script src="three.min.js"></script>
<script>
// ---- OBJ 解析（与 assets/web/viewer.js 同口径的最小复刻，支持负索引） ----
function parseOBJ(txt){
  var verts=[],uvs=[],groups={},cur='default',mats=[],groupUv={},groupHasUv={};
  var lines=txt.split('\n');
  for(var i=0;i<lines.length;i++){
    var line=lines[i];
    if(line.charAt(0)==='v'&&line.charAt(1)===' '){var p=line.trim().split(/\s+/);verts.push([+p[1],+p[2],+p[3]]);}
    else if(line.charAt(0)==='v'&&line.charAt(1)==='t'){var q=line.trim().split(/\s+/);uvs.push([+q[1],+q[2]]);}
    else if(line.indexOf('usemtl')===0){cur=line.trim().split(/\s+/)[1]||'default';}
    else if(line.charAt(0)==='f'){
      if(mats.indexOf(cur)<0)mats.push(cur);
      var t=line.trim().split(/\s+/),idx=[],uvIdx=[];
      for(var k=1;k<t.length;k++){
        var parts=t[k].split('/');
        var vi=+parts[0];
        if(vi<0)vi=verts.length+vi+1;          // 负索引 = 相对当前列表末尾
        idx.push(vi);
        uvIdx.push(parts.length>1&&parts[1]?+parts[1]:0);
      }
      if(idx.length<3)continue;
      if(!groups[cur]){groups[cur]=[];groupUv[cur]=[];groupHasUv[cur]=true;}
      var g=groups[cur],gu=groupUv[cur],hasAll=true;
      for(var m=0;m<idx.length;m++){if(!uvIdx[m]||!uvs[uvIdx[m]-1])hasAll=false;}
      if(!hasAll)groupHasUv[cur]=false;
      for(var j=1;j<idx.length-1;j++){
        [idx[0],idx[j],idx[j+1]].forEach(function(vi,n){
          g.push(vi);
          var ui=uvIdx[n===0?0:(n===1?j:j+1)];
          var uv=ui&&uvs[ui-1]?uvs[ui-1]:[0,0];
          gu.push(uv[0],uv[1]);
        });
      }
    }
  }
  return {verts:verts,uvs:uvs,groups:groups,mats:mats,groupUv:groupUv,groupHasUv:groupHasUv};
}
function parseHexColor(v,fallback){
  if(v==null)return fallback;
  if(typeof v==='number')return isFinite(v)?v:fallback;
  var s=String(v).trim().replace(/^#/,'').replace(/^0x/i,'');
  var n=parseInt(s,16);
  return isFinite(n)?n:fallback;
}
function buildGroup(model){
  var parsed=parseOBJ(model.o);
  var mc=model.mc||{};
  var group=new THREE.Group();
  var box=new THREE.Box3();
  var faces=0;
  parsed.mats.forEach(function(matName){
    var arr=parsed.groups[matName];
    if(!arr||!arr.length)return;
    var pos=[],uv=[],hasUv=parsed.groupHasUv[matName];
    for(var i=0;i<arr.length;i++){
      var v=parsed.verts[arr[i]-1];
      if(!v||!isFinite(v[0])||!isFinite(v[1])||!isFinite(v[2]))continue;
      pos.push(v[0],v[1],v[2]);
      uv.push(parsed.groupUv[matName][i*2],parsed.groupUv[matName][i*2+1]);
      box.expandByPoint(new THREE.Vector3(v[0],v[1],v[2]));
    }
    if(!pos.length)return;
    faces+=pos.length/9;
    var geo=new THREE.BufferGeometry();
    geo.setAttribute('position',new THREE.Float32BufferAttribute(pos,3));
    if(hasUv)geo.setAttribute('uv',new THREE.Float32BufferAttribute(uv,2));
    geo.computeVertexNormals();
    var col=parseHexColor(mc[matName],model.c);
    var mat=new THREE.MeshStandardMaterial({color:col,roughness:0.85,metalness:0.0,side:THREE.DoubleSide});
    group.add(new THREE.Mesh(geo,mat));
  });
  return {group:group,box:box,faces:faces};
}
// ---- 读回画布像素（非透明占比） ----
function readback(renderer){
  var src=renderer.domElement;
  var c=document.createElement('canvas');
  c.width=src.width;c.height=src.height;
  var ctx=c.getContext('2d');
  ctx.clearRect(0,0,c.width,c.height);
  ctx.drawImage(src,0,0);
  var d=ctx.getImageData(0,0,c.width,c.height).data;
  var solid=0,total=d.length/4;
  for(var i=3;i<d.length;i+=4){if(d[i]>0)solid++;}
  return {total:total,solid:solid,ratio:total?solid/total:0};
}
window.__renderModel=function(model,azimuthDeg,elevationDeg){
  var SIZE=256;
  var renderer=new THREE.WebGLRenderer({antialias:true,alpha:true,preserveDrawingBuffer:true});
  renderer.setPixelRatio(1);
  renderer.setSize(SIZE,SIZE);
  renderer.setClearColor(0x000000,0);
  document.body.innerHTML='';
  document.body.appendChild(renderer.domElement);
  var scene=new THREE.Scene();
  scene.add(new THREE.AmbientLight(0xffffff,0.85));
  var sun=new THREE.DirectionalLight(0xfff6e8,0.9);
  sun.position.set(8,14,6);
  scene.add(sun);
  var built=buildGroup(model);
  var box=built.box;
  var center=new THREE.Vector3();box.getCenter(center);
  var size=new THREE.Vector3();box.getSize(size);
  var radius=0.5*Math.sqrt(size.x*size.x+size.y*size.y+size.z*size.z);
  if(!isFinite(radius)||radius<=0){radius=1;}
  scene.add(built.group);
  var cam=new THREE.PerspectiveCamera(35,1,0.01,500);
  var az=azimuthDeg*Math.PI/180, el=elevationDeg*Math.PI/180;
  var dist=radius*3.3+0.001;
  // 部分素材坐标是 mm 尺度（上千），固定 near/far=0.01/500 会把它们全裁掉；
  // 故按 dist 自适应 near/far（只扩远平面、不挪机位）。
  cam.near=Math.max(0.0001,dist*0.001);
  cam.far=dist+radius*20+1;
  cam.position.set(
    center.x+dist*Math.cos(el)*Math.sin(az),
    center.y+dist*Math.sin(el),
    center.z+dist*Math.cos(el)*Math.cos(az));
  cam.lookAt(center);
  cam.updateProjectionMatrix();
  renderer.render(scene,cam);
  var px=readback(renderer);
  return {w:size.x,h:size.y,d:size.z,radius:radius,faces:built.faces,px:px};
};
</script>
</body></html>
"""


# ---------------------------------------------------------------- 主流程


def main():
    ensure_playwright()
    from playwright.sync_api import sync_playwright

    jobs = build_render_list()
    if not jobs:
        raise SystemExit("没有找到可渲染的模型（modelId + JS 'o'）")
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    tmpdir = tempfile.mkdtemp(prefix="thumb_gen_")
    try:
        shutil.copyfile(str(WEB_DIR / "three.min.js"), os.path.join(tmpdir, "three.min.js"))
        html_path = os.path.join(tmpdir, "thumb.html")
        with open(html_path, "w", encoding="utf-8") as f:
            f.write(THUMB_HTML)

        exe = find_browser_exe()
        launch = {"args": ["--enable-unsafe-swiftshader", "--no-sandbox"]}
        if exe:
            launch["executable_path"] = exe
        else:
            print("[warn] 未找到 chromium_headless_shell，交由 playwright 默认解析")

        rows = []
        with sync_playwright() as p:
            browser = p.chromium.launch(**launch)
            page = browser.new_page(viewport={"width": SIZE, "height": SIZE})
            page.goto("file://" + html_path)
            page.wait_for_function("typeof THREE !== 'undefined'")
            for job in jobs:
                mid = job["modelId"]
                wall = job["place"] == "wall"
                az, el = (0.0, 8.0) if wall else (45.0, 35.26)
                info = page.evaluate(
                    "([model, az, el]) => window.__renderModel(model, az, el)",
                    [job["model"], az, el],
                )
                png = page.screenshot(omit_background=True)
                out = OUT_DIR / ("thumb_%s.png" % mid)
                out.write_bytes(png)
                rows.append(
                    {
                        "id": mid,
                        "place": job["place"],
                        "file": out,
                        "bytes": len(png),
                        "canvas_ratio": info["px"]["ratio"],
                        "faces": info["faces"],
                        "radius": info["radius"],
                    }
                )
                print(
                    "rendered %-34s %-5s %7d B  canvas_opaque=%.3f faces=%d"
                    % (mid, job["place"], len(png), info["px"]["ratio"], info["faces"])
                )
            browser.close()
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)

    # ---- 数值自检（对落盘的 PNG 文件本身） ----
    bad = []
    ratios = []
    sizes = []
    for row in rows:
        f = row["file"]
        size = f.stat().st_size
        row["bytes"] = size
        sizes.append(size)
        total, nontrans = png_alpha_stats(f)
        ratio = (nontrans / total) if total else 0.0
        row["file_ratio"] = ratio
        ratios.append(ratio)
        if size < MIN_BYTES or ratio <= MIN_OPAQUE_RATIO:
            bad.append(row)
    print("-" * 72)
    print("件数：%d    PNG 总体积：%.1f KB" % (len(rows), sum(sizes) / 1024.0))
    print("文件大小：min %d B / max %d B" % (min(sizes), max(sizes)))
    print("非透明像素占比：min %.4f / max %.4f" % (min(ratios), max(ratios)))
    if bad:
        print("!! 未达标 %d 件：" % len(bad))
        for row in bad:
            print(
                "   %s size=%d ratio=%.4f"
                % (row["id"], row["bytes"], row["file_ratio"])
            )
        return 1
    print("自检通过：每张 PNG > %d B 且非透明占比 > %.0f%%" % (MIN_BYTES, MIN_OPAQUE_RATIO * 100))
    return 0


if __name__ == "__main__":
    sys.exit(main())
