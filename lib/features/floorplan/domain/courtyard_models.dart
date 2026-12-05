/// 庭院 v2 · 11 件参数化低模（**纯 Dart**，不 import Flutter）。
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
/// v0.2.3 增两件欧式水景（水墙喷泉 / 罗马弧形石盆）：多个 role 同时带 UV
/// （water / wall / basin / pockmark），viewer 的 setItemTex 会刷到**所有**
/// hasUV 材质上；`texRoles` 只记录主 role（UI 判定 + texRoleOf）。
///
/// 单位：条目 w/d/h 为**米**（同 JJ_MODELS）；OBJ 顶点也是米。
/// 贴图 role：草坪 `slab` / 花境 `bed` / 树木 `crown` / 水景 `water`。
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

  // v0.2.2：三件树木/灌木低模（id 前缀 m_courtyard_，与 v0.1.36 的 CC0 素材同前缀；
  // 模型仍由本文件的生成器产出、写进 models_ext.js，不进 v0.1.36 的素材表）。
  static const String shrubBall = 'm_courtyard_shrubball';
  static const String multiBall = 'm_courtyard_multiball';
  static const String maple = 'm_courtyard_maple';

  // v0.2.3：两件欧式水景（水墙喷泉 / 罗马弧形石盆）。多 role 全 UV 进拍照贴图集。
  static const String fountainWall = 'm_courtyard_fountainwall';
  static const String romanBasin = 'm_courtyard_romanbasin';

  // v0.2.4：红枫盆景（日式枯山水摆景，纯色块不进拍照白名单；特别件面数放宽）。
  static const String momiji = 'm_courtyard_momiji';

  /// 十二件（顺序 = 菜单顺序；v0.2.2 +3 件接在六件之后，v0.2.3 +2 件、v0.2.4 +1 件接在末尾）。
  static const List<String> all = [
    pool,
    lawn,
    path,
    umbrella,
    flowerBed,
    tree,
    shrubBall,
    multiBall,
    maple,
    fountainWall,
    romanBasin,
    momiji,
  ];

  /// 支持照片贴图的件 → 主贴图 role（viewer 侧按 uv 自动命中**所有** UV 材质，
  /// Dart 侧只做 UI 判定；水景件的 wall/basin/pockmark 等 role 也带 UV）。
  static const Map<String, String> texRoles = {
    lawn: 'slab',
    flowerBed: 'bed',
    tree: 'crown',
    shrubBall: 'crown',
    multiBall: 'crown',
    maple: 'crown',
    fountainWall: 'water',
    romanBasin: 'water',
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
  ///
  /// [startAngle]/[sweep]（弧度，绕 +y 轴）是 v0.2.3 新增的弧形扫掠窗口：
  /// 默认 `0 / 2π` 走**整圈**老代码路径，顶点顺序与坐标逐字节不变；
  /// `sweep < 2π` 时首尾不闭合（环上 seg+1 个点），端盖退化为扇形。
  /// 返回 `(底环, 顶环)` 顶点下标，调用方可复用环点拼盆沿/环带；旧调用可忽略。
  (List<int>, List<int>) cylinderY({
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
    double startAngle = 0.0,
    double sweep = 2 * math.pi,
  }) {
    final full = sweep >= 2 * math.pi - 1e-9;
    final n = full ? seg : seg + 1;
    final bottom = <int>[];
    final top = <int>[];
    for (var i = 0; i < n; i++) {
      final a = full ? 2 * math.pi * i / seg : startAngle + sweep * i / seg;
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
        final j = full ? (i + 1) % seg : i + 1;
        tri(bottom[i], bottom[j], apex, role);
      }
    } else {
      for (var i = 0; i < seg; i++) {
        final j = full ? (i + 1) % seg : i + 1;
        quad(bottom[i], bottom[j], top[j], top[i], role);
      }
    }
    if (capBottom && r0 > 1e-6) {
      final c = _vert(cx, y0, cz);
      for (var i = 0; i < seg; i++) {
        final j = full ? (i + 1) % seg : i + 1;
        tri(bottom[j], bottom[i], c, role);
      }
    }
    if (capTop && r1 > 1e-6) {
      final c = _vert(cx, y1, cz);
      for (var i = 0; i < seg; i++) {
        final j = full ? (i + 1) % seg : i + 1;
        tri(top[i], top[j], c, role);
      }
    }
    return (bottom, top);
  }

  /// 水平扇形水面（法线 +y）。圆心 ([cx],[cz])、半径 [r]，角度窗口
  /// [startAngle]..[startAngle]+[sweep]（x=r·cos、z=r·sin）。
  /// 顶点 = 弧上 seg+1 点 + 圆心；UV 为平面映射（u/v 覆盖 2r 外接方框）。
  void planeYArc({
    required double cx,
    required double cz,
    required double y,
    required double r,
    required double startAngle,
    required double sweep,
    required int seg,
    required String role,
    bool uv = true,
  }) {
    final c0 = _vert(cx, y, cz, uv ? 0.5 : null, uv ? 0.5 : null);
    final rim = <int>[];
    for (var i = 0; i <= seg; i++) {
      final a = startAngle + sweep * i / seg;
      final x = cx + r * math.cos(a);
      final z = cz + r * math.sin(a);
      rim.add(_vert(x, y, z, uv ? 0.5 + (x - cx) / (2 * r) : null,
          uv ? 0.5 + (z - cz) / (2 * r) : null));
    }
    for (var i = 0; i < seg; i++) {
      tri(c0, rim[i + 1], rim[i], role); // 俯视逆时针 → +y 法线
    }
  }

  /// 半球穹顶（开口朝下，落底环半径 [r]）。[scaleZ] 把半球底压成椭圆，
  /// 用于贴在窄墙厚上（墙 300 厚时 dome 的 z 半径只能 150）。
  ///
  /// [flipWinding]（v0.2.4 新增，默认 false = 老路径逐字节不变）把三角/四边形的
  /// 顶点序反过来。用途：2D 俯视剪影（tool/silhouette_gen.py）的栅格只填
  /// **俯视投影为 CCW** 的面，而 domeY 的原生绕向在俯视下是 CW，整块丘体在剪影里
  /// 会被当成背面漏掉（红枫盆景的苔藓小岛就是俯视轮廓主体）。viewer 用
  /// DoubleSide + 背面法线翻转，3D 观感不受绕向影响。
  void domeY({
    required double cx,
    required double baseY,
    required double cz,
    required double r,
    required int lat,
    required int lon,
    required String role,
    double scaleY = 1.0,
    double scaleZ = 1.0,
    bool uv = false,
    bool flipWinding = false,
  }) {
    final rings = <List<int>>[];
    for (var i = 0; i <= lat; i++) {
      final phi = (math.pi / 2) * i / lat;
      final ring = <int>[];
      for (var j = 0; j <= lon; j++) {
        final theta = 2 * math.pi * j / lon;
        ring.add(_vert(
          cx + r * math.sin(phi) * math.cos(theta),
          baseY + r * math.cos(phi) * scaleY,
          cz + r * math.sin(phi) * math.sin(theta) * scaleZ,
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
        if (flipWinding) {
          if (i == 0) {
            tri(a, d, c, role);
          } else {
            quad(a, d, c, b, role);
          }
        } else if (i == 0) {
          tri(a, c, d, role);
        } else {
          quad(a, b, c, d, role);
        }
      }
    }
  }

  /// 轴对齐盒（同 [box]），但六个面各自带 0..1 UV（每面铺一张照片）。
  /// 顶点 24：盒角点被三个面共用，无法同时满足三面 UV，故每面 4 个独立顶点。
  /// 照片贴图管线要求 role 内**所有**面都有 vt（viewer 的 groupHasUv 是全组与），
  /// 所以石墙/盆壁这类要贴图的实心件走这个而不能走 [box]。
  void boxUv(double cx, double cy, double cz, double sx, double sy, double sz,
      String role) {
    final x0 = cx - sx / 2, x1 = cx + sx / 2;
    final y0 = cy - sy / 2, y1 = cy + sy / 2;
    final z0 = cz - sz / 2, z1 = cz + sz / 2;
    void face(double ax, double ay, double az, double bx, double by, double bz,
        double cx2, double cy2, double cz2, double dx, double dy, double dz) {
      final p0 = _vert(ax, ay, az, 0.0, 0.0);
      final p1 = _vert(bx, by, bz, 1.0, 0.0);
      final p2 = _vert(cx2, cy2, cz2, 1.0, 1.0);
      final p3 = _vert(dx, dy, dz, 0.0, 1.0);
      quad(p0, p1, p2, p3, role);
    }

    face(x0, y1, z0, x1, y1, z0, x1, y1, z1, x0, y1, z1); // 顶
    face(x0, y0, z1, x1, y0, z1, x1, y0, z0, x0, y0, z0); // 底
    face(x0, y0, z0, x1, y0, z0, x1, y1, z0, x0, y1, z0); // -z
    face(x1, y0, z1, x0, y0, z1, x0, y1, z1, x1, y1, z1); // +z
    face(x1, y0, z0, x1, y0, z1, x1, y1, z1, x1, y1, z0); // +x
    face(x0, y0, z1, x0, y0, z0, x0, y1, z0, x0, y1, z1); // -x
  }

  /// 斜置圆柱（基部 [x0],[y0],[z0] → 顶端 [x1],[y1],[z1]）。
  ///
  /// 底环**水平**（y 恒为 y0，绕基部竖轴），顶环垂直于轴线 → 斜杆落地的
  /// 最低点精确等于 y0（bbox 高度不因倾角多出 r·sinθ 的零头）。
  /// 顶点数 = seg×2 + 端盖圆心。
  void cylinderAxis({
    required double x0,
    required double y0,
    required double z0,
    required double x1,
    required double y1,
    required double z1,
    required double r0,
    required double r1,
    required int seg,
    required String role,
    bool capBottom = true,
    bool capTop = true,
  }) {
    final dx = x1 - x0, dy = y1 - y0, dz = z1 - z0;
    final len = math.sqrt(dx * dx + dy * dy + dz * dz);
    final ax = dx / len, ay = dy / len, az = dz / len;
    // 正交基：轴线几乎平行 z 时换 x 轴做参考，避免叉积退化为零向量
    final rz = az.abs() > 0.9 ? 0.0 : 1.0;
    final rx = az.abs() > 0.9 ? 1.0 : 0.0;
    // e1 = normalize(axis × ref)，ref = (rx, 0, rz)
    var e1x = ay * rz;
    var e1y = az * rx - ax * rz;
    var e1z = -ay * rx;
    final n1 = math.sqrt(e1x * e1x + e1y * e1y + e1z * e1z);
    e1x /= n1;
    e1y /= n1;
    e1z /= n1;
    final e2x = ay * e1z - az * e1y;
    final e2y = az * e1x - ax * e1z;
    final e2z = ax * e1y - ay * e1x;
    final bottom = <int>[];
    final top = <int>[];
    for (var i = 0; i < seg; i++) {
      final a = 2 * math.pi * i / seg;
      final ca = math.cos(a), sa = math.sin(a);
      bottom.add(_vert(x0 + r0 * ca, y0, z0 + r0 * sa));
      top.add(_vert(x1 + r1 * (ca * e1x + sa * e2x),
          y1 + r1 * (ca * e1y + sa * e2y),
          z1 + r1 * (ca * e1z + sa * e2z)));
    }
    for (var i = 0; i < seg; i++) {
      final j = (i + 1) % seg;
      quad(bottom[i], bottom[j], top[j], top[i], role);
    }
    if (capBottom && r0 > 1e-6) {
      final c = _vert(x0, y0, z0);
      for (var i = 0; i < seg; i++) {
        tri(bottom[(i + 1) % seg], bottom[i], c, role);
      }
    }
    if (capTop && r1 > 1e-6) {
      final c = _vert(x1, y1, z1);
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
  CourtyardModels.shrubBall: (800, 800, 1000),
  CourtyardModels.multiBall: (1000, 1000, 2600),
  CourtyardModels.maple: (2000, 2000, 4500),
  CourtyardModels.fountainWall: (5000, 1200, 3200),
  CourtyardModels.romanBasin: (4000, 2000, 1400),
  CourtyardModels.momiji: (1200, 1200, 1500),
};

const Map<String, String> courtyardNameZh = {
  CourtyardModels.pool: '水池',
  CourtyardModels.lawn: '草坪',
  CourtyardModels.path: '园路',
  CourtyardModels.umbrella: '遮阳伞',
  CourtyardModels.flowerBed: '花境',
  CourtyardModels.tree: '庭院树（照片）',
  CourtyardModels.shrubBall: '灌木球',
  CourtyardModels.multiBall: '多球造型',
  CourtyardModels.maple: '枫树',
  CourtyardModels.fountainWall: '水墙喷泉',
  CourtyardModels.romanBasin: '罗马石盆',
  CourtyardModels.momiji: '红枫盆景',
};

const Map<String, String> courtyardNameEn = {
  CourtyardModels.pool: 'Garden pool',
  CourtyardModels.lawn: 'Garden lawn',
  CourtyardModels.path: 'Garden path',
  CourtyardModels.umbrella: 'Garden umbrella',
  CourtyardModels.flowerBed: 'Flower bed',
  CourtyardModels.tree: 'Garden tree (photo)',
  CourtyardModels.shrubBall: 'Garden shrub ball',
  CourtyardModels.multiBall: 'Garden multi-ball tree',
  CourtyardModels.maple: 'Garden maple',
  CourtyardModels.fountainWall: 'Water Wall Fountain',
  CourtyardModels.romanBasin: 'Roman Stone Basin',
  CourtyardModels.momiji: 'Red Maple Bonsai',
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
    case CourtyardModels.shrubBall:
      _buildShrubBall(geo, l, w, h, colors);
      uvRoles.add('crown');
    case CourtyardModels.multiBall:
      _buildMultiBall(geo, l, w, h, colors);
      uvRoles.add('crown');
    case CourtyardModels.maple:
      _buildMaple(geo, l, w, h, colors);
      uvRoles.add('crown');
    case CourtyardModels.fountainWall:
      _buildFountainWall(geo, l, w, h, colors);
      uvRoles.addAll(['wall', 'basin', 'water']);
    case CourtyardModels.romanBasin:
      _buildRomanBasin(geo, l, w, h, colors);
      uvRoles.addAll(['wall', 'basin', 'pockmark', 'water']);
    case CourtyardModels.momiji:
      _buildMomiji(geo, l, w, h, colors);
      // 纯色块：无贴图 role（texRoles 不收录 → 拍照面板不出现）。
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
    objText: geo.objText(
        'garden_${id.replaceFirst(RegExp(r'^m_(garden|courtyard)_'), '')}'),
    uvRoles: uvRoles,
  );
}

/// 全部十二件。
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

/// 灌木球：细树干 + 单球冠（贴图 role crown，整球 UV）。
///
/// 球冠半径 = 声明宽/深的一半（x/z 极值精确落在采样点上），
/// 竖向 scaleY 由「冠底接树干顶、冠顶 = 声明高度」反推 → bbox 与 spec 严格一致。
void _buildShrubBall(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final trunkH = h * 0.40;
  final trunkR = math.max(0.02, math.min(l, w) * 0.05);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0, y1: trunkH,
    r0: trunkR * 1.1, r1: trunkR * 0.85,
    seg: 8, role: 'trunk', capBottom: true, capTop: false,
  );
  final crownR = math.min(l, w) / 2;
  final scaleY = (h - trunkH * 0.92) / (2 * crownR);
  g.sphere(
    cx: 0, cy: h - crownR * scaleY, cz: 0, r: crownR,
    lat: 6, lon: 12, role: 'crown',
    scaleY: scaleY, uv: true,
  );
  c['crown'] = _hex(0xFF4E8A45);
  c['trunk'] = _hex(0xFF6B4F36);
}

/// 多球造型（参考照片：细杆从基部斜立 + 4~5 个球形叶冠主要纵向错落）。
///
/// 2026-12 改版（v0.2.3 待定）：默认 1000×1000×2600（瘦高），五球 + 三杆：
///   · 四个球分别压住 ±x / ±z 的水平极值（俯视外包 = 1000×1000，轮廓近圆），
///     第五球为顶点球，顶面严格落 h；
///   · 球心高度 0.367h / 0.550h / 0.631h / 0.723h / (h−r)：低球在前下、
///     两球在 0.55~0.65h、最高球顶点，整体纵错落；
///   · 球径 550/490/490/470/540mm 错落（大 2 + 小 3）；
///   · 三根细杆（基部同一点，倾角 2°/8°/8°，60mm→36mm 收梢）；每球要么被
///     某根杆实体穿入，要么与已生根的相邻球实体重叠 → 无悬浮件；
///   · 全部球冠 UV（拍照贴图 role 不变），杆为纯色 trunk。
void _buildMultiBall(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final half = math.min(l, w) / 2;
  // 球：(x 系数, 高度系数, z 系数, 半径系数)；x/z/半径 ×half，高度 ×h。
  // 极值球的 x/z 系数 + 半径系数 = 1.0 → 精确顶到 ±half（bbox 0 偏差）。
  final balls = <(double, double, double, double)>[
    (-0.45, 0.367, 0.00, 0.55), // 低球，顶 -x：y=0.95m（0.37h），径 550
    (0.00, 0.550, -0.51, 0.49), // 中球，顶 -z：y=1.43m（0.55h），径 490
    (0.51, 0.631, 0.00, 0.49), // 中高球，顶 +x：y=1.64m，径 490
    (0.00, 0.723, 0.53, 0.47), // 高球，顶 +z：y=1.88m，径 470
    (0.04, 0.0, -0.02, 0.54), // 顶球：中心按 h−r 反算，径 540
  ];
  for (var i = 0; i < balls.length; i++) {
    final b = balls[i];
    final r = b.$4 * half;
    final cy = i == balls.length - 1 ? h - r : b.$2 * h;
    g.sphere(
      cx: b.$1 * half, cy: cy, cz: b.$3 * half, r: r,
      lat: 4, lon: 8, role: 'crown', uv: true,
    );
  }
  // 三根细杆：基部同一点（0,0)，微外撇 2°/8°/8°，杆顶插进球体内部。
  final stemR0 = half * 0.06, stemR1 = half * 0.036;
  final stems = <(double, double, double)>[
    (0.00, 0.904, -0.164), // 2°，偏 -z → 穿过中球与顶球
    (-0.296, 0.404, 0.00), // 8°，偏 -x → 穿过低球
    (0.478, 0.654, 0.00), // 8°，偏 +x → 穿过中高球
  ];
  for (final s in stems) {
    g.cylinderAxis(
      x0: 0, y0: 0, z0: 0,
      x1: s.$1 * half, y1: s.$2 * h, z1: s.$3 * half,
      r0: stemR0, r1: stemR1, seg: 6, role: 'trunk',
      capBottom: true, capTop: true,
    );
  }
  c['crown'] = _hex(0xFF5C8F4A);
  c['trunk'] = _hex(0xFF6B4F36);
}

/// 枫树：微收树干 + 4 层扁椭球叠成圆润伞冠（风格化，非写实叶簇）。
///
/// 默认色秋红档（crown）。最下层球冠半径 = 声明宽/深的一半，
/// 最上层球冠顶 = 声明高度；层间竖向半径互相重叠，不出现悬浮球。
void _buildMaple(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final trunkH = h * 0.556;
  final trunkR = math.max(0.03, math.min(l, w) * 0.075);
  g.cylinderY(
    cx: 0, cz: 0, y0: 0, y1: trunkH,
    r0: trunkR, r1: trunkR * 0.66, // 微收
    seg: 8, role: 'trunk', capBottom: true, capTop: false,
  );
  final cw = math.min(l, w) / 2; // 冠幅半径 = 声明半宽
  // (高度系数, 半径系数, 竖向压缩, x 偏移, z 偏移)；顶层的中心由「顶面 = h」反算。
  // 层厚重叠大、半径慢慢收（1.00→0.97→0.90→0.80）→ 一整团圆润宽冠，
  // 横向偏移 2~5cm 打破对称（不越 bbox：偏移量都留在半径余量内）。
  final layers = <(double, double, double, double, double)>[
    (0.6222, 1.00, 0.38, 0.00, 0.00), // 2.80m → 2.42..3.18
    (0.7067, 0.97, 0.40, 0.02, -0.01), // 3.18m → 2.79..3.57
    (0.8044, 0.90, 0.42, -0.04, 0.03), // 3.62m → 3.24..4.00
    (0.0, 0.80, 0.60, 0.05, -0.02), // 顶层顶面 = 4.50m → 4.02..4.50
  ];
  for (var i = 0; i < layers.length; i++) {
    final ly = layers[i];
    final r = ly.$2 * cw;
    final yRad = r * ly.$3;
    final cy = i == layers.length - 1 ? h - yRad : ly.$1 * h;
    g.sphere(
      cx: ly.$4 * cw, cy: cy, cz: ly.$5 * cw, r: r,
      lat: 4, lon: 8, role: 'crown',
      scaleY: ly.$3, uv: true,
    );
  }
  c['crown'] = _hex(0xFFC0392B); // 秋红档
  c['trunk'] = _hex(0xFF5E4632);
}

// ---------------------------------------------------------------------------
// v0.2.3 欧式水景两件
// ---------------------------------------------------------------------------

/// 竖直 UV 面板（法线朝 +z），四顶点 0..1 UV。用于墙面浮雕板/水幕。
void _uvPanel(_Geo g, double cx, double cy, double cz, double w, double hh,
    String role) {
  final x0 = cx - w / 2, x1 = cx + w / 2;
  final y0 = cy - hh / 2, y1 = cy + hh / 2;
  final a = g._vert(x0, y0, cz, 0.0, 0.0);
  final b = g._vert(x1, y0, cz, 1.0, 0.0);
  final c = g._vert(x1, y1, cz, 1.0, 1.0);
  final d = g._vert(x0, y1, cz, 0.0, 1.0);
  g.quad(a, b, c, d, role);
}

/// 半圆弧盆：外壁 + 内壁 + 盆沿 + 半圆水面，**全部面带 UV**（拍照贴图集）。
/// 圆心埋进后墙、弧端截断面落在墙体内 → 视觉上盆从墙里长出来，无悬空件。
void _arcBasin(
  _Geo g, {
  required double cx,
  required double cz,
  required double rOuter,
  required double rimT,
  required double y0,
  required double y1,
  required double startAngle,
  required double sweep,
  required int seg,
  required String role,
  required double waterY,
  required String waterRole,
}) {
  final rInner = rOuter - rimT;
  final (ob, ot) = g.cylinderY(
    cx: cx, cz: cz, y0: y0, y1: y1,
    r0: rOuter, r1: rOuter, seg: seg, role: role,
    capBottom: false, capTop: false, uv: true,
    startAngle: startAngle, sweep: sweep,
  );
  final (ib, it) = g.cylinderY(
    cx: cx, cz: cz, y0: y0, y1: y1,
    r0: rInner, r1: rInner, seg: seg, role: role,
    capBottom: false, capTop: false, uv: true,
    startAngle: startAngle, sweep: sweep,
  );
  // 弧两端的截断面（把内外壁连起来）
  for (final idx in [0, seg]) {
    g.quad(ob[idx], ot[idx], it[idx], ib[idx], role);
  }
  // 盆沿：独立顶点给径向 UV（直接用侧壁顶点会整圈 v=1 拉成条纹）
  final ro = <int>[];
  final ri = <int>[];
  for (var i = 0; i <= seg; i++) {
    final a = startAngle + sweep * i / seg;
    final ca = math.cos(a), sa = math.sin(a);
    ro.add(g._vert(cx + rOuter * ca, y1, cz + rOuter * sa, i / seg, 0.0));
    ri.add(g._vert(cx + rInner * ca, y1, cz + rInner * sa, i / seg, 1.0));
  }
  for (var i = 0; i < seg; i++) {
    g.quad(ro[i], ro[i + 1], ri[i + 1], ri[i], role);
  }
  g.planeYArc(
    cx: cx, cz: cz, y: waterY, r: rInner - 0.02,
    startAngle: startAngle, sweep: sweep, seg: seg, role: waterRole,
  );
}

/// 水墙喷泉（5000×1200×3200）：后水墙（中央阶梯拱龛）+ 前双层圆盆 + 角部小穹顶。
///
/// 布局（z ∈ [-w/2, w/2]）：
///   · 后墙厚 300，占 z 后部；中央 2.6m 高 3.2m（拱龛开口 1.6×2.2），两翼 2.6m；
///   · 拱龛 = 4 层向内递减的阶梯环（每层深 80mm）+ 最内深色面；
///   · 下层半圆盆 Ø2000、高 400，圆心埋进墙里 → 盆前沿精确 = z=+w/2（1200 深）；
///   · 上层半圆盆 Ø1200、高 700（叠在下层水面里），中柱从盆内升到 1.75m；
///   · 两翼顶各一个 300 厚小穹顶（椭圆底贴墙厚），落在 100 高基座上。
void _buildFountainWall(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final zBack = -w / 2;
  const wallT = 0.30;
  final zFront = zBack + wallT;
  final zMid = zBack + wallT / 2;
  final bayW = l * 0.52; // 中央墙宽 2600
  final openW = l * 0.32; // 拱龛开口 1600
  final openY0 = h * 0.11; // 0.352
  final openY1 = h * 0.80; // 2.56
  final wingH = h * 0.8125; // 2.60

  // 后墙：两翼（低）+ 中央拱龛两侧墩柱 + 顶部过梁
  final wingW = (l - bayW) / 2;
  for (final sx in [-1.0, 1.0]) {
    g.boxUv(sx * (bayW / 2 + wingW / 2), wingH / 2, zMid, wingW, wingH, wallT,
        'wall');
  }
  final pierW = (bayW - openW) / 2;
  for (final sx in [-1.0, 1.0]) {
    g.boxUv(sx * (openW / 2 + pierW / 2), h / 2, zMid, pierW, h, wallT, 'wall');
  }
  g.boxUv(0, (openY1 + h) / 2, zMid, openW, h - openY1, wallT, 'wall');

  // 中央阶梯拱龛：4 层环（洞口 → 内缩 3 次），最内环封成深色龛底
  final rings = <List<int>>[];
  for (var k = 0; k < 4; k++) {
    final hw = openW / 2 - 0.14 * k;
    final y0 = openY0 + 0.05 * k;
    final y1 = openY1 - 0.20 * k;
    final z = zFront - 0.08 * k;
    rings.add([
      g._vert(-hw, y0, z),
      g._vert(hw, y0, z),
      g._vert(hw, y1, z),
      g._vert(-hw, y1, z),
    ]);
  }
  for (var k = 0; k + 1 < rings.length; k++) {
    final a = rings[k], b = rings[k + 1];
    g.quad(a[0], a[1], b[1], b[0], 'niche'); // 下
    g.quad(a[1], a[2], b[2], b[1], 'niche'); // 右
    g.quad(a[2], a[3], b[3], b[2], 'niche'); // 上
    g.quad(a[3], a[0], b[0], b[3], 'niche'); // 左
  }
  g.quad(rings.last[0], rings.last[1], rings.last[2], rings.last[3], 'niche');

  // 后墙水幕（左右各一片，避开中央拱龛），贴墙 +4mm 防 z-fight
  final sheetY0 = h * 0.17;
  final sheetY1 = wingH - 0.06;
  final zSheet = zFront + 0.004;
  final sheetIn = openW / 2 + 0.06; // 0.86
  final sheetOut = l * 0.47; // 2.35（不越过墙边）
  _uvPanel(g, -(sheetIn + sheetOut) / 2, (sheetY0 + sheetY1) / 2, zSheet,
      sheetOut - sheetIn, sheetY1 - sheetY0, 'water');
  _uvPanel(g, (sheetIn + sheetOut) / 2, (sheetY0 + sheetY1) / 2, zSheet,
      sheetOut - sheetIn, sheetY1 - sheetY0, 'water');

  // 下层半圆盆 Ø2000 × 400，盆前沿 = bbox 深 1200
  final rLow = math.min(1.0, w - 0.2);
  final czB = w / 2 - rLow; // -0.4（埋在后墙里）
  _arcBasin(g,
      cx: 0, cz: czB, rOuter: rLow, rimT: 0.12, y0: 0, y1: 0.40,
      startAngle: 0, sweep: math.pi, seg: 10, role: 'basin',
      waterY: 0.33, waterRole: 'water');
  // 上层半圆盆 Ø1200 × 700（底面落地/沉在下层水面下，不悬空）
  _arcBasin(g,
      cx: 0, cz: czB, rOuter: 0.60, rimT: 0.10, y0: 0.0, y1: 0.72,
      startAngle: 0, sweep: math.pi, seg: 8, role: 'basin',
      waterY: 0.65, waterRole: 'water');
  // 中柱 + 柱顶小水钵：立在可见半圆盘的中心（半盆圆心埋在墙里 0.1m，
  // 视觉中心 ≈ 墙面前 0.25m 处），柱底落地 → 不悬空、不被墙吞掉。
  final czCol = czB + 0.35; // -0.05
  g.cylinderY(
    cx: 0, cz: czCol, y0: 0.0, y1: 1.75,
    r0: 0.10, r1: 0.07, seg: 8, role: 'stone',
    capBottom: false, capTop: true,
  );
  g.cylinderY(
    cx: 0, cz: czCol, y0: 1.75, y1: 1.83,
    r0: 0.19, r1: 0.16, seg: 8, role: 'stone',
  );

  // 角部小穹顶：基座 360×100×300（与墙同厚）+ 椭圆底半球
  for (final sx in [-1.0, 1.0]) {
    final dx = sx * (l / 2 - 0.5);
    g.box(dx, wingH + 0.05, zMid, 0.36, 0.10, wallT, 'stone');
    g.domeY(
      cx: dx, baseY: wingH + 0.10, cz: zMid, r: 0.18,
      lat: 2, lon: 8, role: 'finial', scaleZ: wallT / 0.36,
    );
  }

  c['wall'] = _hex(0xFFB9B2A4);
  c['basin'] = _hex(0xFFA8A296);
  c['water'] = _hex(0xFF3F7F9A); // 静态深蓝水面（设计锁定，不做水 shader）
  c['niche'] = _hex(0xFF2E2A26);
  c['stone'] = _hex(0xFFB3ACA0);
  c['finial'] = _hex(0xFF9E978A);
}

/// 罗马弧形石盆（4000×2000×1400）：直背墙（中央阶梯拱龛 + 两侧圆孔浮雕板）
/// + 半圆弧形盆 Ø4000（半径 2000 = 整个 bbox 深度）+ 半圆水面。
///
/// 布局（z ∈ [-w/2, w/2]）：背墙厚 300 贴 bbox 后沿，盆圆心就在墙背面上 →
/// 盆前沿精确 = z=+1000，弧端 (±2000, -1000) 与背墙两角相接（无悬空）。
/// 圆孔浮雕板是 UV 贴图面（role pockmark），不做几十个小孔几何。
void _buildRomanBasin(
    _Geo g, double l, double w, double h, Map<String, String> c) {
  final zBack = -w / 2;
  const wallT = 0.30;
  final zFront = zBack + wallT;
  final zMid = zBack + wallT / 2;
  final openW = l * 0.275; // 1100
  final openY0 = h * 0.18; // 0.252
  final openY1 = h * 0.75; // 1.05
  final pierW = (l - openW) / 2;

  for (final sx in [-1.0, 1.0]) {
    g.boxUv(sx * (openW / 2 + pierW / 2), h / 2, zMid, pierW, h, wallT, 'wall');
  }
  g.boxUv(0, (openY1 + h) / 2, zMid, openW, h - openY1, wallT, 'wall');
  // 顶部檐口（前后各凸 20mm，后沿不越 bbox）
  g.boxUv(0, h - 0.05, zMid + 0.02, l, 0.10, wallT + 0.04, 'wall');

  // 中央阶梯拱龛（4 层环 + 深色龛底）
  final rings = <List<int>>[];
  for (var k = 0; k < 4; k++) {
    final hw = openW / 2 - 0.12 * k;
    final y0 = openY0 + 0.04 * k;
    final y1 = openY1 - 0.12 * k;
    final z = zFront - 0.07 * k;
    rings.add([
      g._vert(-hw, y0, z),
      g._vert(hw, y0, z),
      g._vert(hw, y1, z),
      g._vert(-hw, y1, z),
    ]);
  }
  for (var k = 0; k + 1 < rings.length; k++) {
    final a = rings[k], b = rings[k + 1];
    g.quad(a[0], a[1], b[1], b[0], 'niche');
    g.quad(a[1], a[2], b[2], b[1], 'niche');
    g.quad(a[2], a[3], b[3], b[2], 'niche');
    g.quad(a[3], a[0], b[0], b[3], 'niche');
  }
  g.quad(rings.last[0], rings.last[1], rings.last[2], rings.last[3], 'niche');

  // 两侧圆孔浮雕板（UV 承担孔纹）+ 龛内一块小浮雕板
  for (final sx in [-1.0, 1.0]) {
    _uvPanel(g, sx * (openW / 2 + pierW / 2), 0.70, zFront + 0.004,
        pierW * 0.55, 0.90, 'pockmark');
  }
  _uvPanel(g, 0, 0.53, zFront - 0.21 + 0.004, 0.30, 0.30, 'pockmark');

  // 半圆弧盆：半径 2000（= 宽/2）覆盖整个 bbox 深度，圆心贴墙背面
  _arcBasin(g,
      cx: 0, cz: zBack, rOuter: l / 2, rimT: 0.14, y0: 0, y1: 0.80,
      startAngle: 0, sweep: math.pi, seg: 14, role: 'basin',
      waterY: 0.66, waterRole: 'water');

  c['wall'] = _hex(0xFF9A9A94); // 浅石灰档（设计锁定）
  c['basin'] = _hex(0xFF92928C);
  c['water'] = _hex(0xFF3F7F9A);
  c['niche'] = _hex(0xFF565650);
  c['pockmark'] = _hex(0xFF8E8E86);
}

// ---------------------------------------------------------------------------
// v0.2.4 红枫盆景（1200×1200×1500，纯色块特别件）
// ---------------------------------------------------------------------------

/// 苔藓小岛的三坨扁 dome：中心 (x, z)、水平半径 r、丘顶高度 apex（mm），
/// 以及 dome 的 (lat, lon) 分段。三个丘顶面取 max → 肾形小岛。
///
/// 这三个数同时是「落地基准」：石/配植/树基的 y 都由 [momijiMossTop] 反算，
/// 所以几何与苔藓顶面严格同源，不会出现悬浮件。
const List<(double, double, double, double, int, int)> momijiMounds = [
  (130, 70, 470, 130, 16, 16), // 主丘：+x 极值 600 / 苔藓最高 130
  (-140, -180, 420, 115, 14, 16), // 左前丘：-z 极值 -600
  (300, 380, 220, 95, 8, 12), // 前右小叶：+z 极值 600
];

/// 苔藓顶面高度（mm）：圆丘截面 `apex·√(1-(d/r)²)`，d 为到丘心的水平距离。
double momijiMossTop(double x, double z) {
  var best = 0.0;
  for (final m in momijiMounds) {
    final dx = x - m.$1, dz = z - m.$2;
    final d = math.sqrt(dx * dx + dz * dz);
    if (d >= m.$3) continue;
    final hh = m.$4 * math.sqrt(1 - (d / m.$3) * (d / m.$3));
    if (hh > best) best = hh;
  }
  return best;
}

/// 红枫盆景：S/之字绞干红枫（5 坨压扁云片）+ 苔藓小岛 + 灰石（尖石/叠板/碎石）
/// + 蕨与尖叶两簇配植。全部纯色块（无 UV），八件拍照白名单不变。
///
/// bbox 铁律（0.000mm）：极值全部落在原语的采样点上——
///   · 顶 = 顶坨球极（phi=0 → cy + r·0.55 = 1500）；
///   · 左右 = 左/右坨球赤道（lat 偶数 → phi=π/2 被采样，x = cx ± r）；
///   · 前后 = 苔藓丘底环（lon 被 4 整除 → theta=π/2 被采样，z = cz ± r）；
///   · 底 = 苔藓丘底环 y=0。
void _buildMomiji(_Geo g, double l, double w, double h, Map<String, String> c) {
  // mm → 米（l=宽/x、w=深/z、h=高/y；默认 1200/1200/1500 时系数恒为 1）
  double ax(double mm) => mm / 1200.0 * l;
  double ay(double mm) => mm / 1500.0 * h;
  double az(double mm) => mm / 1200.0 * w;
  final zs = w / l; // dome 的 z 向压缩（默认 1）

  // ---- 苔藓小岛（落 y=0，顶面 95~130）
  for (final m in momijiMounds) {
    g.domeY(
      cx: ax(m.$1), baseY: 0, cz: az(m.$2), r: ax(m.$3),
      lat: m.$5, lon: m.$6, role: 'moss',
      scaleY: m.$4 / m.$3, scaleZ: zs, flipWinding: true,
    );
  }

  // ---- 红枫主干：4 段 cylinderAxis 收梢串联成 S/之字（基部嵌进苔藓顶面）
  // 节点 (x, y, z) mm；基部 y=110 < 苔藓顶面 126 → 生根不悬空。
  const trunkPts = [
    (10.0, 110.0, 55.0),
    (72.0, 330.0, 45.0),
    (-28.0, 500.0, 30.0),
    (78.0, 780.0, 15.0),
    (40.0, 900.0, 5.0),
  ];
  const trunkR = [94.0, 82.0, 68.0, 54.0, 40.0];
  // 一段枝干：两端各外伸半个半径 → 折点处相邻两段互相咬住，不露断缝
  void seg(double x0, double y0, double z0, double x1, double y1, double z1,
      double r0, double r1, int n) {
    final dx = x1 - x0, dy = y1 - y0, dz = z1 - z0;
    final len = math.sqrt(dx * dx + dy * dy + dz * dz);
    final ux = dx / len, uy = dy / len, uz = dz / len;
    g.cylinderAxis(
      x0: ax(x0 - ux * r0 * 0.5),
      y0: ay(y0 - uy * r0 * 0.5),
      z0: az(z0 - uz * r0 * 0.5),
      x1: ax(x1 + ux * r1 * 0.5),
      y1: ay(y1 + uy * r1 * 0.5),
      z1: az(z1 + uz * r1 * 0.5),
      r0: ax(r0), r1: ax(r1), seg: n, role: 'trunk',
    );
  }
  for (var i = 0; i < 4; i++) {
    final a = trunkPts[i], b = trunkPts[i + 1];
    seg(a.$1, a.$2, a.$3, b.$1, b.$2, b.$3, trunkR[i], trunkR[i + 1], 8);
  }
  // 一级左长枝：分支点取主干折点 (-28, 500, 30) ≈ y=0.333h，往 -x **水平偏下**伸出，
  // 末端 (-430, 475, 60) 的 y 比分支点低 25mm（末端 y ≤ 分支点 y，绝不上挑），
  // 末端坐进最低云片（球心 y=460 = 5 坨云片最低，云片下沿 361mm 比枝端还低
  // 114mm → 读作「平伸 + 下垂垂冠」）。枝干露出段约 220mm，肉眼看得出是长枝。
  seg(-28, 500, 30, -430, 475, 60, 52, 28, 8);
  // 右上枝（挂中右云片）
  seg(78, 780, 15, 370, 1045, 35, 50, 26, 8);
  // 上探主梢（穿进顶坨云片）
  seg(40, 900, 5, 118, 1300, 0, 40, 24, 8);
  // 细枝（挂小填云片 -150,1100,-60）
  seg(70, 1090, 0, -155, 1100, -58, 20, 11, 6);

  // ---- 红叶云片 5 坨：压扁球（scaleY=0.55），全部被上述枝干实体穿透
  // (cx, cy, cz, r) mm；顶坨 cy 由「顶面 = 1500」反算。
  //
  // v0.2.4 定点修复：左长枝改水平/下垂后，「中左下垂」坨被移到 (cx=-420, cy=460)，
  // 它同时是**全部 5 坨里球心 y 最低**的一坨（= 末端云片），且 cx-r=-600mm
  // 正好落在 bbox 的 -x 边界轴上（铁律：-x 极值顶点精确落轴，0.000mm 偏差）。
  // 云片下沿 461-180×0.55=361mm 比左枝末端(475mm)还低 114mm → 垂冠读感。
  // 其余 4 坨（顶/中右/低中/小填）位置保持不变。
  const squash = 0.55;
  final crowns = <(double, double, double, double)>[
    (118, 1500 - 260 * squash, 0, 260), // 顶坨（头重）
    (370, 1045, 35, 230), // 中右
    (-420, 460, 60, 180), // 中左下垂（**最低云片**，左长枝末端所挂）
    (0, 640, 30, 210), // 低中（主干穿过）
    (-150, 1100, -60, 180), // 小填
  ];
  for (final cr in crowns) {
    g.sphere(
      cx: ax(cr.$1), cy: ay(cr.$2), cz: az(cr.$3), r: ax(cr.$4),
      lat: 6, lon: 12, role: 'crown', scaleY: squash,
    );
  }

  // ---- 尖石（左 -x，视觉重点）：两层六面锥叠成锥形石柱，高 ~300
  const cuspX = -330.0, cuspZ = -80.0;
  final cuspY = momijiMossTop(cuspX, cuspZ) - 8; // 埋进苔藓 8mm
  g.cylinderY(
    cx: ax(cuspX), cz: az(cuspZ), y0: ay(cuspY), y1: ay(cuspY + 175),
    r0: ax(68), r1: ax(42), seg: 6, role: 'cusp',
  );
  g.cylinderY(
    cx: ax(cuspX + 6), cz: az(cuspZ + 4), y0: ay(cuspY + 175),
    y1: ay(cuspY + 300), r0: ax(42), r1: ax(9), seg: 6, role: 'cusp',
  );

  // ---- 平叠板石 3 块（中前，薄 box 错位叠放，模拟汀步）
  // 三层错位叠成阶梯状汀步（上层架在下层上，向 +x/+z 逐层错开）
  const slabs = <(double, double, double, double, double)>[
    (150, 330, 300, 44, 190),
    (185, 380, 250, 38, 165),
    (215, 430, 205, 32, 140),
  ];
  var slabY = momijiMossTop(150, 330) - 4;
  for (final s in slabs) {
    g.box(ax(s.$1), ay(slabY + s.$4 / 2), az(s.$2), ax(s.$3), ay(s.$4),
        az(s.$5), 'slab');
    slabY += s.$4;
  }

  // ---- 碎石 2 块（苔藓边缘，低细分球 + 轻微 noise）
  const rubble = <(double, double, double)>[
    (-380, -60, 72),
    (330, -150, 58),
  ];
  for (final r in rubble) {
    final y0 = momijiMossTop(r.$1, r.$2);
    g.sphere(
      cx: ax(r.$1), cy: ay(y0 + r.$3 * 0.62), cz: az(r.$2), r: ax(r.$3),
      lat: 4, lon: 8, role: 'rubble', scaleY: 0.62, noise: 0.10,
    );
  }

  // ---- 蕨类 1 簇（左）：6 片薄叶放射，每片两段折起 + 尖
  const fx = -250.0, fz = 40.0;
  final fy = momijiMossTop(fx, fz) - 5;
  for (var k = 0; k < 6; k++) {
    final a = (-150 + k * 52) * math.pi / 180;
    final len = 190.0 + (k % 3) * 26.0;
    final rise = 120.0 + (k % 2) * 30.0;
    final w0 = 34.0;
    final dx = math.cos(a), dz = math.sin(a);
    final px = -math.sin(a), pz = math.cos(a);
    final x1 = fx + dx * len * 0.42, y1 = fy + rise * 0.55;
    final z1 = fz + dz * len * 0.42;
    final x2 = fx + dx * len * 0.78, y2 = fy + rise * 0.88;
    final z2 = fz + dz * len * 0.78;
    final x3 = fx + dx * len, y3 = fy + rise, z3 = fz + dz * len;
    final w1 = w0 * 0.92 / 2, w2 = w0 * 0.62 / 2;
    final a0 = g._vert(ax(fx + px * w0 / 2), ay(fy), az(fz + pz * w0 / 2));
    final b0 = g._vert(ax(fx - px * w0 / 2), ay(fy), az(fz - pz * w0 / 2));
    final a1 = g._vert(ax(x1 + px * w1), ay(y1), az(z1 + pz * w1));
    final b1 = g._vert(ax(x1 - px * w1), ay(y1), az(z1 - pz * w1));
    final a2 = g._vert(ax(x2 + px * w2), ay(y2), az(z2 + pz * w2));
    final b2 = g._vert(ax(x2 - px * w2), ay(y2), az(z2 - pz * w2));
    final tip = g._vert(ax(x3), ay(y3), az(z3));
    g.quad(a0, b0, b1, a1, 'fern');
    g.quad(a1, b1, b2, a2, 'fern');
    g.tri(a2, b2, tip, 'fern');
  }

  // ---- 尖叶 1 簇（右）：5 根三角锥放射（挺立，色更深）
  const sx = 420.0, sz = 170.0;
  final sy = momijiMossTop(sx, sz) - 12;
  for (var k = 0; k < 5; k++) {
    final a = (90 + k * 72) * math.pi / 180;
    final dx = math.cos(a), dz = math.sin(a);
    final len = 130.0 + (k % 2) * 22.0;
    g.cylinderAxis(
      x0: ax(sx + dx * 12), y0: ay(sy), z0: az(sz + dz * 12),
      x1: ax(sx + dx * len * 0.55), y1: ay(sy + len),
      z1: az(sz + dz * len * 0.55),
      r0: ax(22), r1: ax(2), seg: 3, role: 'spike',
    );
  }

  c['crown'] = _hex(0xFFC23B22); // 枫红
  c['trunk'] = _hex(0xFF6E5B4E); // 灰褐
  c['moss'] = _hex(0xFF5E7A3E); // 苔绿
  c['cusp'] = _hex(0xFF5A5A58); // 尖石
  c['slab'] = _hex(0xFF9A9A94); // 板石
  c['rubble'] = _hex(0xFF7A7A76); // 碎石
  c['fern'] = _hex(0xFF6FA050); // 蕨（亮绿）
  c['spike'] = _hex(0xFF4E8A4E); // 尖叶（深绿）
}
