import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/i18n.dart';
import '../../../app/theme.dart';
import '../../viewer3d/viewer3d_page.dart';
import '../domain/floor_plan.dart';
import '../domain/garden_data.dart';
import '../domain/garden_geometry.dart';
import '../domain/garden_mesh_builder.dart';
import '../domain/garden_presets.dart';
import '../domain/photo_analyzer.dart';
import '../state/editor_doc.dart';
import 'garden_photo_pick.dart';
import 'garden_turntable.dart';
import 'plan_palette.dart';

/// 庭院编辑器（v0.2.0 P1）：「户型编辑器 → 顶栏庭院」进入。
///
/// 三层分工（同一套老规矩）：
///  · 几何/合法性 = [garden_geometry] 纯函数（吸附、插删点、区域冲突、占地校验）；
///  · 数据 = [editorDocProvider] 里同一份 FloorPlan（garden / gardenItems）；
///  · 本文件只做「屏幕 px → mm → 调纯函数 → 写回 + 提示」。
///
/// 不做（留给后续单）：相机权限流（P3）、3D 侧物品点选/拖动/缩放/删除。
/// P2 已叠：拍照取色（[pickGardenPhotoColor]，只落 matColor）、参数化低模
/// （[buildGardenMesh]，3D 同源）、转台预览（[GardenTurntable]）、rotDeg 旋转 UI。
enum GardenTool { area, path, item }

/// 庭院页自己的画布相机（mm 世界 ↔ px）。
///
/// 不复用户型编辑器的 [CameraCtrl]：那个是「米」世界且带双指阻尼，
/// 庭院用 mm、fit 目标也不同（优先庭院区域），单独一份更清楚。
class GardenCam {
  Offset pan = const Offset(80, 80);
  double ppm = 0.08; // pixels per mm（0.08 → 1m = 80px）

  Offset toScreen(GardenPoint p) =>
      Offset(p.xMm * ppm + pan.dx, p.yMm * ppm + pan.dy);

  GardenPoint toWorld(Offset px) =>
      GardenPoint((px.dx - pan.dx) / ppm, (px.dy - pan.dy) / ppm);

  void panBy(Offset delta) => pan += delta;

  void zoom(Offset center, double d) {
    final f = (ppm * (1.0 + (d - 1.0) * 0.4)).clamp(0.02, 0.6) / ppm;
    final w = toWorld(center);
    ppm *= f;
    pan = center - Offset(w.xMm * ppm, w.yMm * ppm);
  }

  /// 视野 fit：优先庭院区域，其次户型墙，最后给个 8m 见方的默认视野。
  void fit(Size size, FloorPlan plan) {
    double minX = 0, minY = 0, maxX = 8000, maxY = 8000;
    final g = plan.garden;
    if (g != null) {
      minX = g.area.xMm;
      minY = g.area.yMm;
      maxX = g.area.rightMm;
      maxY = g.area.bottomMm;
    } else if (plan.walls.isNotEmpty) {
      minX = 1e12;
      minY = 1e12;
      maxX = -1e12;
      maxY = -1e12;
      for (final w in plan.walls.values) {
        for (final p in [w.a, w.b]) {
          minX = math.min(minX, p.x * 1000);
          maxX = math.max(maxX, p.x * 1000);
          minY = math.min(minY, p.y * 1000);
          maxY = math.max(maxY, p.y * 1000);
        }
      }
    }
    final spanX = math.max(1000.0, maxX - minX + 2000);
    final spanY = math.max(1000.0, maxY - minY + 2000);
    if (size.width <= 0 || size.height <= 0) return;
    ppm = math.min(size.width / spanX, size.height / spanY).clamp(0.02, 0.6);
    pan = Offset(
      (size.width - (maxX - minX) * ppm) / 2 - minX * ppm,
      (size.height - (maxY - minY) * ppm) / 2 - minY * ppm,
    );
  }
}

class GardenEditorPage extends ConsumerStatefulWidget {
  /// 测试注入：照片取色回调（真机为 null → 走系统相册 + 解码）。
  final Future<PhotoColor?> Function()? photoPick;

  const GardenEditorPage({super.key, this.photoPick});

  @override
  ConsumerState<GardenEditorPage> createState() => _GardenEditorPageState();
}

class _GardenEditorPageState extends ConsumerState<GardenEditorPage> {
  GardenTool _tool = GardenTool.area;
  final _cam = GardenCam();
  Size _canvasSize = const Size(360, 480);

  /// 区域重画：已有庭院时默认拖动=平移相机，点「重画区域」才进入画框态。
  bool _drawArmed = false;
  GardenPoint? _areaA;
  GardenPoint? _areaCur;
  bool _areaConflictNow = false;

  /// P3 混铺：子区域画框态 / 草稿 / 选中块下标 / 新块地面。
  /// 子区域只做渲染分层（主 area 仍是碰撞与物品边界）。
  bool _subArmed = false;
  GardenPoint? _subA;
  GardenPoint? _subCur;
  bool _subInsideNow = true;
  int? _selSubIdx;
  GardenGround _subGround = GardenGround.paving;

  /// 步道：草稿（还没「完成」） + 选中的已有步道 + 拖动中的顶点/位置。
  GardenPath? _draft;
  String? _activePathId;
  String? _dragPathId;
  int? _dragVertex;
  GardenPoint? _dragVertexPos;
  double _pathWidth = kGardenPathWidthMm;

  /// 物品：选中 + 拖动。
  String? _selItemId;
  String? _dragItemId;
  GardenPoint? _dragItemPos;

  bool _panning = false;
  String? _warn;

