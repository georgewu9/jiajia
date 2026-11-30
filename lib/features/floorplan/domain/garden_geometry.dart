/// 庭院编辑几何（v0.2.0 P1）：**纯函数**，全 mm，可在纯 Dart 单测里跑。
///
/// UI（garden_editor_page）只做「屏幕 px → mm → 调这里 → 写回 Garden」，
/// 所有吸附/命中/合法性判定都在本文件，方便单测钉死行为。
///
/// 坐标口径与 [GardenRect] 一致：户型 2D 世界系，y 向下。
library;

import 'dart:math' as math;

import 'garden_data.dart';

/// 步道顶点 / 区域拖拽吸附网格：100mm（锁定#6）。
const double kGardenSnapMm = 100;

/// 步道宽度默认 / 上下限（mm）：60cm 单人步道，UI 只给 100mm 档。
const double kGardenPathWidthMm = 600;
const double kGardenPathWidthMinMm = 300;
const double kGardenPathWidthMaxMm = 2000;

/// 新步道（还没落下第二个点时）允许的最小顶点数 = 2。
const int kGardenPathMinPoints = 2;

/// 数值吸附到 [grid]（默认 100mm）。grid<=0 时原样返回。
double snapMm(double mm, {double grid = kGardenSnapMm}) =>
    grid <= 0 ? mm : (mm / grid).round() * grid;

/// 顶点吸附：先吸 X 再吸 Y（两轴独立）。
GardenPoint snapPoint(GardenPoint p, {double grid = kGardenSnapMm}) =>
    GardenPoint(snapMm(p.xMm, grid: grid), snapMm(p.yMm, grid: grid));

/// 拖拽起止两点 → 规范化矩形（x/y 取小值，w/h 恒正，至少一格）。
///
/// 拖得太小（吸附后 w 或 h 为 0）时补到 [grid]，避免「点一下就出 0 面积区域」。
GardenRect gardenRectFromDrag(
  GardenPoint a,
  GardenPoint b, {
  double grid = kGardenSnapMm,
  double minMm = kGardenSnapMm,
}) {
  final p = snapPoint(a, grid: grid);
  final q = snapPoint(b, grid: grid);
  final x = math.min(p.xMm, q.xMm);
  final y = math.min(p.yMm, q.yMm);
  var w = (p.xMm - q.xMm).abs();
  var h = (p.yMm - q.yMm).abs();
  if (w < minMm) w = minMm;
  if (h < minMm) h = minMm;
  return GardenRect(xMm: x, yMm: y, wMm: w, hMm: h);
}

/// 线段与矩形是否相交（含端点落在框内 / 贴边 / 擦角）。
///
/// Liang–Barsky 裁剪：比「4 条边逐条求交」少一半分支，且天然覆盖
/// 「整条线段在框内」与「框在段中间」两种退化情形。
bool segmentHitsRect(GardenPoint a, GardenPoint b, GardenRect r) {
  final dx = b.xMm - a.xMm;
  final dy = b.yMm - a.yMm;
  var t0 = 0.0;
  var t1 = 1.0;

  bool clip(double p, double q) {
    if (p == 0) return q >= 0; // 与该轴平行：在框外则整段不可见
    final t = q / p;
    if (p < 0) {
      if (t > t1) return false;
      if (t > t0) t0 = t;
    } else {
      if (t < t0) return false;
      if (t < t1) t1 = t;
    }
    return true;
  }

  if (!clip(-dx, a.xMm - r.xMm)) return false;
  if (!clip(dx, r.rightMm - a.xMm)) return false;
  if (!clip(-dy, a.yMm - r.yMm)) return false;
  if (!clip(dy, r.bottomMm - a.yMm)) return false;
  return t0 <= t1;
}

