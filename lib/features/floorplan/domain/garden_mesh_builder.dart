/// 庭院 P2 · 4 型参数化低模生成（**纯 Dart**，不 import Flutter）。
///
/// 为什么在 Dart 侧生成而不是写死在 JS：
///  · 尺寸来自用户输入的 mm（每件都可能不同），几何必须按件生成；
///  · 输出直接对齐 `assets/web/models.js` 的 `JJ_MODELS` 条目 schema
///    （n / n_en / cat / cat_en / w / d / h / c / o / mc），
///    viewer.js 用同一条 `parseOBJ` 管线吃进 3D，不再走 P1 的球/锥拼装占位；
///  · 转台预览（Flutter Canvas）与 3D 场景共用同一份三角形，口径不会分叉。
///
/// 单位：对外输入 **mm**；OBJ 顶点与 w/d/h **米**（÷1000，与 JJ_MODELS 一致）。
/// 材质 role 约定（viewer.js 只给主色 role 上 matColor）：
///   lawn → `slab` / `edge`；hedge → `body`；tree → `crown` / `trunk`；
///   flowerBed → `bed` / `frame` / `dot`。
///
/// 顶点预算：每型每 variant 都 < 800（见 test/garden_mesh_builder_test.dart 的表）。
library;

import 'dart:math' as math;

import 'garden_data.dart';
import 'garden_presets.dart';

/// 一个面（三角形，1-based 顶点索引由 [GardenMesh.objText] 转换）。
class GardenFace {
  final int a;
  final int b;
  final int c;
  final String role;

  const GardenFace(this.a, this.b, this.c, this.role);
}

/// 渲染/预览用的三角形（米，已展开坐标 + 面法线）。
class GardenTri {
  final double ax, ay, az;
  final double bx, by, bz;
  final double cx, cy, cz;
  final String role;
  final double nx, ny, nz;

  const GardenTri({
    required this.ax,
    required this.ay,
    required this.az,
    required this.bx,
    required this.by,
    required this.bz,
    required this.cx,
    required this.cy,
    required this.cz,
    required this.role,
    required this.nx,
    required this.ny,
    required this.nz,
  });

  /// 三角形中心 y（画家算法深度排序用）。
  double get midY => (ay + by + cy) / 3;
  double get midX => (ax + bx + cx) / 3;
  double get midZ => (az + bz + cz) / 3;
}

/// 一件低模：顶点（米，xyz 展开）+ 三角形面 + 材质 role 颜色表。
class GardenMesh {
  final GardenItemType type;
  final String? variant;

  /// 实际尺寸（米）。
  final double lM;
  final double wM;
  final double hM;

  /// 顶点坐标：length 3*N（x,y,z 连续）。
  final List<double> positions;
  final List<GardenFace> faces;

  /// role → ARGB（Dart 侧色板同源，3D 侧 viewer.js 的 GCOL 是刻意暗一档的副本）。
  final Map<String, int> roleColors;

  GardenMesh({
    required this.type,
    required this.variant,
    required this.lM,
    required this.wM,
    required this.hM,
    required this.positions,
    required this.faces,
    required this.roleColors,
  });

  int get vertexCount => positions.length ~/ 3;
  int get triangleCount => faces.length;

  /// 该类型的主色 role（matColor 只染这一档）。
  String get primaryRole => switch (type) {
        GardenItemType.lawn => 'slab',
        GardenItemType.hedge => 'body',
        GardenItemType.tree => 'crown',
        GardenItemType.flowerBed => 'bed',
        GardenItemType.water => 'water',
        GardenItemType.pavilion => 'roof',
        GardenItemType.fireplace => 'body',
      };

  /// 展开成 3D 预览三角形（面法线 = 逆时针叉积，归一化）。
  List<GardenTri> triangles() {
    final out = <GardenTri>[];
    for (final f in faces) {
      final ax = positions[f.a * 3], ay = positions[f.a * 3 + 1],
          az = positions[f.a * 3 + 2];
      final bx = positions[f.b * 3], by = positions[f.b * 3 + 1],
          bz = positions[f.b * 3 + 2];
      final cx = positions[f.c * 3], cy = positions[f.c * 3 + 1],
          cz = positions[f.c * 3 + 2];
      final ux = bx - ax, uy = by - ay, uz = bz - az;
      final vx = cx - ax, vy = cy - ay, vz = cz - az;
      var nx = uy * vz - uz * vy;
      var ny = uz * vx - ux * vz;
      var nz = ux * vy - uy * vx;
      final len = math.sqrt(nx * nx + ny * ny + nz * nz);
      if (len > 1e-9) {
        nx /= len;
        ny /= len;
        nz /= len;
      }
      out.add(GardenTri(
        ax: ax, ay: ay, az: az,
        bx: bx, by: by, bz: bz,
        cx: cx, cy: cy, cz: cz,
        role: f.role,
        nx: nx, ny: ny, nz: nz,
      ));
    }
    return out;
  }

