// B 步：用户导入模型（LibModel）的 45° 等距 3D 缩略图——运行时 Dart 纯软件
// 渲染三角面一次，PNG 落盘缓存；tile 读缓存文件，生成期间/失败回退占位图标。
//
// 设计口径（已评估定版）：
//  · 渲染：dart:ui PictureRecorder + Canvas，painter 算法（按深度排序、
//    由远及近填充三角面路径），**不剔除背面**（OBJ 绕向不可靠，实测同文件
//    内正/反绕向混用；法线先翻到朝向相机再打光，观感稳定）。
//  · 着色：每面平着色 = 环境光 0.72 + 一盏方向光 0.85（色 0xFFF6E8），
//    与 viewer.js 的 AmbientLight(0.72) + DirectionalLight(0.85, sun(8,14,6))
//    观感接近（不要求逐像素一致）。
//  · 机位：**正交投影**（选正交而非 FOV35 透视——64px 缩略图里透视畸变无
//    增益，且免去近裁剪面风险），方位 45°、俯仰 35.26°（经典等距
//    asin(1/√3)=35.264°，与 viewer 等距观感一致）；bbox 居中留 12% 边距。
//  · 画布 160×160（显示 64px，2.5x 余量），透明底。
//  · 面数护栏：渲染前 >12000 面 → ObjDecimate 降到 ~8000 面再画（只影响
//    缩略图，不动入库文本；减面产物丢 usemtl → 整件主色）。
//  · 缓存：`<app文档目录>/thumb/thumb_<libId>_<objHash8>.png`（objHash =
//    objText 的 FNV-1a 32 位 8 hex，本文件 [fnv1a32Hex]）。几何变 → 哈希变 →
//    自然新文件名；**生成时顺手清理同 libId 不同哈希的旧文件**（缩略图纯
//    缓存、删了能重建，防止 thumb/ 目录随反复覆盖导入膨胀）。
//  · 颜色版本：同名旁路小文件 `.mcv` 记渲染时的主色/分色版本；只改色不改
//    几何时按版本失配重渲（覆盖同名文件），避免缩略图颜色与库条目脱节。
//  · 不进 isolate：dart:ui Picture 在后台 isolate 不可靠，主 isolate 异步
//    分帧生成（单件目标 <100ms；5000 面 painter 排序+填充真机 ~10-30ms）。

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';

import '../state/lib_models_store.dart';
import 'obj_decimate.dart';
import 'obj_parse.dart';

class LibThumb {
  const LibThumb._();

  /// 画布边长（px）。显示 64，留 2.5x 余量。
  static const int kSize = 160;

  /// 面数护栏：超过则减面再画（只影响缩略图）。
  static const int _maxRenderFaces = 12000;

  /// 减面目标（给四舍五入留余量，与入库闸 5000 无关——这是渲染预算）。
  static const int _decimateTarget = 8000;

  /// 缓存目录名（app 文档目录下）。
  static const String dirName = 'thumb';

  /// 测试注入：非 null 时 `root==null` 的 generate() 落到该目录
  /// （widget/纯单测环境没有 path_provider 插件注册，
  /// getApplicationDocumentsDirectory 会抛；模式同 CourtyardTexStore）。
  static Directory? debugRoot;

  // ------------------------------------------------------------------ 哈希

