/// 庭院 v2 · 6 件参数化低模（**纯 Dart**，不 import Flutter）。
///
/// 几何思路沿用 v0.2.0-P2 的 garden_mesh_builder（盒/柱/球累加器 + role 分组），
/// 但输出改成**静态** `JJ_EXT_MODELS` 条目：尺寸由条目 w/d/h 声明，viewer 的
/// extGeometry 按三轴 fit，用户改尺寸时再按实例缩放（既有机制，不改）。
///
/// 与 P2 的两处差异（都是为了照片贴图）：
///   · 贴图 role 的面额外带 UV（顶面平面 / 树冠球面 / 花境种植面）；
///     非贴图面不写 vt，viewer 侧缺 uv 的材质自然回退色块。
///   · 新增水池 / 园路 / 遮阳伞三件纯色低模（不做贴图）。
///
/// 单位：条目 w/d/h 为**米**（同 JJ_MODELS）；OBJ 顶点也是米。
/// 贴图 role：草坪 `slab` / 花境 `bed` / 树木 `crown`。
/// 其余 role 只吃 mc 色块。
library;

import 'dart:math' as math;

/// 六件庭院模型的 id（与 models_ext.js / ModelSpec.modelId 同字）。
class CourtyardModels {
  const CourtyardModels._();

  static const String pool = 'm_garden_pool';
  static const String lawn = 'm_garden_lawn';
  static const String path = 'm_garden_path';
  static const String umbrella = 'm_garden_umbrella';
  static const String flowerBed = 'm_garden_flowerbed';
  static const String tree = 'm_garden_tree';

  /// 六件（顺序 = 菜单顺序）。
  static const List<String> all = [
    pool,
    lawn,
    path,
    umbrella,
    flowerBed,
    tree,
  ];

  /// 支持照片贴图的件 → 贴图 role（viewer 侧按 uv 自动命中，Dart 侧只做 UI 判定）。
  static const Map<String, String> texRoles = {
    lawn: 'slab',
    flowerBed: 'bed',
    tree: 'crown',
  };

  static bool isTexModel(String? modelId) =>
      modelId != null && texRoles.containsKey(modelId);

  static String? texRoleOf(String? modelId) =>
      modelId == null ? null : texRoles[modelId];
}

/// 一件低模的三角形（米，已展开）+ role。
class _Tri {
  final int a, b, c;
  final String role;
  const _Tri(this.a, this.b, this.c, this.role);
}

/// 几何累加器：顶点池（xyz 连续）+ 每顶点可选 UV + 三角形。
class _Geo {
  final List<double> v = [];
  final List<List<double>?> _uvPairs = []; // 与顶点一一对应；null = 无 UV
  final List<_Tri> f = [];

  int _vert(double x, double y, double z, [double? u, double? vv]) {
    v.add(x);
    v.add(y);
    v.add(z);
    _uvPairs.add((u == null || vv == null) ? null : [u, vv]);
    return v.length ~/ 3 - 1;
  }

  void tri(int a, int b, int c, String role) => f.add(_Tri(a, b, c, role));

  void quad(int a, int b, int c, int d, String role) {
    tri(a, b, c, role);
    tri(a, c, d, role);
  }

