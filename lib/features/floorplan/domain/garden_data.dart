/// 庭院数据模型（v0.2.0 P0）。
///
/// 口径（全工程统一）：
///  · 单位 **mm** —— 与编辑器 UI 一致；进 3D 时由调用方用 `fromMm` 转米。
///  · 坐标 = 户型 2D 平面同一套世界系（y 向下，原点同户型）。
///
/// 设计锁定（courtyard-design v0.2 §③）：
///  · 庭院物品独立 `gardenItems` 列表，**不混进**室内 [FurnitureItem]；
///  · 照片不落任何图像数据，只存主色 `matColor`（锁定#8）；
///  · 老版本 app 读新文件忽略未知键 → 只见室内、不崩（解析器只按键取值）。
///
/// 纯数据层：不 import Flutter（无 Color/Widget），可在纯 Dart 单测里跑。
library;

import 'dart:math' as math;

/// 庭院地面类型。P1 只两种；`mix`（混铺）进 P2。
///
/// 未知值（如 P2 的 `mix` 被老版读到）降级为 [lawn]：宁可地面铺错，
/// 也不让整份户型打不开。
enum GardenGround {
  lawn,
  paving;

  static GardenGround parse(Object? v) =>
      v == 'paving' ? GardenGround.paving : GardenGround.lawn;
}

/// 庭院物品类型（P1 四型 + P3 三型）。
///
/// 未知类型 → 解析为 null、调用方跳过该件（一条脏数据不毁整份户型，
/// 与 [FurnitureKind] 未知 kind 的处理同一条原则）。
/// 同一机制保证老版本 app 读到 P3 的 water/pavilion/fireplace 只跳过该件。
enum GardenItemType {
  lawn,
  hedge,
  tree,
  flowerBed,

  // P3：水景 / 茶亭 / 壁炉（无 variant，形态由固定低模决定）
  water,
  pavilion,
  fireplace;

  static GardenItemType? parse(Object? v) {
    for (final t in values) {
      if (t.name == v) return t;
    }
    return null;
  }
}

/// 材质来源：`photo` = 照片取色（只存色），`palette` = 内置色板直选。
///
/// 未知值降级为 [palette]（只影响 UI 标签，颜色本体在 `matColor`）。
enum GardenMaterial {
  photo,
  palette;

  static GardenMaterial parse(Object? v) =>
      v == 'photo' ? GardenMaterial.photo : GardenMaterial.palette;
}

/// v1 形态 key（引擎按类型取）。只是常量表：**不做**白名单校验 ——
/// 未知 key 原样保留并回写，P2 换端侧自动分类时不会丢用户数据。
abstract final class GardenVariants {
  // 树
  static const conifer = 'conifer'; // 针叶：三层叠锥
  static const broad = 'broad'; // 阔叶：UV 球微噪声
  static const ellip = 'ellip'; // 椭球冠：缩放球
  // 绿篱
  static const square = 'square'; // 方头
  static const round = 'round'; // 圆头

  /// 各类型在 v1 提供的形态（其余类型无形态 chips）。
  static const Map<GardenItemType, List<String>> byType = {
    GardenItemType.tree: [conifer, broad, ellip],
    GardenItemType.hedge: [square, round],
  };

  /// 该 variant 是否是当前版本认识的形态（P1 UI 用来决定 chips 选中态）。
  static bool isKnown(GardenItemType type, String? variant) =>
      variant != null && (byType[type]?.contains(variant) ?? false);
}

/// JSON 里的 mm 数值：整数 mm 写成整数（紧凑、与设计文档示例一致），
/// 非整数（吸附前的中间值）保留小数。解析侧一律 `toDouble()`，不丢精度。
num _compactNum(num v) => v == v.roundToDouble() ? v.round() : v;

/// 宽容取数：非 num（字符串/布尔/对象）→ null，绝不抛。
double? _numOr(Object? v) => v is num ? v.toDouble() : null;

/// 庭院区域：矩形（mm）。P1 绘制时贴建筑外墙，不得与室内墙体闭环相交。
class GardenRect {
  final double xMm;
  final double yMm;
  final double wMm;
  final double hMm;

  const GardenRect({
    required this.xMm,
    required this.yMm,
    required this.wMm,
    required this.hMm,
  });

  double get rightMm => xMm + wMm;
  double get bottomMm => yMm + hMm;
  double get areaMm2 => wMm * hMm;

  /// 点是否在框内（含边界）。庭院物品的放置约束 = 件中心在框内。
  bool containsPoint(num x, num y) =>
      x >= xMm && x <= rightMm && y >= yMm && y <= bottomMm;

  /// [o] 是否整体落在本框内（P1 放置时校验整件占地，比中心点更严）。
  bool containsRect(GardenRect o) =>
      o.xMm >= xMm && o.yMm >= yMm && o.rightMm <= rightMm && o.bottomMm <= bottomMm;