  @override
  void initState() {
    super.initState();
    // 首帧拿到画布尺寸后再 fit（initState 里 _canvasSize 还是默认值）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _cam.fit(_canvasSize, ref.read(editorDocProvider).plan));
    });
  }

  // ---------------- 小工具 ----------------

  GardenPoint _world(Offset local) => _cam.toWorld(local);

  /// 顶点命中容差：22px 换算成当前缩放下的 mm（放大后手感自然变细）。
  double get _vertexTolMm => 22 / _cam.ppm;

  /// 线段命中容差：18px。
  double get _segTolMm => 18 / _cam.ppm;

  void _toast(String m) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));
  }

  void _warnOnce(String m) {
    setState(() => _warn = m);
    _toast(m);
  }

  static String _m(double mm) => (mm / 1000).toStringAsFixed(1);

  String _nextId(String prefix, Iterable<String> existing) {
    var n = 1;
    for (final id in existing) {
      if (id.startsWith(prefix)) {
        final v = int.tryParse(id.substring(prefix.length));
        if (v != null && v >= n) n = v + 1;
      }
    }
    return '$prefix$n';
  }

  // 冲突校验用的墙线段 / 房间质心缓存：拖框时每帧都要判一次，
  // 现场跑 roomLoops()（DFS）太重 —— 开始拖框前算一次，拖完清掉。
  List<(GardenPoint, GardenPoint)>? _segsMm;
  List<GardenPoint>? _centroidsMm;

  void _prepareConflictData(FloorPlan plan) {
    _segsMm = <(GardenPoint, GardenPoint)>[
      for (final w in plan.walls.values)
        (
          GardenPoint(w.a.x * 1000, w.a.y * 1000),
          GardenPoint(w.b.x * 1000, w.b.y * 1000),
        ),
    ];
    _centroidsMm = <GardenPoint>[
      for (final loop in plan.roomLoops())
        GardenPoint(loop.centroid.x * 1000, loop.centroid.y * 1000),
    ];
  }

  /// 区域 vs 室内结构（墙线穿入 + 房间质心）。
  bool _areaConflicts(FloorPlan plan, GardenRect r) {
    _prepareConflictDataIfNeeded(plan);
    return gardenAreaConflicts(
      r,
      _segsMm ?? const <(GardenPoint, GardenPoint)>[],
      interiorPoints: _centroidsMm ?? const <GardenPoint>[],
    );
  }

  void _prepareConflictDataIfNeeded(FloorPlan plan) {
    if (_segsMm == null || _centroidsMm == null) _prepareConflictData(plan);
  }

  ({String path, int index})? _hitVertex(FloorPlan plan, GardenPoint w) {
    final g = plan.garden;
    if (g == null) return null;
    for (final p in g.paths) {
      final hit = nearestVertex(p, w, tolMm: _vertexTolMm);
      if (hit != null) return (path: p.id, index: hit.index);
    }
    final d = _draft;
    if (d != null && d.pts.isNotEmpty) {
      final hit = nearestVertex(d, w, tolMm: _vertexTolMm);
      if (hit != null) return (path: '__draft', index: hit.index);
    }
    return null;
  }

  ({String path, int seg})? _hitSegment(FloorPlan plan, GardenPoint w) {
    final g = plan.garden;
    if (g == null) return null;
    for (final p in g.paths) {
      final hit = nearestSegment(p, w, tolMm: _segTolMm);
      if (hit != null) return (path: p.id, seg: hit.seg);
    }
    return null;
  }

  GardenItem? _hitItem(FloorPlan plan, GardenPoint w) {
    GardenItem? best;
    for (final it in plan.gardenItems.values) {
      final fp = itemFootprintAabb(it);
      if (fp.containsPoint(w.xMm, w.yMm)) {
        // 多件重叠时取面积最小的（更符合「点谁选谁」直觉）
        if (best == null || fp.areaMm2 < itemFootprintAabb(best).areaMm2) {
          best = it;
        }
      }
    }
    return best;
  }

  GardenPath? _pathById(FloorPlan plan, String id) {
    for (final p in plan.garden?.paths ?? const <GardenPath>[]) {
      if (p.id == id) return p;
    }
    return null;
  }

  // ---------------- 手势 ----------------

  void _onScaleStart(ScaleStartDetails d, FloorPlan plan) {
    if (d.pointerCount != 1) return;
    final w = _world(d.localFocalPoint);
    switch (_tool) {
      case GardenTool.area:
        if (_drawArmed || plan.garden == null) {
          _prepareConflictData(plan);
          final p = snapPoint(w);
          setState(() {
            _areaA = p;
            _areaCur = p;
            _areaConflictNow = false;
            _warn = null;
          });
        } else if (_subArmed && plan.garden != null) {
          final p = snapPoint(w);
          setState(() {
            _subA = p;
            _subCur = p;
            _subInsideNow = true;
            _warn = null;
          });
        } else {
          _panning = true;
        }
      case GardenTool.path:
        final hit = _hitVertex(plan, w);
        if (hit != null) {
          setState(() {
            _dragPathId = hit.path;
            _dragVertex = hit.index;
            _dragVertexPos = snapPoint(w);
            _activePathId = hit.path == '__draft' ? _activePathId : hit.path;
            _warn = null;
          });
        } else {
          _panning = true;
        }
      case GardenTool.item:
        final it = _hitItem(plan, w);
        if (it != null) {
          setState(() {
            _selItemId = it.id;
            _dragItemId = it.id;
            _dragItemPos = snapPoint(GardenPoint(it.xMm, it.yMm));
            _warn = null;
          });
        } else {
          _panning = true;
          setState(() => _selItemId = null);
        }
    }
  }

  void _onScaleUpdate(ScaleUpdateDetails d, FloorPlan plan) {
    if (d.pointerCount >= 2) {
      setState(() {
        _cam.zoom(d.localFocalPoint, d.scale);
        _cam.panBy(d.focalPointDelta);
        _panning = false;
        _areaA = null;
        _areaCur = null;
      });
      return;
    }
    if (_panning) {
      setState(() => _cam.panBy(d.focalPointDelta));
      return;
    }
    final w = _world(d.localFocalPoint);
    if (_areaA != null) {
      final p = snapPoint(w);
      final r = gardenRectFromDrag(_areaA!, p, minMm: 1000);
      setState(() {
        _areaCur = p;
        _areaConflictNow = _areaConflicts(plan, r);
      });
    } else if (_subA != null) {
      final p = snapPoint(w);
      final r = gardenRectFromDrag(_subA!, p, minMm: 500);
      final g = plan.garden;
      setState(() {
        _subCur = p;
        _subInsideNow = g == null ? false : g.area.containsRect(r);
      });
    } else if (_dragVertex != null) {
      setState(() => _dragVertexPos = snapPoint(w));
    } else if (_dragItemId != null) {
      setState(() => _dragItemPos = snapPoint(w));
    }
  }

  void _onScaleEnd(ScaleEndDetails d, FloorPlan plan) {
    _panning = false;
    if (_areaA != null && _areaCur != null) {
      _commitArea(plan, _areaA!, _areaCur!);
      return;
    }
    if (_subA != null && _subCur != null) {
      _commitSubArea(plan, _subA!, _subCur!);
      return;
    }
    if (_dragVertex != null && _dragVertexPos != null) {
      _commitVertex(plan, _dragVertex!, _dragVertexPos!);
      return;
    }
    if (_dragItemId != null && _dragItemPos != null) {
      _commitItemMove(plan, _dragItemId!, _dragItemPos!);
    }
  }

  // ---------------- 区域 ----------------

  void _commitArea(FloorPlan plan, GardenPoint a, GardenPoint b) {
    final r = gardenRectFromDrag(a, b, minMm: 1000);
    setState(() {
      _areaA = null;
      _areaCur = null;
      _areaConflictNow = false;
      _segsMm = null;
      _centroidsMm = null;
    });
    if (_areaConflicts(plan, r)) {
      _warnOnce(t('garden_area_conflict'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final old = p.garden;
      p.garden = Garden(
        area: r,
        ground: old?.ground ?? GardenGround.lawn,
        paths: [
          // 步道保留（可能超出新区域 → 用户在步道页可见并删）
          for (final path in old?.paths ?? const <GardenPath>[]) path,
        ],
      );
    });
    setState(() {
      _drawArmed = false;
      _subArmed = false;
      _subA = null;
      _subCur = null;
      _selSubIdx = null;
      _warn = null;
      _cam.fit(_canvasSize, plan);
    });
  }

  void _setGround(GardenGround g) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      final garden = p.garden;
      if (garden == null) return;
      garden.ground = g;
    });
  }

  // ---------------- P3 混铺子区域 ----------------

  /// 拖出一个子区域（必须整块落在主区域内）。后画的叠在上面。
  void _commitSubArea(FloorPlan plan, GardenPoint a, GardenPoint b) {
    final r = gardenRectFromDrag(a, b, minMm: 500);
    setState(() {
      _subA = null;
      _subCur = null;
      _subInsideNow = true;
    });
    final garden = plan.garden;
    if (garden == null) return;
    if (!garden.area.containsRect(r)) {
      _warnOnce(t('garden_sub_outside'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.garden?.areas.add(GardenArea(rect: r, ground: _subGround));
    });
    final n = ref.read(editorDocProvider).plan.garden?.areas.length ?? 0;
    setState(() {
      _selSubIdx = n > 0 ? n - 1 : null;
      _warn = null;
    });
    _toast(t('garden_sub_added'));
  }

  /// 选中块 / 待画块的地面类型：有选中块时直接改那块，否则只改「下一块」的默认。
  void _setSubGround(GardenGround g) {
    final idx = _selSubIdx;
    if (idx == null) {
      setState(() => _subGround = g);
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final areas = p.garden?.areas;
      if (areas == null || idx < 0 || idx >= areas.length) return;
      areas[idx].ground = g;
    });
    setState(() => _subGround = g);
  }

  void _deleteSubArea(int idx) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      final areas = p.garden?.areas;
      if (areas == null || idx < 0 || idx >= areas.length) return;
      areas.removeAt(idx);
    });
    setState(() {
      _selSubIdx = null;
      _warn = null;
    });
    _toast(t('garden_sub_deleted'));
  }

  /// 点中哪块子区域（后画的在上 → 从后往前命中）。
  int? _hitSubArea(FloorPlan plan, GardenPoint w) {
    final areas = plan.garden?.areas;
    if (areas == null) return null;
    for (var i = areas.length - 1; i >= 0; i--) {
      if (areas[i].rect.containsPoint(w.xMm, w.yMm)) return i;
    }
    return null;
  }

  void _clearGarden() {
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.garden = null;
      p.gardenItems.clear();
    });
    setState(() {
      _draft = null;
      _activePathId = null;
      _selItemId = null;
      _subArmed = false;
      _subA = null;
      _subCur = null;
      _selSubIdx = null;
      _warn = null;
    });
    _toast(t('garden_cleared'));
  }

  // ---------------- 步道 ----------------

  void _startPath() {
    final plan = ref.read(editorDocProvider).plan;
    if (plan.garden == null) {
      _warnOnce(t('garden_need_area'));
      return;
    }
    setState(() {
      _tool = GardenTool.path;
      _draft = GardenPath(id: '__draft', widthMm: _pathWidth, pts: []);
      _activePathId = null;
      _warn = null;
    });
  }

  void _finishPath() {
    final draft = _draft;
    if (draft == null) return;
    final plan = ref.read(editorDocProvider).plan;
    final area = plan.garden?.area;
    if (area == null) return;
    if (draft.pts.length < kGardenPathMinPoints) {
      setState(() => _draft = null);
      _warnOnce(t('garden_path_min_points'));
      return;
    }
    final outside = draft.pts.any((p) => !area.containsPoint(p.xMm, p.yMm));
    if (outside) {
      setState(() => _draft = null);
      _warnOnce(t('garden_path_outside'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final garden = p.garden;
      if (garden == null) return;
      garden.paths.add(GardenPath(
        id: _nextId('p', garden.paths.map((e) => e.id)),
        widthMm: clampPathWidth(draft.widthMm),
        pts: [for (final pt in draft.pts) pt],
      ));
    });
    setState(() {
      _draft = null;
      _warn = null;
    });
    _toast(t('garden_path_created'));
  }

  void _deletePath(String id) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.garden?.paths.removeWhere((e) => e.id == id);
    });
    setState(() {
      _activePathId = null;
      _warn = null;
    });
  }

  void _replacePath(FloorPlan plan, GardenPath next) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      final paths = p.garden?.paths;
      if (paths == null) return;
      for (var i = 0; i < paths.length; i++) {
        if (paths[i].id == next.id) {
          paths[i] = next;
          return;
        }
      }
    });
  }

  void _commitVertex(FloorPlan plan, int index, GardenPoint pos) {
    final id = _dragPathId;
    final area = plan.garden?.area;
    setState(() {
      _dragPathId = null;
      _dragVertex = null;
      _dragVertexPos = null;
    });
    if (id == null || area == null) return;
    if (!area.containsPoint(pos.xMm, pos.yMm)) {
      _warnOnce(t('garden_path_outside'));
      return;
    }
    if (id == '__draft') {
      final d = _draft;
      if (d == null) return;
      setState(() => _draft = moveVertex(d, index, pos));
      return;
    }
    final path = _pathById(plan, id);
    if (path == null) return;
    _replacePath(plan, moveVertex(path, index, pos));
  }

  // ---------------- 物品 ----------------

  Future<void> _openAddItemSheet() async {
    final plan = ref.read(editorDocProvider).plan;
    if (plan.garden == null) {
      _warnOnce(t('garden_need_area'));
      return;
    }
    final created = await showModalBottomSheet<GardenItem>(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _AddGardenItemSheet(
        nextId: _nextId('g', plan.gardenItems.keys),
        photoPick: widget.photoPick,
      ),
    );
    if (created == null || !mounted) return;

    final area = ref.read(editorDocProvider).plan.garden?.area;
    if (area == null) return;
    final placed = _fitIntoArea(created, area);
    if (placed == null) {
      _warnOnce(t('garden_item_too_big'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.gardenItems[placed.id] = placed;
    });
    setState(() {
      _selItemId = placed.id;
      _tool = GardenTool.item;
      _warn = null;
    });
    _toast(t('garden_placed'));
  }

  /// 把物品中心夹到「整件仍落在区域内」的合法位置；区域比物品还小 → null。
  GardenItem? _fitIntoArea(GardenItem it, GardenRect area) {
    final fp = itemFootprintAabb(it);
    if (fp.wMm > area.wMm || fp.hMm > area.hMm) return null;
    final minX = area.xMm + fp.wMm / 2;
    final maxX = area.rightMm - fp.wMm / 2;
    final minY = area.yMm + fp.hMm / 2;
    final maxY = area.bottomMm - fp.hMm / 2;
    it.xMm = it.xMm.clamp(minX, maxX);
    it.yMm = it.yMm.clamp(minY, maxY);
    return it;
  }

  void _commitItemMove(FloorPlan plan, String id, GardenPoint pos) {
    final it = plan.gardenItems[id];
    final area = plan.garden?.area;
    setState(() {
      _dragItemId = null;
      _dragItemPos = null;
    });
    if (it == null || area == null) return;
    final moved = GardenItem(
      id: it.id,
      type: it.type,
      variant: it.variant,
      lMm: it.lMm,
      wMm: it.wMm,
      hMm: it.hMm,
      xMm: pos.xMm,
      yMm: pos.yMm,
      rotDeg: it.rotDeg,
      mat: it.mat,
      matColor: it.matColor,
    );
    final fitted = _fitIntoArea(moved, area);
    if (fitted == null || !gardenItemFitsArea(fitted, area)) {
      _warnOnce(t('garden_item_outside'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.gardenItems[id] = fitted;
    });
  }

  void _deleteItem(String id) {
    ref.read(editorDocProvider.notifier).mutate((p) => p.gardenItems.remove(id));
    setState(() => _selItemId = null);
    _toast(t('garden_item_deleted'));
  }

  /// 当前操作对象：优先选中件，否则第一件（转台/旋转按钮随时可用）。
  GardenItem? _activeItem(FloorPlan plan) {
    final id = _selItemId;
    if (id != null && plan.gardenItems.containsKey(id)) {
      return plan.gardenItems[id];
    }
    if (plan.gardenItems.isEmpty) return null;
    return plan.gardenItems.values.first;
  }

  String _itemName(GardenItem it) {
    final type = switch (it.type) {
      GardenItemType.lawn => t('garden_item_lawn'),
      GardenItemType.hedge => t('garden_item_hedge'),
      GardenItemType.tree => t('garden_item_tree'),
      GardenItemType.flowerBed => t('garden_item_flower_bed'),
      GardenItemType.water => t('garden_item_water'),
      GardenItemType.pavilion => t('garden_item_pavilion'),
      GardenItemType.fireplace => t('garden_item_fireplace'),
    };
    final v = switch (it.variant) {
      GardenVariants.conifer => t('garden_variant_conifer'),
      GardenVariants.broad => t('garden_variant_broad'),
      GardenVariants.ellip => t('garden_variant_ellip'),
      GardenVariants.square => t('garden_variant_square'),
      GardenVariants.round => t('garden_variant_round'),
      _ => null,
    };
    return v == null ? type : '$type · $v';
  }

  /// 转台预览：几何与 3D 场景同源（[buildGardenMeshForItem]），照片主色盖在
  /// mesh 的主色 role 上（其余 role 用网格自带色）。
  Future<void> _openItemPreview(FloorPlan plan) async {
    final it = _activeItem(plan);
    if (it == null) return;
    await showGardenTurntable(
      context,
      mesh: buildGardenMeshForItem(it),
      tint: it.matColor == null ? null : Color(it.matColor!),
      subtitle: '${_itemName(it)} · '
          '${it.lMm.round()}×${it.wMm.round()}×${it.hMm.round()} mm · '
          '${it.rotDeg.round()}°',
    );
  }

  /// 2D 编辑器内旋转（rotDeg 数据模型已有；每次 15°）。
  void _rotateItem(FloorPlan plan, double delta) {
    final it = _activeItem(plan);
    if (it == null) return;
    final rot = ((it.rotDeg + delta) % 360 + 360) % 360;
    final next = GardenItem(
      id: it.id,
      type: it.type,
      variant: it.variant,
      lMm: it.lMm,
      wMm: it.wMm,
      hMm: it.hMm,
      xMm: it.xMm,
      yMm: it.yMm,
      rotDeg: rot,
      mat: it.mat,
      matColor: it.matColor,
    );
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.gardenItems[it.id] = next;
    });
    setState(() => _selItemId = it.id);
    _toast(t('garden_rotated', args: [rot.round()]));
  }

  // ---------------- 点击 / 长按 ----------------

  void _handleTap(Offset local, FloorPlan plan) {
    final w = _world(local);
    switch (_tool) {
      case GardenTool.area:
        // 区域页单击不建东西（画框靠拖拽，避免误点出 1m 小框）；
        // P3：点中混铺子区域 → 选中（可改地面/删除）。
        if (plan.garden == null) break;
        setState(() => _selSubIdx = _hitSubArea(plan, w));
      case GardenTool.path:
        final area = plan.garden?.area;
        if (area == null) {
          _warnOnce(t('garden_need_area'));
          return;
        }
        final draft = _draft;
        if (draft != null) {
          final p = snapPoint(w);
          if (!area.containsPoint(p.xMm, p.yMm)) {
            _warnOnce(t('garden_path_outside'));
            return;
          }
          setState(() {
            _draft = GardenPath(
              id: draft.id,
              widthMm: draft.widthMm,
              pts: [...draft.pts, p],
            );
            _warn = null;
          });
          return;
        }
        // 没有草稿：点顶点选中该步道；点线段插点（折线形状不变）
        final v = _hitVertex(plan, w);
        if (v != null && v.path != '__draft') {
          setState(() => _activePathId = v.path);
          return;
        }
        final seg = _hitSegment(plan, w);
        if (seg != null) {
          final p = _pathById(plan, seg.path);
          if (p == null) return;
          final q = snapPoint(nearestSegment(p, w, tolMm: _segTolMm)!.proj);
          if (!area.containsPoint(q.xMm, q.yMm)) {
            _warnOnce(t('garden_path_outside'));
            return;
          }
          _replacePath(plan, insertVertex(p, seg.seg, q));
          setState(() => _activePathId = seg.path);
          return;
        }
        setState(() => _activePathId = null);
      case GardenTool.item:
        final it = _hitItem(plan, w);
        setState(() => _selItemId = it?.id);
    }
  }

  void _handleLongPress(Offset local, FloorPlan plan) {
    if (_tool != GardenTool.path) return;
    final w = _world(local);
    final v = _hitVertex(plan, w);
    if (v == null) return;
    if (v.path == '__draft') {
      final d = _draft;
      if (d == null) return;
      if (d.pts.length <= kGardenPathMinPoints) {
        _warnOnce(t('garden_path_min_points'));
        return;
      }
      setState(() => _draft = removeVertex(d, v.index));
      return;
    }
    final p = _pathById(plan, v.path);
    if (p == null) return;
    if (p.pts.length <= kGardenPathMinPoints) {
      _warnOnce(t('garden_path_min_points'));
      return;
    }
    _replacePath(plan, removeVertex(p, v.index));
  }

  // ---------------- 构建 ----------------

  @override
  Widget build(BuildContext context) {
    ref.watch(languageProvider);
    final plan = ref.watch(editorDocProvider).plan;
    final garden = plan.garden;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          t('garden_tab'),
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: JiajiaColors.text1,
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.undo, size: 20),
            tooltip: t('undo'),
            onPressed: ref.read(editorDocProvider.notifier).canUndo
                ? () => ref.read(editorDocProvider.notifier).undo()
                : null,
          ),
          IconButton(
            icon: const Icon(
              Icons.view_in_ar,
              size: 20,
              color: JiajiaColors.accent,
            ),
            tooltip: t('view_3d'),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const Viewer3dPage()),
            ),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, c) {
          _canvasSize = c.biggest;
          return Stack(
            children: [
              GestureDetector(
                key: const ValueKey('garden_cv'),
                behavior: HitTestBehavior.opaque,
                onScaleStart: (d) => _onScaleStart(d, plan),
                onScaleUpdate: (d) => _onScaleUpdate(d, plan),
                onScaleEnd: (d) => _onScaleEnd(d, plan),
                onTapUp: (d) => _handleTap(d.localPosition, plan),
                onLongPressStart: (d) => _handleLongPress(d.localPosition, plan),
                child: CustomPaint(
                    painter: _GardenPainter(
                      plan: plan,
                      cam: _cam,
                      tool: _tool,
                      areaDraftA: _areaA,
                      areaDraftB: _areaCur,
                      areaConflict: _areaConflictNow,
                      draft: _draft,
                      activePathId: _activePathId,
                      dragPathId: _dragPathId,
                      dragVertex: _dragVertex,
                      dragVertexPos: _dragVertexPos,
                      selItemId: _selItemId,
                      dragItemId: _dragItemId,
                      dragItemPos: _dragItemPos,
                      subDraftA: _subA,
                      subDraftB: _subCur,
                      subInside: _subInsideNow,
                      selSubIdx: _selSubIdx,
                    ),
                    child: const SizedBox.expand(),
                  ),
              ),
              // 告警优先：同时出现时让告警占顶部，别和引导条叠在一起
              if (garden == null && _warn == null)
                Positioned(
                  left: 12,
                  right: 12,
                  top: 12,
                  child: _banner(
                    t('garden_draw_area_hint'),
                    color: JiajiaColors.raised,
                    border: JiajiaColors.line,
                    textColor: JiajiaColors.text2,
                  ),
                ),
              if (garden == null)
                Center(
                  child: Text(
                    t('garden_empty_title'),
                    style: const TextStyle(
                      color: JiajiaColors.text3,
                      fontSize: 13,
                    ),
                  ),
                ),
              if (_warn != null)
                Positioned(
                  left: 12,
                  right: 12,
                  top: 12,
                  child: _banner(
                    _warn!,
                    color: const Color(0x1FE74C3C),
                    border: JiajiaColors.err,
                    textColor: JiajiaColors.err,
                  ),
                ),
              if (_tool == GardenTool.area &&
                  garden != null &&
                  !_drawArmed &&
                  !_subArmed &&
                  _areaA == null)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 4,
                  child: Text(
                    t('garden_area_pan_hint'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: JiajiaColors.text3,
                      fontSize: 10,
                    ),
                  ),
                ),
              if (_tool == GardenTool.area && _subArmed)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 4,
                  child: Text(
                    t('garden_sub_hint'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: JiajiaColors.text3,
                      fontSize: 10,
                    ),
                  ),
                ),
              if (_tool == GardenTool.path && garden != null)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 4,
                  child: Text(
                    t('garden_path_hint'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: JiajiaColors.text3,
                      fontSize: 10,
                    ),
                  ),
                ),
              if (_tool == GardenTool.item && _selItemId != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 108,
                  child: _actionBar([
                    _act(t('garden_delete_item'), Icons.delete_outline,
                        () => _deleteItem(_selItemId!)),
                  ]),
                ),
            ],
          );
        },
      ),
      bottomNavigationBar: Container(
        color: JiajiaColors.surface,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 46,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  children: [
                    _toolChip(t('garden_tool_area'), Icons.crop_free,
                        _tool == GardenTool.area,
                        () => setState(() => _tool = GardenTool.area)),
                    _toolChip(t('garden_tool_path'), Icons.route,
                        _tool == GardenTool.path,
                        () => setState(() => _tool = GardenTool.path)),
                    _toolChip(t('garden_tool_item'), Icons.park,
                        _tool == GardenTool.item,
                        () => setState(() => _tool = GardenTool.item)),
                    GestureDetector(
                      onTap: () => setState(
                          () => _cam.fit(_canvasSize, plan)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Icon(Icons.fit_screen,
                            size: 18, color: JiajiaColors.text2),
                      ),
                    ),
                  ],
                ),
              ),
              if (_tool == GardenTool.area)
                SizedBox(height: 42, child: _areaBar(plan, garden))
              else if (_tool == GardenTool.path)
                SizedBox(height: 42, child: _pathBar(plan, garden))
              else
                SizedBox(height: 42, child: _itemBar(plan, garden)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _banner(
    String text, {
    required Color color,
    required Color border,
    required Color textColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border),
      ),
      child: Text(text, style: TextStyle(color: textColor, fontSize: 11)),
    );
  }

  Widget _toolChip(String label, IconData icon, bool active, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ActionChip(
        avatar: Icon(icon,
            size: 14,
            color: active ? JiajiaColors.accent : JiajiaColors.text2),
        label: Text(label, style: const TextStyle(fontSize: 13)),
        backgroundColor: active ? JiajiaColors.accentSoft : JiajiaColors.raised,
        side: BorderSide(
            color: active ? JiajiaColors.accent : JiajiaColors.line),
        labelStyle: TextStyle(
          color: active ? JiajiaColors.accent : JiajiaColors.text1,
          fontSize: 13,
        ),
        onPressed: onTap,
      ),
    );
  }

  Widget _groundChip(String label, GardenGround g, GardenGround? cur) {
    final active = cur == g;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: active,
        onSelected: (_) => _setGround(g),
      ),
    );
  }

  Widget _areaBar(FloorPlan plan, Garden? garden) {
    final area = garden?.area;
    final subCount = garden?.areas.length ?? 0;
    return ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        _groundChip(t('garden_ground_lawn'), GardenGround.lawn, garden?.ground),
        _groundChip(
            t('garden_ground_paving'), GardenGround.paving, garden?.ground),
        if (area != null)
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 10, right: 8),
            child: Text(
              t('garden_area_size', args: [_m(area.wMm), _m(area.hMm)]),
              style: const TextStyle(
                  fontSize: 11, color: JiajiaColors.text2),
            ),
          ),
        if (garden != null) ...[
          _subToggleChip(),
          if (_subArmed || _selSubIdx != null) ...[
            _subGroundChip(t('garden_ground_lawn'), GardenGround.lawn),
            _subGroundChip(t('garden_ground_paving'), GardenGround.paving),
          ],
          if (_selSubIdx != null)
            TextButton(
              key: const ValueKey('garden_sub_delete'),
              onPressed: () => _deleteSubArea(_selSubIdx!),
              child: Text(
                t('garden_sub_delete'),
                style: const TextStyle(fontSize: 12, color: JiajiaColors.err),
              ),
            ),
          if (subCount > 0)
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 12, right: 6),
              child: Text(
                t('garden_sub_count', args: [subCount]),
                style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
              ),
            ),
        ],
        TextButton(
          onPressed: () => setState(() {
            _drawArmed = true;
            _tool = GardenTool.area;
            _warn = null;
          }),
          child: Text(t('garden_redraw_area'),
              style: const TextStyle(fontSize: 12)),
        ),
        if (garden != null)
          TextButton(
            onPressed: _clearGarden,
            child: Text(
              t('garden_delete_garden'),
              style: const TextStyle(fontSize: 12, color: JiajiaColors.err),
            ),
          ),
      ],
    );
  }

  /// 混铺开关：开启后区域工具从「拖动平移」变成「拖出子区域」。
  Widget _subToggleChip() {
    final active = _subArmed;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: FilterChip(
        key: const ValueKey('garden_sub_toggle'),
        label: Text(t('garden_sub_area'), style: const TextStyle(fontSize: 12)),
        selected: active,
        onSelected: (v) => setState(() {
          _subArmed = v;
          _drawArmed = false;
          if (!v) _subA = null;
          if (!v) _subCur = null;
        }),
      ),
    );
  }

  /// 子区域地面 chip（与主地面 chip 分开，避免「改子块却改了整块庭院」）。
  Widget _subGroundChip(String label, GardenGround g) {
    final areas = ref.read(editorDocProvider).plan.garden?.areas ??
        const <GardenArea>[];
    final idx = _selSubIdx;
    final active = (idx != null && idx >= 0 && idx < areas.length)
        ? areas[idx].ground == g
        : _subGround == g;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        key: ValueKey('garden_sub_ground_${g.name}'),
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: active,
        onSelected: (_) => _setSubGround(g),
      ),
    );
  }

  Widget _pathBar(FloorPlan plan, Garden? garden) {
    final count = garden?.paths.length ?? 0;
    return ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        for (final w in const [300.0, 600.0, 900.0, 1200.0])
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ChoiceChip(
              label: Text(
                t('garden_path_width', args: [w.round()]),
                style: const TextStyle(fontSize: 11),
              ),
              selected: _pathWidth == w,
              onSelected: (_) => setState(() {
                _pathWidth = w;
                final d = _draft;
                if (d != null) {
                  _draft =
                      GardenPath(id: d.id, widthMm: w, pts: [...d.pts]);
                }
              }),
            ),
          ),
        TextButton(
          onPressed: _draft == null ? _startPath : _finishPath,
          child: Text(
            _draft == null ? t('garden_path_new') : t('garden_path_done'),
            style: const TextStyle(fontSize: 12),
          ),
        ),
        if (_activePathId != null)
          TextButton(
            onPressed: () => _deletePath(_activePathId!),
            child: Text(
              t('garden_path_delete'),
              style: const TextStyle(fontSize: 12, color: JiajiaColors.err),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(left: 4, top: 12),
          child: Text(
            t('garden_path_count', args: [count]),
            style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
          ),
        ),
      ],
    );
  }

  Widget _itemBar(FloorPlan plan, Garden? garden) {
    final items = plan.gardenItems.length;
    return ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 4, right: 6),
          child: FilledButton.icon(
            onPressed: _openAddItemSheet,
            icon: const Icon(Icons.add, size: 16, color: Colors.white),
            label: Text(
              t('garden_item_add'),
              style: const TextStyle(fontSize: 12, color: Colors.white),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: JiajiaColors.accent,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              minimumSize: const Size(0, 34),
            ),
          ),
        ),
        if (items > 0)
          TextButton.icon(
            key: const ValueKey('garden_preview_btn'),
            onPressed: () => _openItemPreview(plan),
            icon: const Icon(Icons.threed_rotation,
                size: 16, color: JiajiaColors.accent),
            label: Text(
              t('garden_preview'),
              style:
                  const TextStyle(fontSize: 12, color: JiajiaColors.accent),
            ),
          ),
        if (_selItemId != null) ...[
          IconButton(
            key: const ValueKey('garden_rotate_left'),
            tooltip: t('garden_rotate_left'),
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.rotate_left, size: 18),
            onPressed: () => _rotateItem(plan, -15),
          ),
          IconButton(
            key: const ValueKey('garden_rotate_right'),
            tooltip: t('garden_rotate_right'),
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.rotate_right, size: 18),
            onPressed: () => _rotateItem(plan, 15),
          ),
        ],
        if (_selItemId != null)
          TextButton(
            onPressed: () => _deleteItem(_selItemId!),
            child: Text(
              t('garden_delete_item'),
              style: const TextStyle(fontSize: 12, color: JiajiaColors.err),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(left: 4, top: 12),
          child: Text(
            t('garden_item_count', args: [items]),
            style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
          ),
        ),
      ],
    );
  }

  Widget _act(String label, IconData icon, VoidCallback cb) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: TextButton.icon(
          onPressed: cb,
          icon: Icon(icon, size: 16, color: JiajiaColors.err),
          label: Text(label,
              style: const TextStyle(fontSize: 12, color: JiajiaColors.err)),
        ),
      );

  Widget _actionBar(List<Widget> children) => Container(
        color: JiajiaColors.surface,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: children,
            ),
          ),
        ),
      );
}