  /// OBJ 文本（`o` + 分 role 的 `usemtl` 组），viewer.js parseOBJ 可直接吃。
  /// 顶点保留 4 位小数（0.1mm 精度，米制下足够）。
  String get objText {
    final b = StringBuffer()
      ..writeln('o garden_${type.name}${variant == null ? '' : '_$variant'}');
    for (var i = 0; i < positions.length; i += 3) {
      b
        ..write('v ')
        ..write(_f(positions[i]))
        ..write(' ')
        ..write(_f(positions[i + 1]))
        ..write(' ')
        ..writeln(_f(positions[i + 2]));
    }
    String? cur;
    for (final f in faces) {
      if (f.role != cur) {
        cur = f.role;
        b.writeln('usemtl $cur');
      }
      b
        ..write('f ')
        ..write(f.a + 1)
        ..write(' ')
        ..write(f.b + 1)
        ..write(' ')
        ..writeln(f.c + 1);
    }
    return b.toString();
  }

  String _f(double v) {
    final s = v.toStringAsFixed(4);
    // 去掉 -0.0000，避免 OBJ 里出现负零
    return s == '-0.0000' ? '0.0000' : s;
  }

  /// 与 `JJ_MODELS` 条目**同 key 集**（不多不少）：n/n_en/cat/cat_en/w/d/h/c/o/mc。
  Map<String, dynamic> toJson() => {
        'n': _zhName,
        'n_en': _enName,
        'cat': '庭院',
        'cat_en': 'Courtyard',
        'w': _rounded(lM),
        'd': _rounded(wM),
        'h': _rounded(hM),
        'c': gardenRgbOf(roleColors[primaryRole] ?? gardenFallbackColor(type)),
        'o': objText,
        'mc': {
          for (final e in roleColors.entries)
            e.key: '0x${gardenRgbOf(e.value).toRadixString(16).toUpperCase().padLeft(6, '0')}',
        },
      };

  double _rounded(double v) => double.parse(v.toStringAsFixed(4));

  String get _zhName {
    final base = switch (type) {
      GardenItemType.lawn => '草坪',
      GardenItemType.hedge => '绿篱',
      GardenItemType.tree => '庭院树',
      GardenItemType.flowerBed => '花境',
      GardenItemType.water => '水景',
      GardenItemType.pavilion => '茶亭',
      GardenItemType.fireplace => '壁炉',
    };
    final v = switch (variant) {
      GardenVariants.conifer => '·针叶',
      GardenVariants.broad => '·阔叶',
      GardenVariants.ellip => '·椭球冠',
      GardenVariants.square => '·方头',
      GardenVariants.round => '·圆头',
      _ => '',
    };
    return '$base$v';
  }

  String get _enName {
    final base = switch (type) {
      GardenItemType.lawn => 'Lawn',
      GardenItemType.hedge => 'Hedge',
      GardenItemType.tree => 'Garden tree',
      GardenItemType.flowerBed => 'Flower bed',
      GardenItemType.water => 'Water feature',
      GardenItemType.pavilion => 'Tea pavilion',
      GardenItemType.fireplace => 'Fireplace',
    };
    final v = switch (variant) {
      GardenVariants.conifer => ' (conifer)',
      GardenVariants.broad => ' (broadleaf)',
      GardenVariants.ellip => ' (ellipsoid crown)',
      GardenVariants.square => ' (square top)',
      GardenVariants.round => ' (round top)',
      _ => '',
    };
    return '$base$v';
  }
}

/// 几何累加器：顶点池 + 三角形（按 role 分组输出）。
class _Geo {
  final List<double> v = [];
  final List<GardenFace> f = [];