  Map<String, dynamic> toJson() => {
        'x': _compactNum(xMm),
        'y': _compactNum(yMm),
        'w': _compactNum(wMm),
        'h': _compactNum(hMm),
      };

  /// 宽容解析：缺键/非数/非正尺寸 → null（调用方据此丢弃整个庭院块）。
  static GardenRect? tryParse(Object? v) {
    if (v is! Map) return null;
    final x = v['x'], y = v['y'], w = v['w'], h = v['h'];
    if (x is! num || y is! num || w is! num || h is! num) return null;
    if (w <= 0 || h <= 0) return null;
    return GardenRect(
      xMm: x.toDouble(),
      yMm: y.toDouble(),
      wMm: w.toDouble(),
      hMm: h.toDouble(),
    );
  }
}

/// 混铺子区域（P3）：主区域 `area` 内的一块地面。
///
/// JSON 是**扁平**形状 `{x,y,w,h,ground}`（比嵌套 rect 省一层键；与主
/// `area` 同口径）。列表顺序 = 绘制顺序：后画的盖在先画的上面。
/// 子区域只做渲染分层 —— 墙体碰撞、物品允许范围仍以主 area 为准。
class GardenArea {
  final GardenRect rect;
  GardenGround ground;

  GardenArea({required this.rect, this.ground = GardenGround.lawn});

  Map<String, dynamic> toJson() => {...rect.toJson(), 'ground': ground.name};

  /// 宽容解析：rect 坏（缺键/非正尺寸）→ null（跳过该块）；
  /// 未知 ground → 降级 lawn（与 [GardenGround.parse] 同一条口径）。
  static GardenArea? tryParse(Object? v) {
    final rect = GardenRect.tryParse(v);
    if (rect == null) return null;
    return GardenArea(rect: rect, ground: GardenGround.parse((v as Map)['ground']));
  }
}

/// 折线顶点（mm）。JSON 是 `[x, y]` 二元组（步道/铺装共用）。
class GardenPoint {
  final double xMm;
  final double yMm;

  const GardenPoint(this.xMm, this.yMm);

  List<num> toJson() => [_compactNum(xMm), _compactNum(yMm)];

  static GardenPoint? tryParse(Object? v) {
    if (v is List && v.length >= 2 && v[0] is num && v[1] is num) {
      return GardenPoint((v[0] as num).toDouble(), (v[1] as num).toDouble());
    }
    return null;
  }
}

/// 步道 / 铺装：自由折线 + 宽度（mm，100mm 吸附在编辑器侧做）。
class GardenPath {
  final String id;
  final double widthMm;
  final List<GardenPoint> pts;

  GardenPath({required this.id, required this.widthMm, required this.pts});

  /// 折线长度（mm）：铺装算量 / 3D 顶点预算用。
  double get lengthMm {
    var sum = 0.0;
    for (var i = 1; i < pts.length; i++) {
      final dx = pts[i].xMm - pts[i - 1].xMm;
      final dy = pts[i].yMm - pts[i - 1].yMm;
      sum += math.sqrt(dx * dx + dy * dy);
    }
    return sum;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'w': _compactNum(widthMm),
        'pts': [for (final p in pts) p.toJson()],
      };

  /// 宽容解析：id 缺失或顶点 < 2 → null（该条步道丢弃，其余照常）。
  static GardenPath? tryParse(Object? v) {
    if (v is! Map) return null;
    final id = v['id'];
    if (id is! String || id.isEmpty) return null;
    final raw = v['pts'];
    if (raw is! List) return null;
    final pts = <GardenPoint>[];
    for (final p in raw) {
      final gp = GardenPoint.tryParse(p);
      if (gp != null) pts.add(gp);
    }
    if (pts.length < 2) return null;
    // 宽度缺省 = 600mm（60cm 单人步道，设计示例值）
    final w = v['w'];
    return GardenPath(
      id: id,
      widthMm: w is num && w > 0 ? w.toDouble() : 600,
      pts: pts,
    );
  }
}

/// 庭院：区域几何 + 地面类型 + 步道。`garden` 顶层键的整体映射。
class Garden {
  GardenRect area;
  GardenGround ground;
  final List<GardenPath> paths;

  /// P3 混铺子区域（有序 = 绘制顺序）。空列表 → 序列化不写 `areas` 键，
  /// 旧文件字节零变化。
  final List<GardenArea> areas;

  Garden({
    required this.area,
    this.ground = GardenGround.lawn,
    List<GardenPath>? paths,
    List<GardenArea>? areas,
  })  : paths = paths ?? <GardenPath>[],
        areas = areas ?? <GardenArea>[];

  bool contains(num xMm, num yMm) => area.containsPoint(xMm, yMm);

  /// 主区域内的全部地面块（主块在前，子块按绘制顺序在后）。
  List<GardenArea> get groundLayers => [
        GardenArea(rect: area, ground: ground),
        ...areas,
      ];