/// 庭院区域是否与室内结构冲突（绘制时即时校验 → UI 告警）。
///
/// 两个判据：
///  1. 任一段墙线**穿进**区域内部 → 区域压在墙上（贴外墙边线不算，
///     庭院本来就该贴墙画）；
///  2. 任一参考点（房间质心）落在区域内 → 区域把整间房圈进去了，
///     这种情形边线可能一条都没穿过，但明显不合法。
///
/// 空墙表（未画户型）→ false：庭院允许先于户型存在。
bool gardenAreaConflicts(
  GardenRect area,
  Iterable<(GardenPoint, GardenPoint)> wallSegments, {
  Iterable<GardenPoint> interiorPoints = const <GardenPoint>[],
}) {
  // 判据用「内缩 1mm 的框」：庭院必须贴住建筑外墙，贴边不算冲突；
  // 只有墙线真正穿进区域内部才拦（等价于严格相交）。区域过小时退回原框。
  final inset = area.wMm > 4 && area.hMm > 4 ? 1.0 : 0.0;
  final inner = GardenRect(
    xMm: area.xMm + inset,
    yMm: area.yMm + inset,
    wMm: area.wMm - inset * 2,
    hMm: area.hMm - inset * 2,
  );
  for (final (a, b) in wallSegments) {
    if (segmentHitsRect(a, b, inner)) return true;
  }
  for (final p in interiorPoints) {
    if (area.containsPoint(p.xMm, p.yMm)) return true;
  }
  return false;
}

/// 命中折线顶点：返回最近顶点下标 + 距离（mm）；超过 [tolMm] → null。
({int index, double distMm})? nearestVertex(
  GardenPath path,
  GardenPoint q, {
  double tolMm = 200,
}) {
  int? bestI;
  var best = double.infinity;
  for (var i = 0; i < path.pts.length; i++) {
    final p = path.pts[i];
    final d = math.sqrt(
      math.pow(p.xMm - q.xMm, 2) + math.pow(p.yMm - q.yMm, 2),
    );
    if (d < best) {
      best = d;
      bestI = i;
    }
  }
  if (bestI == null || best > tolMm) return null;
  return (index: bestI, distMm: best);
}

/// 命中折线段：返回段下标 + 段上投影点 + 距离（mm）；超过 [tolMm] → null。
///
/// 插点用它：点在段上（而非顶点附近）时插入 → 折线形状不变、多一个可拖的点。
({int seg, GardenPoint proj, double distMm})? nearestSegment(
  GardenPath path,
  GardenPoint q, {
  double tolMm = 250,
}) {
  if (path.pts.length < 2) return null;
  int? bestSeg;
  GardenPoint? bestProj;
  var best = double.infinity;
  for (var i = 1; i < path.pts.length; i++) {
    final a = path.pts[i - 1];
    final b = path.pts[i];
    final dx = b.xMm - a.xMm;
    final dy = b.yMm - a.yMm;
    final len2 = dx * dx + dy * dy;
    var t = 0.0;
    if (len2 > 0) {
      t = (((q.xMm - a.xMm) * dx + (q.yMm - a.yMm) * dy) / len2)
          .clamp(0.0, 1.0);
    }
    final px = a.xMm + dx * t;
    final py = a.yMm + dy * t;
    final d = math.sqrt(math.pow(q.xMm - px, 2) + math.pow(q.yMm - py, 2));
    if (d < best) {
      best = d;
      bestSeg = i - 1;
      bestProj = GardenPoint(px, py);
    }
  }
  if (bestSeg == null || bestProj == null || best > tolMm) return null;
  return (seg: bestSeg, proj: bestProj, distMm: best);
}

/// 在第 [segIndex] 段内插入顶点（点已吸附）。返回**新** [GardenPath]，
/// 原对象不动（Riverpod 快照/撤销栈按值比较，改原地会丢历史）。
GardenPath insertVertex(GardenPath path, int segIndex, GardenPoint pt) {
  final pts = [...path.pts];
  final i = segIndex.clamp(0, pts.length - 1) + 1;
  pts.insert(i, pt);
  return GardenPath(id: path.id, widthMm: path.widthMm, pts: pts);
}