  int _vert(double x, double y, double z) {
    v.add(x);
    v.add(y);
    v.add(z);
    return v.length ~/ 3 - 1;
  }

  void tri(int a, int b, int c, String role) => f.add(GardenFace(a, b, c, role));

  void quad(int a, int b, int c, int d, String role) {
    tri(a, b, c, role);
    tri(a, c, d, role);
  }

  /// 轴对齐盒（中心 cx,cy,cz；尺寸 sx,sy,sz）。面朝向：外法线逆时针。
  void box(double cx, double cy, double cz, double sx, double sy, double sz,
      String role) {
    final x0 = cx - sx / 2, x1 = cx + sx / 2;
    final y0 = cy - sy / 2, y1 = cy + sy / 2;
    final z0 = cz - sz / 2, z1 = cz + sz / 2;
    final p000 = _vert(x0, y0, z0), p100 = _vert(x1, y0, z0);
    final p110 = _vert(x1, y0, z1), p010 = _vert(x0, y0, z1);
    final p001 = _vert(x0, y1, z0), p101 = _vert(x1, y1, z0);
    final p111 = _vert(x1, y1, z1), p011 = _vert(x0, y1, z1);
    quad(p001, p101, p111, p011, role); // 顶
    quad(p010, p110, p100, p000, role); // 底
    quad(p000, p100, p101, p001, role); // 前 (-z)
    quad(p111, p110, p010, p011, role); // 后 (+z)
    quad(p110, p100, p101, p111, role); // 右 (+x)
    quad(p001, p011, p010, p000, role); // 左 (-x)
  }

  /// 竖直圆柱（可锥化，rTop=0 → 圆锥），y 从 cy0 到 cy1，共 seg 边。
  /// 底面/顶面按需封口（默认都封，保证闭合、法线稳定）。
  void cylinderY({
    required double cx,
    required double cz,
    required double y0,
    required double y1,
    required double r0,
    required double r1,
    required int seg,
    required String role,
    bool capBottom = true,
    bool capTop = true,
  }) {
    final bottom = <int>[];
    final top = <int>[];
    for (var i = 0; i < seg; i++) {
      final a = 2 * math.pi * i / seg;
      bottom.add(_vert(cx + r0 * math.cos(a), y0, cz + r0 * math.sin(a)));
      if (r1 > 1e-6) {
        top.add(_vert(cx + r1 * math.cos(a), y1, cz + r1 * math.sin(a)));
      }
    }
    if (r1 <= 1e-6) {
      // 圆锥：底环 → 单个顶点（不生成重合的整圈 apex，顶点数诚实）
      final apex = _vert(cx, y1, cz);
      for (var i = 0; i < seg; i++) {
        tri(bottom[i], bottom[(i + 1) % seg], apex, role);
      }
    } else {
      for (var i = 0; i < seg; i++) {
        final j = (i + 1) % seg;
        quad(bottom[i], bottom[j], top[j], top[i], role);
      }
    }
    if (capBottom && r0 > 1e-6) {
      final c = _vert(cx, y0, cz);
      for (var i = 0; i < seg; i++) {
        tri(bottom[(i + 1) % seg], bottom[i], c, role);
      }
    }
    if (capTop && r1 > 1e-6) {
      final c = _vert(cx, y1, cz);
      for (var i = 0; i < seg; i++) {
        tri(top[i], top[(i + 1) % seg], c, role);
      }
    }
  }

  /// 球（UV，低分段）；[noise] > 0 时按确定性正弦扰动半径（阔叶冠的「微噪声」）。
  void sphere({
    required double cx,
    required double cy,
    required double cz,
    required double r,
    required int lat,
    required int lon,
    required String role,
    double scaleY = 1.0,
    double noise = 0.0,
  }) {
    final rings = <List<int>>[];
    for (var i = 0; i <= lat; i++) {
      final phi = math.pi * i / lat; // 0..π
      final ring = <int>[];
      for (var j = 0; j <= lon; j++) {
        final theta = 2 * math.pi * j / lon;
        var rr = r;
        if (noise > 0) {
          rr *= 1 + noise * math.sin(3 * theta + 2 * phi);
        }
        ring.add(_vert(
          cx + rr * math.sin(phi) * math.cos(theta),
          cy + rr * math.cos(phi) * scaleY,
          cz + rr * math.sin(phi) * math.sin(theta),
        ));
      }
      rings.add(ring);
    }
    for (var i = 0; i < lat; i++) {
      for (var j = 0; j < lon; j++) {
        final a = rings[i][j], b = rings[i][j + 1];
        final c = rings[i + 1][j + 1], d = rings[i + 1][j];
        if (i == 0) {
          tri(a, c, d, role);
        } else if (i == lat - 1) {
          tri(a, b, c, role);
        } else {
          quad(a, b, c, d, role);
        }
      }
    }
  }