  /// FNV-1a 32 位 → 8 位小写 hex（B 步缓存键；不引新依赖，纯位运算）。
  /// 已知向量：fnv1a32Hex('a') = 'e40c292c'，fnv1a32Hex('') = '811c9dc5'。
  static String fnv1a32Hex(String s) {
    var h = 0x811C9DC5;
    for (final c in utf8.encode(s)) {
      h = (h ^ c) * 0x01000193 & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// 缓存文件名：`thumb_<libId>_<objHash8>.png`（objHash = objText 的 FNV-1a）。
  static String thumbFileName(String libId, String objText) =>
      'thumb_${libId}_${fnv1a32Hex(objText)}.png';

  /// 颜色版本戳：主色 + 分色表（key 排序）→ FNV-1a 8 hex。
  /// 改色面板改主色/分色 → 戳变 → generate() 重渲（同名覆盖）。
  static String colorVersionOf({
    required int color,
    required Map<String, int> mc,
  }) {
    final b = StringBuffer()..write(color.toRadixString(16));
    final keys = mc.keys.toList()..sort();
    for (final k in keys) {
      b
        ..write('|')
        ..write(k)
        ..write('=')
        ..write(mc[k]!.toRadixString(16));
    }
    return fnv1a32Hex(b.toString());
  }

  // -------------------------------------------------------------- 缓存生成

  /// 渲染 [m] 的缩略图并写缓存；成功返回缓存文件，失败（解析失败/0 面/
  /// 写盘失败）返回 null（调用方停占位图标，不再重试）。
  static Future<File?> generate(LibModel m, {Directory? root}) async {
    final Directory dir;
    try {
      dir = await _dir(root);
    } catch (_) {
      // path_provider 未注册（widget 测试环境）/ 文档目录拿不到 → 停占位，不抛。
      return null;
    }
    final fileName = thumbFileName(m.id, m.objText);
    final file = File('${dir.path}/$fileName');
    final sidecar = File('${file.path}.mcv');
    final mcv = colorVersionOf(color: m.color, mc: m.mc);
    try {
      if (await file.exists() && await sidecar.exists()) {
        final stamped = await sidecar.readAsString();
        if (stamped == mcv) return file; // 缓存命中（几何 + 颜色都没变）
        // 颜色变了 → 往下重渲，覆盖同名文件。
      }
    } catch (_) {
      // 读缓存失败 → 走重渲（缓存纯可重建，不报错）
    }

    final bytes = await renderPng(m);
    if (bytes == null) return null;
    try {
      await file.writeAsBytes(bytes, flush: true);
      await sidecar.writeAsString(mcv, flush: true);
    } catch (_) {
      return null; // 写盘失败 → 调用方停占位
    }
    await _cleanStale(dir, m.id, fileName);
    return file;
  }

  /// 顺手清理同 libId 不同哈希的旧缓存（含其 `.mcv` 旁路）。
  /// 缩略图是纯缓存（删了能重建），覆盖导入换了几何后旧文件永不被引用。
  static Future<void> _cleanStale(Directory dir, String libId, String keep) async {
    try {
      final prefix = 'thumb_${libId}_';
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = e.path.split(RegExp(r'[\\/]')).last;
        if (!name.startsWith(prefix) || name == keep) continue;
        if (name.endsWith('.png')) {
          await e.delete();
          File('${e.path}.mcv').delete().catchError((_) => e);
        }
      }
    } catch (_) {
      // 清理失败不影响主流程
    }
  }

  static Future<Directory> _dir(Directory? root) async {
    final base = root ?? debugRoot ?? await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/$dirName');
    if (!await d.exists()) {
      await d.create(recursive: true);
    }
    return d;
  }

  // -------------------------------------------------------------- 几何准备

  /// 解析 + 面数护栏 + 逐面取色。失败/0 面 → null（走占位）。
  static (List<double>, List<int>, List<int>)? _prepare(LibModel m) {
    ObjData data;
    try {
      data = ObjParser.parse(m.objText);
    } catch (_) {
      return null; // 解析失败 / 无顶点 / 无面 / 空 bbox
    }
    var verts = data.verts;
    var tris = data.tris;
    var mtls = data.faceMtls;
    if (tris.length ~/ 3 > _maxRenderFaces) {
      // 面数护栏：只影响缩略图（入库文本不动）。减面器输出丢 usemtl 组
      // → mtls 置空表 → 全部回落主色。
      final dec = ObjDecimate.tryDecimate(data, targetFaces: _decimateTarget);
      verts = dec.data.verts;
      tris = dec.data.tris;
      mtls = const <String?>[];
    }
    if (tris.length < 3 || verts.length < 9) return null;
    final mc = m.mc;
    final faceColors = <int>[];
    for (var fi = 0; fi < tris.length; fi += 3) {
      final name = fi < mtls.length ? mtls[fi] : null;
      // 无 usemtl（null）/ mc 没有该组名 → 主色（mc 值本身已是 0xRRGGBB int，
      // '0x…'/'#…' 两种文本形态在 parseMcMap 里已归一）。
      faceColors.add((name == null ? null : mc[name]) ?? m.color);
    }
    return (verts, tris, faceColors);
  }

  /// 解析 + 护栏 + 逐面取色 + 渲染，一步出 PNG 字节；失败/退化 → null。
  static Future<Uint8List?> renderPng(LibModel m) async {
    final geo = _prepare(m);
    if (geo == null) return null;
    return renderPngBytes(
      verts: geo.$1,
      tris: geo.$2,
      faceColors: geo.$3,
    );
  }

  // -------------------------------------------------------------- 纯渲染

  /// painter 算法渲染一张透明底 PNG（[size]×[size]）。
  ///
  /// [faceColors] 与面同序（0xRRGGBB）。返回 null = 退化几何（投影后无
  /// 有效范围）或编帧失败。
  static Future<Uint8List?> renderPngBytes({
    required List<double> verts,
    required List<int> tris,
    required List<int> faceColors,
    int size = kSize,
  }) async {
    final nFaces = tris.length ~/ 3;
    if (nFaces == 0 || faceColors.length < nFaces || verts.length < 9) {
      return null;
    }

    // ---- 机位：正交投影，方位 45°、俯仰 35.264°（= asin(1/√3) 经典等距）----
    const az = 45.0 * math.pi / 180.0;
    const el = 35.264 * math.pi / 180.0;
    final cA = math.cos(az), sA = math.sin(az);
    final cE = math.cos(el), sE = math.sin(el);
    // 相机朝向（原点在模型中心）；right/up 基向量按方位/俯仰推导。
    final vx = -cA * cE, vy = -sE, vz = -sA * cE; // 视线（远离相机为深）
    final ux = -cA * sE, uy = cE, uz = -sA * sE; // 屏幕上向（已归一）
    final rx = sA * cE, ry = 0.0, rz = -cA * cE; // 屏幕右向（已归一）

    // 光：viewer.js sun(8,14,6) 方向 + 0xFFF6E8 色；环境 0.72 + 方向 0.85。
    final ll = math.sqrt(8 * 8 + 14 * 14 + 6 * 6);
    final lx = 8 / ll, ly = 14 / ll, lz = 6 / ll;
    const amb = 0.72;
    const dif = 0.85;
    final tintR = 1.0, tintG = 246 / 255, tintB = 232 / 255; // 0xFFF6E8

    // ---- bbox 居中（面法线用原始坐标算，平移不影响）----
    var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
    var maxX = double.negativeInfinity;
    var maxY = double.negativeInfinity;
    var maxZ = double.negativeInfinity;
    for (var i = 0; i < verts.length; i += 3) {
      final x = verts[i], y = verts[i + 1], z = verts[i + 2];
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
      if (z < minZ) minZ = z;
      if (z > maxZ) maxZ = z;
    }
    final cx = (minX + maxX) / 2, cy = (minY + maxY) / 2, cz = (minZ + maxZ) / 2;

    // ---- 顶点投影（米 → px；Y 翻转适配图像坐标系）----
    var minSx = double.infinity, maxSx = double.negativeInfinity;
    var minSy = double.infinity, maxSy = double.negativeInfinity;
    final vCount = verts.length ~/ 3;
    final sx = List<double>.filled(vCount, 0);
    final sy = List<double>.filled(vCount, 0);
    for (var i = 0; i < vCount; i++) {
      final px = verts[i * 3] - cx, py = verts[i * 3 + 1] - cy, pz = verts[i * 3 + 2] - cz;
      final sxx = rx * px + ry * py + rz * pz;
      final syy = ux * px + uy * py + uz * pz;
      sx[i] = sxx;
      sy[i] = syy;
      if (sxx < minSx) minSx = sxx;
      if (sxx > maxSx) maxSx = sxx;
      if (syy < minSy) minSy = syy;
      if (syy > maxSy) maxSy = syy;
    }
    final range = math.max(maxSx - minSx, maxSy - minSy);
    if (range < 1e-9) return null; // 投影退化成点（病态几何）→ 走占位

    // 12% 边距：可用区 = size × (1 - 2×0.12)
    const margin = 0.12;
    final scale = size * (1 - 2 * margin) / range;
    final midX = (minSx + maxSx) / 2, midY = (minSy + maxSy) / 2;
    double pxOf(double v) => size / 2 + (v - midX) * scale;
    double pyOf(double v) => size / 2 - (v - midY) * scale; // 图像 Y 向下

    // ---- 每面：屏幕坐标 + 深度 + 着色（只保留有效面）----
    final valid = <int>[]; // 参与绘制的面下标
    final depth = List<double>.filled(nFaces, 0);
    final colorOf = List<int>.filled(nFaces, 0xFF000000);
    final tri0 = List<int>.filled(nFaces, 0);
    final tri1 = List<int>.filled(nFaces, 0);
    final tri2 = List<int>.filled(nFaces, 0);
    for (var f = 0; f < nFaces; f++) {
      final ia = tris[f * 3], ib = tris[f * 3 + 1], ic = tris[f * 3 + 2];
      if (ia < 0 || ib < 0 || ic < 0) continue; // 越界跳过
      if (ia >= vCount || ib >= vCount || ic >= vCount) continue; // 越界跳过
      tri0[f] = ia;
      tri1[f] = ib;
      tri2[f] = ic;
      final ax = verts[ia * 3] - cx, ay = verts[ia * 3 + 1] - cy, az = verts[ia * 3 + 2] - cz;
      final bx = verts[ib * 3] - cx, by = verts[ib * 3 + 1] - cy, bz = verts[ib * 3 + 2] - cz;
      final cxd = verts[ic * 3] - cx, cyd = verts[ic * 3 + 1] - cy, czd = verts[ic * 3 + 2] - cz;
      // 法线（平着色，按面）
      var nx = (by - ay) * (czd - az) - (bz - az) * (cyd - ay);
      var ny = (bz - az) * (cxd - ax) - (bx - ax) * (czd - az);
      var nz = (bx - ax) * (cyd - ay) - (by - ay) * (cxd - ax);
      final nl = math.sqrt(nx * nx + ny * ny + nz * nz);
      if (nl < 1e-12) continue; // 零面积面：不画
      nx /= nl;
      ny /= nl;
      nz /= nl;
      // 绕向不可靠 → 法线翻到朝向相机（eye = -视线），再打光，观感稳定。
      final ex = -vx, ey = -vy, ez = -vz;
      if (nx * ex + ny * ey + nz * ez < 0) {
        nx = -nx;
        ny = -ny;
        nz = -nz;
      }
      // 半 Lambert 平着色（环境 + 一盏方向光）
      var lam = nx * lx + ny * ly + nz * lz;
      if (lam < 0) lam = 0;
      final base = faceColors[f];
      final r0 = ((base >> 16) & 0xFF) / 255;
      final g0 = ((base >> 8) & 0xFF) / 255;
      final b0 = (base & 0xFF) / 255;
      double shade(double c, double tint) => math.min(1.0, c * (amb + dif * tint * lam));
      final R = (shade(r0, tintR) * 255).round();
      final G = (shade(g0, tintG) * 255).round();
      final B = (shade(b0, tintB) * 255).round();
      colorOf[f] = 0xFF000000 | (R << 16) | (G << 8) | B;
      // 深度 = 质心沿视线投影（大 = 远）
      depth[f] = ((ax + bx + cxd) * vx + (ay + by + cyd) * vy + (az + bz + czd) * vz) / 3;
      valid.add(f); // 有效面（越界/零面积已在上方 continue 掉）
    }

    // ---- painter：远 → 近 排序（不剔除背面）----
    if (valid.isEmpty) return null;
    final order = List<int>.of(valid)
      ..sort((a, b) => depth[b].compareTo(depth[a]));

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, size.toDouble(), size.toDouble()));
    final fillPaint = ui.Paint()..isAntiAlias = true;
    final edgePaint = ui.Paint()
      ..isAntiAlias = true
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..strokeCap = ui.StrokeCap.round;
    for (final f in order) {
      final path = ui.Path()
        ..moveTo(pxOf(sx[tri0[f]]), pyOf(sy[tri0[f]]))
        ..lineTo(pxOf(sx[tri1[f]]), pyOf(sy[tri1[f]]))
        ..lineTo(pxOf(sx[tri2[f]]), pyOf(sy[tri2[f]]))
        ..close();
      fillPaint.color = ui.Color(colorOf[f]);
      canvas.drawPath(path, fillPaint);
      // 同色描边 1px：盖住相邻三角共边处的发丝缝（painter 填充经典伪影）。
      edgePaint.color = ui.Color(colorOf[f]);
      canvas.drawPath(path, edgePaint);
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(size, size);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png); // PNG
    image.dispose();
    picture.dispose();
    if (byteData == null) return null;
    return byteData.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
  }
}