// ---------------------------------------------------------------------------
// 添加物品面板：类型 / 形态 / LWH / 色板（P1 无照片）
// ---------------------------------------------------------------------------

class _AddGardenItemSheet extends StatefulWidget {
  const _AddGardenItemSheet({
    required this.nextId,
    this.photoPick,
  });

  final String nextId;

  /// 测试注入点：返回照片主色（null = 取消/失败）。
  /// 真机为 null → 走 [pickGardenPhotoColor]（系统相册 + 解码取色）。
  final Future<PhotoColor?> Function()? photoPick;

  @override
  State<_AddGardenItemSheet> createState() => _AddGardenItemSheetState();
}

class _AddGardenItemSheetState extends State<_AddGardenItemSheet> {
  GardenItemType _type = GardenItemType.tree;
  String? _variant = GardenVariants.conifer;
  late final TextEditingController _l;
  late final TextEditingController _w;
  late final TextEditingController _h;
  int _color = gardenFallbackColor(GardenItemType.tree);
  GardenMaterial _mat = GardenMaterial.palette;
  bool _photoBusy = false;
  bool _photoFailed = false;
  bool _photoDone = false;

  @override
  void initState() {
    super.initState();
    final d = gardenDefaultDims(_type);
    _l = TextEditingController(text: '${d.lMm.round()}');
    _w = TextEditingController(text: '${d.wMm.round()}');
    _h = TextEditingController(text: '${d.hMm.round()}');
  }