  /// 沿 X 轴的半圆柱冠（y-z 半圆，拱顶朝 +y），用于绿篱圆头。
  void halfCylinderX({
    required double x0,
    required double x1,
    required double cy,
    required double cz,
    required double r,
    required int seg,
    required String role,
  }) {
    final left = <int>[];
    final right = <int>[];
    for (var i = 0; i <= seg; i++) {
      final a = math.pi * i / seg; // 0..π → y=cos, z=sin
      final y = cy + r * math.cos(a);
      final z = cz + r * math.sin(a);
      left.add(_vert(x0, y, z));
      right.add(_vert(x1, y, z));
    }
    for (var i = 0; i < seg; i++) {
      quad(left[i], right[i], right[i + 1], left[i + 1], role);
    }
    // 两端封口（扇形）
    final cl = _vert(x0, cy, cz), cr = _vert(x1, cy, cz);
    for (var i = 0; i < seg; i++) {
      tri(left[i + 1], left[i], cl, role);
      tri(right[i], right[i + 1], cr, role);
    }
  }
}

/// 生成一件低模。尺寸按 mm 传入，内部统一转米。
///
/// 宽容：尺寸 ≤ 0 或缺失 → 用该类型默认尺寸（不会生成空 mesh / NaN 顶点）。
GardenMesh buildGardenMesh({
  required GardenItemType type,
  String? variant,
  double? lMm,
  double? wMm,
  double? hMm,
}) {
  final d = gardenDefaultDims(type);
  final lM = _safeMm(lMm, d.lMm) / 1000.0;
  final wM = _safeMm(wMm, d.wMm) / 1000.0;
  final hM = _safeMm(hMm, d.hMm) / 1000.0;
  final v = GardenVariants.isKnown(type, variant) ? variant : null;
  final geo = _Geo();
  final colors = <String, int>{};

  // role 配色一律取自 garden_presets 的同一色板（3D 侧 GCOL 是场景曝光副本）。
  final pal = gardenPaletteOf(type);
  final wood = _woodColor();

  switch (type) {
    case GardenItemType.lawn:
      _buildLawn(geo, lM, wM, hM, pal);
      colors['slab'] = pal[0];
      colors['edge'] = pal.length > 2 ? pal[2] : pal[0];
    case GardenItemType.hedge:
      _buildHedge(geo, lM, wM, hM, pal, v ?? GardenVariants.square);
      colors['body'] = pal[0];
      colors['trim'] = pal.length > 1 ? pal[1] : pal[0];
    case GardenItemType.tree:
      _buildTree(geo, lM, wM, hM, pal, v ?? GardenVariants.broad);
      colors['crown'] = pal[0];
      colors['trunk'] = wood;
    case GardenItemType.flowerBed:
      _buildFlowerBed(geo, lM, wM, hM, pal);
      colors['frame'] = wood;
      colors['bed'] = pal[0];
      colors['dot'] = pal.length > 1 ? pal[1] : pal[0];
    case GardenItemType.water:
      _buildWater(geo, lM, wM, hM, pal);
      colors['water'] = pal[0];
      colors['rim'] = pal.length > 2 ? pal[2] : pal[0];
    case GardenItemType.pavilion:
      _buildPavilion(geo, lM, wM, hM, pal);
      colors['roof'] = pal[0];
      colors['post'] = pal.length > 1 ? pal[1] : pal[0];
      colors['base'] = pal.length > 3 ? pal[3] : pal[0];
    case GardenItemType.fireplace:
      _buildFireplace(geo, lM, wM, hM, pal);
      colors['body'] = pal[0];
      colors['fire'] = pal.length > 2 ? pal[2] : pal[0];
      colors['hearth'] = pal.length > 1 ? pal[1] : pal[0];
  }

  return GardenMesh(
    type: type,
    variant: v,
    lM: lM,
    wM: wM,
    hM: hM,
    positions: geo.v,
    faces: geo.f,
    roleColors: colors,
  );
}