/// 删除第 [index] 个顶点；剩不到 [kGardenPathMinPoints] 点时原样返回
/// （调用方据此提示「至少保留两个点」，而不是删出一条无效步道）。
GardenPath removeVertex(GardenPath path, int index) {
  if (path.pts.length <= kGardenPathMinPoints) return path;
  if (index < 0 || index >= path.pts.length) return path;
  final pts = [...path.pts]..removeAt(index);
  return GardenPath(id: path.id, widthMm: path.widthMm, pts: pts);
}

/// 拖动单个顶点（点已吸附）。
GardenPath moveVertex(GardenPath path, int index, GardenPoint pt) {
  if (index < 0 || index >= path.pts.length) return path;
  final pts = [...path.pts];
  pts[index] = pt;
  return GardenPath(id: path.id, widthMm: path.widthMm, pts: pts);
}

/// 宽度夹到 UI 允许区间（mm）。
double clampPathWidth(double mm) =>
    mm.clamp(kGardenPathWidthMinMm, kGardenPathWidthMaxMm);

/// 物品占地的轴对齐外框（mm）：长宽按 [GardenItem.rotDeg] 绕底面中心旋转后取 AABB。
GardenRect itemFootprintAabb(GardenItem it) {
  if (it.rotDeg % 360 == 0) {
    return GardenRect(
      xMm: it.xMm - it.lMm / 2,
      yMm: it.yMm - it.wMm / 2,
      wMm: math.max(it.lMm, 0),
      hMm: math.max(it.wMm, 0),
    );
  }
  final rad = it.rotDeg * math.pi / 180;
  final c = math.cos(rad);
  final s = math.sin(rad);
  final hx = it.lMm / 2;
  final hy = it.wMm / 2;
  var minX = double.infinity, minY = double.infinity;
  var maxX = -double.infinity, maxY = -double.infinity;
  for (final (dx, dy) in [(-hx, -hy), (hx, -hy), (hx, hy), (-hx, hy)]) {
    final x = it.xMm + dx * c - dy * s;
    final y = it.yMm + dx * s + dy * c;
    minX = math.min(minX, x);
    maxX = math.max(maxX, x);
    minY = math.min(minY, y);
    maxY = math.max(maxY, y);
  }
  return GardenRect(xMm: minX, yMm: minY, wMm: maxX - minX, hMm: maxY - minY);
}

/// 物品能否放进庭院区域：整件占地（含旋转）都在框内。
///
/// 用 AABB 而不是旋转后的精确多边形：略严（斜放时角上多扣一点），
/// 但对用户是「安全侧」——不会出现半棵树悬在墙外。
bool gardenItemFitsArea(GardenItem it, GardenRect area) =>
    area.containsRect(itemFootprintAabb(it));

/// P3：把物品中心夹到「整件（含旋转占地）仍落在 [area] 内」的位置。
///
/// 与 2D 放置 [_fitIntoArea]（编辑器私有）同一口径：按 AABB 半宽夹；
/// 区域比件还小时退到区域中心（调用方随后用 [gardenItemFitsArea] 判定）。
/// 3D 拖拽回写与 2D 拖动共用这条规则，免得两边一个夹 AABB 一个夹中心。
GardenItem clampGardenItemCenter(GardenItem it, GardenRect area) {
  final fp = itemFootprintAabb(it);
  final minX = area.xMm + fp.wMm / 2;
  final maxX = area.rightMm - fp.wMm / 2;
  final minY = area.yMm + fp.hMm / 2;
  final maxY = area.bottomMm - fp.hMm / 2;
  final x = minX <= maxX ? it.xMm.clamp(minX, maxX) : (area.xMm + area.rightMm) / 2;
  final y = minY <= maxY ? it.yMm.clamp(minY, maxY) : (area.yMm + area.bottomMm) / 2;
  return it.movedTo(x.toDouble(), y.toDouble());
}