  @override
  void dispose() {
    _l.dispose();
    _w.dispose();
    _h.dispose();
    super.dispose();
  }

  String _typeLabel(GardenItemType tp) => switch (tp) {
        GardenItemType.lawn => t('garden_item_lawn'),
        GardenItemType.hedge => t('garden_item_hedge'),
        GardenItemType.tree => t('garden_item_tree'),
        GardenItemType.flowerBed => t('garden_item_flower_bed'),
        GardenItemType.water => t('garden_item_water'),
        GardenItemType.pavilion => t('garden_item_pavilion'),
        GardenItemType.fireplace => t('garden_item_fireplace'),
      };

  String _variantLabel(String v) => switch (v) {
        GardenVariants.conifer => t('garden_variant_conifer'),
        GardenVariants.broad => t('garden_variant_broad'),
        GardenVariants.ellip => t('garden_variant_ellip'),
        GardenVariants.square => t('garden_variant_square'),
        GardenVariants.round => t('garden_variant_round'),
        _ => v,
      };

  void _pickType(GardenItemType tp) {
    final d = gardenDefaultDims(tp);
    setState(() {
      _type = tp;
      final variants = GardenVariants.byType[tp];
      _variant = (variants != null && variants.isNotEmpty) ? variants.first : null;
      _l.text = '${d.lMm.round()}';
      _w.text = '${d.wMm.round()}';
      _h.text = '${d.hMm.round()}';
      _color = gardenFallbackColor(tp);
      _mat = GardenMaterial.palette; // 换类型 = 换色板语义，照片色不再适用
      _photoDone = false;
      _photoFailed = false;
    });
  }