/// 由物品实例生成（尺寸/variant 都取件上的值）。
GardenMesh buildGardenMeshForItem(GardenItem it) => buildGardenMesh(
      type: it.type,
      variant: it.variant,
      lMm: it.lMm,
      wMm: it.wMm,
      hMm: it.hMm,
    );

/// 一件低模在 viewer.js 运行表里的 key：type|variant|l|w|h（mm 取整）。
/// Dart 与 JS 必须用同一取整口径（round），否则查不到会回退 P1 占位。
String gardenMeshKey(GardenItem it) =>
    '${it.type.name}|${it.variant ?? ''}'
    '|${it.lMm.round()}|${it.wMm.round()}|${it.hMm.round()}';

/// 3D 下发载荷：只包含当前户型实际用到的 (type,variant,尺寸) 组合。
///
/// 结构：`{ "<key>": <JJ_MODELS 形状的条目>, ... }`；
/// 同 key 只生成一次（photo 色不参与几何，靠 matColor 运行时染主色 role）。
Map<String, dynamic> gardenMeshPayload(Iterable<GardenItem> items) {
  final out = <String, dynamic>{};
  for (final it in items) {
    final key = gardenMeshKey(it);
    if (out.containsKey(key)) continue;
    out[key] = buildGardenMeshForItem(it).toJson();
  }
  return out;
}

// ---------------------------------------------------------------------------
// 各类型几何
// ---------------------------------------------------------------------------

/// 草坪：底板 + 四周压边条（比纯平板多一圈轮廓，2D/3D 都看得出是「草皮块」）。
void _buildLawn(_Geo g, double l, double w, double h, List<int> pal) {
  final t = math.max(0.01, math.min(h, 0.12)); // 草皮厚度上限 12cm
  g.box(0, t / 2, 0, l, t, w, 'slab');
  final bw = math.max(0.02, math.min(0.08, math.min(l, w) * 0.06));
  // 四条压边（贴地略高一点）
  g.box(0, t + 0.004, -w / 2 + bw / 2, l, 0.008, bw, 'edge');
  g.box(0, t + 0.004, w / 2 - bw / 2, l, 0.008, bw, 'edge');
  g.box(-l / 2 + bw / 2, t + 0.004, 0, bw, 0.008, w - 2 * bw, 'edge');
  g.box(l / 2 - bw / 2, t + 0.004, 0, bw, 0.008, w - 2 * bw, 'edge');
}

/// 绿篱：方头 = 收顶盒 + 顶部压条；圆头 = 收顶盒 + 半圆柱冠。
void _buildHedge(
    _Geo g, double l, double w, double h, List<int> pal, String variant) {
  final round = variant == GardenVariants.round;
  final r = round ? math.min(w / 2, h * 0.30) : 0.0;
  final bodyH = math.max(0.05, h - r);
  // 收顶盒：顶部内缩 6%（低模也有一点造型感，不是纯方块）
  _taperedBox(g, 0, bodyH / 2, 0, l, bodyH, w, 0.06, 'body');
  if (round) {
    g.halfCylinderX(
      x0: -l / 2,
      x1: l / 2,
      cy: bodyH,
      cz: 0,
      r: r,
      seg: 10,
      role: 'body',
    );
    g.box(0, bodyH + r * 0.18, -w / 2 + 0.02, l * 0.98, 0.03, 0.04, 'trim');
    g.box(0, bodyH + r * 0.18, w / 2 - 0.02, l * 0.98, 0.03, 0.04, 'trim');
  } else {
    // 方头：顶部四条压条（顶面与 h 齐平，不突破声明高度）
    final ty = h - 0.02;
    g.box(0, ty, -w / 2 + 0.035, l * 0.98, 0.04, 0.07, 'trim');
    g.box(0, ty, w / 2 - 0.035, l * 0.98, 0.04, 0.07, 'trim');
    g.box(-l / 2 + 0.035, ty, 0, 0.07, 0.04, w * 0.9, 'trim');
    g.box(l / 2 - 0.035, ty, 0, 0.07, 0.04, w * 0.9, 'trim');
  }
}