  /// 步道总长（mm）。
  double get pathLengthMm =>
      paths.fold<double>(0, (sum, p) => sum + p.lengthMm);

  Map<String, dynamic> toJson() => {
        'area': area.toJson(),
        'ground': ground.name,
        'paths': [for (final p in paths) p.toJson()],
        // 有数据才写键（P0 铁律）：无混铺的旧文件输出字节不变。
        if (areas.isNotEmpty)
          'areas': [for (final a in areas) a.toJson()],
      };

  /// 宽容解析：`garden` 缺失（旧文件）、不是对象、area 坏 → null。
  /// 返回 null 时整份户型仍照常打开，只是「没有庭院」。
  static Garden? tryParse(Object? v) {
    if (v is! Map) return null;
    final area = GardenRect.tryParse(v['area']);
    if (area == null) return null;
    final paths = <GardenPath>[];
    final rawPaths = v['paths'];
    if (rawPaths is List) {
      for (final p in rawPaths) {
        final gp = GardenPath.tryParse(p);
        if (gp != null) paths.add(gp);
      }
    }
    // P3 混铺：非列表/坏块跳过，未知 ground 降级 lawn；其余照常。
    final areas = <GardenArea>[];
    final rawAreas = v['areas'];
    if (rawAreas is List) {
      for (final a in rawAreas) {
        GardenArea? ga;
        try {
          ga = GardenArea.tryParse(a);
        } catch (_) {
          ga = null;
        }
        if (ga != null) areas.add(ga);
      }
    }
    return Garden(
      area: area,
      ground: GardenGround.parse(v['ground']),
      paths: paths,
      areas: areas,
    );
  }
}

/// 庭院物品（草坪 / 绿篱 / 树 / 花境）。
///
/// 位置 [xMm]/[yMm] = **底面中心**（与家具 `pos` 同一约定），[rotDeg] 绕 Z 轴。
/// 尺寸 [lMm]×[wMm]×[hMm] = 长×宽×高（mm）。
class GardenItem {
  final String id;
  GardenItemType type;

  /// 形态 key，见 [GardenVariants]；null/空 = 该类型无形态（P2 自动分类会写它）。
  String? variant;

  double lMm;
  double wMm;
  double hMm;
  double xMm;
  double yMm;
  double rotDeg;

  GardenMaterial mat;

  /// 主色 ARGB（`0xAARRGGBB`）。**只存色**，不存照片/缩略图（锁定#8）。
  /// null = 未取色（P1 引擎回退内置色板）。
  int? matColor;

  GardenItem({
    required this.id,
    required this.type,
    this.variant,
    this.lMm = 0,
    this.wMm = 0,
    this.hMm = 0,
    this.xMm = 0,
    this.yMm = 0,
    this.rotDeg = 0,
    this.mat = GardenMaterial.palette,
    this.matColor,
  });

  double get footprintMm2 => lMm * wMm;

  /// 同件挪到底面中心 (x, y)（3D 拖拽回写用；其余字段原样保留）。
  GardenItem movedTo(double x, double y) => GardenItem(
        id: id,
        type: type,
        variant: variant,
        lMm: lMm,
        wMm: wMm,
        hMm: hMm,
        xMm: x,
        yMm: y,
        rotDeg: rotDeg,
        mat: mat,
        matColor: matColor,
      );

  /// 放置约束（P1 绘制时校验）：件中心落在庭院区域内。
  bool centerInside(GardenRect area) => area.containsPoint(xMm, yMm);

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type.name,
        if (variant != null && variant!.isNotEmpty) 'variant': variant,
        'l': _compactNum(lMm),
        'w': _compactNum(wMm),
        'h': _compactNum(hMm),
        'x': _compactNum(xMm),
        'y': _compactNum(yMm),
        'rot': _compactNum(rotDeg),
        'mat': mat.name,
        if (matColor != null) 'matColor': matColor,
      };

  /// 宽容解析：id/type 无效 → null（调用方跳过）；其余缺键取默认 0。
  /// 未知 `type`（未来版本新类型）同样跳过 —— 结构化数据不能猜几何。
  static GardenItem? tryParse(Object? v) {
    if (v is! Map) return null;
    final id = v['id'];
    if (id is! String || id.isEmpty) return null;
    final type = GardenItemType.parse(v['type']);
    if (type == null) return null;
    final variant = v['variant'];
    final matColor = v['matColor'];
    return GardenItem(
      id: id,
      type: type,
      variant: variant is String && variant.isNotEmpty ? variant : null,
      lMm: _numOr(v['l']) ?? 0,
      wMm: _numOr(v['w']) ?? 0,
      hMm: _numOr(v['h']) ?? 0,
      xMm: _numOr(v['x']) ?? 0,
      yMm: _numOr(v['y']) ?? 0,
      rotDeg: _numOr(v['rot']) ?? 0,
      mat: GardenMaterial.parse(v['mat']),
      matColor: matColor is int ? matColor : null,
    );
  }
}