  /// 拍照/相册取色。失败不写 matColor（保持当前色板色），只在面板内提示。
  Future<void> _pickPhoto() async {
    if (_photoBusy) return;
    setState(() {
      _photoBusy = true;
      _photoFailed = false;
    });
    PhotoColor? got;
    try {
      got = await (widget.photoPick ?? pickGardenPhotoColor)();
    } catch (_) {
      got = null;
    }
    if (!mounted) return;
    setState(() {
      _photoBusy = false;
      if (got == null) {
        // 用户取消选图：静默保持当前色板色（不加 toast / 不亮红字，P3 锁定）
        _photoFailed = false;
      } else if (!got.fromImage) {
        _photoFailed = true;
      } else {
        _color = got.argb; // 落 matColor（ARGB，不存图）
        _mat = GardenMaterial.photo;
        _photoDone = true;
      }
    });
  }

  double _dim(TextEditingController c) =>
      clampGardenDim(double.tryParse(c.text.trim()) ?? kGardenDimMinMm);

  void _submit() {
    Navigator.pop(
      context,
      GardenItem(
        id: widget.nextId,
        type: _type,
        variant: _variant,
        lMm: _dim(_l),
        wMm: _dim(_w),
        hMm: _dim(_h),
        // 初始落点 = 区域中心（区域中心由调用方后续夹到合法位置）
        xMm: 0,
        yMm: 0,
        mat: _mat,
        matColor: _color,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final variants = GardenVariants.byType[_type] ?? const <String>[];
    final palette = gardenPaletteOf(_type);
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t('garden_item_add'),
              style: const TextStyle(
                color: JiajiaColors.text1,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final tp in GardenItemType.values)
                  ChoiceChip(
                    label: Text(_typeLabel(tp),
                        style: const TextStyle(fontSize: 12)),
                    selected: _type == tp,
                    onSelected: (_) => _pickType(tp),
                  ),
              ],
            ),
            if (variants.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                t('garden_variant'),
                style: const TextStyle(
                    fontSize: 12, color: JiajiaColors.text2),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  for (final v in variants)
                    ChoiceChip(
                      label: Text(_variantLabel(v),
                          style: const TextStyle(fontSize: 12)),
                      selected: _variant == v,
                      onSelected: (_) => setState(() => _variant = v),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: _dimField(_l, 'garden_dim_l')),
                const SizedBox(width: 8),
                Expanded(child: _dimField(_w, 'garden_dim_w')),
                const SizedBox(width: 8),
                Expanded(child: _dimField(_h, 'garden_dim_h')),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              '${t('garden_color')} · '
              '${_mat == GardenMaterial.photo ? t('garden_photo_taken') : t('garden_mat_palette')}',
              style:
                  const TextStyle(fontSize: 12, color: JiajiaColors.text2),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 10,
              children: [
                for (final c in palette)
                  GestureDetector(
                    onTap: () => setState(() {
                      _color = c;
                      _mat = GardenMaterial.palette;
                      _photoDone = false;
                      _photoFailed = false;
                    }),
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: Color(c),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: _color == c
                              ? JiajiaColors.accent
                              : JiajiaColors.line,
                          width: _color == c ? 2.5 : 1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Flexible(
                  child: OutlinedButton.icon(
                    key: const ValueKey('garden_photo_pick'),
                    onPressed: _photoBusy ? null : _pickPhoto,
                    icon: const Icon(Icons.photo_camera_outlined, size: 16),
                    label: Text(
                      _photoBusy
                          ? t('garden_photo_busy')
                          : t('garden_photo_pick'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                if (_photoDone)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration: BoxDecoration(
                      color: Color(_color),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: JiajiaColors.line),
                    ),
                    child: Text(
                      '#${(gardenRgbOf(_color)).toRadixString(16).toUpperCase().padLeft(6, '0')}',
                      style: const TextStyle(fontSize: 11, color: Colors.white),
                    ),
                  ),
              ],
            ),
            if (_photoFailed)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  t('garden_photo_failed'),
                  key: const ValueKey('garden_photo_failed'),
                  style: const TextStyle(
                      fontSize: 11, color: JiajiaColors.err),
                ),
              ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: Text(t('cancel'),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: _submit,
                    style: FilledButton.styleFrom(
                      backgroundColor: JiajiaColors.accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: Text(t('garden_place'),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _dimField(TextEditingController c, String key) => TextField(
        controller: c,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(
          isDense: true,
          labelText: t(key),
          border: const OutlineInputBorder(),
        ),
        style: const TextStyle(fontSize: 13),
      );
}

// ---------------------------------------------------------------------------
// 画布绘制：参考墙线 → 庭院地面 → 步道 → 物品剪影 → 草稿/选中
// ---------------------------------------------------------------------------

class _GardenPainter extends CustomPainter {
  final FloorPlan plan;
  final GardenCam cam;
  final GardenTool tool;
  final GardenPoint? areaDraftA;
  final GardenPoint? areaDraftB;
  final bool areaConflict;
  final GardenPath? draft;
  final String? activePathId;
  final String? dragPathId;
  final int? dragVertex;
  final GardenPoint? dragVertexPos;
  final String? selItemId;
  final String? dragItemId;
  final GardenPoint? dragItemPos;

  /// P3 混铺：子区域草稿 + 是否在主区域内 + 选中块下标。
  final GardenPoint? subDraftA;
  final GardenPoint? subDraftB;
  final bool subInside;
  final int? selSubIdx;

  _GardenPainter({
    required this.plan,
    required this.cam,
    required this.tool,
    this.areaDraftA,
    this.areaDraftB,
    this.areaConflict = false,
    this.draft,
    this.activePathId,
    this.dragPathId,
    this.dragVertex,
    this.dragVertexPos,
    this.selItemId,
    this.dragItemId,
    this.dragItemPos,
    this.subDraftA,
    this.subDraftB,
    this.subInside = true,
    this.selSubIdx,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(PlanPalette.bg, BlendMode.src);
    _paintGrid(canvas, size);
    _paintWallsRef(canvas);
    final garden = plan.garden;
    if (garden != null) _paintArea(canvas, garden);
    if (garden != null) _paintSubAreas(canvas, garden);
    if (garden != null) {
      for (final p in garden.paths) {
        _paintPath(canvas, p, active: p.id == activePathId);
      }
    }
    _paintItems(canvas);
    if (areaDraftA != null && areaDraftB != null) {
      _paintAreaDraft(canvas);
    }
    if (subDraftA != null && subDraftB != null) {
      _paintSubDraft(canvas);
    }
    final d = draft;
    if (d != null) _paintDraftPath(canvas, d);
  }

  @override
  bool shouldRepaint(covariant _GardenPainter old) => true;

  void _paintGrid(Canvas canvas, Size size) {
    // 100mm 细网格只在高倍率下画（否则一片糊）；1m 粗网格常显。
    final minor = cam.ppm * 100 >= 9;
    if (minor) {
      final paint = Paint()
        ..color = PlanPalette.gridMinor
        ..strokeWidth = 1;
      final step = 100.0;
      final x0 = (-cam.pan.dx / cam.ppm / step).floor() * step;
      final y0 = (-cam.pan.dy / cam.ppm / step).floor() * step;
      final x1 = (size.width - cam.pan.dx) / cam.ppm;
      final y1 = (size.height - cam.pan.dy) / cam.ppm;
      for (var x = x0; x <= x1; x += step) {
        final sx = x * cam.ppm + cam.pan.dx;
        canvas.drawLine(Offset(sx, 0), Offset(sx, size.height), paint);
      }
      for (var y = y0; y <= y1; y += step) {
        final sy = y * cam.ppm + cam.pan.dy;
        canvas.drawLine(Offset(0, sy), Offset(size.width, sy), paint);
      }
    }
  }

  /// 室内墙线只作参考：浅灰细线，不抢庭院视觉。
  void _paintWallsRef(Canvas canvas) {
    final paint = Paint()
      ..color = PlanPalette.wall.withValues(alpha: 0.35)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    for (final w in plan.walls.values) {
      canvas.drawLine(
        cam.toScreen(GardenPoint(w.a.x * 1000, w.a.y * 1000)),
        cam.toScreen(GardenPoint(w.b.x * 1000, w.b.y * 1000)),
        paint,
      );
    }
  }

  Rect _rectScreen(GardenRect r) => Rect.fromPoints(
        cam.toScreen(GardenPoint(r.xMm, r.yMm)),
        cam.toScreen(GardenPoint(r.rightMm, r.bottomMm)),
      );

  void _paintArea(Canvas canvas, Garden garden) {
    _paintGroundRect(canvas, garden.area, garden.ground);
  }

  /// 一块地面（主区域 / 混铺子区域共用）：填充 + 草坪条纹 + 描边。
  void _paintGroundRect(
    Canvas canvas,
    GardenRect r,
    GardenGround ground, {
    bool selected = false,
  }) {
    final rect = _rectScreen(r);
    canvas.drawRect(
      rect,
      Paint()..color = Color(gardenGroundFill(ground)),
    );
    // 草坪：加一层浅条纹暗示草纹（不引入图片资源）
    if (ground == GardenGround.lawn) {
      final stripe = Paint()
        ..color = Color(gardenGroundEdge(ground)).withValues(alpha: 0.18)
        ..strokeWidth = 1.5;
      for (var x = r.xMm + 400; x < r.rightMm; x += 800) {
        canvas.drawLine(
          cam.toScreen(GardenPoint(x, r.yMm)),
          cam.toScreen(GardenPoint(x, r.bottomMm)),
          stripe,
        );
      }
    }
    canvas.drawRect(
      rect,
      Paint()
        ..color = selected ? JiajiaColors.sel : Color(gardenGroundEdge(ground))
        ..style = PaintingStyle.stroke
        ..strokeWidth = selected ? 2.5 : 2,
    );
  }

  /// P3 混铺：按列表顺序绘制（后画的盖住先画的 = 覆盖顺序与数据一致）。
  void _paintSubAreas(Canvas canvas, Garden garden) {
    for (var i = 0; i < garden.areas.length; i++) {
      final a = garden.areas[i];
      _paintGroundRect(canvas, a.rect, a.ground, selected: selSubIdx == i);
    }
  }

  void _paintSubDraft(Canvas canvas) {
    final r = gardenRectFromDrag(subDraftA!, subDraftB!, minMm: 500);
    final rect = _rectScreen(r);
    final col = subInside ? JiajiaColors.accent : JiajiaColors.err;
    canvas.drawRect(rect, Paint()..color = col.withValues(alpha: 0.12));
    canvas.drawRect(
      rect,
      Paint()
        ..color = col
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  void _paintAreaDraft(Canvas canvas) {
    final r = gardenRectFromDrag(areaDraftA!, areaDraftB!, minMm: 1000);
    final rect = _rectScreen(r);
    final col = areaConflict ? JiajiaColors.err : JiajiaColors.accent;
    canvas.drawRect(
      rect,
      Paint()..color = col.withValues(alpha: 0.10),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..color = col
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  void _paintPath(Canvas canvas, GardenPath p, {required bool active}) {
    if (p.pts.isEmpty) return;
    final col = Color(kGardenPathFill);
    final edge = active ? JiajiaColors.sel : Color(kGardenPathEdge);
    final wpx = math.max(3.0, p.widthMm * cam.ppm);

    Offset s(GardenPoint pt) => cam.toScreen(pt);

    if (p.pts.length >= 2) {
      final path = Path()..moveTo(s(p.pts.first).dx, s(p.pts.first).dy);
      for (final pt in p.pts.skip(1)) {
        path.lineTo(s(pt).dx, s(pt).dy);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = col
          ..style = PaintingStyle.stroke
          ..strokeWidth = wpx
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = edge
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..strokeCap = StrokeCap.round,
      );
    }
    // 顶点手柄：只在非「步道工具」时也画出来（用户能看出可拖点）
    for (var i = 0; i < p.pts.length; i++) {
      final pt = p.pts[i];
      final isDragging = dragPathId == p.id && dragVertex == i;
      final c = isDragging && dragVertexPos != null ? dragVertexPos! : pt;
      final center = s(c);
      canvas.drawCircle(center, 4, Paint()..color = Colors.white);
      canvas.drawCircle(
        center,
        4,
        Paint()
          ..color = isDragging ? JiajiaColors.accent : edge
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  void _paintDraftPath(Canvas canvas, GardenPath d) {
    if (d.pts.isEmpty) return;
    if (d.pts.length == 1) {
      // 只有一个点：画个准星，提示「再点一下成段」
      final c = cam.toScreen(d.pts.first);
      canvas.drawCircle(c, 6, Paint()..color = JiajiaColors.accent);
      return;
    }
    _paintPath(canvas, d, active: true);
  }

  void _paintItems(Canvas canvas) {
    for (final it in plan.gardenItems.values) {
      var x = it.xMm;
      var y = it.yMm;
      if (dragItemId == it.id && dragItemPos != null) {
        x = dragItemPos!.xMm;
        y = dragItemPos!.yMm;
      }
      final color = Color(it.matColor ?? gardenFallbackColor(it.type));
      final center = cam.toScreen(GardenPoint(x, y));
      final lpx = it.lMm * cam.ppm;
      final wpx = it.wMm * cam.ppm;
      final selected = selItemId == it.id;

      switch (it.type) {
        case GardenItemType.tree:
          final r = math.max(lpx, wpx) / 2;
          canvas.drawCircle(
              center, r, Paint()..color = color.withValues(alpha: 0.85));
          canvas.drawCircle(
            center,
            r,
            Paint()
              ..color = _darken(color)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5,
          );
          // 树干小点（占位剪影，形状细节留给 3D）
          canvas.drawCircle(
              center, math.max(2.0, r * 0.18), Paint()..color = _darken(color));
        case GardenItemType.hedge:
          _paintRotatedRect(canvas, center, lpx, wpx, it.rotDeg,
              fill: color.withValues(alpha: 0.8), stroke: _darken(color));
        case GardenItemType.lawn:
          _paintRotatedRect(canvas, center, lpx, wpx, it.rotDeg,
              fill: color.withValues(alpha: 0.45),
              stroke: _darken(color));
        case GardenItemType.flowerBed:
          _paintRotatedRect(canvas, center, lpx, wpx, it.rotDeg,
              fill: color.withValues(alpha: 0.5),
              stroke: _darken(color),
              strokeWidth: 1.5,
              dotCount: 4,
              dotColor: _darken(color));
        // P3 三型：俯视剪影（水 = 池沿内水面 + 波纹；亭 = 四柱 + 坡顶对角线；
        // 壁炉 = 炉体 + 前脸火膛暗块）。细节全在 3D，这里只保「一眼认得出」。
        case GardenItemType.water:
          _paintWater(canvas, center, lpx, wpx, it.rotDeg, color);
        case GardenItemType.pavilion:
          _paintPavilion(canvas, center, lpx, wpx, it.rotDeg, color);
        case GardenItemType.fireplace:
          _paintFireplace(canvas, center, lpx, wpx, it.rotDeg, color);
      }
      if (selected) {
        final fp = itemFootprintAabb(GardenItem(
          id: it.id,
          type: it.type,
          lMm: it.lMm,
          wMm: it.wMm,
          hMm: it.hMm,
          xMm: x,
          yMm: y,
          rotDeg: it.rotDeg,
        ));
        canvas.drawRect(
          _rectScreen(fp),
          Paint()
            ..color = JiajiaColors.sel
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2,
        );
      }
    }
  }

  /// 画一个按 [rotDeg] 旋转的占地矩形（矩形类物品共用）。
  /// 花点也在同一旋转坐标系里画，保持「花随物品转」。
  void _paintRotatedRect(
    Canvas canvas,
    Offset center,
    double lpx,
    double wpx,
    double rotDeg, {
    required Color fill,
    required Color stroke,
    double strokeWidth = 1,
    int dotCount = 0,
    Color? dotColor,
  }) {
    final l = math.max(3.0, lpx);
    final w = math.max(3.0, wpx);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(rotDeg * math.pi / 180);
    final rect = Rect.fromCenter(center: Offset.zero, width: l, height: w);
    canvas.drawRect(rect, Paint()..color = fill);
    canvas.drawRect(
      rect,
      Paint()
        ..color = stroke
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth,
    );
    if (dotCount > 0) {
      final dot = Paint()..color = dotColor ?? stroke;
      final r = math.max(1.5, rect.shortestSide * 0.06);
      for (final o in const [
        Offset(-0.25, -0.25),
        Offset(0.25, -0.25),
        Offset(-0.25, 0.25),
        Offset(0.25, 0.25),
      ].take(dotCount)) {
        canvas.drawCircle(
            Offset(o.dx * rect.width, o.dy * rect.height), r, dot);
      }
    }
    canvas.restore();
  }

  static Color _darken(Color c) {
    final hsl = HSLColor.fromColor(c);
    return hsl.withLightness((hsl.lightness * 0.62).clamp(0.0, 1.0)).toColor();
  }

  // ---------------- P3 新类型俯视剪影 ----------------

  /// 在旋转后的局部坐标系里跑 [body]（lpx/wpx 已下限钳过）。
  void _inRotated(Canvas canvas, Offset center, double lpx, double wpx,
      double rotDeg, void Function(Rect rect) body) {
    final l = math.max(3.0, lpx);
    final w = math.max(3.0, wpx);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(rotDeg * math.pi / 180);
    body(Rect.fromCenter(center: Offset.zero, width: l, height: w));
    canvas.restore();
  }

  /// 水景：池沿框（外框填充 + 内水面）+ 两道波纹。
  void _paintWater(
      Canvas canvas, Offset center, double lpx, double wpx, double rot, Color c) {
    _inRotated(canvas, center, lpx, wpx, rot, (rect) {
      canvas.drawRect(rect, Paint()..color = c.withValues(alpha: 0.35));
      final rim = math.max(2.0, math.min(rect.width, rect.height) * 0.10);
      final inner = rect.deflate(rim);
      canvas.drawRect(inner, Paint()..color = c.withValues(alpha: 0.75));
      canvas.drawRect(
        rect,
        Paint()
          ..color = _darken(c)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
      if (inner.height > 6) {
        final wave = Paint()
          ..color = _darken(c).withValues(alpha: 0.55)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1;
        for (final t in const [0.35, 0.65]) {
          final y = inner.top + inner.height * t;
          canvas.drawLine(
              Offset(inner.left + 2, y), Offset(inner.right - 2, y), wave);
        }
      }
    });
  }

  /// 茶亭：四角柱点 + 坡顶对角线（对角线交汇 = 屋顶最高点俯视）。
  void _paintPavilion(
      Canvas canvas, Offset center, double lpx, double wpx, double rot, Color c) {
    _inRotated(canvas, center, lpx, wpx, rot, (rect) {
      canvas.drawRect(rect, Paint()..color = c.withValues(alpha: 0.18));
      canvas.drawRect(
        rect,
        Paint()
          ..color = _darken(c)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
      final roof = Paint()
        ..color = _darken(c).withValues(alpha: 0.8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1;
      canvas.drawLine(rect.topLeft, rect.bottomRight, roof);
      canvas.drawLine(rect.topRight, rect.bottomLeft, roof);
      final r = math.max(2.0, math.min(rect.width, rect.height) * 0.05);
      for (final p in [rect.topLeft, rect.topRight, rect.bottomLeft,
          rect.bottomRight]) {
        canvas.drawCircle(p, r, Paint()..color = _darken(c));
      }
    });
  }

  /// 壁炉：炉体块 + 前脸（长边中点）火膛暗块。
  void _paintFireplace(
      Canvas canvas, Offset center, double lpx, double wpx, double rot, Color c) {
    _inRotated(canvas, center, lpx, wpx, rot, (rect) {
      canvas.drawRect(rect, Paint()..color = c.withValues(alpha: 0.55));
      canvas.drawRect(
        rect,
        Paint()
          ..color = _darken(c)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
      final fw = rect.width * 0.52;
      final fh = math.max(2.0, rect.height * 0.26);
      final fire = Rect.fromCenter(
        center: Offset(rect.center.dx, rect.center.dy),
        width: fw,
        height: fh,
      );
      canvas.drawRect(fire, Paint()..color = _darken(c).withValues(alpha: 0.9));
    });
  }
}