/// 树：树干（8 边柱）+ 冠。conifer=三层叠锥；broad=带噪声球；ellip=压扁/拉高球。
void _buildTree(
    _Geo g, double l, double w, double h, List<int> pal, String variant) {
  final trunkH = math.max(0.1, h * 0.42);
  final trunkR = math.max(0.02, math.min(l, w) * 0.10);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0, y1: trunkH,
    r0: trunkR * 1.15, r1: trunkR * 0.85,
    seg: 8, role: 'trunk', capBottom: true, capTop: false,
  );
  final crownR = math.max(0.05, math.min(l, w) / 2);
  if (variant == GardenVariants.conifer) {
    // 2.79 = 三层锥从第一层底到最高层顶的总跨度系数（保证树顶 = h）
    final coneH = math.max(0.1, (h - trunkH) / 2.79);
    for (var k = 0; k < 3; k++) {
      final y = trunkH + coneH * (0.35 + k * 0.72);
      final rad = crownR * (1.0 - k * 0.24);
      g.cylinderY(
        cx: 0, cz: 0, y0: y, y1: y + coneH,
        r0: rad, r1: 0.0,
        seg: 8, role: 'crown', capBottom: true, capTop: false,
      );
    }
  } else {
    final crownY = trunkH + crownR * 0.55;
    final scaleY = variant == GardenVariants.ellip ? 1.25 : 0.9;
    g.sphere(
      cx: 0, cy: crownY, cz: 0, r: crownR,
      lat: 6, lon: 10, role: 'crown',
      scaleY: scaleY,
      noise: variant == GardenVariants.broad ? 0.06 : 0.0,
    );
  }
}

/// 花境：木棕边框 + 花色种植面 + 5 颗花点。
void _buildFlowerBed(_Geo g, double l, double w, double h, List<int> pal) {
  final fh = math.max(0.05, h * 0.55);
  g.box(0, fh / 2, 0, l, fh, w, 'frame');
  g.box(0, fh + 0.01, 0, l * 0.92, 0.06, w * 0.88, 'bed');
  final dotR = math.max(0.02, math.min(0.09, math.min(l, w) * 0.10));
  const n = 5;
  final dy = fh + 0.05 + dotR * 0.6;
  for (var i = 0; i < n; i++) {
    final t = n == 1 ? 0.5 : i / (n - 1);
    g.sphere(
      cx: (t - 0.5) * l * 0.78,
      cy: dy,
      cz: (i.isEven ? -1 : 1) * w * 0.18,
      r: dotR,
      lat: 3, lon: 4, role: 'dot',
    );
  }
}

/// P3 水景：四条池沿（box）+ 静水薄板（纯色，不做水 shader —— 设计锁定）。
///
/// 水位略低于沿顶：远看是「有水的池子」，近看沿口有厚度。
void _buildWater(_Geo g, double l, double w, double h, List<int> pal) {
  final rim = math.max(0.04, math.min(0.20, math.min(l, w) * 0.08)); // 池沿宽
  final rimH = math.max(0.05, math.min(h, 0.45));
  final innerL = math.max(0.05, l - 2 * rim);
  final innerW = math.max(0.05, w - 2 * rim);
  // 前后两条整宽，左右两条只补内段（避免四角重叠两次）
  g.box(0, rimH / 2, -w / 2 + rim / 2, l, rimH, rim, 'rim');
  g.box(0, rimH / 2, w / 2 - rim / 2, l, rimH, rim, 'rim');
  g.box(-l / 2 + rim / 2, rimH / 2, 0, rim, rimH, innerW, 'rim');
  g.box(l / 2 - rim / 2, rimH / 2, 0, rim, rimH, innerW, 'rim');
  // 静水面：贴在池底上方（高 = 沿高的 72%），无波浪、无透明
  g.box(0, rimH * 0.72, 0, innerL, 0.02, innerW, 'water');
}

/// P3 茶亭：台基 + 四柱 + 四坡顶（檐板出挑 4%）。
void _buildPavilion(_Geo g, double l, double w, double h, List<int> pal) {
  final baseH = math.max(0.04, math.min(0.12, h * 0.03));
  g.box(0, baseH / 2, 0, l, baseH, w, 'base');
  final postR = math.max(0.06, math.min(0.16, math.min(l, w) * 0.035));
  final postH = math.max(0.3, h * 0.80);
  final inset = math.max(postR, math.min(l, w) * 0.06);
  for (final sx in const [-1.0, 1.0]) {
    for (final sz in const [-1.0, 1.0]) {
      g.box(
        sx * (l / 2 - inset),
        baseH + postH / 2,
        sz * (w / 2 - inset),
        postR,
        postH,
        postR,
        'post',
      );
    }
  }
  final eaveY = baseH + postH;
  final rl = l * 1.04, rw = w * 1.04; // 出檐
  const thick = 0.06;
  g.box(0, eaveY + thick / 2, 0, rl, thick, rw, 'roof'); // 檐板
  final roofBase = eaveY + thick;
  final apexY = math.max(roofBase + 0.05, h);
  _pyramidRoof(g, rl / 2, rw / 2, roofBase, apexY);
}