  /// 轴对齐盒（中心 cx,cy,cz；尺寸 sx,sy,sz）。无 UV。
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
    quad(p000, p100, p101, p001, role); // -z
    quad(p111, p110, p010, p011, role); // +z
    quad(p110, p100, p101, p111, role); // +x
    quad(p001, p011, p010, p000, role); // -x
  }

  /// 水平矩形（法线 +y），四顶点带 0..1 UV。用于草坪顶面/花境种植面。
  /// [insetU]/[insetV] 可把 UV 缩到中间（照片四周留白观感更好）。
  void planeY(double y, double l, double w, String role,
      {double insetU = 0.0, double insetV = 0.0}) {
    final x0 = -l / 2, x1 = l / 2, z0 = -w / 2, z1 = w / 2;
    final a = _vert(x0, y, z0, insetU, insetV);
    final b = _vert(x1, y, z0, 1 - insetU, insetV);
    final c = _vert(x1, y, z1, 1 - insetU, 1 - insetV);
    final d = _vert(x0, y, z1, insetU, 1 - insetV);
    // 俯视逆时针（+y 法线）
    quad(a, d, c, b, role);
  }

  /// 竖直圆柱/圆锥（y 从 y0 到 y1）。uv=true 时侧面带环形 UV。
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
    bool uv = false,
  }) {
    final bottom = <int>[];
    final top = <int>[];
    for (var i = 0; i < seg; i++) {
      final a = 2 * math.pi * i / seg;
      final u = i / seg;
      bottom.add(_vert(cx + r0 * math.cos(a), y0, cz + r0 * math.sin(a),
          uv ? u : null, uv ? 0.0 : null));
      if (r1 > 1e-6) {
        top.add(_vert(cx + r1 * math.cos(a), y1, cz + r1 * math.sin(a),
            uv ? u : null, uv ? 1.0 : null));
      }
    }
    if (r1 <= 1e-6) {
      final apex = _vert(cx, y1, cz, uv ? 0.5 : null, uv ? 0.98 : null);
      for (var i = 0; i < seg; i++) {
        final j = (i + 1) % seg;
        tri(bottom[i], bottom[j], apex, role);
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

  /// 球（UV 分段的经纬球）；uv=true 时整球带 UV（照片贴树冠）。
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
    bool uv = false,
  }) {
    final rings = <List<int>>[];
    for (var i = 0; i <= lat; i++) {
      final phi = math.pi * i / lat; // 0..π
      final ring = <int>[];
      for (var j = 0; j <= lon; j++) {
        final theta = 2 * math.pi * j / lon;
        var rr = r;
        if (noise > 0) rr *= 1 + noise * math.sin(3 * theta + 2 * phi);
        ring.add(_vert(
          cx + rr * math.sin(phi) * math.cos(theta),
          cy + rr * math.cos(phi) * scaleY,
          cz + rr * math.sin(phi) * math.sin(theta),
          uv ? j / lon : null,
          uv ? i / lat : null,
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

  List<List<double>?> get uvPairs => _uvPairs;

  String _f(double x) {
    final s = x.toStringAsFixed(4);
    return s == '-0.0000' ? '0.0000' : s;
  }

  /// OBJ 文本：`o` + `v` + 有 UV 的顶点 `vt` + 按 role 分组的 `usemtl`/`f`。
  /// 带 UV 的顶点才进 vt 表，面按 `a/ua` 引用；缺 UV 的面写纯 `f a b c`。
  String objText(String objName) {
    final b = StringBuffer()..writeln('o $objName');
    for (var i = 0; i < v.length; i += 3) {
      b
        ..write('v ')
        ..write(_f(v[i]))
        ..write(' ')
        ..write(_f(v[i + 1]))
        ..write(' ')
        ..writeln(_f(v[i + 2]));
    }
    final vtOf = <int>[]; // 顶点 → vt 序号（1-based，0 = 无）
    var vtCount = 0;
    for (var i = 0; i < _uvPairs.length; i++) {
      final p = _uvPairs[i];
      if (p == null) {
        vtOf.add(0);
      } else {
        vtCount++;
        vtOf.add(vtCount);
        b
          ..write('vt ')
          ..write(_f(p[0]))
          ..write(' ')
          ..writeln(_f(p[1]));
      }
    }
    String? cur;
    for (final t in f) {
      if (t.role != cur) {
        cur = t.role;
        b.writeln('usemtl $cur');
      }
      final hasUv = vtOf[t.a] != 0 && vtOf[t.b] != 0 && vtOf[t.c] != 0;
      b.write('f ');
      if (hasUv) {
        b
          ..write('${t.a + 1}/${vtOf[t.a]} ')
          ..write('${t.b + 1}/${vtOf[t.b]} ')
          ..writeln('${t.c + 1}/${vtOf[t.c]}');
      } else {
        b
          ..write('${t.a + 1} ')
          ..write('${t.b + 1} ')
          ..writeln('${t.c + 1}');
      }
    }
    return b.toString();
  }
}

/// 一棵/一件庭院低模的完整数据。
class CourtyardModel {
  final String id;
  final String nameZh;
  final String nameEn;
  final double wM, dM, hM;
  final int primaryColor;
  final Map<String, String> roleColors; // role → '0xRRGGBB'
  final String objText;
  final List<String> uvRoles; // 实际带 UV 的 role

  const CourtyardModel({
    required this.id,
    required this.nameZh,
    required this.nameEn,
    required this.wM,
    required this.dM,
    required this.hM,
    required this.primaryColor,
    required this.roleColors,
    required this.objText,
    required this.uvRoles,
  });

  int get vertexCount => _countLines(objText, 'v ');
  int get triangleCount => _countLines(objText, 'f ');
  int get uvCount => _countLines(objText, 'vt ');

  /// 与 `JJ_MODELS`/`JJ_EXT_MODELS` 同 key 集（10 键，不多不少）。
  Map<String, dynamic> toJson() => {
        'n': nameZh,
        'n_en': nameEn,
        'cat': '庭院',
        'cat_en': 'Courtyard',
        'w': _r(wM),
        'd': _r(dM),
        'h': _r(hM),
        'c': primaryColor,
        'o': objText,
        'mc': roleColors,
      };

  static double _r(double x) => double.parse(x.toStringAsFixed(4));

  static int _countLines(String s, String prefix) {
    var n = 0;
    for (final line in s.split('\n')) {
      if (line.startsWith(prefix)) n++;
    }
    return n;
  }
}

/// 默认尺寸（mm）：宽×深×高。与 model_items.dart 的 spec 同源。
const Map<String, (int, int, int)> courtyardDefaultMm = {
  CourtyardModels.pool: (3000, 2000, 300),
  CourtyardModels.lawn: (3000, 2000, 60),
  CourtyardModels.path: (1200, 600, 30),
  CourtyardModels.umbrella: (2500, 2500, 2600),
  CourtyardModels.flowerBed: (2000, 800, 450),
  CourtyardModels.tree: (2000, 2000, 3500),
};

const Map<String, String> courtyardNameZh = {
  CourtyardModels.pool: '水池',
  CourtyardModels.lawn: '草坪',
  CourtyardModels.path: '园路',
  CourtyardModels.umbrella: '遮阳伞',
  CourtyardModels.flowerBed: '花境',
  CourtyardModels.tree: '庭院树（照片）',
};

const Map<String, String> courtyardNameEn = {
  CourtyardModels.pool: 'Garden pool',
  CourtyardModels.lawn: 'Garden lawn',
  CourtyardModels.path: 'Garden path',
  CourtyardModels.umbrella: 'Garden umbrella',
  CourtyardModels.flowerBed: 'Flower bed',
  CourtyardModels.tree: 'Garden tree (photo)',
};

/// 生成一件（默认尺寸，米制）。
CourtyardModel buildCourtyardModel(String id) {
  final dims = courtyardDefaultMm[id];
  if (dims == null) throw ArgumentError('未知庭院模型: $id');
  final l = dims.$1 / 1000.0, w = dims.$2 / 1000.0, h = dims.$3 / 1000.0;
  final geo = _Geo();
  final colors = <String, String>{};
  final uvRoles = <String>[];

  switch (id) {
    case CourtyardModels.pool:
      _buildPool(geo, l, w, h, colors);
    case CourtyardModels.lawn:
      _buildLawn(geo, l, w, h, colors);
      uvRoles.add('slab');
    case CourtyardModels.path:
      _buildPath(geo, l, w, h, colors);
    case CourtyardModels.umbrella:
      _buildUmbrella(geo, l, w, h, colors);
    case CourtyardModels.flowerBed:
      _buildFlowerBed(geo, l, w, h, colors);
      uvRoles.add('bed');
    case CourtyardModels.tree:
      _buildTree(geo, l, w, h, colors);
      uvRoles.add('crown');
    default:
      throw ArgumentError('未知庭院模型: $id');
  }

  final primaryRole = CourtyardModels.texRoles[id];
  final primary = int.parse(
      (colors[primaryRole] ?? colors.values.first).substring(2),
      radix: 16);
  return CourtyardModel(
    id: id,
    nameZh: courtyardNameZh[id]!,
    nameEn: courtyardNameEn[id]!,
    wM: l,
    dM: w,
    hM: h,
    primaryColor: primary,
    roleColors: colors,
    objText: geo.objText('garden_${id.replaceFirst('m_garden_', '')}'),
    uvRoles: uvRoles,
  );
}

/// 全部六件。
List<CourtyardModel> buildAllCourtyardModels() =>
    [for (final id in CourtyardModels.all) buildCourtyardModel(id)];

String _hex(int argb) {
  final rgb = argb & 0xFFFFFF;
  return '0x${rgb.toRadixString(16).toUpperCase().padLeft(6, '0')}';
}

// ---------------------------------------------------------------------------
// 六件几何
// ---------------------------------------------------------------------------

/// 水池：石质边框 + 内嵌水面（水面略低于框顶，避免同面 z-fight）。
void _buildPool(_Geo g, double l, double w, double h, Map<String, String> c) {
  final rimT = math.min(0.12, math.min(l, w) * 0.06);
  final water = h * 0.62;
  g.box(0, h / 2, -w / 2 + rimT / 2, l, h, rimT, 'rim');
  g.box(0, h / 2, w / 2 - rimT / 2, l, h, rimT, 'rim');
  g.box(-l / 2 + rimT / 2, h / 2, 0, rimT, h, w - 2 * rimT, 'rim');
  g.box(l / 2 - rimT / 2, h / 2, 0, rimT, h, w - 2 * rimT, 'rim');
  // 水面：一块水平面（水深 = h - water，低于框顶 38%）
  final iw = w - 2 * rimT, il = l - 2 * rimT;
  final p0 = g._vert(-il / 2, water, -iw / 2);
  final p1 = g._vert(il / 2, water, -iw / 2);
  final p2 = g._vert(il / 2, water, iw / 2);
  final p3 = g._vert(-il / 2, water, iw / 2);
  g.quad(p0, p3, p2, p1, 'water');
  c['rim'] = _hex(0xFFB9B2A4);
  c['water'] = _hex(0xFF2F6F86);
}

/// 草坪：草皮顶面（贴图 role slab）+ 土层侧壁 + 四边压边条。
void _buildLawn(_Geo g, double l, double w, double h, Map<String, String> c) {
  final t = math.max(0.02, math.min(h, 0.08));
  // 土层主体（顶面被草皮面盖住，刻意下沉 1mm 防 z-fight）
  g.box(0, t / 2 - 0.001, 0, l, t - 0.001, w, 'soil');
  g.planeY(t, l * 0.995, w * 0.995, 'slab');
  final bw = math.max(0.02, math.min(0.06, math.min(l, w) * 0.04));
  // 压边条顶面与声明高度齐平（不突破 bbox，2D/3D 尺寸口径一致）
  final by = math.max(t, h) - 0.006;
  g.box(0, by, -w / 2 + bw / 2, l, 0.012, bw, 'edge');
  g.box(0, by, w / 2 - bw / 2, l, 0.012, bw, 'edge');
  g.box(-l / 2 + bw / 2, by, 0, bw, 0.012, w - 2 * bw, 'edge');
  g.box(l / 2 - bw / 2, by, 0, bw, 0.012, w - 2 * bw, 'edge');
  c['slab'] = _hex(0xFF5E8C4A);
  c['soil'] = _hex(0xFF6B5A3E);
  c['edge'] = _hex(0xFF8C8A7A);
}

/// 园路：三块错缝石板 + 细缝（纯色块）。
void _buildPath(_Geo g, double l, double w, double h, Map<String, String> c) {
  final t = math.max(0.01, math.min(h, 0.05));
  const n = 3;
  final gap = math.min(0.02, l * 0.02);
  final sw = (l - gap * (n - 1)) / n;
  for (var i = 0; i < n; i++) {
    final x = -l / 2 + sw / 2 + i * (sw + gap);
    // 每块石板厚薄/长宽略有差异，低模也有铺装感
    final dz = (i.isEven ? 1.0 : 0.94);
    g.box(x, t / 2, 0, sw, t, w * dz, 'stone');
    // 细缝顶面与 h 齐平（不抬 bbox）
    g.box(x, h - 0.002, 0, sw * 0.92, 0.004, w * dz * 0.9, 'joint');
  }
  c['stone'] = _hex(0xFFA8A29A);
  c['joint'] = _hex(0xFF7C7870);
}

/// 遮阳伞：底座 + 伞杆 + 圆锥伞面 + 顶针。
void _buildUmbrella(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final cr = math.min(l, w) / 2;
  final baseR = math.max(0.12, cr * 0.22);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0, y1: 0.06,
    r0: baseR, r1: baseR * 0.86, seg: 10, role: 'base',
  );
  final poleR = math.max(0.02, cr * 0.035);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0.06, y1: h * 0.86,
    r0: poleR, r1: poleR, seg: 8, role: 'pole',
    capBottom: false, capTop: false,
  );
  // 伞面：从 h*0.80 张到 h（外沿半径 = 目标半径，略下垂用两段）
  final skirtY = h * 0.80;
  final rimR = cr; // 伞面外沿 = 声明半径（bbox 与 w/d 严格一致）
  final ringN = 12;
  final rim = <int>[];
  for (var i = 0; i < ringN; i++) {
    final a = 2 * math.pi * i / ringN;
    rim.add(g._vert(rimR * math.cos(a), skirtY, rimR * math.sin(a)));
  }
  final apex = g._vert(0, h, 0);
  for (var i = 0; i < ringN; i++) {
    g.tri(rim[i], rim[(i + 1) % ringN], apex, 'canopy');
  }
  // 内圈收口（让伞面不是纯平面锥，有一点厚度轮廓）
  final innerR = rimR * 0.42;
  final inner = <int>[];
  for (var i = 0; i < ringN; i++) {
    final a = 2 * math.pi * i / ringN;
    inner.add(g._vert(innerR * math.cos(a), h * 0.93, innerR * math.sin(a)));
  }
  for (var i = 0; i < ringN; i++) {
    final j = (i + 1) % ringN;
    g.quad(rim[i], rim[j], inner[j], inner[i], 'canopy');
  }
  c['canopy'] = _hex(0xFFE8E2D6);
  c['pole'] = _hex(0xFF8B7355);
  c['base'] = _hex(0xFF6E6B66);
}

/// 花境：木框 + 种植面（贴图 role bed，略高于框）+ 花点。
void _buildFlowerBed(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final fh = math.max(0.08, h * 0.72);
  final ft = math.min(0.08, math.min(l, w) * 0.05);
  // 四条木框边（中间是种植土，留出顶面给贴图面）
  g.box(0, fh / 2, -w / 2 + ft / 2, l, fh, ft, 'frame');
  g.box(0, fh / 2, w / 2 - ft / 2, l, fh, ft, 'frame');
  g.box(-l / 2 + ft / 2, fh / 2, 0, ft, fh, w - 2 * ft, 'frame');
  g.box(l / 2 - ft / 2, fh / 2, 0, ft, fh, w - 2 * ft, 'frame');
  g.planeY(fh - 0.006, l - 2 * ft, w - 2 * ft, 'bed');
  // 五颗花点（贴图后仍保留，做体积提示）
  final dotR = math.max(0.02, math.min(0.09, math.min(l, w) * 0.09));
  const n = 5;
  for (var i = 0; i < n; i++) {
    final t = i / (n - 1);
    g.sphere(
      cx: (t - 0.5) * (l - 2 * ft) * 0.7,
      cy: math.max(fh, h - dotR),
      cz: (i.isEven ? -1 : 1) * (w - 2 * ft) * 0.16,
      r: dotR,
      lat: 3,
      lon: 4,
      role: 'dot',
    );
  }
  c['frame'] = _hex(0xFF8B6F4E);
  c['bed'] = _hex(0xFF7A5C3E);
  c['dot'] = _hex(0xFFC46A8A);
}

/// 树：树干（8 边柱）+ 球冠（贴图 role crown）。
void _buildTree(_Geo g, double l, double w, double h, Map<String, String> c) {
  final trunkH = math.max(0.2, h * 0.42);
  final trunkR = math.max(0.03, math.min(l, w) * 0.08);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0, y1: trunkH,
    r0: trunkR * 1.15, r1: trunkR * 0.85,
    seg: 8, role: 'trunk', capBottom: true, capTop: false,
  );
  final crownR = math.max(0.1, math.min(l, w) / 2);
  // 冠顶严格 = 声明高度：中心 = h - 半高，底部 = 树干顶
  final scaleY = ((h - trunkH) / (2 * crownR)).clamp(0.6, 1.8);
  final crownY = h - crownR * scaleY;
  g.sphere(
    cx: 0, cy: crownY, cz: 0, r: crownR,
    // lon=12：让 θ=90° 落在采样点上，z 向直径也到 2r（lon=10 时 z 只有 0.951d）
    lat: 6, lon: 12, role: 'crown',
    scaleY: scaleY,
    uv: true,
  );
  c['crown'] = _hex(0xFF4A7A3C);
  c['trunk'] = _hex(0xFF6B4F36);
}