/// 四坡顶：檐口 4 角 + 顶点（4 三角），顶点落在声明高度 h。
void _pyramidRoof(_Geo g, double hx, double hz, double y0, double y1) {
  final a = g._vert(-hx, y0, -hz);
  final b = g._vert(hx, y0, -hz);
  final c = g._vert(hx, y0, hz);
  final d = g._vert(-hx, y0, hz);
  final apex = g._vert(0, y1, 0);
  g.tri(a, b, apex, 'roof');
  g.tri(b, c, apex, 'roof');
  g.tri(c, d, apex, 'roof');
  g.tri(d, a, apex, 'roof');
}

/// P3 壁炉：炉体 + 火膛内凹（暗色面板）+ 炉台基座 + 顶部烟道。
void _buildFireplace(_Geo g, double l, double w, double h, List<int> pal) {
  final bodyH = math.max(0.25, h * 0.86);
  g.box(0, bodyH / 2, 0, l, bodyH, w, 'body');
  // 火膛：前脸（-z）一块暗色开口，再往里一层更暗更小的内腔
  final fw = l * 0.62;
  final fh = bodyH * 0.52;
  final fy = bodyH * 0.42;
  g.box(0, fy, -w / 2 + 0.02, fw, fh, 0.04, 'fire');
  g.box(0, fy, -w / 2 - 0.015, fw * 0.88, fh * 0.86, 0.05, 'fire');
  // 炉台：落地石台（不超出声明占地——LWH 是物品占地口径）
  g.box(0, 0.04, 0, l, 0.08, w, 'hearth');
  // 烟道：顶部收窄，保证总高 = h
  final chH = h - bodyH;
  if (chH > 0.05) {
    g.box(0, bodyH + chH / 2, w * 0.10, l * 0.45, chH, w * 0.55, 'body');
  }
}

/// 收顶盒：底面矩形 + 顶面按 [inset] 比例内缩（8 顶点 / 12 三角）。
void _taperedBox(_Geo g, double cx, double cy, double cz, double l, double h,
    double w, double inset, String role) {
  final y0 = cy - h / 2, y1 = cy + h / 2;
  final x0 = cx - l / 2, x1 = cx + l / 2;
  final z0 = cz - w / 2, z1 = cz + w / 2;
  final ix = l * inset / 2, iz = w * inset / 2;
  final b0 = g._vert(x0, y0, z0), b1 = g._vert(x1, y0, z0);
  final b2 = g._vert(x1, y0, z1), b3 = g._vert(x0, y0, z1);
  final t0 = g._vert(x0 + ix, y1, z0 + iz), t1 = g._vert(x1 - ix, y1, z0 + iz);
  final t2 = g._vert(x1 - ix, y1, z1 - iz), t3 = g._vert(x0 + ix, y1, z1 - iz);
  g.quad(t0, t1, t2, t3, role); // 顶
  g.quad(b3, b2, b1, b0, role); // 底
  g.quad(b0, b1, t1, t0, role); // -z
  g.quad(b2, b3, t3, t2, role); // +z
  g.quad(b1, b2, t2, t1, role); // +x
  g.quad(b3, b0, t0, t3, role); // -x
}

/// 木棕：取草坪/花境色板里的木棕档（0xFF8B6F4E），没有则用常量。
int _woodColor() {
  for (final c in [gardenPaletteOf(GardenItemType.flowerBed), gardenPaletteOf(GardenItemType.lawn)]) {
    for (final v in c) {
      if (v == 0xFF8B6F4E) return v;
    }
  }
  return 0xFF8B6F4E;
}

double _safeMm(double? v, double fallback) {
  if (v == null || !v.isFinite || v <= 0) return fallback;
  return clampGardenDim(v);
}
