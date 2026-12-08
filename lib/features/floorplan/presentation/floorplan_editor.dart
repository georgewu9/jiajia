import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../app/i18n.dart';
import '../../../app/theme.dart';
import '../../../diag/boot_log.dart' show bootLog;
import '../domain/courtyard_models.dart';
import '../domain/floor_plan.dart';
import '../domain/furniture_tabs.dart';
import '../domain/import_unit.dart';
import '../domain/model_assets.dart';
import '../domain/model_items.dart';
import '../domain/model_leaves.dart';
import '../domain/model_silhouettes.dart';
import '../domain/obj_decimate.dart';
import '../domain/obj_groups.dart';
import '../domain/obj_parse.dart';
import '../state/editor_doc.dart';
import '../state/courtyard_photo.dart';
import '../state/courtyard_tex_store.dart';
import '../state/lib_models_store.dart';
import '../state/model_transfer.dart';
import '../state/model_transfer_io.dart';
import '../state/plan_io.dart';
import 'model_tile.dart';
import 'plan_palette.dart';
import '../../viewer3d/viewer3d_page.dart';

enum EditorTool { wall, select, opening, furniture, erase }

class _Sel {
  final String id;
  final String type; // wall | item | opening
  const _Sel(this.id, this.type);
  @override
  bool operator ==(Object o) => o is _Sel && o.id == id && o.type == type;
  @override
  int get hashCode => Object.hash(id, type);
}

/// 画布相机：世界(米) <-> 屏幕(px)。pan 平移，ppm 缩放。
class CameraCtrl {
  Offset pan = const Offset(80, 80);
  double ppm = 90; // pixels per meter

  Offset toScreen(Vec2 w) => Offset(w.dx * ppm + pan.dx, w.dy * ppm + pan.dy);
  Vec2 toWorld(Offset p) => Vec2((p.dx - pan.dx) / ppm, (p.dy - pan.dy) / ppm);

  /// 双指缩放：围绕两点中点放大 [d]。
  /// 缩放按 40% 响应（damping）：双指手势每帧上报累计 scale，全量响应
  /// 会「一动就放大过头」；阻尼后手感更细腻，上限/下限照旧。
  void zoom(Offset center, double d) {
    final damped = 1.0 + (d - 1.0) * 0.4;
    final f = (ppm * damped).clamp(20.0, 400.0) / ppm;
    final w = toWorld(center);
    ppm *= f;
    pan = center - Offset(w.dx * ppm, w.dy * ppm);
  }

  void panBy(Offset delta) => pan += delta;

  void fit(Size canvasSize, FloorPlan plan) {
    if (plan.walls.isEmpty) return;
    double minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
    for (final w in plan.walls.values) {
      minX = math.min(minX, math.min(w.a.dx, w.b.dx));
      maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
      minY = math.min(minY, math.min(w.a.dy, w.b.dy));
      maxY = math.max(maxY, math.max(w.a.dy, w.b.dy));
    }
    final mW = maxX - minX + 2, mH = maxY - minY + 2;
    ppm = math.min(canvasSize.width / mW, canvasSize.height / mH);
    pan = Offset(
      (canvasSize.width - mW * ppm) / 2 - minX * ppm,
      (canvasSize.height - mH * ppm) / 2 - minY * ppm,
    );
  }
}

class FloorplanEditorPage extends ConsumerStatefulWidget {
  const FloorplanEditorPage({super.key, this.store, this.libStore});

  /// 可注入的存储（单测传临时目录）：保存 + 回写原路径都走它；
  /// 默认 null → 生产用 `PlanStore()`（app 文档目录）。
  final PlanStore? store;

  /// 可注入的用户模型库（单测传临时目录，预置用户模型看 tile 颜色/用户素材）；
  /// 默认 null → 生产用 `LibModelsStore()`（app 文档目录）。
  final LibModelsStore? libStore;

  @override
  ConsumerState<FloorplanEditorPage> createState() =>
      _FloorplanEditorPageState();
}

class _FloorplanEditorPageState extends ConsumerState<FloorplanEditorPage> {
  EditorTool _tool = EditorTool.select;
  FurnitureKind _furnKind = FurnitureKind.sofa;
  _Sel? _sel;
  Vec2? _wallStart; // 画墙拖拽起点
  Vec2? _wallCur; // 画墙拖拽实时终点
  final _cam = CameraCtrl();
  bool _draggingItem = false;
  bool _draggingOpening = false; // 选中开洞后按住拖动 → 沿墙平移（改位置）
  bool _draggingWall = false; // 选中墙后单指按住该墙拖动 = 平移整面墙（非平移相机）
  bool _draggingRoom = false; // v0.1.22：选中房间后从房间内拖动 = 移动整间房（非平移相机）
  Size _canvasSize = const Size(360, 480);
  final GlobalKey _paintKey = GlobalKey();
  Offset? _downLocal; // 最近一次手指按下位置（画墙起点用它，避开 scale slop 偏移）
  static const bool _showAreas = true; // 面积标注（v0.1.17 起无开关入口，默认常显）
  String _roomsSig = '';
  List<RoomLoop> _rooms = const [];

  /// 用户模型库条目缓存（P2）：画家同步绘制，不能等 IO；`library.id → 条目`
  /// 里带着 2D 轮廓 `sil`。由 [_warmLibModels]/[_reloadLibModels] 沿现有
  /// LibModelsStore 通道刷新，导入/放置后立即重读，不放全局状态。
  List<LibModel> _libModels = const <LibModel>[];
  ModelSpec? _pendingModel; // 「模型」面板选中的待放置项（门/窗贴墙，柱/楼梯/台面摆地）
  FurnitureKind? _pendingKind; // 「家具」抽屉选中的待放置家具种类（点画布放下 → 回选择）
  String? _pendingLib; // kind=lib 时待放置的库模型 id（同一条放置路径，仅多带 lib）
  (double, double, double)? _pendingLibDims; // 待放置库模型的 W/D/H（米）
  int? _mergeFrom; // 合并房：待合并的房间下标（点相邻房间完成）
  // 「建房」面板是否正在显示：独立于 _tool 的高亮状态，
  // 避免「建房」与「画墙」共用 EditorTool.wall 导致两个按钮同时点亮。
  bool _roomSheetOpen = false;

  @override
  void initState() {
    super.initState();
    bootLog.line('editor-init');
    _warmLibModels();
  }

  /// 预热模型库：名字缓存（2D 标注/操作条） + 条目缓存（P2 轮廓要读 `sil`）。
  /// 库文件缺失/平台不可用 → 静默忽略，2D 回退「库模型」/RRect。
  Future<void> _warmLibModels() async {
    await _reloadLibModels(notify: false);
    if (mounted) setState(() {});
  }

  /// 重读模型库条目（导入/放置后调）。[notify]=false 用于 initState 预热。
  Future<void> _reloadLibModels({bool notify = true}) async {
    List<LibModel> out;
    try {
      out = await _libStore.load();
    } catch (_) {
      out = const <LibModel>[];
    }
    if (!mounted) return;
    if (notify) {
      setState(() => _libModels = out);
    } else {
      _libModels = out;
    }
  }

  /// 单条 upsert：刚导入/刚放置的条目不必等整库重读就能画轮廓。
  void _rememberLibModel(LibModel m) {
    final next = [
      for (final x in _libModels)
        if (x.id != m.id) x,
      m,
    ];
    if (!mounted) {
      _libModels = next;
      return;
    }
    setState(() => _libModels = next);
  }

  /// 用户模型库（测试可注入临时目录；生产是 app 文档目录下的 lib_models.json）。
  LibModelsStore get _libStore => widget.libStore ?? LibModelsStore();

  /// 库条目按 id 索引（painter 每帧要按 item.lib 查 `sil`；条目数一般几十条）。
  Map<String, LibModel> get _libById => {
    for (final m in _libModels) m.id: m,
  };

  @override
  Widget build(BuildContext context) {
    ref.watch(languageProvider); // 切语言 → 整页（底栏/操作条）重建
    final doc = ref.watch(editorDocProvider);
    final plan = doc.plan;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          plan.name,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: JiajiaColors.text1,
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.post_add, size: 20),
            tooltip: t('new_plan'),
            onPressed: () => _newPlan(plan),
          ),
          IconButton(
            icon: const Icon(Icons.auto_stories, size: 20),
            tooltip: t('load_sample'),
            onPressed: () => ref.read(editorDocProvider.notifier).mutate((p) {
              final s = samplePlan();
              p.name = s.name;
              p.importPlan(s);
            }),
          ),
          IconButton(
            icon: const Icon(Icons.undo, size: 20),
            tooltip: t('undo'),
            onPressed: ref.read(editorDocProvider.notifier).canUndo
                ? () => ref.read(editorDocProvider.notifier).undo()
                : null,
          ),
          IconButton(
            icon: const Icon(Icons.redo, size: 20),
            tooltip: t('redo'),
            onPressed: ref.read(editorDocProvider.notifier).canRedo
                ? () => ref.read(editorDocProvider.notifier).redo()
                : null,
          ),
          IconButton(
            icon: const Icon(Icons.save, size: 20),
            tooltip: t('save'),
            onPressed: () => _showSaveDialog(context, plan),
          ),
          IconButton(
            icon: const Icon(Icons.rotate_90_degrees_cw, size: 20),
            tooltip: t('rotate_plan'),
            onPressed: _openRotateDialog,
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
              // 画布。手势全部挂在同一个 GestureDetector（scale 是 pan 的超集）：
              //  单指 → 平移/画墙/拖家具（onScale* 的 pointerCount==1 分支）
              //  双指 → 缩放（pointerCount>=2 分支，接管时丢弃单指草稿）
              //  单击/双击 → 选中 / 墙面板
              // 坑①：同一 detector 不能既写 onPan* 又写 onScale*（框架断言 scale 是超集）
              // 坑②：拆成嵌套两层也不行——外层 scale 识别器会抢走单指拖拽（画墙无反应）
              GestureDetector(
                // 坑③（本 Bug 根因）：CustomPaint 无 child 时该 detector 区域不可命中，
                // 单指拖/画墙事件根本到不了识别器 → 加 SizedBox.expand() 撑满区域
                // + opaque 兜底（实测 3.47.9：仅 opaque 不够，必须有 child 区域）
                behavior: HitTestBehavior.opaque,
                key: const ValueKey('cv'),
                onScaleStart: (d) {
                  if (d.pointerCount == 1) {
                    _panStart(_toLocal(d.focalPoint), plan); // 按当前工具分发
                  }
                },
                onScaleUpdate: (d) {
                  if (d.pointerCount >= 2) {
                    _panCancel(); // 双指接管：丢弃单指草稿/家具拖拽
                    _cam.zoom(_toLocal(d.focalPoint), d.scale);
                    _cam.panBy(d.focalPointDelta);
                    setState(() {});
                  } else {
                    _panUpdateAt(
                      _toLocal(d.focalPoint),
                      d.focalPointDelta,
                      plan,
                    );
                  }
                },
                onScaleEnd: (d) {
                  _panEnd(plan);
                },
                onTapUp: (d) => _handleTap(d.localPosition, plan, c.biggest),
                onDoubleTapDown: (d) =>
                    _handleDoubleTap(d.localPosition, plan, c.biggest),
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (e) => _downLocal = e.localPosition,
                  child: CustomPaint(
                    key: _paintKey,
                    painter: _PlanPainter(
                      plan: plan,
                      cam: _cam,
                      sel: _sel,
                      draft: _tool == EditorTool.wall
                          ? (_wallStart == null
                                ? null
                                : (_wallStart!, _wallCur ?? _wallStart!))
                          : null,
                      rooms: _roomsOf(plan),
                      showAreas: _showAreas,
                      libs: _libById,
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
              // 空画布引导
              if (plan.walls.isEmpty)
                Positioned(
                  top: 12,
                  left: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: JiajiaColors.raised,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: JiajiaColors.line),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('wall_hint'),
                          style: TextStyle(
                            color: JiajiaColors.text2,
                            fontSize: 11,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: TextButton(
                            onPressed: () => _openRoomDialog(),
                            child: Text(
                              t('room_quick_entry'),
                              style: TextStyle(
                                color: JiajiaColors.accent,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              // 选中墙时：快捷操作条
              if (_sel?.type == 'wall')
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 64,
                  child: _WallActionBar(
                    wallId: _sel!.id,
                    plan: plan,
                    onOpen: () => _openWallDialog(_sel!.id),
                    onErase: () => _eraseWall(_sel!.id),
                    onClear: () => setState(() => _sel = null),
                  ),
                ),
              // 选中开洞（门/窗）时：单击选中也给「改尺寸/位置 + 拖动沿墙移动」出口
              if (_sel?.type == 'opening')
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 64,
                  child: _OpeningActionBar(
                    openingId: _sel!.id,
                    plan: plan,
                    onOpen: () => _openOpeningDialog(_sel!.id),
                    onRemove: () => _eraseOpening(_sel!.id),
                    onClear: () => setState(() => _sel = null),
                  ),
                ),
              // 选中房间时：拆/合/删 操作条（原 app 分房入口）
              if (_sel?.type == 'room')
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 64,
                  child: _RoomActionBar(
                    roomIdx: int.tryParse(
                            _sel!.id.replaceFirst('room:', '')) ??
                        0,
                    onSplit: () {
                      final i = _roomIndexOf();
                      if (i != null) _openSplitDialog(i);
                    },
                    onMerge: () {
                      final i = _roomIndexOf();
                      if (i != null) _armMerge(i);
                    },
                    onRemove: () {
                      final i = _roomIndexOf();
                      if (i != null) _removeRoom(i);
                    },
                    onClear: () => setState(() => _sel = null),
                  ),
                ),
              // 选中家具/模型件：删除/取消（v0.1.17 底栏删除工具并入后，
              // 件的删除走这里）
              if (_sel?.type == 'item')
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 64,
                  child: _ItemActionBar(
                    itemId: _sel!.id,
                    plan: plan,
                    onEdit: () => _openItemDialog(_sel!.id),
                    onRemove: () {
                      final id = _sel!.id;
                      // v0.2.2：先记 tex，删件后做 GC（独占文件删除，共享保留）
                      final tex = plan.items[id]?.tex;
                      ref
                          .read(editorDocProvider.notifier)
                          .mutate((p) {
                        p.items.remove(id);
                        _sel = null;
                      });
                      unawaited(PlanTexIo.releaseTex(
                          ref.read(editorDocProvider).plan, tex));
                      _toast(t('deleted_item'));
                    },
                    onClear: () => setState(() => _sel = null),
                  ),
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
                child:                ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  children: [
                    // v0.1.17：底栏只留 4 个主入口，选择常驻最左（防误操作），
                    // 开洞/家具/素材/模型/删除 并入「模块」二级菜单。
                    // Bug 修复：「建房」与「画墙」高亮必须互不影响。
                    // 旧代码两个 chip 都用 EditorTool.wall 做高亮条件 → 按一个两个都亮。
                    // 现在每个 chip 用各自独立的判定：
                    //   · 选择/画墙/模块 → 看 _tool（建房面板打开时让位给「建房」）
                    //   · 建房 → 看 _roomSheetOpen（面板打开期间高亮）
                    _toolChip(
                      t('tool_select'),
                      Icons.touch_app,
                      _tool == EditorTool.select && !_roomSheetOpen,
                      () => _setTool(EditorTool.select),
                    ),
                    _toolChip(
                      t('tool_wall'),
                      Icons.draw,
                      _tool == EditorTool.wall && !_roomSheetOpen,
                      () => _setTool(EditorTool.wall),
                    ),
                    _toolChip(
                      t('tool_room'),
                      Icons.room,
                      _roomSheetOpen,
                      _openRoomDialog,
                    ),
                    _toolChip(
                      t('module'),
                      Icons.category,
                      _tool == EditorTool.furniture && !_roomSheetOpen,
                      _openModuleSheet,
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: () => _cam.fit(_canvasSize, plan),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Icon(
                          Icons.fit_screen,
                          size: 18,
                          color: JiajiaColors.text2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_tool == EditorTool.furniture)
                SizedBox(
                  height: 42,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    children: [
                      if (_pendingModel != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: ActionChip(
                            avatar: Icon(
                              Icons.touch_app,
                              size: 14,
                              color: JiajiaColors.accent,
                            ),
                            label: Text(
                              t('placing_model', args: [
                                _pendingModel!.label,
                                _pendingModel!.place == ModelPlace.wall
                                    ? t('wall_word')
                                    : t('canvas_word'),
                              ]),
                              style: const TextStyle(fontSize: 12),
                            ),
                            backgroundColor: JiajiaColors.accentSoft,
                            side: const BorderSide(color: JiajiaColors.accent),
                          ),
                        )
                      else if (_pendingKind != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: ActionChip(
                            avatar: Icon(
                              Icons.touch_app,
                              size: 14,
                              color: JiajiaColors.accent,
                            ),
                            label: Text(
                              t('placing_canvas', args: [_pendingKindLabel()]),
                              style: const TextStyle(fontSize: 12),
                            ),
                            backgroundColor: JiajiaColors.accentSoft,
                            side: const BorderSide(color: JiajiaColors.accent),
                          ),
                        )
                      else
                        for (final k in FurnitureCatalog.kinds)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(
                                FurnitureCatalog.labelOf(k),
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: _furnKind == k,
                              onSelected: (_) => setState(() {
                                _furnKind = k;
                                // 手动换目录内家具时清掉库模型待放置态，避免串件
                                _pendingLib = null;
                                _pendingLibDims = null;
                              }),
                            ),
                          ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 底栏工具 chip：[active] 由调用方独立判定（不再共用 EditorTool 比较），
  /// 避免「建房」与「画墙」互相点亮。
  Widget _toolChip(
    String label,
    IconData icon,
    bool active,
    VoidCallback onTap,
  ) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ActionChip(
        avatar: Icon(
          icon,
          size: 14,
          color: active ? JiajiaColors.accent : JiajiaColors.text2,
        ),
        label: Text(label, style: const TextStyle(fontSize: 13)),
        backgroundColor: active ? JiajiaColors.accentSoft : JiajiaColors.raised,
        side: BorderSide(
          color: active ? JiajiaColors.accent : JiajiaColors.line,
        ),
        labelStyle: TextStyle(
          color: active ? JiajiaColors.accent : JiajiaColors.text1,
          fontSize: 13,
        ),
        onPressed: onTap,
      ),
    );
  }

  void _setTool(EditorTool t) => setState(() {
    _tool = t;
    _sel = null;
    _wallStart = _wallCur = null;
    if (t != EditorTool.furniture) {
      _pendingModel = null;
      _pendingKind = null;
      _pendingLib = null;
      _pendingLibDims = null;
    }
    _mergeFrom = null;
  });

  // ---------------- 一键建房间 / 面积标注 ----------------

  /// 房间环缓存：户型没变（墙数量+总长一致）时不重算 DFS。
  List<RoomLoop> _roomsOf(FloorPlan p) {
    double sig = 0;
    for (final w in p.walls.values) {
      sig = sig * 31 + w.length;
    }
    final key = '${p.walls.length}:$sig';
    if (key != _roomsSig) {
      _roomsSig = key;
      _rooms = p.roomLoops();
    }
    return _rooms;
  }

  /// 一键建房间：弹尺寸面板 → 在视口中央生成 4 面墙围合矩形（+门）→ 相机 fit。
  /// 面板打开期间「建房」按钮独立高亮（_roomSheetOpen），完成后自动回「选择」。
  void _openRoomDialog() {
    // 「建房」的高亮独立于 _tool：打开面板时只点亮「建房」，
    // 不再让「画墙」跟着一起亮（用户报的按钮串亮 bug）。
    setState(() => _roomSheetOpen = true);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _RoomDialog(
        cam: _cam,
        canvasSize: _canvasSize,
        // 建房完成 → 自动回「选择」，用户不用手动切回
        onCreated: () => _setTool(EditorTool.select),
      ),
    ).then((_) {
      if (!mounted) return;
      setState(() => _roomSheetOpen = false);
    });
  }


  // ---------------- 模块（二级菜单：门/窗/梁柱/楼梯/拆改/特殊墙窗/家具） ----------------

  /// 模块一级菜单：7 个入口 → 二级素材网格 / 家具抽屉 / 拆改面板。
  /// 模块一级菜单：素材入口（门/窗/梁柱/楼梯/特殊墙窗/家具/庭院）+ 拆改，
  /// v0.1.38 新增三个模型搬运入口：全量导出 / 全量导入 / 用户素材。
  void _openModuleSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.5,
        minChildSize: 0.4,
        maxChildSize: 0.75,
        builder: (c, sc) => ListView(
          controller: sc,
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              t('module'),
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
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.door),
                  Icons.door_sliding,
                  () => _openModuleModelsSheet(
                    ModelLeaves.door,
                    ModelItems.ofCategory('门'),
                  ),
                ),
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.window),
                  Icons.crop_square,
                  () => _openModuleModelsSheet(
                    ModelLeaves.window,
                    ModelItems.ofCategory('窗'),
                  ),
                ),
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.columnBeam),
                  Icons.architecture,
                  () => _openModuleModelsSheet(
                    ModelLeaves.columnBeam,
                    ModelItems.byCategories(['柱', '梁']),
                  ),
                ),
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.stair),
                  Icons.escalator,
                  () => _openModuleModelsSheet(
                    ModelLeaves.stair,
                    ModelItems.ofCategory('楼梯'),
                  ),
                ),
                _moduleEntry(t('renovate'), Icons.call_split, _openRenovSheet),
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.specialWallWindow),
                  Icons.opacity,
                  () => _openModuleModelsSheet(
                    ModelLeaves.specialWallWindow,
                    ModelItems.ofCategory('特殊墙窗'),
                  ),
                ),
                // v0.1.31：第 7 入口「家具」→ 单 sheet（5 分类 chips + 素材网格）
                _moduleEntry(t('leaf_furniture'), Icons.bed, _openFurnitureSheet),
                // v0.1.36：第 8 入口「庭院」→ 11 件 CC0/CC-BY 庭院 OBJ
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.courtyard),
                  Icons.park,
                  () => _openModuleModelsSheet(
                    ModelLeaves.courtyard,
                    ModelItems.ofCategory('庭院'),
                  ),
                ),
                // ---- v0.1.38：用户模型搬运（模块页平级入口）----
                _moduleEntry(
                  t('export_all'),
                  Icons.file_upload_outlined,
                  _exportAllUserModels,
                  key: const ValueKey('module_full_export'),
                ),
                _moduleEntry(
                  t('import_all'),
                  Icons.file_download_outlined,
                  _importAllUserModels,
                  key: const ValueKey('module_full_import'),
                ),
                _moduleEntry(
                  ModelLeaves.labelOf(ModelLeaves.userAssets),
                  Icons.folder_special,
                  _openUserAssetsSheet,
                  key: const ValueKey('module_user_assets'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _moduleEntry(
    String label,
    IconData icon,
    VoidCallback onTap, {
    Key? key,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        width: 96,
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: JiajiaColors.raised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: JiajiaColors.line),
        ),
        child: Column(
          children: [
            Icon(icon, size: 20, color: JiajiaColors.accent),
            const SizedBox(height: 4),
            Text(label, style: const TextStyle(color: JiajiaColors.text1, fontSize: 12)),
          ],
        ),
      ),
    );
  }

  /// 模块二级：素材网格（门/窗/梁柱/楼梯/特殊墙窗/庭院 共用）。
  /// 网格 = 导入 tile + 系统素材 + 本叶子分类下的用户模型；长按 tile 导出单件 JSON。
  void _openModuleModelsSheet(String cat, List<ModelSpec> items, {String? subCat}) {
    Navigator.pop(context); // 收一级菜单
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _ModelMenuSheet(
        cat: cat,
        subCat: subCat,
        items: items,
        libStore: _libStore,
        onPickSpec: _startPlacingModel,
        onPickLib: _startPlacingLib,
        onBack: _openModuleSheet,
        onLibsChanged: () => unawaited(_reloadLibModels()),
      ),
    );
  }

  /// 全量导出（v0.1.38）：只导出用户模型（LibModelsStore 全体），
  /// 每条带 libId/cat/subCat/尺寸/颜色/objText；落到用户选的目录。
  Future<void> _exportAllUserModels() async {
    Navigator.pop(context); // 收一级菜单，SnackBar 才看得见
    List<LibModel> models;
    try {
      models = await _libStore.load();
    } catch (_) {
      models = const <LibModel>[];
    }
    String? where;
    try {
      where = await ModelFiles.saveJson(
        fileName: UserModelExportCodec.fileName,
        json: UserModelExportCodec.encodeAll(models),
        dialogTitle: t('dlg_export_user_models'),
      );
    } catch (e) {
      _toast(t('export_failed_reason', args: [_errText(e)]));
      return;
    }
    if (where == null) return; // 用户取消
    _toast(models.isEmpty
        ? t('export_user_empty', args: [where])
        : t('export_user_count', args: [models.length, where]));
  }

  /// 全量导入（v0.1.38）：逐条写回 LibModelsStore，libId 已存在跳过；
  /// 解析失败/缺字段/超闸的条目宽容跳过并计数 → 「导入 N 件，跳过 M 件」。
  /// v0.2.5：文件里有 id 已存在的条目时，先问「其中 N 个模型 ID 已存在，覆盖？」
  /// —— 确认 → 原地覆盖（id 不变），取消 → 走原路径（跳过重复）。
  Future<void> _importAllUserModels() async {
    Navigator.pop(context); // 收一级菜单
    // 覆盖确认框挂 root nav（不用 sheet context：选择器期间 sheet 可能已死）。
    final nav = Navigator.of(context, rootNavigator: true);
    PlatformFile? file;
    try {
      file = await ModelFiles.pickModelFile(
        dialogTitle: t('dlg_import_user_models'),
        jsonOnly: true,
      );
    } catch (e) {
      _toast(t('picker_failed', args: [_errText(e)]));
      return;
    }
    if (file == null) return; // 用户取消
    UserModelImportPayload payload;
    try {
      payload = UserModelImportCodec.decode(await ModelFiles.readText(file));
    } on FormatException catch (e) {
      _toast(e.message);
      return;
    } catch (e) {
      _toast(t('read_user_models_failed', args: [_errText(e)]));
      return;
    }
    // 先数一数「会覆盖几条」：文件里的 id 与库里已有的 id 相同 → 会被覆盖。
    var dupCount = 0;
    try {
      final existing = await _libStore.load();
      final ids = existing.map((m) => m.id).toSet();
      dupCount = payload.models.where((m) => ids.contains(m.id)).length;
    } catch (_) {
      dupCount = 0;
    }
    var overwrite = false;
    if (dupCount > 0) {
      overwrite = await _askOverwrite(
        nav,
        message: t('overwrite_batch_ask', args: [dupCount]),
      );
    }
    UserModelMergeResult r;
    try {
      r = await UserModelMerger.merge(
        _libStore,
        payload.models,
        invalid: payload.invalid,
        overwriteExisting: overwrite,
      );
    } catch (e) {
      _toast(t('import_failed_reason', args: [_errText(e)]));
      return;
    }
    if (!mounted) return;
    await _reloadLibModels(); // 新条目立刻进 2D 轮廓缓存（覆盖后旧剪影也换掉）
    // 覆盖/跳过都要报数，不许静默。
    _toast(r.overwritten > 0
        ? t('import_count_overwrite', args: [r.added, r.overwritten, r.skipped])
        : t('import_count', args: [r.added, r.skipped]));
  }

  /// 用户素材（v0.1.38）：无分类（cat 空/未知）用户模型 + cat=用户素材 的条目。
  void _openUserAssetsSheet() {
    Navigator.pop(context);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _UserAssetsSheet(
        libStore: _libStore,
        onPick: _startPlacingLib,
        onBack: _openModuleSheet,
        onLibsChanged: () => unawaited(_reloadLibModels()),
      ),
    );
  }

  /// 用户模型（kind=lib）放置：与库 tile 同一条路径（_startPlacingLibItem）。
  /// 顺手把条目塞进 [_libModels]：刚导入的条目立刻能画 2D 轮廓，不等整库重读。
  void _startPlacingLib(LibModel m) {
    _rememberLibModel(m);
    _startPlacingLibItem(
      FurnitureTabItem(
        ref: 'lib:${m.id}',
        label: m.name,
        libId: m.id,
        libW: m.wM,
        libD: m.dM,
        libH: m.hM,
      ),
    );
  }

  /// 异常文本截断（平台异常可能带一大段通道信息，SnackBar 只看前 80 字）。
  String _errText(Object e) {
    final s = e.toString();
    return s.length > 80 ? '${s.substring(0, 80)}…' : s;
  }

  /// 模块 → 家具：单个 sheet（5 分类 chips + 素材网格），不另开二级 sheet。
  void _openFurnitureSheet() {
    Navigator.pop(context); // 收一级菜单
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _FurnitureTabSheet(
        onPick: _startPlacingTabItem,
        onBack: _openModuleSheet,
        libStore: _libStore,
        onLibsChanged: () => unawaited(_reloadLibModels()),
      ),
    );
  }

  /// 家具抽屉选中一项 → 复用两条既有的放置路径（不合并）：
  ///  · model 素材（梳妆台/暖气片）→ _startPlacingModel（floor 摆地，放下回选择）
  ///  · kind 家具 → 工具切 furniture + 记 _pendingKind，点画布生成 FurnitureItem
  void _startPlacingTabItem(FurnitureTabItem it) {
    final m = it.model;
    if (m != null) {
      _startPlacingModel(m);
      return;
    }
    if (it.isLib) {
      _startPlacingLibItem(it);
      return;
    }
    final k = it.kind;
    if (k == null) return;
    _setTool(EditorTool.furniture);
    setState(() {
      _furnKind = k;
      _pendingKind = k;
      _pendingLib = null;
      _pendingLibDims = null;
    });
    _toast(t('tap_canvas_place', args: [it.label]));
  }

  /// 模型库条目（kind=lib）：与 kind 家具同一条放置路径（_placeKindItem），
  /// 只是额外带上 lib id 与库尺寸（放下后可双击改尺寸）。
  void _startPlacingLibItem(FurnitureTabItem it) {
    _setTool(EditorTool.furniture);
    // 走这条路径的 lib 件（家具 tab 里的用户模型）也必须能画轮廓：条目缓存
    // 可能还是建页时那份 → 后台重读一次（命中内存，不阻塞放置）。
    if (it.libId != null) unawaited(_reloadLibModels());
    setState(() {
      _furnKind = FurnitureKind.lib;
      _pendingKind = FurnitureKind.lib;
      _pendingLib = it.libId;
      _pendingLibDims = (it.libW ?? 1.0, it.libD ?? 0.6, it.libH ?? 1.0);
    });
    _toast(t('place_lib', args: [it.label]));
  }

  /// 待放置项标题：库模型显示库里的名字，其余按目录 label。
  String _pendingKindLabel() {
    final k = _pendingKind;
    if (k == null) return '';
    if (k == FurnitureKind.lib) {
      return LibModelsStore.nameOf(_pendingLib) ??
          FurnitureCatalog.labelOf(k);
    }
    return FurnitureCatalog.labelOf(k);
  }

  /// 模块 → 拆改：分房间（先做）/ 合并房间（待上线）。
  void _openRenovSheet() {
    Navigator.pop(context);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.4,
        minChildSize: 0.35,
        maxChildSize: 0.6,
        builder: (c, sc) => ListView(
          controller: sc,
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    t('renovate'),
                    style: TextStyle(
                      color: JiajiaColors.text1,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    _openModuleSheet();
                  },
                  child: Text(t('back_to_module'), style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            _renovOption(t('split_room_option'), t('split_room_hint'), true, () {
              Navigator.pop(context);
              _splitSelectedRoom();
            }),
            const SizedBox(height: 8),
            _renovOption(t('merge_room_option'), t('merge_room_hint'), false, () {}),
          ],
        ),
      ),
    );
  }

  Widget _renovOption(String title, String hint, bool enabled, VoidCallback onTap) {
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: JiajiaColors.raised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: JiajiaColors.line),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: enabled ? JiajiaColors.text1 : JiajiaColors.text3,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(hint, style: const TextStyle(color: JiajiaColors.text2, fontSize: 11)),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right,
              size: 18,
              color: enabled ? JiajiaColors.accent : JiajiaColors.text3,
            ),
          ],
        ),
      ),
    );
  }

  /// 拆改·分房间：选中房间 → 拆房对话框；未选 → 提示先选。
  void _splitSelectedRoom() {
    final i = _roomIndexOf();
    if (i == null) {
      _toast(t('split_need_room'));
      return;
    }
    _openSplitDialog(i);
  }

  /// 进入放置模式：门/窗 → 点墙开洞；柱/楼梯/台面五金 → 点地面摆放。
  /// 放置成功后自动回「选择」（v0.1.17 防误操作），选中态保留新件。
  void _startPlacingModel(ModelSpec m) {
    _setTool(EditorTool.furniture);
    _pendingModel = m;
    _toast(m.place == ModelPlace.wall
        ? t('place_model_wall', args: [m.label])
        : t('tap_canvas_place', args: [m.label]));
  }

  void _placeModelItem(Offset local, FloorPlan plan) {
    final m = _pendingModel;
    if (m == null) return;
    final notifier = ref.read(editorDocProvider.notifier);
    final world = _cam.toWorld(local);
    if (m.place == ModelPlace.wall) {
      final hit = _hitWall(plan, world);
      if (hit == null) {
        _toast(t('no_wall_for_opening'));
        return;
      }
      final wall = plan.walls[hit.id]!;
      // 点处投影到墙（offset = 距墙起点 a 的距离）
      final dv = world - wall.a;
      final ab = wall.b - wall.a;
      final alen = ab.length;
      final along = alen == 0 ? 0.0 : (dv.dx * ab.dx + dv.dy * ab.dy) / alen;
      final wM = m.defaultWmm / 1000;
      final off = (along.clamp(0.0, wall.length) - wM / 2)
          .clamp(0.02, wall.length - wM / 2);
      final oid = plan.newId('o');
      notifier.mutate((p) {
        p.openings[oid] = Opening(
          id: oid,
          wallId: hit.id,
          kind: m.kind,
          doorType: m.kind == OpeningKind.door ? m.doorType : DoorType.single,
          offset: m.noLeaf ? along.clamp(0.0, wall.length) : off,
          width: wM,
          sill: m.sillMm / 1000,
          height: m.heightMm / 1000,
          modelId: m.modelId,
        );
      });
      _toast(m.noLeaf
          ? t('cut_opening_item', args: [m.specText])
          : t('opened_item', args: [m.specText]));
      // v0.1.17：放置/开洞确认即回「选择」，防误操作
      _setTool(EditorTool.select);
    } else {
      final fid = plan.newId('i');
      notifier.mutate((p) {
        p.items[fid] = FurnitureItem(
          id: fid,
          kind: m.floorKind ?? FurnitureKind.asset,
          pos: _snapPoint(world, plan),
          // v0.1.36：庭院等 floor 实模素材——挂 modelId 走 models_ext.js 查表，
          // 尺寸取 spec（米）；双击可改（sizeW/D/H 覆盖）。
          modelId: m.modelId,
          sizeW: m.specWmm == null ? null : m.specWmm! / 1000,
          sizeD: m.specDmm == null ? null : m.specDmm! / 1000,
          sizeH: m.specHmm == null ? null : m.specHmm! / 1000,
          // v0.1.37：离地高度（mm）随放置写进物品；spec 为 null → 0（落地）
          offFloorMm: m.offFloorMm ?? 0,
        );
        _sel = _Sel(fid, 'item');
      });
      _toast(t('placed_item', args: [m.label]));
      _setTool(EditorTool.select);
      setState(() => _sel = _Sel(fid, 'item')); // 保留选中新件（_setTool 会清 _sel）
    }
  }

  /// 家具抽屉选的 kind：点画布放下 → 生成 FurnitureItem 并自动回「选择」（铁律）。
  void _placeKindItem(Offset local, FloorPlan plan) {
    final k = _pendingKind;
    if (k == null) return;
    final libId = k == FurnitureKind.lib ? _pendingLib : null;
    final dims = libId == null ? null : _pendingLibDims;
    // v0.1.32：柜类挂原 app 素材模型（真几何）；尺寸按柜类目标尺寸覆盖，
    // 2D 仍画占地框、3D 走 JJ_MODELS fit。
    final cab = FurnitureCatalog.cabinetModel[k];
    final notifier = ref.read(editorDocProvider.notifier);
    final world = _cam.toWorld(local);
    final fid = plan.newId('i');
    notifier.mutate((p) {
      p.items[fid] = FurnitureItem(
        id: fid,
        kind: k,
        pos: _snapPoint(world, plan),
        modelId: libId == null ? cab?.$1 : null,
        // 库模型：记 lib id + 库尺寸（用户双击可改）；其它 kind 保持默认尺寸
        lib: libId,
        sizeW: libId == null ? cab?.$2 : dims?.$1,
        sizeD: libId == null ? cab?.$3 : dims?.$2,
        sizeH: libId == null ? cab?.$4 : dims?.$3,
        // v0.2.7：导入件的默认离地（库条目的 'off'，mm）→ 写实例的 offFloorMm。
        // 非 lib kind 不写（null = 落地，行为与今天一致）。
        // 铁律：楼梯走 elevation，其余走 offFloorMm —— 同一件只写一个字段。
        offFloorMm: libId == null ? null : (_libById[libId]?.offFloorMm ?? 0),
      );
      _sel = _Sel(fid, 'item');
    });
    final label = libId == null
        ? FurnitureCatalog.labelOf(k)
        : (LibModelsStore.nameOf(libId) ?? FurnitureCatalog.labelOf(k));
    _toast(t('placed_item', args: [label]));
    _setTool(EditorTool.select);
    setState(() => _sel = _Sel(fid, 'item')); // 保留选中新件（_setTool 会清 _sel）
  }

  /// 画布（CustomPaint）相对全局的左上角。
  /// 坑④（Flutter 3.47.9 实测）：同一 detector 里不同识别器坐标空间不一致——
  ///  · scale 识别器（onScale*）的 focalPoint 是【全局（窗口）坐标】，
  ///    直接当画布坐标用 toWorld，会把墙整体平移一个画布全局偏移
  ///    （= AppBar 高 + 安全区 ≈ 0.6m，用户反馈"墙起点比手指偏下"的根因）→ 需 _toLocal 转换；
  ///  · tap 识别器（onTapUp/onDoubleTapDown）的 localPosition 是【detector 局部坐标】
  ///    （与画布局部一致，= 全局 - _canvasOrigin()）→ 直接用，不转换；
  ///  · Listener（画布子树）的 localPosition 也是画布局部坐标。
  Offset _canvasOrigin() {
    final r = _paintKey.currentContext?.findRenderObject() as RenderBox?;
    final t = r?.getTransformTo(null);
    if (t == null) return Offset.zero;
    final v = t.getTranslation();
    return Offset(v.x, v.y);
  }

  /// 识别器坐标（全局）→ 画布局部坐标。
  Offset _toLocal(Offset recognizerCoord) => recognizerCoord - _canvasOrigin();

  // ---------------- 新建 / 保存 ----------------

  /// 户型中心（墙 bbox 中点；无墙时取画布中心对应的世界坐标）。
  Vec2 _planCenter(FloorPlan p) {
    if (p.walls.isEmpty) {
      return _cam.toWorld(Offset(
          _canvasSize.width / 2, _canvasSize.height / 2));
    }
    double minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
    for (final w in p.walls.values) {
      minX = math.min(minX, w.a.x);
      maxX = math.max(maxX, w.a.x);
      minY = math.min(minY, w.a.y);
      maxY = math.max(maxY, w.a.y);
      minX = math.min(minX, w.b.x);
      maxX = math.max(maxX, w.b.x);
      minY = math.min(minY, w.b.y);
      maxY = math.max(maxY, w.b.y);
    }
    return Vec2((minX + maxX) / 2, (minY + maxY) / 2);
  }

  /// 旋转整个户型 [deg] 度（绕户型中心刚性旋转）。
  /// 墙上开洞的 offset 是「相对墙起点」的距离 → 刚性变换下不变，无需迁移。
  ///
  /// 【铁律】全图旋转时，房间内所有设施与家具必须与墙同步刚性旋转：
  /// `pos`（位置）和 `rotationDeg`（朝向）两个都要动。只转位置会让 L 型楼梯、
  /// 沙发等带朝向的件看起来「没转」。以后改本方法或新增坐标变换（镜像/整体搬移），
  /// 先检查 墙 / 开洞 / 家具位置 / 家具朝向 四类是否全部同步。
  void _applyRotate(double deg) {
    if (deg == 0) return;
    // 归一化到 0..359：滑杆可能给出负值或超过 360 的值（Dart 的 % 对正除数恒非负）
    final d = deg % 360;
    final notifier = ref.read(editorDocProvider.notifier);
    notifier.mutate((p) {
      final c = _planCenter(p);
      final r = d * math.pi / 180;
      final cos = math.cos(r), sin = math.sin(r);
      Vec2 rot(Vec2 v) => Vec2(
            c.x + (v.x - c.x) * cos - (v.y - c.y) * sin,
            c.y + (v.x - c.x) * sin + (v.y - c.y) * cos,
          );
      for (final w in p.walls.values.toList()) {
        p.walls[w.id] = Wall(
          id: w.id,
          a: rot(w.a),
          b: rot(w.b),
          thickness: w.thickness,
          height: w.height,
        );
      }
      for (final i in p.items.values) {
        // 位置与朝向同步刚性旋转（见方法注释里的铁律）
        i.pos = rot(i.pos);
        i.rotationDeg = ((i.rotationDeg + d) % 360).abs();
      }
    });
    _sel = null;
    _cam.fit(_canvasSize, ref.read(editorDocProvider).plan);
    setState(() {});
    _toast(t('rotated', args: [deg]));
  }

  void _openRotateDialog() {
    final plan = ref.read(editorDocProvider).plan;
    if (plan.walls.isEmpty) {
      _toast(t('no_walls_to_rotate'));
      return;
    }
    double angle = 0;
    showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c2, setS) => AlertDialog(
          backgroundColor: JiajiaColors.surface,
          title: Text(
            t('rotate_plan'),
            style: const TextStyle(color: JiajiaColors.text1, fontSize: 16),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t('current_angle', args: [angle]),
                style: const TextStyle(color: JiajiaColors.text2, fontSize: 12),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final d in const [90.0, 180.0, 270.0])
                    ChoiceChip(
                      label: Text('${d.round()}°'),
                      selected: angle == d,
                      onSelected: (_) => setS(() => angle = d),
                      labelStyle: const TextStyle(fontSize: 12),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Slider(
                value: angle,
                min: 0,
                max: 359,
                divisions: 359,
                label: '${angle.round()}°',
                onChanged: (v) => setS(() => angle = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: Text(t('cancel'),
                  style: const TextStyle(color: JiajiaColors.text2)),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(c);
                _applyRotate(angle.round() % 360);
              },
              child: Text(
                t('apply_rotate'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 保存：先弹文件名输入框（可改名），再写 plans/<名称>.json。
  void _showSaveDialog(BuildContext context, FloorPlan plan) {
    final controller = TextEditingController(text: plan.name);
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: JiajiaColors.surface,
        title: Text(
          t('save_plan_title'),
          style: const TextStyle(color: JiajiaColors.text1, fontSize: 16),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              maxLength: 40,
              style: const TextStyle(color: JiajiaColors.text1, fontSize: 14),
              decoration: InputDecoration(
                labelText: t('file_name'),
                helperText: t('save_helper'),
              ),
            ),
            const SizedBox(height: 4),
            // 另存到外部目录（SAF）：重装 app 不会丢，可直接分享/备份。
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: () async {
                  // 导出文件里的 name 与文件名保持一致（导回来显示同一个名字）；
                  // 只改这份 JSON 拷贝，不动编辑器里的 plan.name。
                  final name = PlanStore.sanitizeName(controller.text);
                  final data =
                      jsonDecode(plan.toJsonString()) as Map<String, dynamic>;
                  data['name'] = name;
                  Navigator.pop(c);
                  await _exportExternal(context, plan,
                      fileName: '$name.json', json: jsonEncode(data));
                },
                icon: const Icon(Icons.save_alt,
                    size: 16, color: JiajiaColors.accent),
                label: Text(
                  t('save_as_external'),
                  style: const TextStyle(fontSize: 12, color: JiajiaColors.text1),
                ),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: JiajiaColors.line),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child:
                Text(t('cancel'), style: const TextStyle(color: JiajiaColors.text2)),
          ),
          FilledButton(
            onPressed: () async {
              final name = PlanStore.sanitizeName(controller.text);
              ref.read(editorDocProvider.notifier).mutate((p) {
                p.name = name;
              });
              Navigator.pop(c);
              await _save(c, ref.read(editorDocProvider).plan);
            },
            child: Text(
              t('save'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  /// 另存到外部目录（系统「另存为」）：写用户选的目录，重装 app 不丢。
  /// 与 [_save]（私有 plans/ 目录）互不影响；取消选择时静默返回。
  /// [json] 可覆盖导出内容（对话框改名时用），默认写当前 plan。
  Future<void> _exportExternal(BuildContext context, FloorPlan plan,
      {String? fileName, String? json}) async {
    final name = fileName ?? '${PlanStore.sanitizeName(plan.name)}.json';
    try {
      // v0.3.0：导出时把本户型引用的庭院照片（texFiles，base64）一并塞进 JSON，
      // 单文件自带贴图；无贴图时与旧格式逐字节等价（不加空键）。
      final body = json ?? await PlanTexIo.encodePlan(plan);
      final saved = await PlanIo.exportJson(
        fileName: name,
        json: body,
      );
      if (saved == null) return; // 用户取消：不提示
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(t('exported_to', args: [PlanIo.displayLocation(saved, name)])),
      ));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t('export_failed'))));
    }
  }

  void _newPlan(FloorPlan plan) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: JiajiaColors.surface,
        title: Text(t('new_plan'), style: const TextStyle(color: JiajiaColors.text1)),
        content: Text(
          t('clear_canvas_q'),
          style: const TextStyle(color: JiajiaColors.text2),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('cancel')),
          ),
          TextButton(
            onPressed: () {
              ref.read(editorDocProvider.notifier).mutate((p) {
                p.name = '新建户型';
                p.walls.clear();
                p.openings.clear();
                p.items.clear();
              });
              _sel = null;
              _wallStart = _wallCur = null;
              _cam.pan = const Offset(60, 60);
              _cam.ppm = 90;
              setState(() {});
              Navigator.pop(context);
            },
            child: Text(
              t('create_new'),
              style: const TextStyle(color: JiajiaColors.accent),
            ),
          ),
        ],
      ),
    );
  }

  /// 当前存储：注入优先（单测），否则生产默认。
  PlanStore get _store => widget.store ?? PlanStore();

  /// 测试/调试用：当前相机平移量（T4 断言「相机没被拖动」）。
  Offset get cameraPan => _cam.pan;

  Future<void> _save(BuildContext context, FloorPlan plan) async {
    try {
      // v0.1.33：保存到私有目录；导入来的户型再回写一次原文件（同次 JSON 字节）
      final msg = await PlanIo.saveAndSync(_store, plan);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(t('save_failed'))));
      }
    }
  }

  // ---------------- 单指 pan（按工具分发） ----------------

  /// 画墙吸附（原 app 式）：
  ///  ① 端点磁吸：靠近任意已有墙的端点（屏幕 ~14px 内）→ 精确吸附到该端点，墙与墙自动衔接；
  ///  ② 45° 角锁定：方向接近 0/45/90°/135°/…（±5° 内）→ 锁到精确角度，房间四壁更直；
  ///  ③ 兜底 0.05m 细网格（原 0.1m 会把起点拉离手指，改细网格降低偏移）。
  Vec2 _snapPoint(Vec2 w, FloorPlan plan, {Vec2? anchor}) {
    final r = math.max(0.2, 14 / _cam.ppm);
    Vec2? best;
    double bd = r;
    for (final wall in plan.walls.values) {
      for (final e in [wall.a, wall.b]) {
        final d = w.distanceTo(e);
        if (d < bd) {
          bd = d;
          best = e;
        }
      }
    }
    if (best != null) return best;
    if (anchor != null) {
      final dv = w - anchor;
      if (dv.length > 0.15) {
        final ang = math.atan2(dv.dy, dv.dx);
        final step = math.pi / 4;
        final near = (ang / step).round() * step;
        if ((ang - near).abs() < 0.09) {
          final dist = dv.length;
          w = anchor + Vec2(math.cos(near), math.sin(near)) * dist;
        }
      }
    }
    final g = 0.05;
    return Vec2((w.dx / g).round() * g, (w.dy / g).round() * g);
  }

  void _panStart(Offset local, FloorPlan plan) {
    // 画墙起点用「手指按下」位置（_downLocal），而非 scale 接受后的位置——
    // scale 识别器有 touchSlop（~18px），起点会跟着首段位移漂移（"墙起点偏下"的根因）
    final downLocal = _downLocal ?? local;
    final world = _cam.toWorld(downLocal);
    switch (_tool) {
      case EditorTool.wall:
        _wallStart = _snapPoint(world, plan);
        _wallCur = _wallStart;
        setState(() {});
      case EditorTool.select:
        final hit = _hitTest(plan, world);
        // v0.1.33 T4：拖物品的判定不能只看「精确命中已选物品」——手指稍偏
        // 0.05m 就落进相机平移分支（用户报「选中茶几一拖整个户型图在动」）。
        //   ① 精确命中物品（无论是否被选）→ 按下即选中并进入拖物品；
        //   ② 未精确命中，但按点贴着「已选物品」中心（≤ 半对角线 + 0.35m）
        //      且没命中墙 → 仍算拖物品（贴着它拖 = 拖它；空白远处拖 = 移相机）。
        _draggingItem = false;
        if (hit != null && hit.type == 'item') {
          _draggingItem = true;
          if (hit.id != _sel?.id) {
            setState(() => _sel = hit); // 按下即选中（原 app「长按模型再拖」语义）
          }
        } else if (_sel?.type == 'item' && hit?.type != 'wall') {
          final item = plan.items[_sel!.id];
          if (item != null) {
            final (fw, fd) = item.footprint;
            final reach = math.sqrt(fw * fw + fd * fd) / 2 + 0.35;
            _draggingItem = world.distanceTo(item.pos) <= reach;
          }
        }
        _draggingOpening =
            hit != null && hit.id == _sel?.id && hit.type == 'opening';
        // 按住「选中的墙」→ 平移该墙（含墙上门窗）；按住别处 → 平移相机
        _draggingWall = hit != null && hit.type == 'wall' && hit.id == _sel?.id;
        // v0.1.22：选中房间 + 点在房间内 + 没命中墙/门/家具 → 拖整间房
        _draggingRoom = hit == null && _sel?.type == 'room' &&
            (() {
              final idx = int.tryParse(_sel!.id.replaceFirst('room:', ''));
              if (idx == null) return false;
              final rooms = _roomsOf(plan);
              if (idx < 0 || idx >= rooms.length) return false;
              return plan.roomContains(rooms[idx], world);
            })();
        break;
      default:
        break;
    }
  }

  /// 单指移动（scale 识别器的 1 指分支）：local=当前指位，delta=指位移。
  void _panUpdateAt(Offset local, Offset delta, FloorPlan plan) {
    switch (_tool) {
      case EditorTool.wall:
        _wallCur = _snapPoint(_cam.toWorld(local), plan, anchor: _wallStart);
        setState(() {});
      case EditorTool.select:
        if (_draggingOpening && _sel != null) {
          // 开洞沿墙拖动改位置：投影到墙起点距离 clamp 到墙内
          ref.read(editorDocProvider.notifier).mutate((p2) {
            final o = p2.openings[_sel!.id];
            final w = o == null ? null : p2.walls[o.wallId];
            if (o == null || w == null) return;
            final worldNow = _cam.toWorld(local);
            final ab = w.b - w.a;
            final alen2 = ab.dx * ab.dx + ab.dy * ab.dy;
            if (alen2 < 1e-12) return;
            final dv = worldNow - w.a;
            final t = (dv.dx * ab.dx + dv.dy * ab.dy) / alen2;
            o.offset =
                (t * math.sqrt(alen2) - o.width / 2).clamp(0.02, math.max(0.02, w.length - o.width - 0.02));
          }, record: false);
        } else if (_draggingWall && _sel != null) {
          // 墙 a 端点是 final → 重建 Wall；墙上开洞按 wallId 跟随，无需迁移
          ref.read(editorDocProvider.notifier).mutate((p2) {
            final w = p2.walls[_sel!.id];
            if (w == null) return;
            final d = Vec2(delta.dx / _cam.ppm, delta.dy / _cam.ppm);
            p2.walls[w.id] = Wall(
              id: w.id,
              a: w.a + d,
              b: w.b + d,
              thickness: w.thickness,
              height: w.height,
            );
          }, record: false);
        } else if (_draggingItem && _sel != null) {
          ref.read(editorDocProvider.notifier).mutate((p2) {
            final item = p2.items[_sel!.id];
            if (item == null) return;
            item.pos =
                item.pos + Vec2(delta.dx / _cam.ppm, delta.dy / _cam.ppm);
          }, record: false);
        } else if (_draggingRoom && _sel != null && _sel!.type == 'room') {
          // v0.1.22：移动整间房 — 偏移该房间所有墙端点
          final idx = int.tryParse(_sel!.id.replaceFirst('room:', ''));
          if (idx != null) {
            ref.read(editorDocProvider.notifier).mutate((p2) {
              final rooms = p2.roomLoops();
              if (idx < 0 || idx >= rooms.length) return;
              final d = Vec2(delta.dx / _cam.ppm, delta.dy / _cam.ppm);
              for (final w in rooms[idx].walls) {
                p2.walls[w.id] = Wall(
                  id: w.id,
                  a: w.a + d,
                  b: w.b + d,
                  thickness: w.thickness,
                  height: w.height,
                );
              }
            }, record: false);
          }
        } else {
          _cam.panBy(delta);
          setState(() {});
        }
      default:
        _cam.panBy(delta);
        setState(() {});
    }
  }

  void _panEnd(FloorPlan plan) {
    _downLocal = null;
    if (_tool == EditorTool.wall) {
      // 画墙结束 → 自动回「选择」工具（防误操作连画），新墙仍保持选中
      final newWallId = _commitWallDraft(plan);
      if (newWallId != null) {
        _setTool(EditorTool.select);
        // _setTool 会清 _sel，需再 setState 回设新墙选中（沿用放置模型的既有做法）
        setState(() => _sel = _Sel(newWallId, 'wall'));
      }
      // 画墙会改变房间环（围合/拆开/删段）：切回选择后校验 _sel 是否仍有效，
      // 房间已不存在时必须清掉，否则 _RoomActionBar 用旧 room 索引会越界崩。
      _clearSelIfInvalid();
      return;
    }
    switch (_tool) {
      case EditorTool.select:
        if (_draggingWall) {
          ref.read(editorDocProvider.notifier).mutate((p2) {}, record: true);
          _draggingWall = false;
        }
        if (_draggingItem) {
          ref.read(editorDocProvider.notifier).mutate((p2) {}, record: true);
          _draggingItem = false;
        }
        if (_draggingOpening) {
          ref.read(editorDocProvider.notifier).mutate((p2) {}, record: true);
          _draggingOpening = false;
        }
        if (_draggingRoom) {
          ref.read(editorDocProvider.notifier).mutate((p2) {}, record: true);
          _draggingRoom = false;
        }
      default:
        break;
    }
  }

  void _panCancel() {
    // 双指缩放抢走手势：取消画墙草稿 / 家具拖拽 / 墙拖动 / 房间拖动
    _wallStart = _wallCur = null;
    _downLocal = null;
    _draggingItem = false;
    _draggingOpening = false;
    _draggingWall = false;
    _draggingRoom = false;
    setState(() {});
  }

  /// 提交画墙草稿。返回新墙 id（未成墙——起点终点太近——返回 null）。
  /// 选中态由调用方设置（切工具会清 _sel，故需在切工具之后再回设）。
  String? _commitWallDraft(FloorPlan plan) {
    final s = _wallStart, c = _wallCur;
    _wallStart = _wallCur = null;
    if (s == null || c == null || s.distanceTo(c) < 0.05) return null;
    HapticFeedback.lightImpact();
    String? newId;
    ref.read(editorDocProvider.notifier).mutate((p) {
      final id = p.newId('w');
      newId = id;
      p.walls[id] = Wall(id: id, a: s, b: c);
    });
    return newId;
  }

  // ---------------- 点击 / 双击 ----------------

  void _handleTap(Offset local, FloorPlan plan, Size canvas) {
    final notifier = ref.read(editorDocProvider.notifier);
    final world = _cam.toWorld(local);

    switch (_tool) {
      case EditorTool.wall:
        final hit = _hitWall(plan, world);
        setState(() => _sel = hit);
        break;
      case EditorTool.select:
        final hit = _hitTest(plan, world);
        if (hit != null) {
          _mergeFrom = null;
          setState(() => _sel = hit);
        } else {
          // 点空处 → 选房间（原 app 分房/合并入口）
          final rooms = _roomsOf(plan);
          var idx = -1;
          for (var i = 0; i < rooms.length; i++) {
            if (plan.roomContains(rooms[i], world)) {
              idx = i;
              break;
            }
          }
          if (idx < 0) {
            setState(() => _sel = null);
            _mergeFrom = null;
          } else {
            final rooms2 = _roomsOf(plan);
            if (_mergeFrom != null &&
                _mergeFrom! >= 0 &&
                _mergeFrom! < rooms2.length) {
              _tryMerge(rooms2[_mergeFrom!], rooms2[idx]);
              _mergeFrom = null;
              setState(() => _sel = null);
            } else {
              setState(() => _sel = _Sel('room:$idx', 'room'));
            }
          }
        }
        break;
      case EditorTool.opening:
        final wallSel = _hitWall(plan, world);
        if (wallSel != null) {
          _openWallDialog(wallSel.id);
        } else {
          _toast(t('no_wall_draw_first'));
        }
        break;
      case EditorTool.furniture:
        if (_pendingModel != null) {
          _placeModelItem(local, plan);
        } else if (_pendingKind != null) {
          _placeKindItem(local, plan);
        } else {
          notifier.mutate((p) {
            final id = p.newId('i');
            p.items[id] = FurnitureItem(
              id: id,
              kind: _furnKind,
              pos: _snapPoint(world, plan),
              rotationDeg: 0,
            );
            _sel = _Sel(id, 'item');
          });
        }
        break;
      case EditorTool.erase:
        final hit = _hitTest(plan, world);
        if (hit == null) {
          _toast(t('nothing_hit'));
          return;
        }
        // v0.2.2：删件时带走贴图（独占删文件，共享保留）
        final hitTex =
            hit.type == 'item' ? plan.items[hit.id]?.tex : null;
        notifier.mutate((p) {
          if (hit.type == 'wall') {
            p.openings.removeWhere((_, o) => o.wallId == hit.id);
            p.walls.remove(hit.id);
          } else if (hit.type == 'item') {
            p.items.remove(hit.id);
          } else {
            p.openings.remove(hit.id);
          }
          if (_sel?.id == hit.id) _sel = null;
        });
        if (hitTex != null) {
          unawaited(PlanTexIo.releaseTex(
              ref.read(editorDocProvider).plan, hitTex));
        }
        break;
    }
  }

  void _handleDoubleTap(Offset local, FloorPlan plan, Size canvas) {
    final world = _cam.toWorld(local);
    // 双击开洞（门/窗）→ 改参数对话框（宽度/边距/离地高度/洞高/门型）
    final oHit = _hitTest(plan, world);
    if (oHit != null && oHit.type == 'opening') {
      _openOpeningDialog(oHit.id);
      return;
    }
    if (oHit != null && oHit.type == 'item') {
      _openItemDialog(oHit.id); // v0.1.20：双击物品→改尺寸/旋转
      return;
    }
    final wh = _hitWall(plan, world);
    if (wh != null) {
      _openWallDialog(wh.id);
    } else {
      _cam.fit(canvas, plan);
      setState(() {});
    }
  }

  void _openOpeningDialog(String openingId) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: JiajiaColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (_) => _OpeningDialog(
        openingId: openingId,
        onApplied: () => _setTool(EditorTool.select),
      ),
    );
  }

  void _eraseWall(String wallId) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.openings.removeWhere((_, o) => o.wallId == wallId);
      p.walls.remove(wallId);
      if (_sel?.id == wallId) _sel = null;
    });
    setState(() {});
  }

  void _eraseOpening(String openingId) {
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.openings.remove(openingId);
      if (_sel?.id == openingId) _sel = null;
    });
    setState(() {});
  }

  void _openItemDialog(String itemId) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: JiajiaColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (_) => _ItemDialog(
        itemId: itemId,
        onApplied: () => _setTool(EditorTool.select),
      ),
    );
  }

  void _toast(String m) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(m)));
  }

  // ---------------- 房间操作：拆 / 合 / 删（原 app「分房/合并」） ----------------

  int? _roomIndexOf() {
    if (_sel?.type != 'room') return null;
    final n = int.tryParse(_sel!.id.replaceFirst('room:', ''));
    return n;
  }

  /// 选中态是否仍指向 plan 中存在的对象；房间索引失效（拆房/删墙后房间没了）
  /// 即清空 _sel —— 底栏操作条按索引取房间，留着旧索引会 RangeError。
  void _clearSelIfInvalid() {
    final sel = _sel;
    if (sel == null) return;
    final plan = ref.read(editorDocProvider).plan;
    bool valid;
    switch (sel.type) {
      case 'room':
        final idx = int.tryParse(sel.id.replaceFirst('room:', ''));
        valid = idx != null && idx >= 0 && idx < plan.roomLoops().length;
        break;
      case 'wall':
        valid = plan.walls.containsKey(sel.id);
        break;
      case 'opening':
        valid = plan.openings.containsKey(sel.id);
        break;
      case 'item':
        valid = plan.items.containsKey(sel.id);
        break;
      default:
        valid = false;
    }
    if (!valid) {
      setState(() {
        _sel = null;
        _mergeFrom = null;
      });
    }
  }

  /// 点「合并」后：记录来源房间，等用户点相邻房间。
  void _armMerge(int idx) {
    _mergeFrom = idx;
    _toast(t('merge_pick_neighbor'));
    setState(() {});
  }

  void _tryMerge(RoomLoop a, RoomLoop b) {
    final plan = ref.read(editorDocProvider).plan;
    final shared = plan.sharedWallBetween(a, b);
    if (shared == null) {
      _toast(t('not_adjacent'));
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    showDialog(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: JiajiaColors.surface,
        title: Text(t('merge_title'), style: const TextStyle(color: JiajiaColors.text1)),
        content: Text(
          t('merge_body'),
          style: const TextStyle(color: JiajiaColors.text2),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: Text(t('cancel')),
          ),
          TextButton(
            onPressed: () {
              ref.read(editorDocProvider.notifier).mutate((p) {
                p.mergeRooms(a, b);
              });
              _sel = null;
              _mergeFrom = null;
              Navigator.pop(c);
              messenger?.showSnackBar(
                SnackBar(content: Text(t('merged'))),
              );
            },
            child: Text(t('merge_action'),
                style: const TextStyle(color: JiajiaColors.accent)),
          ),
        ],
      ),
    );
  }

  /// 拆房面板（DSS 同款，坑⑤）：方向（竖/横）+ 位置比例 + 是否加门。
  void _openSplitDialog(int roomIdx) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: JiajiaColors.surface,
      builder: (_) => _SplitDialog(roomIdx: roomIdx),
    );
  }

  /// 删除房间：删不共用的墙（外墙保留）。
  void _removeRoom(int roomIdx) {
    final plan = ref.read(editorDocProvider).plan;
    final rooms = plan.roomLoops();
    if (roomIdx < 0 || roomIdx >= rooms.length) {
      _toast(t('room_changed'));
      _sel = null;
      return;
    }
    final loop = rooms[roomIdx];
    final messenger = ScaffoldMessenger.maybeOf(context);
    showDialog(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: JiajiaColors.surface,
        title: Text(t('remove_room_title'), style: const TextStyle(color: JiajiaColors.text1)),
        content: Text(
          t('remove_room_body'),
          style: const TextStyle(color: JiajiaColors.text2),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: Text(t('cancel')),
          ),
          TextButton(
            onPressed: () {
              var n = 0;
              ref.read(editorDocProvider.notifier).mutate((p) {
                n = p.removeRoomWalls(loop);
              });
              _sel = null;
              Navigator.pop(c);
              messenger?.showSnackBar(SnackBar(
                content: Text(n > 0
                    ? t('removed_walls', args: [n])
                    : t('room_all_shared')),
              ));
            },
            child: Text(t('delete'),
                style: const TextStyle(color: JiajiaColors.accent)),
          ),
        ],
      ),
    );
  }

  /// 墙的完整编辑面板：尺寸 mm（长/墙高/墙厚）+ 开洞（门型/离墙距离/宽/高）。
  void _openWallDialog(String wallId) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: JiajiaColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (_) => _WallDialog(
        wallId: wallId,
        onApplied: () => _setTool(EditorTool.select),
      ),
    );
  }

  // ---------------- 命中检测 ----------------

  /// 点 p 在墙 a→b 上的投影参数 t∈[0,1]（越界则夹取）。
  double? _paramOnWall(Wall wall, Vec2 p) {
    final abx = wall.b.dx - wall.a.dx;
    final aby = wall.b.dy - wall.a.dy;
    final len2 = abx * abx + aby * aby;
    if (len2 < 1e-6) return null;
    final t = ((p.dx - wall.a.dx) * abx + (p.dy - wall.a.dy) * aby) / len2;
    return t.clamp(0.0, 1.0);
  }

  _Sel? _hitWall(FloorPlan plan, Vec2 w) {
    // v0.1.18：命中修复。旧实现 best 初值 0.3 把容差封顶 0.3m——fit 缩放下
    // 只有 ~18px，手指一偏就点不中墙（「有时无法选中」）。现按墙厚/2+0.45
    // 的容差取最近的一根，手机上一根墙的命中宽度 ≈ 手指大小。
    _Sel? bestHit;
    double best = double.infinity;
    for (final wall in plan.walls.values) {
      final t = _paramOnWall(wall, w);
      if (t == null) continue;
      final proj = wall.a + (wall.b - wall.a) * t;
      final d = w.distanceTo(proj);
      if (d < wall.thickness / 2 + 0.45 && d < best) {
        best = d;
        bestHit = _Sel(wall.id, 'wall');
      }
    }
    return bestHit;
  }

  _Sel? _hitTest(FloorPlan plan, Vec2 w) {
    // v0.1.21 修复：开洞命中必须同时满足 ①点在墙命中带内（垂直距离 ≤ 墙厚/2+0.35）
    // ②投影 offset 落在洞宽±容差内。旧代码只查投影不查距离，两扇相邻墙的门
    // 在角落处互相"抢命中"（如左上单门被右上双门截走）。
    _Sel? bestOpen;
    double bestOpenScore = double.infinity;
    for (final o in plan.openings.values) {
      final wall = plan.walls[o.wallId];
      if (wall == null) continue;
      final t = _paramOnWall(wall, w);
      if (t == null) continue;
      // ① 垂直距离门槛
      final proj = wall.a + (wall.b - wall.a) * t;
      final dist = w.distanceTo(proj);
      if (dist > wall.thickness / 2 + 0.35) continue;
      // ② offset 命中带
      final off = wall.length * t;
      if ((off - o.offset).abs() < o.width / 2 + 0.15) {
        // 取最近（垂直距离最小）的开洞，避免同一条墙上两个门重叠时误选
        if (dist < bestOpenScore) {
          bestOpenScore = dist;
          bestOpen = _Sel(o.id, 'opening');
        }
      }
    }
    if (bestOpen != null) return bestOpen;
    // 【命中顺序：开洞 → 物品 → 墙】物品贴墙摆放（靠墙圆柱/包管等）时，物品
    // 中心到墙中线的距离往往小于墙命中容差（墙厚/2 + 0.45m），若先判墙则点物品
    // 永远先命中墙 → 物品选不中、拖不动、双击改不了尺寸。故物品命中必须优先于墙。
    // 物品只在自身 footprint ±0.18m 内命中，不影响离物品稍远处选墙。
    for (final i in plan.items.values) {
      final (fw, fd) = i.footprint;
      final c = math.cos(i.rotationDeg * math.pi / 180);
      final s = math.sin(i.rotationDeg * math.pi / 180);
      final dx = w.dx - i.pos.dx;
      final dy = w.dy - i.pos.dy;
      final lx = dx * c + dy * s;
      final ly = -dx * s + dy * c;
      if (lx.abs() < fw / 2 + 0.18 && ly.abs() < fd / 2 + 0.18) {
        return _Sel(i.id, 'item');
      }
    }
    final walls = _hitWall(plan, w);
    if (walls != null) return walls;
    return null;
  }
}

/// 物品显示名：素材模型 > 库模型（含缓存回退）> 目录 label。
/// 2D 标注 / 操作条 / 编辑面板三处共用，避免三份不一致。
String _itemLabelOf(FurnitureItem i) {
  final mid = i.modelId;
  if (mid != null) {
    // v0.1.36：庭院等 floor 实模素材的显示名从 ModelSpec 取（ModelAssets 只认原 app 数字 id）
    final spec = ModelItems.byId(mid);
    if (spec != null) return spec.label;
    return ModelAssets.byId(mid)?.label ?? FurnitureCatalog.labelOf(i.kind);
  }
  if (i.kind == FurnitureKind.lib) {
    return LibModelsStore.nameOf(i.lib) ?? FurnitureCatalog.labelOf(i.kind);
  }
  return FurnitureCatalog.labelOf(i.kind);
}

/// 选中家具/模型件的操作条：删除/取消（底栏删除工具并入后的件删除入口）。
class _ItemActionBar extends ConsumerWidget {
  final String itemId;
  final FloorPlan plan;
  final VoidCallback onEdit;
  final VoidCallback onRemove;
  final VoidCallback onClear;
  const _ItemActionBar({
    required this.itemId,
    required this.plan,
    required this.onEdit,
    required this.onRemove,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = plan.items[itemId];
    if (item == null) return const SizedBox.shrink();
    final label = _itemLabelOf(item);
    return Container(
      color: JiajiaColors.raised,
      child: SafeArea(
        // 英文标签（Size/Delete/Cancel…）比中文长：整条可横向滚动，
        // 360 宽也不会 RenderFlex 溢出（中文本来就不用滑）。
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 132,
                child: Text(
                  t('item_bar_hint', args: [label]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
                ),
              ),
              _act(t('act_size'), Icons.straighten, onEdit),
              _act(t('act_delete'), Icons.delete_outline, onRemove),
              _act(t('act_cancel'), Icons.close, onClear),
            ],
          ),
        ),
      ),
    );
  }

  Widget _act(String label, IconData icon, VoidCallback cb) => Padding(
        padding: const EdgeInsets.only(left: 4),
        child: TextButton.icon(
          icon: Icon(icon, size: 15),
          // 英文标签更长（Size/Delete/Cancel）：压紧内边距 + 单行省略，
          // 三个按钮 + 左侧提示在同一行里 360 宽也不溢出（v0.1.50）。
          label: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          style: TextButton.styleFrom(
            minimumSize: Size.zero,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
          ),
          onPressed: cb,
          ),
      );
}

/// 选中开洞（门/窗）的操作条：改尺寸/位置 + 沿墙拖动提示 + 删除。
class _OpeningActionBar extends StatelessWidget {
  final String openingId;
  final FloorPlan plan;
  final VoidCallback onOpen;
  final VoidCallback onRemove;
  final VoidCallback onClear;

  const _OpeningActionBar({
    required this.openingId,
    required this.plan,
    required this.onOpen,
    required this.onRemove,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final o = plan.openings[openingId];
    if (o == null) return const SizedBox.shrink();
    return Container(
      color: JiajiaColors.raised,
      child: SafeArea(
        // 英文标签（Size/Delete/Cancel…）比中文长：整条可横向滚动，
        // 360 宽也不会 RenderFlex 溢出（中文本来就不用滑）。
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 132,
                child: Text(
                  t('opening_bar_hint', args: [o.label]),
                  maxLines: 1,
                  style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _act(t('act_size'), Icons.straighten, onOpen),
              _act(t('act_remove_opening'), Icons.delete_outline, onRemove),
              _act(t('act_cancel'), Icons.close, onClear),
            ],
          ),
        ),
      ),
    );
  }

  Widget _act(String label, IconData icon, VoidCallback cb) => Padding(
        padding: const EdgeInsets.only(left: 4),
        child: TextButton.icon(
          icon: Icon(icon, size: 15),
          // 英文标签更长（Size/Delete/Cancel）：压紧内边距 + 单行省略，
          // 三个按钮 + 左侧提示在同一行里 360 宽也不溢出（v0.1.50）。
          label: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          style: TextButton.styleFrom(
            minimumSize: Size.zero,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
          ),
          onPressed: cb,
          ),
      );
}

/// 选中墙时的快捷操作条。
class _WallActionBar extends StatelessWidget {
  final String wallId;
  final FloorPlan plan;
  final VoidCallback onOpen;
  final VoidCallback onErase;
  final VoidCallback onClear;

  const _WallActionBar({
    required this.wallId,
    required this.plan,
    required this.onOpen,
    required this.onErase,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final wall = plan.walls[wallId];
    if (wall == null) return const SizedBox.shrink();
    final opens = plan.openings.values.where((o) => o.wallId == wallId).length;
    return Container(
      color: JiajiaColors.raised,
      child: SafeArea(
        // 英文标签（Size/Delete/Cancel…）比中文长：整条可横向滚动，
        // 360 宽也不会 RenderFlex 溢出（中文本来就不用滑）。
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 132,
                child: Text(
                  t('wall_bar_hint', args: [
                    wallId,
                    toMm(wall.length),
                    toMm(wall.thickness),
                    opens,
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    color: JiajiaColors.text2,
                  ),
                ),
              ),
              _act(t('act_add_opening'), Icons.add_comment, onOpen),
              _act(t('act_delete_wall'), Icons.delete_outline, onErase),
              _act(t('act_cancel'), Icons.close, onClear),
            ],
          ),
        ),
      ),
    );
  }

  Widget _act(String label, IconData icon, VoidCallback cb) => Padding(
    padding: const EdgeInsets.only(left: 4),
    child: TextButton.icon(
      icon: Icon(icon, size: 15),
      // 英文标签更长（Size/Delete/Cancel）：压紧内边距 + 单行省略，
      // 三个按钮 + 左侧提示在同一行里 360 宽也不溢出（v0.1.50）。
      label: Text(label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12)),
      style: TextButton.styleFrom(
        minimumSize: Size.zero,
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
      ),
      onPressed: cb,
      ),
  );
}

/// 选中房间的操作条（原 app 分房/合并入口）：面积 + 拆房/合并/删除。
class _RoomActionBar extends ConsumerWidget {
  final int roomIdx;
  final VoidCallback onSplit;
  final VoidCallback onMerge;
  final VoidCallback onRemove;
  final VoidCallback onClear;
  const _RoomActionBar({
    required this.roomIdx,
    required this.onSplit,
    required this.onMerge,
    required this.onRemove,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plan = ref.read(editorDocProvider).plan;
    // 防崩：plan 没有房间时 roomLoops() 为空，旧代码回退到 [0] 直接 RangeError。
    // 场景：拆房/删墙后 _sel 仍指向 room，或新建户型房间尚未识别。
    final rooms = plan.roomLoops();
    if (rooms.isEmpty) return const SizedBox.shrink();
    final idx = (roomIdx >= 0 && roomIdx < rooms.length) ? roomIdx : 0;
    final loop = rooms[idx];
    final m2 = (loop.area * 100).roundToDouble() / 100;
    return Container(
      color: JiajiaColors.raised,
      child: SafeArea(
        // 英文标签（Size/Delete/Cancel…）比中文长：整条可横向滚动，
        // 360 宽也不会 RenderFlex 溢出（中文本来就不用滑）。
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 132,
                child: Text(
                  t('room_bar_hint', args: [m2.toStringAsFixed(1)]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    color: JiajiaColors.text2,
                  ),
                ),
              ),
              _act(t('act_split'), Icons.call_split, onSplit),
              _act(t('merge_action'), Icons.merge, onMerge),
              _act(t('act_delete'), Icons.delete_outline, onRemove),
              _act(t('act_cancel'), Icons.close, onClear),
            ],
          ),
        ),
      ),
    );
  }

  Widget _act(String label, IconData icon, VoidCallback cb) => Padding(
        padding: const EdgeInsets.only(left: 4),
        child: TextButton.icon(
          icon: Icon(icon, size: 15),
          // 英文标签更长（Size/Delete/Cancel）：压紧内边距 + 单行省略，
          // 三个按钮 + 左侧提示在同一行里 360 宽也不溢出（v0.1.50）。
          label: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          style: TextButton.styleFrom(
            minimumSize: Size.zero,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
          ),
          onPressed: cb,
          ),
      );
}

/// 拆房面板：方向（竖/横）+ 位置比例（10~90%）+ 是否加门。
/// 坑⑤：BottomSheet 内容用 DraggableScrollableSheet（与墙面板同款）。
class _SplitDialog extends ConsumerStatefulWidget {
  final int roomIdx;
  const _SplitDialog({required this.roomIdx});

  @override
  ConsumerState<_SplitDialog> createState() => _SplitDialogState();
}

class _SplitDialogState extends ConsumerState<_SplitDialog> {
  String _axis = 'v'; // v=竖直隔墙（分左右） h=水平隔墙（分上下）
  double _frac = 0.5;
  bool _withDoor = true;

  @override
  Widget build(BuildContext context) {
    final plan = ref.read(editorDocProvider).plan;
    final idx = widget.roomIdx;
    final rooms = plan.roomLoops();
    final loop = (idx >= 0 && idx < rooms.length) ? rooms[idx] : null;
    final messenger = ScaffoldMessenger.maybeOf(context);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.5,
      minChildSize: 0.4,
      maxChildSize: 0.8,
      builder: (BuildContext c, ScrollController sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('split_title', args: [m2Text(loop)]),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: JiajiaColors.text1,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          if (loop == null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                t('room_changed'),
                style: TextStyle(color: JiajiaColors.text2),
              ),
            )
          else ...[
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                _axisChip(t('split_axis_lr'), 'v', _axis,
                    () => setState(() => _axis = 'v')),
                _axisChip(t('split_axis_tb'), 'h', _axis,
                    () => setState(() => _axis = 'h')),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  t('split_position', args: [( _frac * 100).round()]),
                  style: const TextStyle(color: JiajiaColors.text2, fontSize: 12),
                ),
                Expanded(
                  child: Slider(
                    value: _frac,
                    min: 0.1,
                    max: 0.9,
                    divisions: 8,
                    onChanged: (v) => setState(() => _frac = v),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                Checkbox(
                  value: _withDoor,
                  onChanged: (v) => setState(() => _withDoor = v ?? true),
                ),
                Text(t('split_with_door'), style: const TextStyle(fontSize: 12)),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () {
                  var ok = false;
                  ref.read(editorDocProvider.notifier).mutate((p) {
                    ok = p.splitRoom(
                            loop,
                            axis: _axis,
                            frac: _frac,
                            withDoor: _withDoor) !=
                        null;
                  });
                  Navigator.pop(context);
                  messenger?.showSnackBar(SnackBar(
                    content: Text(
                      ok
                          ? t('split_done', args: [_withDoor ? t('door_word') : ''])
                          : t('split_failed'),
                    ),
                  ));
                },
                icon: const Icon(Icons.call_split, size: 18),
                label: Text(t('split_action')),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String? m2Text(RoomLoop? l) => l == null ? '' : '${(l.area * 100).roundToDouble() / 100}㎡';

  Widget _axisChip(String label, String val, String cur, VoidCallback cb) {
    final on = cur == val;
    return ActionChip(
      label: Text(label, style: TextStyle(fontSize: 12, color: on ? JiajiaColors.accent : JiajiaColors.text1)),
      backgroundColor: on ? JiajiaColors.accentSoft : JiajiaColors.raised,
      side: BorderSide(color: on ? JiajiaColors.accent : JiajiaColors.line),
      onPressed: cb,
    );
  }
}

/// 墙编辑面板（双击墙 / 开洞工具 / 操作条 共用）：
///  ① 墙尺寸（mm）：长（缩放墙）/ 墙高 / 墙厚
///  ② 开洞：门型（门洞/单开门/双开门/移门/窗）+ 离墙距离 + 宽 + 高（+窗台）
class _WallDialog extends ConsumerStatefulWidget {
  final String wallId;

  /// v0.1.17：墙尺寸/开洞「应用」成功后回「选择」工具（防误操作）。
  final VoidCallback? onApplied;
  const _WallDialog({required this.wallId, this.onApplied});

  @override
  ConsumerState<_WallDialog> createState() => _WallDialogState();
}

class _WallDialogState extends ConsumerState<_WallDialog> {
  late final TextEditingController _lenC;
  late final TextEditingController _hC;
  late final TextEditingController _tC;
  late final TextEditingController _offC;
  late final TextEditingController _wC;
  late final TextEditingController _ohC;
  late final TextEditingController _sillC;

  DoorType _dt = DoorType.single;
  bool _asWindow = false;
  bool _outSwing = false; // v0.1.18：开门方向（外开=true）
  bool _hingeLeft = true; // v0.1.24：铰链侧（左开=true）

  @override
  void initState() {
    super.initState();
    final wall = ref.read(editorDocProvider).plan.walls[widget.wallId];
    if (wall != null) {
      _lenC = TextEditingController(text: '${toMm(wall.length)}');
      _hC = TextEditingController(text: '${toMm(wall.height)}');
      _tC = TextEditingController(text: '${toMm(wall.thickness)}');
    }
    _offC = TextEditingController(text: '450');
    _wC = TextEditingController(text: '900');
    _ohC = TextEditingController(text: '2000');
    _sillC = TextEditingController(text: '900');
  }

  @override
  void dispose() {
    for (final c in [_lenC, _hC, _tC, _offC, _wC, _ohC, _sillC]) {
      c.dispose();
    }
    super.dispose();
  }

  /// 切换门型 → 按家易量默认值预填宽/高。
  void _pickType(bool asWindow, DoorType dt) {
    setState(() {
      _asWindow = asWindow;
      _dt = dt;
      if (asWindow) {
        _wC.text = '1500';
        _ohC.text = '1500';
      } else {
        _wC.text = '${dt.defaultWidthMm}';
        _ohC.text = '${dt.defaultHeightMm}';
      }
    });
  }

  int? _parseMm(TextEditingController f, {int min = 1}) {
    final v = int.tryParse(f.text.trim());
    if (v == null || v < min) return null;
    return v;
  }

  void _applyWallDims() {
    final wall = ref.read(editorDocProvider).plan.walls[widget.wallId];
    if (wall == null) return;
    final lenMm = _parseMm(_lenC), hMm = _parseMm(_hC), tMm = _parseMm(_tC);
    if (lenMm == null || hMm == null || tMm == null) {
      _msg(t('mm_size_int_required'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      // 缩放：固定 a 端，沿墙方向伸缩 b
      final lenM = fromMm(lenMm);
      wall.height = fromMm(hMm);
      wall.thickness = fromMm(tMm);
      final dir = wall.b.distanceTo(wall.a) > 1e-6
          ? ((wall.b - wall.a).normalized())
          : const Vec2(1, 0);
      wall.b = wall.a + dir * lenM;
      // 开洞随墙夹取，避免出界
      for (final o in p.openings.values) {
        if (o.wallId != wall.id) continue;
        if (o.width > lenM * 0.9) o.width = lenM * 0.9;
        if (o.offset > lenM - o.width) o.offset = lenM - o.width;
      }
    });
    _msg(t('wall_dims_updated'));
    widget.onApplied?.call();
  }

  void _addOpening() {
    final plan = ref.read(editorDocProvider).plan;
    final wall = plan.walls[widget.wallId];
    if (wall == null) return;
    final offMm = _parseMm(_offC, min: 0);
    final wMm = _parseMm(_wC), hMm = _parseMm(_ohC);
    if (offMm == null || wMm == null || hMm == null) {
      _msg(t('opening_ints_required'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final lenM = wall.length;
      var offM = fromMm(offMm), wM = fromMm(wMm);
      if (wM > lenM * 0.9) wM = lenM * 0.9;
      if (offM > lenM - wM) offM = lenM - wM;
      final id = p.newId('o');
      final sill = _asWindow ? fromMm(_parseMm(_sillC, min: 0) ?? 900) : 0.0;
      p.openings[id] = Opening(
        id: id,
        wallId: wall.id,
        kind: _asWindow ? OpeningKind.window : OpeningKind.door,
        doorType: _dt,
        offset: offM,
        width: wM,
        sill: sill,
        height: fromMm(hMm),
        outSwing:
            (!_asWindow &&
                (_dt == DoorType.single || _dt == DoorType.double))
            ?
            _outSwing :
            false,
        hingeLeft: _asWindow ? true : _hingeLeft,
      );
    });
    _msg(t('opening_added'));
    widget.onApplied?.call();
    if (context.mounted) Navigator.pop(context);
  }

  void _msg(String m) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(m)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final plan = ref.read(editorDocProvider).plan;
    final wall = plan.walls[widget.wallId];
    if (wall == null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(t('wall_missing')),
      );
    }
    Widget mmField(String label, TextEditingController c) => Padding(
      padding: const EdgeInsets.only(right: 8),
      child: TextFormField(
        controller: c,
        keyboardType: TextInputType.number,
        style: const TextStyle(color: JiajiaColors.text1, fontSize: 14),
        decoration: InputDecoration(
          labelText: '$label (mm)',
          labelStyle: const TextStyle(color: JiajiaColors.text3),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
          ),
          border: const OutlineInputBorder(),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            borderSide: BorderSide(color: JiajiaColors.line),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            borderSide: const BorderSide(color: JiajiaColors.accent),
          ),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.55,
      maxChildSize: 0.9,
      minChildSize: 0.4,
      builder: (BuildContext c, ScrollController sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            t('wall_info', args: [
              wall.id,
              toMm(wall.length),
              toMm(wall.thickness),
              toMm(wall.height),
            ]),
            style: const TextStyle(
              color: JiajiaColors.accent,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            t('wall_size'),
            style: const TextStyle(
              color: JiajiaColors.text2,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          Row(
            children: [
              Expanded(child: mmField(t('field_size'), _lenC)),
              Expanded(child: mmField(t('wall_height'), _hC)),
              Expanded(child: mmField(t('wall_thickness'), _tC)),
            ],
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: _accentBtn(t('apply_wall_dims'), _applyWallDims),
          ),
          const Divider(height: 24),
          Text(
            t('openings_section'),
            style: const TextStyle(
              color: JiajiaColors.text2,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final dt in DoorType.values)
                ChoiceChip(
                  label: Text(dt.label, style: const TextStyle(fontSize: 12)),
                  selected: !_asWindow && _dt == dt,
                  onSelected: (_) => _pickType(false, dt),
                ),
              ChoiceChip(
                label: Text(t('window_word'),
                    style: const TextStyle(fontSize: 12)),
                selected: _asWindow,
                onSelected: (_) => _pickType(true, _dt),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: mmField(t('offset_from_wall'), _offC)),
              Expanded(child: mmField(t('width'), _wC)),
              Expanded(child: mmField(
                  _asWindow ? t('window_height') : t('door_height'), _ohC)),
            ],
          ),
          if (_asWindow)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(children: [
                Expanded(child: mmField(t('sill_height'), _sillC)),
              ]),
            ),
          if (!_asWindow &&
              (_dt == DoorType.single || _dt == DoorType.double))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Text(
                    t('swing_direction'),
                    style: const TextStyle(
                        color: JiajiaColors.text3, fontSize: 12),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: Text(t('swing_in'),
                        style: const TextStyle(fontSize: 12)),
                    selected: !_outSwing,
                    onSelected: (_) => setState(() => _outSwing = false),
                  ),
                  const SizedBox(width: 4),
                  ChoiceChip(
                    label: Text(t('swing_out'),
                        style: const TextStyle(fontSize: 12)),
                    selected: _outSwing,
                    onSelected: (_) => setState(() => _outSwing = true),
                  ),
                ],
              ),
            ),
          if (!_asWindow &&
              (_dt == DoorType.single || _dt == DoorType.double))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Text(
                    t('hinge'),
                    style: const TextStyle(
                        color: JiajiaColors.text3, fontSize: 12),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: Text(t('hinge_left'),
                        style: const TextStyle(fontSize: 12)),
                    selected: _hingeLeft,
                    onSelected: (_) => setState(() => _hingeLeft = true),
                  ),
                  const SizedBox(width: 4),
                  ChoiceChip(
                    label: Text(t('hinge_right'),
                        style: const TextStyle(fontSize: 12)),
                    selected: !_hingeLeft,
                    onSelected: (_) => setState(() => _hingeLeft = false),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _accentBtn(_asWindow ? t('add_window') : t('add_door'), _addOpening),
              TextButton(
                onPressed: () {
                  ref.read(editorDocProvider.notifier).mutate((p) {
                    p.openings.removeWhere((_, o) => o.wallId == wall.id);
                    p.walls.remove(wall.id);
                  });
                  if (context.mounted) Navigator.pop(context);
                },
                child: Text(
                  t('delete_this_wall'),
                  style: const TextStyle(color: Colors.redAccent),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _accentBtn(String label, VoidCallback cb) => FilledButton(
    style: FilledButton.styleFrom(
      backgroundColor: JiajiaColors.accentSoft,
      foregroundColor: JiajiaColors.accent,
    ),
    onPressed: cb,
    child: Text(
      label,
      style: const TextStyle(fontSize: 13, color: JiajiaColors.accent),
    ),
  );
}

// ---------------- 双击门窗：改参数（宽度/边距/离地高度/洞高/门型） ----------------

class _OpeningDialog extends ConsumerStatefulWidget {
  final String openingId;

  /// v0.1.17：参数「应用」/删除成功后回「选择」工具。
  final VoidCallback? onApplied;
  const _OpeningDialog({required this.openingId, this.onApplied});

  @override
  ConsumerState<_OpeningDialog> createState() => _OpeningDialogState();
}

class _OpeningDialogState extends ConsumerState<_OpeningDialog> {
  late final TextEditingController _wC;
  late final TextEditingController _offC;
  late final TextEditingController _sillC;
  late final TextEditingController _hC;
  late OpeningKind _kind;
  late DoorType _dt;
  late bool _outSwing; // v0.1.18：开门方向（外开=true，内开=false）
  late bool _hingeLeft; // v0.1.24：铰链侧（左开=true）

  @override
  void initState() {
    super.initState();
    final o = ref.read(editorDocProvider).plan.openings[widget.openingId];
    if (o == null) {
      _kind = OpeningKind.door;
      _dt = DoorType.single;
      _outSwing = false;
      _hingeLeft = true;
      _wC = TextEditingController(text: '900');
      _offC = TextEditingController(text: '450');
      _sillC = TextEditingController(text: '900');
      _hC = TextEditingController(text: '2000');
      return;
    }
    _kind = o.kind;
    _dt = o.doorType;
    _outSwing = o.outSwing;
    _hingeLeft = o.hingeLeft;
    _wC = TextEditingController(text: '${toMm(o.width)}');
    _offC = TextEditingController(text: '${toMm(o.offset)}');
    _sillC = TextEditingController(text: '${toMm(o.sill)}');
    _hC = TextEditingController(text: '${toMm(o.height)}');
  }

  @override
  void dispose() {
    for (final c in [_wC, _offC, _sillC, _hC]) {
      c.dispose();
    }
    super.dispose();
  }

  void _pickType(OpeningKind k, DoorType dt) {
    setState(() {
      _kind = k;
      _dt = dt;
      if (k == OpeningKind.window) {
        if (int.tryParse(_wC.text) == null) _wC.text = '1500';
        if (int.tryParse(_hC.text) == null) _hC.text = '1500';
        if (int.tryParse(_sillC.text) == null) _sillC.text = '900';
      } else {
        _wC.text = '${dt.defaultWidthMm}';
        _hC.text = '${dt.defaultHeightMm}';
      }
    });
  }

  int? _parseMm(TextEditingController f, {int min = 0}) {
    final v = int.tryParse(f.text.trim());
    if (v == null || v < min) return null;
    return v;
  }

  void _msg(String m) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(m)));
    }
  }

  void _apply() {
    final plan = ref.read(editorDocProvider).plan;
    final o = plan.openings[widget.openingId];
    if (o == null) {
      _msg(t('opening_missing'));
      return;
    }
    final wall = plan.walls[o.wallId];
    if (wall == null) {
      _msg(t('opening_wall_missing'));
      return;
    }
    final wMm = _parseMm(_wC, min: 1), offMm = _parseMm(_offC);
    final hMm = _parseMm(_hC, min: 1);
    final sillMm = _kind == OpeningKind.window ? _parseMm(_sillC) : 0;
    if (wMm == null || offMm == null || hMm == null || sillMm == null) {
      _msg(t('opening_params_invalid'));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final lenM = wall.length;
      var wM = fromMm(wMm), offM = fromMm(offMm);
      if (wM > lenM * 0.9) wM = lenM * 0.9;
      if (offM > lenM - wM) offM = lenM - wM;
      p.openings[o.id] = Opening(
        id: o.id,
        wallId: o.wallId,
        kind: _kind,
        doorType: _dt,
        offset: offM,
        width: wM,
        sill: _kind == OpeningKind.window ? fromMm(sillMm) : 0.0,
        height: fromMm(hMm),
        outSwing:
            (_dt == DoorType.single || _dt == DoorType.double) ?
            _outSwing :
            false,
        hingeLeft: _kind == OpeningKind.window ? true : _hingeLeft,
        modelId: o.modelId, // v0.1.34：改开洞参数不丢 CC0 门窗素材
      );
    });
    _msg(t('opening_updated'));
    widget.onApplied?.call();
    if (context.mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final plan = ref.read(editorDocProvider).plan;
    final o = plan.openings[widget.openingId];
    if (o == null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(t('opening_gone')),
      );
    }
    Widget mmField(String label, TextEditingController c, {bool enabled = true}) =>
        Padding(
      padding: const EdgeInsets.only(right: 8),
      child: TextFormField(
        controller: c,
        enabled: enabled,
        keyboardType: TextInputType.number,
        style: const TextStyle(color: JiajiaColors.text1, fontSize: 14),
        decoration: InputDecoration(
          labelText: enabled
              ? '$label (mm)'
              : '$label${t('label_door_zero')}',
          labelStyle: const TextStyle(color: JiajiaColors.text3),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
          ),
          border: const OutlineInputBorder(),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            borderSide: BorderSide(color: JiajiaColors.line),
          ),
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            borderSide: BorderSide(color: JiajiaColors.line),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            borderSide: const BorderSide(color: JiajiaColors.accent),
          ),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );

    Widget typeChip(String label, bool selected, VoidCallback onTap) => Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: selected,
        onSelected: (_) => onTap(),
      ),
    );

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.5,
      maxChildSize: 0.9,
      minChildSize: 0.35,
      builder: (BuildContext c, ScrollController sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            t('opening_info', args: [
              o.id,
              o.kind == OpeningKind.window ? t('window_word') : t('door_word'),
              toMm(o.width),
            ]),
            style: const TextStyle(
              color: JiajiaColors.accent,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              typeChip(
                t('window_word'),
                _kind == OpeningKind.window,
                () => _pickType(OpeningKind.window, _dt),
              ),
              typeChip(
                t('door_word'),
                _kind == OpeningKind.door,
                () => _pickType(OpeningKind.door, _dt),
              ),
            ],
          ),
          if (_kind == OpeningKind.door) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final t in [
                  DoorType.doorway,
                  DoorType.single,
                  DoorType.double,
                  DoorType.sliding,
                ])
                  typeChip(
                    t.label,
                    _dt == t,
                    () => _pickType(OpeningKind.door, t),
                  ),
              ],
            ),
            if (_dt == DoorType.single || _dt == DoorType.double) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    t('swing_direction'),
                    style: const TextStyle(
                        color: JiajiaColors.text3, fontSize: 12),
                  ),
                  const SizedBox(width: 8),
                  typeChip(
                    t('swing_in'),
                    !_outSwing,
                    () => setState(() => _outSwing = false),
                  ),
                  typeChip(
                    t('swing_out'),
                    _outSwing,
                    () => setState(() => _outSwing = true),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    t('hinge'),
                    style: const TextStyle(
                        color: JiajiaColors.text3, fontSize: 12),
                  ),
                  const SizedBox(width: 8),
                  typeChip(
                    t('hinge_left'),
                    _hingeLeft,
                    () => setState(() => _hingeLeft = true),
                  ),
                  typeChip(
                    t('hinge_right'),
                    !_hingeLeft,
                    () => setState(() => _hingeLeft = false),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: mmField(t('field_width_full'), _wC)),
              Expanded(child: mmField(t('margin_wall_end'), _offC)),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: mmField(t('height_from_floor'), _sillC,
                  enabled: _kind == OpeningKind.window)),
              Expanded(child: mmField(t('opening_height'), _hC)),
            ],
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: JiajiaColors.accentSoft,
                foregroundColor: JiajiaColors.accent,
              ),
              onPressed: _apply,
              child: Text(
                t('apply'),
                style: const TextStyle(fontSize: 13, color: JiajiaColors.accent),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () {
                ref.read(editorDocProvider.notifier).mutate((p) {
                  p.openings.remove(o.id);
                });
                widget.onApplied?.call();
                if (context.mounted) Navigator.pop(context);
              },
              child: Text(t('delete_this_opening'),
                  style: const TextStyle(fontSize: 13)),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------- 绘制 ----------------

/// v0.1.20：物品改尺寸/旋转对话框（双击或操作条进入）。
class _ItemDialog extends ConsumerStatefulWidget {
  final String itemId;

  /// 应用成功后回「选择」工具。
  final VoidCallback? onApplied;
  const _ItemDialog({required this.itemId, this.onApplied});

  @override
  ConsumerState<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends ConsumerState<_ItemDialog> {
  late final TextEditingController _wC;
  late final TextEditingController _dC;
  late final TextEditingController _hC;
  late final TextEditingController _elC; // v0.1.24：离地高度（mm，楼梯/实模/梁/地台）
  late double _rot;

  /// 楼梯类（模块·楼梯三种）：只有这些显示「离地高度」。
  static bool _isStairKind(FurnitureKind k) =>
      k == FurnitureKind.stair ||
      k == FurnitureKind.stairL ||
      k == FurnitureKind.stairR;

  /// v0.1.49：走 mm 口径「离地高度」的件——写 offFloorMm（3D 底面抬高）。
  /// 含实模（挂 modelId 的素材/柜类）、梁（梁底标高）、地台（台底标高）、
  /// v0.2.7 起含导入模型（kind=lib，库条目的默认离地）。
  /// 楼梯走 elevation（米，楼层抬升），排除在外保证同一件只写一个字段。
  static bool _usesMmFloorLift(FurnitureItem it) =>
      !_isStairKind(it.kind) &&
      (it.modelId != null ||
          it.kind == FurnitureKind.beam ||
          it.kind == FurnitureKind.platform ||
          it.kind == FurnitureKind.lib);

  static bool _isBeamKind(FurnitureKind k) => k == FurnitureKind.beam;

  /// 离地高度上限（mm）：梁 6000（挑高/别墅），地台与实模 3000。
  static int _liftMaxMmOf(FurnitureItem? it) =>
      (it != null && _isBeamKind(it.kind)) ? 6000 : 3000;

  static const int _liftStepMm = 50;

  /// ±50mm 步进（夹在 0..该件上限）；2D 占地不变，仅 3D 抬高。
  void _bumpLift(int delta) {
    final cur = _parseMm0(_elC) ?? 0;
    final item = ref.read(editorDocProvider).plan.items[widget.itemId];
    final v = (cur + delta).clamp(0, _liftMaxMmOf(item));
    setState(() => _elC.text = '$v');
  }

  @override
  void initState() {
    super.initState();
    final item = ref.read(editorDocProvider).plan.items[widget.itemId];
    final (bw, bd, bh) = item?.baseDims ?? (1.0, 1.0, 1.0);
    _wC = TextEditingController(text: '${toMm(item?.sizeW ?? bw)}');
    _dC = TextEditingController(text: '${toMm(item?.sizeD ?? bd)}');
    _hC = TextEditingController(text: '${toMm(item?.sizeH ?? bh)}');
    // 楼梯用 elevation（米）；实模/梁/地台用 offFloorMm（mm，吊装/架空件用）。
    // 梁旧数据 off==null → 显示 0（落地），不回退去读 el，避免双重抬高。
    final liftMm = item == null
        ? 0
        : (_usesMmFloorLift(item)
            ? (item.offFloorMm ?? 0)
            : toMm(item.elevation));
    _elC = TextEditingController(text: '$liftMm');
    _rot = item?.rotationDeg ?? 0;
  }

  @override
  void dispose() {
    for (final c in [_wC, _dC, _hC, _elC]) {
      c.dispose();
    }
    super.dispose();
  }

  int? _parseMm(TextEditingController f) {
    final v = int.tryParse(f.text.trim());
    if (v == null || v < 10) return null;
    return v;
  }

  /// 离地高度允许 0（mm）。
  int? _parseMm0(TextEditingController f) {
    final v = int.tryParse(f.text.trim());
    if (v == null || v < 0) return null;
    return v;
  }

  void _msg(String m) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(m)));
    }
  }

  void _apply() {
    final wMm = _parseMm(_wC), dMm = _parseMm(_dC), hMm = _parseMm(_hC);
    if (wMm == null || dMm == null || hMm == null) {
      _msg(t('item_size_int_required'));
      return;
    }
    final item = ref.read(editorDocProvider).plan.items[widget.itemId];
    final isStair = item != null && _isStairKind(item.kind);
    final isLift = item != null && _usesMmFloorLift(item);
    final liftMaxMm = _liftMaxMmOf(item);
    final elMm = (isStair || isLift) ? _parseMm0(_elC) : null;
    if ((isStair || isLift) && elMm == null) {
      _msg(t('lift_int_required'));
      return;
    }
    if (isLift && elMm! > liftMaxMm) {
      _msg(t('lift_range', args: [liftMaxMm]));
      return;
    }
    ref.read(editorDocProvider.notifier).mutate((p) {
      final it = p.items[widget.itemId];
      if (it == null) return;
      it.sizeW = fromMm(wMm);
      it.sizeD = fromMm(dMm);
      it.sizeH = fromMm(hMm);
      if (isStair && elMm != null) it.elevation = fromMm(elMm);
      // v0.1.37/v0.1.49：实模·梁·地台的离地高度（mm 整数存 offFloorMm，
      // viewer 按 /1000 抬高）；elevation 不动，保证不会 el+off 双重抬高。
      if (isLift && elMm != null) it.offFloorMm = elMm;
      it.rotationDeg = _rot;
    });
    _msg(t('item_updated'));
    widget.onApplied?.call();
    if (context.mounted) Navigator.pop(context);
  }

  void _delete() {
    final tex = ref.read(editorDocProvider).plan.items[widget.itemId]?.tex;
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.items.remove(widget.itemId);
    });
    // v0.2.2：删除物品即回收其独占贴图（共享文件保留）
    unawaited(PlanTexIo.releaseTex(ref.read(editorDocProvider).plan, tex));
    _msg(t('deleted_item'));
    widget.onApplied?.call();
    if (context.mounted) Navigator.pop(context);
  }

  // ---------------- v0.3.0：庭院照片贴图（树/花境/草坪） ----------------
  bool _texBusy = false;

  /// 该件是否支持照片（按 modelId 白名单：m_garden_tree/flowerbed/lawn）。
  bool _isTexCapable(FurnitureItem? it) =>
      it != null && CourtyardModels.isTexModel(it.modelId);

  /// 照片链路错误文案（面板内不需要完整堆栈，取首行即可）。
  static String _photoErr(Object e) {
    final s = e.toString().replaceFirst('Exception: ', '');
    final line = s.split('\n').first.trim();
    return line.length > 120 ? line.substring(0, 120) : line;
  }

  Future<void> _pickCourtyardPhoto(ImageSource source) async {
    if (_texBusy) return;
    setState(() => _texBusy = true);
    try {
      XFile? picked;
      try {
        // 不传 maxWidth/quality：先拿原图，统一由 CourtyardPhoto 处理
        // （EXIF 纠正 + ≤1024 长边 + q80），一处口径好测。
        picked = await ImagePicker().pickImage(source: source);
      } catch (e) {
        _msg(t('courtyard_photo_failed', args: [_photoErr(e)]));
        return;
      }
      if (picked == null) return; // 用户取消：静默保持现状
      final raw = await picked.readAsBytes();
      CourtyardPhotoResult out;
      try {
        // 原生解码（Skia，~80-150ms）在 UI isolate；缩放/旋转/JPEG 编码
        // 交给 compute（12MP 不阻塞 UI）。纯 Dart 的 CourtyardPhoto.process
        // 仍保留给测试/无引擎环境，两者尺寸/质量口径一致。
        final native = await CourtyardPhoto.decodeNative(raw);
        out = await compute(CourtyardPhoto.finish, native);
      } catch (e) {
        _msg(t('courtyard_photo_failed', args: [_photoErr(e)]));
        return;
      }
      if (!out.withinBudget) {
        // 预算兜底：正常不会走到（1024/q80 实测 150–300KB），超了就拒绝写盘
        _msg(t('courtyard_photo_failed', args: ['${out.bytes.length} B']));
        return;
      }
      final name = await CourtyardTexStore.save(out.bytes);
      ref.read(editorDocProvider.notifier).mutate((p) {
        final it = p.items[widget.itemId];
        if (it != null) it.tex = name;
      });
      _msg(t('courtyard_photo_done',
          args: ['${out.width}×${out.height}',
                 '${(out.bytes.length / 1024).round()} KB']));
      widget.onApplied?.call();
    } finally {
      if (mounted) setState(() => _texBusy = false);
    }
  }

  Future<void> _removeCourtyardPhoto() async {
    final it = ref.read(editorDocProvider).plan.items[widget.itemId];
    final name = it?.tex;
    ref.read(editorDocProvider.notifier).mutate((p) {
      final x = p.items[widget.itemId];
      if (x != null) x.tex = null;
    });
    // v0.2.2：摘掉照片也走 GC（同一文件仍被其它件引用 → 保留）
    await PlanTexIo.releaseTex(ref.read(editorDocProvider).plan, name);
    _msg(t('courtyard_photo_removed'));
    widget.onApplied?.call();
  }

  /// 离地高度说明小字，按 kind 分支（梁/地台/实模）。
  static String _liftHintOf(FurnitureKind k) {
    switch (k) {
      case FurnitureKind.beam:
        return t('beam_lift_hint');
      case FurnitureKind.platform:
        return t('platform_lift_hint');
      default:
        return t('asset_lift_hint');
    }
  }

  Widget _mmField(String label, TextEditingController c) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: TextFormField(
          controller: c,
          keyboardType: TextInputType.number,
          style: const TextStyle(color: JiajiaColors.text1, fontSize: 14),
          decoration: InputDecoration(
            labelText: '$label (mm)',
            labelStyle: const TextStyle(color: JiajiaColors.text3),
            isDense: true,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: JiajiaColors.line),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final item = ref.watch(editorDocProvider).plan.items[widget.itemId];
    if (item == null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(t('item_missing'),
            style: const TextStyle(color: JiajiaColors.text2)),
      );
    }
    final label = _itemLabelOf(item);
    final isStair = _isStairKind(item.kind);
    final isLift = _usesMmFloorLift(item);
    // 坑⑤：sheet 内容必须 DraggableScrollableSheet（与 _WallDialog 同款）
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.55,
      minChildSize: 0.4,
      maxChildSize: 0.85,
      builder: (_, scrollCtrl) => Container(
        color: JiajiaColors.surface,
        child: SafeArea(
          child: ListView(
            controller: scrollCtrl,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            children: [
              Text(
                t('item_title', args: [label]),
                style: const TextStyle(
                  color: JiajiaColors.text1,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: _mmField(t('width'), _wC)),
                  Expanded(child: _mmField(t('field_depth'), _dC)),
                  Expanded(child: _mmField(t('field_high'), _hC)),
                ],
              ),
              // v0.3.0：庭院照片贴图（仅 m_garden_tree / flowerbed / lawn）。
              // UI 全在物品面板内，不碰顶栏（P1 顶栏 360 宽溢出教训）。
              if (_isTexCapable(item)) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                  decoration: BoxDecoration(
                    color: JiajiaColors.raised,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: JiajiaColors.line),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.add_a_photo_outlined,
                              size: 16, color: JiajiaColors.accent),
                          const SizedBox(width: 6),
                          Text(
                            t('courtyard_photo_title'),
                            style: const TextStyle(
                                color: JiajiaColors.text1,
                                fontSize: 13,
                                fontWeight: FontWeight.w600),
                          ),
                          const Spacer(),
                          if (item.tex != null)
                            Text(
                              t('courtyard_photo_attached'),
                              style: const TextStyle(
                                  color: JiajiaColors.accent, fontSize: 11),
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        t('courtyard_photo_hint'),
                        style: const TextStyle(
                            color: JiajiaColors.text3, fontSize: 11),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const ValueKey('courtyard_photo_camera'),
                              onPressed: _texBusy
                                  ? null
                                  : () => _pickCourtyardPhoto(ImageSource.camera),
                              icon: const Icon(Icons.photo_camera_outlined,
                                  size: 16, color: JiajiaColors.accent),
                              label: Text(t('courtyard_photo_camera'),
                                  style: const TextStyle(fontSize: 12)),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const ValueKey('courtyard_photo_gallery'),
                              onPressed: _texBusy
                                  ? null
                                  : () => _pickCourtyardPhoto(ImageSource.gallery),
                              icon: const Icon(Icons.photo_library_outlined,
                                  size: 16, color: JiajiaColors.accent),
                              label: Text(t('courtyard_photo_gallery'),
                                  style: const TextStyle(fontSize: 12)),
                            ),
                          ),
                        ],
                      ),
                      if (item.tex != null) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                item.tex!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: JiajiaColors.text3, fontSize: 10),
                              ),
                            ),
                            TextButton(
                              key: const ValueKey('courtyard_photo_remove'),
                              onPressed: _texBusy ? null : _removeCourtyardPhoto,
                              child: Text(t('courtyard_photo_remove'),
                                  style: const TextStyle(
                                      color: JiajiaColors.text2, fontSize: 12)),
                            ),
                          ],
                        ),
                      ],
                      if (_texBusy)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(t('courtyard_photo_busy'),
                              style: const TextStyle(
                                  color: JiajiaColors.text2, fontSize: 11)),
                        ),
                    ],
                  ),
                ),
              ],
              // v0.1.24：楼梯整体底部离地高度（二楼/错层用）
              if (isStair) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(child: _mmField(t('height_from_floor'), _elC)),
                    const Expanded(child: SizedBox()),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  t('stair_lift_hint'),
                  style: const TextStyle(
                      color: JiajiaColors.text3, fontSize: 11),
                ),
              ],
              // v0.1.37/v0.1.49：实模/梁/地台的离地高度（写 offFloorMm；
              // 2D 占地不变，只影响 3D）。三块互斥，lift_minus/lift_plus 复用。
              if (isLift) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    IconButton(
                      key: const ValueKey('lift_minus'),
                      icon: const Icon(Icons.remove_circle_outline,
                          color: JiajiaColors.accent, size: 20),
                      onPressed: () => _bumpLift(-_liftStepMm),
                    ),
                    Expanded(child: _mmField(t('height_from_floor'), _elC)),
                    IconButton(
                      key: const ValueKey('lift_plus'),
                      icon: const Icon(Icons.add_circle_outline,
                          color: JiajiaColors.accent, size: 20),
                      onPressed: () => _bumpLift(_liftStepMm),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  _liftHintOf(item.kind),
                  style: const TextStyle(color: JiajiaColors.text3, fontSize: 11),
                ),
              ],
              const SizedBox(height: 8),
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.rotate_left, color: JiajiaColors.accent),
                    onPressed: () => setState(() => _rot = (_rot - 90) % 360),
                  ),
                  Expanded(
                    child: Slider(
                      value: _rot.clamp(0.0, 360.0),
                      min: 0,
                      max: 360,
                      divisions: 72,
                      activeColor: JiajiaColors.accent,
                      inactiveColor: JiajiaColors.line,
                      onChanged: (v) => setState(() => _rot = v),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.rotate_right, color: JiajiaColors.accent),
                    onPressed: () => setState(() => _rot = (_rot + 90) % 360),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                children: [0, 90, 180, 270]
                    .map(
                      (a) => ChoiceChip(
                        label: Text('$a°'),
                        selected: (_rot % 360).round() == a,
                        selectedColor: JiajiaColors.selSoft,
                        labelStyle: TextStyle(
                          color: (_rot % 360).round() == a
                              ? JiajiaColors.sel
                              : JiajiaColors.text2,
                          fontSize: 12,
                        ),
                        onSelected: (_) => setState(() => _rot = a.toDouble()),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        icon: const Icon(Icons.delete_outline,
                            color: JiajiaColors.accent),
                        label: Text(
                          t('delete_this_item'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: JiajiaColors.accent),
                        ),
                        onPressed: _delete,
                      ),
                    ),
                  ),
                  FilledButton(
                    onPressed: _apply,
                    style: FilledButton.styleFrom(
                      backgroundColor: JiajiaColors.accent,
                      foregroundColor: Colors.white,
                    ),
                    child: Text(t('apply')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 2D 轮廓来源（P2）：内置件查 P1 生成表，用户库物品查条目自带的 `sil`。
/// 查不到（旧数据/还没生成/库条目缺失）→ null，画布回落 RRect。
/// 抽成顶层函数是为了单测能直接验回落，不用起 painter。
ModelSilhouette? planItemSilhouette(
  FurnitureItem item,
  Map<String, LibModel> libs,
) {
  final mid = item.modelId;
  if (mid != null) return silhouetteFor(mid);
  final libId = item.lib;
  if (libId == null || libId.isEmpty) return null;
  return libs[libId]?.sil;
}

class _PlanPainter extends CustomPainter {
  final FloorPlan plan;
  final CameraCtrl cam;
  final _Sel? sel;
  final (Vec2, Vec2)? draft; // 画墙拖拽中：(起点, 实时终点)
  final List<RoomLoop> rooms; // 房间环（面积标注 + 选中高亮）
  final bool showAreas;

  /// P2：本户型引用到的用户库条目（id → LibModel），由编辑器状态经
  /// `_warmLibModels`/`_reloadLibModels` 沿既有数据通道传进来；缺条目 →
  /// 该 lib 物品回落 RRect（不崩）。painter 自己不查文件、不做 IO。
  final Map<String, LibModel> libs;

  _PlanPainter({
    required this.plan,
    required this.cam,
    required this.sel,
    this.draft,
    this.rooms = const [],
    this.showAreas = true,
    this.libs = const {},
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(PlanPalette.bg, BlendMode.src);
    _paintGrid(canvas, size);
    if (rooms.isNotEmpty && showAreas) _paintRooms(canvas);
    _paintWalls(canvas);
    _paintItems(canvas);
    _paintSelection(canvas);
    if (sel?.type == 'room') _paintSelRoom(canvas);
    if (draft != null) _paintWallDraft(canvas, draft!.$1, draft!.$2);
  }

  /// 选中房间：外轮廓高亮（亮橙描边 + 半透明填充）。
  void _paintSelRoom(Canvas canvas) {
    final i = int.tryParse(sel!.id.replaceFirst('room:', ''));
    if (i == null || i < 0 || i >= rooms.length) return;
    final nodes = plan.orderedNodes(rooms[i]);
    if (nodes.length < 3) return;
    final path = Path();
    path.moveTo(cam.toScreen(nodes.first).dx, cam.toScreen(nodes.first).dy);
    for (final n in nodes.skip(1)) {
      final p = cam.toScreen(n);
      path.lineTo(p.dx, p.dy);
    }
    path.close();
    canvas.drawPath(
      path,
      Paint()
        ..color = PlanPalette.sel.withValues(alpha: 0.14)
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = PlanPalette.sel
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke,
    );
  }

  /// 房间面积标注（原 app「房间面积」同款）：房间中心画 面积㎡。
  void _paintRooms(Canvas canvas) {
    for (final r in rooms) {
      final p = cam.toScreen(r.centroid);
      final m2 = (r.area * 100).roundToDouble() / 100;
      final tp = TextPainter(
        text: TextSpan(
          text: '${m2.toStringAsFixed(1)}㎡',
          style: const TextStyle(
            color: PlanPalette.text,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final off = Offset(p.dx - tp.width / 2, p.dy - tp.height / 2);
      _paintLabelBg(canvas, off, tp);
      tp.paint(canvas, off);
    }
  }

  void _paintGrid(Canvas canvas, Size size) {
    final w0 = cam.toWorld(Offset.zero);
    final w1 = cam.toWorld(Offset(size.width, size.height));
    final x0 = (w0.dx / 0.5).floor() * 0.5;
    final x1 = (w1.dx / 0.5).ceil() * 0.5;
    final y0 = (w0.dy / 0.5).floor() * 0.5;
    final y1 = (w1.dy / 0.5).ceil() * 0.5;

    for (double x = x0; x <= x1; x += 0.5) {
      final major = (x % 1.0).abs() < 0.01 || (x % 1.0 - 1).abs() < 0.01;
      final px = cam.toScreen(Vec2(x, 0)).dx;
      final paint = Paint()
        ..color = major ? PlanPalette.gridMajor : PlanPalette.gridMinor
        ..strokeWidth = major ? 1.2 : 0.7;
      canvas.drawLine(Offset(px, 0), Offset(px, size.height), paint);
      if (major && x.abs() > 0.01) {
        final tp = TextPainter(
          text: TextSpan(
            text: '${(x / 1.0).round()}',
            style: const TextStyle(color: PlanPalette.gridText, fontSize: 9),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(px + 2, 2));
      }
    }
    for (double y = y0; y <= y1; y += 0.5) {
      final major = (y % 1.0).abs() < 0.01 || (y % 1.0 - 1).abs() < 0.01;
      final py = cam.toScreen(Vec2(0, y)).dy;
      final paint = Paint()
        ..color = major ? PlanPalette.gridMajor : PlanPalette.gridMinor
        ..strokeWidth = major ? 1.2 : 0.7;
      canvas.drawLine(Offset(0, py), Offset(size.width, py), paint);
      if (major && y.abs() > 0.01) {
        final tp = TextPainter(
          text: TextSpan(
            text: '${(y / 1.0).round()}m',
            style: const TextStyle(color: PlanPalette.gridText, fontSize: 9),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(2, py + 2));
      }
    }
  }

  void _paintWalls(Canvas canvas) {
    for (final w in plan.walls.values) {
      final p0 = cam.toScreen(w.a);
      final p1 = cam.toScreen(w.b);
      // 实墙段（开洞分段）
      for (final s in _wallSegments(w)) {
        final t0 = s.$1, t1 = s.$2, isSolid = s.$3;
        if (!isSolid) continue;
        final dir = (p1 - p0);
        final len = dir.distance;
        if (len < 1e-3) continue;
        final u = Offset(dir.dx / len, dir.dy / len); // 单位方向
        final perp = Offset(-u.dy, u.dx);
        final half = w.thickness / 2 * cam.ppm;
        final p0o = p0 + perp * half, p0i = p0 - perp * half;
        final p1o = p1 + perp * half, p1i = p1 - perp * half;
        final p0so = p0o + (p1o - p0o) * t0;
        final p0si = p0i + (p1i - p0i) * t0;
        final p1so = p0o + (p1o - p0o) * t1;
        final p1si = p0i + (p1i - p0i) * t1;
        final path = Path()
          ..moveTo(p0so.dx, p0so.dy)
          ..lineTo(p1so.dx, p1so.dy)
          ..lineTo(p1si.dx, p1si.dy)
          ..lineTo(p0si.dx, p0si.dy)
          ..close();
        canvas.drawPath(
          path,
          Paint()
            ..color = sel?.id == w.id
                ? PlanPalette.sel
                : PlanPalette.wall,
        );
        // 墙壁边框：同一 path 描 1px 黑色细线（选中/未选中都描，B 方案 v0.1.48）
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = const Color(0xFF000000)
            ..strokeWidth = 1.0,
        );
        // 尺寸标注（mm）
        final mid = (p0o + p0i + p1o + p1i) / 4;
        final tp = TextPainter(
          text: TextSpan(
            text: '${toMm(w.length)}mm',
            style: const TextStyle(
              color: PlanPalette.text,
              fontSize: 10,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final labelPos = mid - Offset(0, half + 14); // 墙外侧（上侧）
        _paintLabelBg(canvas, labelPos, tp);
        tp.paint(canvas, labelPos);
      }
      // 开洞绘制（按门型）
      _paintOpenings(canvas, w, p0, p1);
    }
  }

  void _paintLabelBg(Canvas canvas, Offset p, TextPainter tp) {
    final paint = Paint()..color = PlanPalette.bg;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(
          p.dx - 3,
          p.dy - 2,
          p.dx + tp.width + 3,
          p.dy + tp.height + 2,
        ),
        const Radius.circular(4),
      ),
      paint,
    );
  }

  void _paintOpenings(Canvas canvas, Wall w, Offset p0, Offset p1) {
    final opens = plan.openings.values.where((o) => o.wallId == w.id).toList();
    final vec = p1 - p0;
    final len = vec.distance;
    if (len < 1e-3) return;
    final u = Offset(vec.dx / len, vec.dy / len); // 屏幕方向单位向量
    final n = Offset(-u.dy, u.dx); // 法向（左侧）
    final halfT = w.thickness / 2 * cam.ppm;

    for (final o in opens) {
      final t0 = (o.offset / w.length).clamp(0.0, 1.0);
      final t1 = ((o.offset + o.width) / w.length).clamp(0.0, 1.0);
      final hA = p0 + vec * t0; // 开洞起点（墙上）
      final hB = p0 + vec * t1; // 开洞终点
      final oPx = o.width * cam.ppm;

      // 选中开洞 → 亮橙高亮；门扇方向随 内开/外开（side ±1）
      final openColor =
          sel?.id == o.id ? PlanPalette.sel : PlanPalette.opening;
      final swingSide = o.outSwing ? -1.0 : 1.0;

      final paint = Paint()
        ..color = openColor
        ..strokeWidth = sel?.id == o.id ? 3 : 2
        ..style = PaintingStyle.stroke;

      switch (o.kind) {
        case OpeningKind.window:
          // 双细线（玻璃）+ 标签
          final lo = n * halfT * 0.45, hi = -n * halfT * 0.45;
          canvas.drawLine(hA + lo, hB + lo, paint..strokeWidth = 1.5);
          canvas.drawLine(hA + hi, hB + hi, paint..strokeWidth = 1.5);
          _openLabel(canvas, (hA + hB) / 2 - n * (halfT + 12), o, color: openColor);
          break;

        case OpeningKind.door:
          switch (o.doorType) {
            case DoorType.doorway:
              // 门洞：中线虚线
              _dashed(
                canvas,
                hA,
                hB,
                paint,
                dash: 8,
                gap: 5,
                color: openColor,
              );
              _openLabel(canvas, (hA + hB) / 2 - n * (halfT + 12), o, color: openColor);
              break;

            case DoorType.single:
              // 铰链在左端 hA（左开）或右端 hB（右开）：门扇弧线（半径=宽）
              _doorSwing(canvas, o.hingeLeft ? hA : hB, o.hingeLeft ? u : -u, n,
                  oPx, oPx, side: swingSide, color: openColor);
              _openLabel(canvas, (o.hingeLeft ? hA : hB) - n * (halfT + 12), o,
                  color: openColor);
              break;

            case DoorType.double:
              // 双扇：两端铰链，各半宽
              _doorSwing(canvas, hA, u, n, oPx, oPx / 2,
                  side: swingSide, color: openColor);
              _doorSwing(canvas, hB, -u, n, oPx, oPx / 2,
                  side: swingSide, color: openColor);
              _openLabel(canvas, (hA + hB) / 2 - n * (halfT + 12), o, color: openColor);
              break;

            case DoorType.sliding:
              // 推拉：两扇错层（沿法向 ±halfT*0.7），各占 55% 宽、错开 10%
              final s = halfT * 0.7;
              final a1 = hA + n * s;
              final b1 = hA + u * (oPx * 0.55) + n * s;
              final a2 = hB - n * s;
              final b2 = hB - u * (oPx * 0.45) - n * s;
              canvas.drawLine(a1, b1, paint);
              canvas.drawLine(a2, b2, paint);
              _openLabel(canvas, (hA + hB) / 2 - n * (halfT + 12), o, color: openColor);
              break;
          }
          break;
      }
    }
  }

  /// 门扇：[hinge] 铰链、[u] 墙方向、[n] 法向、[radius] 弧线半径（px）。
  /// [side] ±1 = 门扇开向法向哪一侧（内开/外开）；[color] 选中时高亮色。
  void _doorSwing(
    Canvas canvas,
    Offset hinge,
    Offset u,
    Offset n,
    double _,
    double radius, {
    double side = 1,
    Color color = PlanPalette.opening,
  }) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    // 门扇（开启 45°）：铰链 → 墙向+法向合成方向 * 半径
    final leafDir = (u * 0.7071 + n * 0.7071 * side);
    canvas.drawLine(hinge, hinge + leafDir * radius, paint);
    // 弧线：从墙向角 到 90° 扇形
    final a0 = math.atan2(u.dy, u.dx);
    final nvec = n * side;
    final a1 = math.atan2(nvec.dy, nvec.dx);
    canvas.drawArc(
      Rect.fromCircle(center: hinge, radius: radius),
      a0,
      a1 - a0,
      false,
      paint..strokeWidth = 1,
    );
  }

  void _dashed(
    Canvas canvas,
    Offset a,
    Offset b,
    Paint p, {
    required double dash,
    required double gap,
    required Color color,
  }) {
    final v = b - a;
    final L = v.distance;
    if (L < 1) return;
    final u = Offset(v.dx / L, v.dy / L);
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    var s = 0.0;
    while (s < L) {
      final e = math.min(s + dash, L);
      canvas.drawLine(a + u * s, a + u * e, paint);
      s = e + gap;
    }
  }

  void _openLabel(Canvas canvas, Offset p, Opening o, {Color? color}) {
    final tp = TextPainter(
      text: TextSpan(
        text: o.label,
        style: TextStyle(
          color: color ?? PlanPalette.opening,
          fontSize: 9,
          height: 1.2,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _paintLabelBg(canvas, p, tp);
    tp.paint(canvas, p);
  }

  /// 返回墙的分段：(t0, t1, isSolid)。开洞处 isSolid=false。
  List<(double, double, bool)> _wallSegments(Wall w) {
    final opens =
        plan.openings.values
            .where((o) => o.wallId == w.id)
            .map(
              (o) => (
                (o.offset / w.length).clamp(0.0, 1.0),
                ((o.offset + o.width) / w.length).clamp(0.0, 1.0),
              ),
            )
            .toList()
          ..sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(double, double, bool)>[];
    double cursor = 0.0;
    for (final o in opens) {
      if (o.$2 <= o.$1) continue; // 零宽开洞跳过
      if (o.$1 > cursor) out.add((cursor, o.$1, true));
      out.add((o.$1, o.$2, false));
      cursor = o.$2;
    }
    if (cursor < 1.0) out.add((cursor, 1.0, true));
    if (out.isEmpty) out.add((0.0, 1.0, true));
    return out;
  }

  void _paintItems(Canvas canvas) {
    for (final i in plan.items.values) {
      final p = cam.toScreen(i.pos);
      final (fw, fd) = i.footprint;
      final w = fw * cam.ppm;
      final h = fd * cam.ppm;
      final selected = sel?.id == i.id;
      final color = selected ? PlanPalette.sel : JiajiaColors.furniture;
      canvas.save();
      canvas.translate(p.dx, p.dy);
      canvas.rotate(i.rotationDeg * math.pi / 180);
      // 圆柱/裸管是回转体，2D 平面图上要画成圆形（画方框会误导施工定位）。
      final isRound = i.kind == FurnitureKind.roundPillar ||
          i.kind == FurnitureKind.barePipe;
      if (isRound) {
        final r = math.min(w, h) / 2;
        canvas.drawCircle(
          Offset.zero,
          r,
          Paint()..color = color.withValues(alpha: 0.25),
        );
        canvas.drawCircle(
          Offset.zero,
          r,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = selected ? 2.5 : 1.5,
        );
      } else {
        // v0.1.40：有 3D 素材的 floor 物品画俯视矢量轮廓（外轮廓 + 孔洞 + 顶面
        // 分隔线），比绿方块更像原 app；v0.1.41（P2）用户库物品同法（条目 sil）。
        // 查不到轮廓（旧数据 / 用户素材还没生成 / 库条目缺失）才回落到 RRect。
        // 配色：轮廓描边走 PlanPalette.text（深灰，未选中不再发绿），选中时 sel 橙；
        // 内部线同色系。RRect 回落与圆柱 kind 仍用 JiajiaColors.furniture（绿框）。
        final sil = planItemSilhouette(i, libs);
        final silPath = sil == null ? null : buildSilhouettePath(sil, w, h);
        if (silPath != null) {
          canvas.drawPath(
            silPath,
            Paint()..color = PlanPalette.text.withValues(alpha: 0.10),
          );
          canvas.drawPath(
            silPath,
            Paint()
              ..color = selected ? PlanPalette.sel : PlanPalette.text
              ..style = PaintingStyle.stroke
              ..strokeWidth = selected ? 2.5 : 1.5
              ..strokeJoin = StrokeJoin.round,
          );
          final linePath = buildSilhouetteLinesPath(sil!, w, h);
          if (linePath != null) {
            canvas.drawPath(
              linePath,
              Paint()
                ..color = selected
                    ? PlanPalette.sel
                    : PlanPalette.text.withValues(alpha: 0.55)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.2
                ..strokeCap = StrokeCap.round,
            );
          }
        } else {
          final rRect = RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset.zero, width: w, height: h),
            const Radius.circular(4),
          );
          canvas.drawRRect(rRect, Paint()..color = color.withValues(alpha: 0.25));
          canvas.drawRRect(
            rRect,
            Paint()
              ..color = color
              ..style = PaintingStyle.stroke
              ..strokeWidth = selected ? 2.5 : 1.5,
          );
        }
      }
      final label = _itemLabelOf(i);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(color: PlanPalette.text, fontSize: 10),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
      canvas.restore();
    }
  }

  void _paintSelection(Canvas canvas) {
    if (sel == null || sel!.type != 'wall') return;
    final w = plan.walls[sel!.id];
    if (w == null) return;
    final p0 = cam.toScreen(w.a);
    final p1 = cam.toScreen(w.b);
    final paint = Paint()
      ..color = PlanPalette.sel
      ..strokeWidth = 3;
    canvas.drawLine(p0, p1, paint);
    for (final e in [p0, p1]) {
      canvas.drawCircle(e, 5, Paint()..color = PlanPalette.sel);
    }
  }

  /// 画墙拖拽中：预览线 + 实时尺寸 mm。
  void _paintWallDraft(Canvas canvas, Vec2 a, Vec2 b) {
    final p0 = cam.toScreen(a);
    final p1 = cam.toScreen(b);
    final paint = Paint()
      ..color = PlanPalette.opening
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke;
    canvas.drawLine(p0, p1, paint);
    for (final e in [p0, p1]) {
      canvas.drawCircle(
        e,
        6,
        Paint()
          ..color = PlanPalette.opening
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    final mid = (p0 + p1) / 2;
    final tp = TextPainter(
      text: TextSpan(
        text: '${toMm(a.distanceTo(b))}mm',
        style: const TextStyle(color: PlanPalette.text, fontSize: 12),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _paintLabelBg(canvas, mid - Offset(tp.width / 2, -20), tp);
    tp.paint(canvas, mid - Offset(tp.width / 2, -20));
  }

  @override
  bool shouldRepaint(_PlanPainter old) => true;
}

// ---------------- 一键建房间面板（原 app「分房」式：输尺寸自动成房） ----------------

/// 输入 长×宽×高（mm）→ 在视口中央生成围合矩形房间（4 面墙，可选门）。
class _RoomDialog extends ConsumerStatefulWidget {
  final CameraCtrl cam;
  final Size canvasSize;
  final VoidCallback? onCreated; // 建房完成回调（父级据此切回「选择」工具）
  const _RoomDialog({
    required this.cam,
    required this.canvasSize,
    this.onCreated,
  });

  @override
  ConsumerState<_RoomDialog> createState() => _RoomDialogState();
}

class _RoomDialogState extends ConsumerState<_RoomDialog> {
  final _lC = TextEditingController(text: '4000');
  final _wC = TextEditingController(text: '3000');
  final _hC = TextEditingController(text: '2800');
  final _dwC = TextEditingController(text: '900');
  bool _withDoor = true;
  String? _err;

  @override
  void dispose() {
    for (final c in [_lC, _wC, _hC, _dwC]) {
      c.dispose();
    }
    super.dispose();
  }

  /// 常用房型一键预填（长×宽 mm）。
  void _preset(String l, String w) => setState(() {
    _lC.text = l;
    _wC.text = w;
    _err = null;
  });

  Widget _presetChip(String label, String l, String w) => ActionChip(
    avatar: const Icon(Icons.room, size: 14),
    label: Text(label),
    backgroundColor: JiajiaColors.raised,
    side: BorderSide(color: JiajiaColors.line),
    labelStyle: const TextStyle(color: JiajiaColors.text1, fontSize: 12),
    onPressed: () => _preset(l, w),
  );

  int? _parseMm(TextEditingController f, int min) {
    final v = int.tryParse(f.text.trim());
    return (v == null || v < min) ? null : v;
  }

  void _create() {
    final lMm = _parseMm(_lC, 500);
    final wMm = _parseMm(_wC, 500);
    final hMm = _parseMm(_hC, 1000);
    final dwMm = _parseMm(_dwC, 400);
    if (lMm == null ||
        wMm == null ||
        hMm == null ||
        (_withDoor && dwMm == null)) {
      setState(() => _err = t('room_dims_invalid'));
      return;
    }
    final l = fromMm(lMm), w = fromMm(wMm), h = fromMm(hMm);
    final center = widget.cam.toWorld(
      Offset(widget.canvasSize.width / 2, widget.canvasSize.height / 2),
    );
    final at = Vec2(center.dx - l / 2, center.dy - w / 2);
    ref.read(editorDocProvider.notifier).mutate((p) {
      p.addRoom(
        at: at,
        l: l,
        w: w,
        h: h,
        withDoor: _withDoor,
        doorW: _withDoor ? fromMm(dwMm!) : 0,
      );
    });
    HapticFeedback.mediumImpact();
    final after = ref.read(editorDocProvider).plan;
    widget.cam.fit(widget.canvasSize, after);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final note = t('room_created_note', args: [
      lMm,
      wMm,
      _withDoor ? t('with_door_suffix') : '',
    ]);
    // 建房完成 → 通知父级切回「选择」工具（防误操作，用户不用手动切回）
    // 在 pop 之前回调：父级 setState 先落地，再让面板收起
    widget.onCreated?.call();
    Navigator.pop(context);
    messenger?.showSnackBar(SnackBar(content: Text(note)));
  }

  Widget mmField(String label, TextEditingController c) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: TextFormField(
      controller: c,
      keyboardType: TextInputType.number,
      style: const TextStyle(color: JiajiaColors.text1, fontSize: 14),
      decoration: InputDecoration(
        labelText: '$label (mm)',
        labelStyle: const TextStyle(color: JiajiaColors.text3),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
        border: const OutlineInputBorder(),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(8)),
          borderSide: BorderSide(color: JiajiaColors.line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(8)),
          borderSide: const BorderSide(color: JiajiaColors.accent),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // 坑⑤（实测 3.47.9）：BottomSheet 内容自适应高度（Column/SCV 直接当 sheet
    // 子节点）时几何错乱——内容整块顶到屏幕下沿之外（按钮 y=924 点不到）。
    // 与 _WallDialog 同款：DraggableScrollableSheet 相对高度（0.5~0.85 屏）
    // + ListView 滚动，几何确定、键盘/小屏都稳。
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.62,
      minChildSize: 0.5,
      maxChildSize: 0.85,
      builder: (BuildContext c, ScrollController sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('room_dialog_title'),
                  style: const TextStyle(
                    color: JiajiaColors.accent,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Icon(Icons.close, size: 20),
              ),
            ],
          ),
          // 常用房型一键预填
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _presetChip(t('preset_bedroom'), '3000', '4000'),
              _presetChip(t('preset_living'), '4500', '6000'),
              _presetChip(t('preset_bath'), '2500', '3000'),
              _presetChip(t('preset_kitchen'), '2400', '2100'),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            t('room_dims_hint'),
            style: const TextStyle(
              color: JiajiaColors.text2,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          Row(
            children: [
              Expanded(child: mmField(t('field_length'), _lC)),
              Expanded(child: mmField(t('width'), _wC)),
              Expanded(child: mmField(t('field_high'), _hC)),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Checkbox(
                value: _withDoor,
                onChanged: (v) => setState(() => _withDoor = v ?? false),
              ),
              Text(t('bottom_door')),
              if (_withDoor) Expanded(child: mmField(t('door_width'), _dwC)),
            ],
          ),
          if (_err != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _err!,
                style: const TextStyle(color: Color(0xFFE57373), fontSize: 12),
              ),
            ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _create,
              icon: const Icon(Icons.room, size: 18),
              label: Text(t('create_room'),
                  style: const TextStyle(fontSize: 14)),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------- 模块 → 家具 抽屉 ----------------

/// 「家具」抽屉：一个 sheet 内 5 个分类 chips + 素材网格，切 chip 换列表。
/// 几何与 _WallDialog 同款（DSS expand:false + ListView），避免 sheet 高度错乱。
class _FurnitureTabSheet extends StatefulWidget {
  final ValueChanged<FurnitureTabItem> onPick;
  final VoidCallback onBack;
  final LibModelsStore libStore;

  /// 模型库变了（导入/覆盖）→ 编辑器级 2D 剪影/名字缓存重读。
  final VoidCallback? onLibsChanged;

  const _FurnitureTabSheet({
    required this.onPick,
    required this.onBack,
    required this.libStore,
    this.onLibsChanged,
  });

  @override
  State<_FurnitureTabSheet> createState() => _FurnitureTabSheetState();
}

class _FurnitureTabSheetState extends State<_FurnitureTabSheet> {
  String _cat = FurnitureTabs.cats.first; // 默认「卧室」
  List<LibModel> _libs = const <LibModel>[];
  bool _busy = false; // 导入/导出进行中：防连点、禁再开文件框

  @override
  void initState() {
    super.initState();
    _reloadLibs();
  }

  /// 重读模型库（失败 → 空表，sheet 照常可用；单测无 path_provider 时也走这里）。
  Future<void> _reloadLibs() async {
    List<LibModel> out;
    try {
      out = await widget.libStore.load();
    } catch (_) {
      out = const <LibModel>[];
    }
    if (!mounted) return;
    setState(() => _libs = out);
  }

  void _snack(String m) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(m)));
  }

  /// 异常文本截断（平台异常可能带一大段通道信息，SnackBar 只看前 80 字）。
  String _errText(Object e) {
    final s = e.toString();
    return s.length > 80 ? '${s.substring(0, 80)}…' : s;
  }

  /// 家具 kind 的占位图标（assets/models2d 里没有家具图标，与原二级网格一致用 Icon）。
  IconData _iconOf(FurnitureTabItem it) {
    final k = it.kind;
    switch (k) {
      case FurnitureKind.sofa:
        return Icons.weekend;
      case FurnitureKind.bed:
        return Icons.bed;
      case FurnitureKind.table:
        return Icons.table_restaurant;
      case FurnitureKind.chair:
        return Icons.chair;
      case FurnitureKind.wardrobe:
        return Icons.checkroom;
      case FurnitureKind.tv:
        return Icons.tv;
      case FurnitureKind.plant:
        return Icons.local_florist;
      case FurnitureKind.desk:
        return Icons.desk;
      case FurnitureKind.stool:
        return Icons.event_seat;
      case FurnitureKind.fridge:
        return Icons.kitchen;
      case FurnitureKind.washer:
        return Icons.local_laundry_service;
      case FurnitureKind.heater:
        return Icons.thermostat;
      case FurnitureKind.stove:
        return Icons.local_fire_department;
      case FurnitureKind.hood:
        return Icons.air;
      case FurnitureKind.sink:
        return Icons.water_drop;
      case FurnitureKind.microwave:
        return Icons.microwave;
      case FurnitureKind.oven:
        return Icons.local_dining;
      case FurnitureKind.coffee:
        return Icons.coffee;
      case FurnitureKind.shoe:
        return Icons.inventory_2;
      case FurnitureKind.shelf:
        return Icons.inventory_2;
      default:
        return Icons.category;
    }
  }

  // ---------------- 导入（.obj 或单模型 JSON）→ 闸 → 命名/分类/尺寸 → 入库 ----------------

  Future<void> _importInto() async {
    if (_busy) return;
    // 锚到 root Navigator：系统文件选择器打开期间 sheet 可能被关掉
    // （返回手势 / MIUI 后台回收后重建 UI），sheet 自己的 context 随之 dispose；
    // root nav 挂在 MaterialApp 级，只要编辑器页面还在就仍可用。
    final nav = Navigator.of(context, rootNavigator: true);
    PlatformFile? file;
    try {
      file = await ModelFiles.pickModelFile(dialogTitle: t('dlg_import_model'));
    } catch (e) {
      // 平台通道不可用（widget 测试/桌面预览）→ 记日志 + 提示，不崩
      bootLog.error('model-import(furniture): picker failed: ${_errText(e)}');
      _rootSnack(nav, t('picker_failed', args: [_errText(e)]));
      return;
    }
    if (file == null) {
      // 用户取消 或 平台通道把结果丢了：两者屏上都必须可见（旧实现只留一行日志）。
      bootLog.line('model-import(furniture): picker null (user cancel / lost)');
      _rootSnack(nav, t('no_file_selected'));
      return;
    }
    final out = await _runModelImportFlow(
      nav: nav,
      store: widget.libStore,
      cat: ModelLeaves.furniture,
      subCat: _cat,
      file: file,
      menu: 'furniture',
    );
    // 结果提示走 root messenger：sheet 在选择器期间被销毁也照样可见。
    if (out != null) _rootSnack(nav, _importResultText(out));
    // 库刷新仍留在 sheet 侧：sheet 没了就跳过刷新，但上面的提示已经发出。
    // 覆盖（overwritten）也要刷新：2D 剪影/名字得跟上新几何。
    if (out == null || !mounted) return;
    if (out.status != ModelImportStatus.added &&
        out.status != ModelImportStatus.overwritten) {
      return;
    }
    await _reloadLibs();
    // 编辑器级 2D 缓存（剪影/名字）也要重读：覆盖后旧剪影必须换掉。
    widget.onLibsChanged?.call();
    if (!mounted) return;
    setState(() => _cat = out.model?.subCat ?? _cat);
  }

  // ---------------- 模型库导出 / 导入（P3） ----------------

  Future<void> _exportLib() async {
    if (_busy) return;
    List<LibModel> models;
    try {
      models = await widget.libStore.load();
    } catch (_) {
      models = _libs;
    }
    setState(() => _busy = true);
    try {
      final json = LibModelsCodec.encodeExport(models);
      final saved = await FilePicker.saveFile(
        dialogTitle: t('export_lib'),
        fileName: 'jiajia_models.json',
        bytes: Uint8List.fromList(utf8.encode(json)),
        mimeType: 'application/json',
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (saved == null) return; // 用户取消
      final where = PlanIo.displayLocation(saved, 'jiajia_models.json');
      _snack(models.isEmpty
          ? t('lib_empty', args: [where])
          : t('lib_exported', args: [models.length, where]));
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      _snack(t('export_failed_reason', args: [_errText(e)]));
    }
  }

  Future<void> _importLibFile() async {
    if (_busy) return;
    PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        dialogTitle: t('import_lib'),
        type: FileType.custom,
        allowedExtensions: const ['json'],
      );
    } catch (e) {
      _snack(t('picker_failed', args: [_errText(e)]));
      return;
    }
    if (file == null) return;
    LibImportPayload payload;
    try {
      final txt = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      payload = LibModelsCodec.decodeImport(txt);
    } on FormatException catch (e) {
      _snack(e.message);
      return;
    } catch (e) {
      _snack(t('lib_read_failed', args: [_errText(e)]));
      return;
    }
    setState(() => _busy = true);
    try {
      final existing = await widget.libStore.load();
      final merged = LibModelsStore.merge(existing, payload.models);
      await widget.libStore.save(merged.models);
      if (!mounted) return;
      setState(() {
        _libs = merged.models;
        _busy = false;
      });
      final tail = payload.invalid > 0
        ? t('lib_invalid_suffix', args: [payload.invalid])
        : '';
      _snack(t('lib_imported', args: [merged.added, merged.skipped, tail]));
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      _snack(t('import_failed_reason', args: [_errText(e)]));
    }
  }

  // ---------------- 网格 tile ----------------

  Widget _builtinTile(FurnitureTabItem it) {
    final m = it.model;
    return ModelTile(
      key: ValueKey('tile_${it.ref}'),
      label: it.label,
      specText: it.specText,
      iconPath: it.icon,
      fallbackIcon: _iconOf(it),
      credit: m?.credit,
      onTap: () {
        Navigator.pop(context);
        widget.onPick(it);
      },
      onLongPress: m != null
          ? () => _exportSpec(m)
          : (it.kind != null ? () => _exportKind(it) : null),
    );
  }

  /// 长按系统素材 tile → 导出单件 JSON（OBJ 原文逐字节来自 assets）。
  Future<void> _exportSpec(ModelSpec m) async {
    try {
      final item = await ModelExport.forSpec(
        m,
        cat: ModelLeaves.furniture,
        subCat: _cat,
      );
      final where = await ModelExport.save(item);
      if (where == null || !mounted) return;
      _snack(t('single_exported', args: [item.name, where]));
    } catch (e) {
      _snack(t('export_failed_reason', args: [_errText(e)]));
    }
  }

  /// 长按目录 kind tile（床/衣柜等无 OBJ）→ 按目录尺寸生成占位盒再导出。
  Future<void> _exportKind(FurnitureTabItem it) async {
    final k = it.kind;
    if (k == null) return;
    try {
      final item = ModelExport.forKind(
        k,
        cat: ModelLeaves.furniture,
        subCat: _cat,
        name: it.label,
      );
      final where = await ModelExport.save(item);
      if (where == null || !mounted) return;
      _snack(t('single_exported_box', args: [item.name, where]));
    } catch (e) {
      _snack(t('export_failed_reason', args: [_errText(e)]));
    }
  }

  /// 用户模型 tile：翡翠绿边 + 「用户」角标（ModelTile 统一处理）。
  Widget _libTile(LibModel m) {
    final it = FurnitureTabItem(
      ref: 'lib:${m.id}',
      label: m.name,
      libId: m.id,
      libW: m.wM,
      libD: m.dM,
      libH: m.hM,
    );
    return ModelTile(
      key: ValueKey('lib_tile_${m.id}'),
      label: m.name,
      specText: it.specText,
      fallbackIcon: Icons.view_in_ar,
      isUser: true,
      onTap: () {
        Navigator.pop(context);
        widget.onPick(it);
      },
      onLongPress: () => _libTileActions(m),
    );
  }

  Future<void> _exportLibTile(LibModel m) async {
    try {
      final where = await ModelExport.save(ModelExport.forLib(m));
      if (where == null || !mounted) return;
      _snack(t('single_exported', args: [m.name, where]));
    } catch (e) {
      _snack(t('export_failed_reason', args: [_errText(e)]));
    }
  }

  /// 长按用户模型 tile → 操作面板（导出 JSON / 删除 / 取消），挂 root nav。
  /// 面板里的「导出」走 [_exportLibTile]（原导出逻辑不动）。
  Future<void> _libTileActions(LibModel m) async {
    // 同导入流程：先锚 root nav，sheet 被回收时结果也不会丢。
    final nav = Navigator.of(context, rootNavigator: true);
    await _showLibTileActions(
      nav,
      m,
      onExport: _exportLibTile,
      libStore: widget.libStore,
      onChanged: _afterLibDeleted,
    );
  }

  /// 删除成功后：刷新本 sheet 列表 + 编辑器级 2D 剪影/名字缓存。
  Future<void> _afterLibDeleted() async {
    await _reloadLibs();
    widget.onLibsChanged?.call();
  }

  /// 固定 tile：导入外部 .obj / 单模型 JSON（每个分类下都出现，不随 chip 消失）。
  Widget _importTile() {
    return InkWell(
      key: const ValueKey('import_obj_tile'),
      borderRadius: BorderRadius.circular(10),
      onTap: _busy ? null : _importInto,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: JiajiaColors.raised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: JiajiaColors.line),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.add_circle_outline,
                color: JiajiaColors.accent, size: 26),
            const SizedBox(height: 4),
            Text(
              t('import_model_ellipsis'),
              style: const TextStyle(color: JiajiaColors.text1, fontSize: 12),
            ),
            const Text('OBJ / JSON',
                style: TextStyle(color: JiajiaColors.text2, fontSize: 9)),
          ],
        ),
      ),
    );
  }

  Widget _headerButton(String label, IconData icon, VoidCallback? onTap) {
    return TextButton.icon(
      onPressed: onTap,
      icon: Icon(icon, size: 14, color: JiajiaColors.accent),
      label: Text(
        label,
        style: const TextStyle(fontSize: 11, color: JiajiaColors.text1),
      ),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final builtins = FurnitureTabs.ofCat(_cat);
    // v0.1.38：用户模型按「叶子分类 = 家具 + subCat = 当前 tab」入网格。
    // 旧条目（cat=卧室/书房/厨房…）不再混进家具 tab，统一收进「用户素材」菜单，
    // 避免同一个模型在两个地方重复出现。
    final libs = _libs
        .where((m) => m.cat == ModelLeaves.furniture && m.subCat == _cat)
        .toList(growable: false);
    final total = builtins.length + libs.length;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.62,
      minChildSize: 0.5,
      maxChildSize: 0.85,
      builder: (BuildContext c, ScrollController sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(12),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('furniture_header',
                      args: [FurnitureTabs.catLabel(_cat), total]),
                  style: const TextStyle(
                    color: JiajiaColors.text1,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.onBack();
                },
                child: Text(t('back_to_module'), style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
          // 英文按钮更长：整行横向可滚，避免 360 宽硬溢出
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _headerButton(t('export_lib'), Icons.ios_share,
                    _busy ? null : _exportLib),
                const SizedBox(width: 4),
                _headerButton(t('import_lib'), Icons.file_download,
                    _busy ? null : _importLibFile),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(left: 8),
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final cat in FurnitureTabs.cats)
                ChoiceChip(
                  label: Text(FurnitureTabs.catLabel(cat),
                      style: const TextStyle(fontSize: 12)),
                  selected: _cat == cat,
                  onSelected: (_) => setState(() => _cat = cat),
                ),
            ],
          ),
          const SizedBox(height: 10),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 8,
            ),
            itemCount: 1 + builtins.length + libs.length,
            itemBuilder: (_, j) {
              if (j == 0) return _importTile();
              final n = j - 1;
              if (n < builtins.length) return _builtinTile(builtins[n]);
              return _libTile(libs[n - builtins.length]);
            },
          ),
        ],
      ),
    );
  }
}

/// 导入 OBJ 的命名/分类/尺寸草稿。
class _LibDraft {
  final String name;
  final String cat;
  final String? subCat;
  final int wMm;
  final int dMm;
  final int hMm;

  /// 原文件单位换算系数（v0.1.45）：入库 objText 的 `v` 坐标要 ×这个值，
  /// wMm/dMm/hMm 已是换算后的值。米（或 JSON 等非 OBJ 路径）= 1.0。
  final double unitScale;

  const _LibDraft({
    required this.name,
    required this.cat,
    this.subCat,
    required this.wMm,
    required this.dMm,
    required this.hMm,
    this.unitScale = 1.0,
  });
}

/// 导入模型对话框：名称（默认文件名）+ 分类 chips（家具再带 subCat chips）
/// + W/D/H mm（bbox 预填）。
class _LibModelDialog extends StatefulWidget {
  final String defaultName;
  final int wMm;
  final int dMm;
  final int hMm;
  final int faceCount;

  /// 可选目标分类（通常就一个：当前叶子菜单）；长度 >1 才显示 chips。
  final List<String> cats;
  final String initialCat;

  /// 家具二级 tab（非家具传空 → 不显示 subCat 行）。
  final List<String> subCats;
  final String? initialSubCat;

  /// 可选补充说明（翡翠绿强调色，显示在面数行下面）。v0.1.44：超闸自动减面时
  /// 传「面数较大，已自动压缩 100000 → 4780」；未减面为 null（旧观感不变）。
  final String? note;

  /// 原文件单位 chips（v0.1.45）：OBJ 导入路径传 [ImportUnits.options]，
  /// JSON/其它路径传空 → 整行不显示（旧观感不变）。
  final List<UnitOption> units;

  /// 预选单位（autoPick 的结果；null → chips 第一项 = 米）。
  /// [wMm]/[dMm]/[hMm] 是**原始米约定**的跨度，切单位时按它重填三栏。
  final UnitOption? initialUnit;

  const _LibModelDialog({
    required this.defaultName,
    required this.wMm,
    required this.dMm,
    required this.hMm,
    required this.faceCount,
    required this.cats,
    required this.initialCat,
    this.subCats = const [],
    this.initialSubCat,
    this.note,
    this.units = const [],
    this.initialUnit,
  });

  @override
  State<_LibModelDialog> createState() => _LibModelDialogState();
}

class _LibModelDialogState extends State<_LibModelDialog> {
  late final TextEditingController _nameC;
  late final TextEditingController _wC;
  late final TextEditingController _dC;
  late final TextEditingController _hC;
  late String _cat;
  String? _subCat;

  /// 当前原文件单位（[widget.units] 为空时无意义，恒为米/1.0）。
  late UnitOption _unit;

  @override
  void initState() {
    super.initState();
    _unit = widget.initialUnit ??
        (widget.units.isEmpty ? ImportUnits.meters : widget.units.first);
    _nameC = TextEditingController(text: widget.defaultName);
    _wC = TextEditingController(text: '${ImportUnits.toMm(widget.wMm, _unit.scale)}');
    _dC = TextEditingController(text: '${ImportUnits.toMm(widget.dMm, _unit.scale)}');
    _hC = TextEditingController(text: '${ImportUnits.toMm(widget.hMm, _unit.scale)}');
    _cat = widget.initialCat;
    _subCat = widget.initialSubCat ??
        (widget.subCats.isEmpty ? null : widget.subCats.first);
    // 边输边校验：红字行与「入库」禁用态要跟着输入实时变（v0.1.45）。
    for (final c in [_nameC, _wC, _dC, _hC]) {
      c.addListener(_onEdit);
    }
  }

  void _onEdit() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    for (final c in [_nameC, _wC, _dC, _hC]) {
      c
        ..removeListener(_onEdit)
        ..dispose();
    }
    super.dispose();
  }

  /// 切单位：三栏按**原始** bbox 重填（用户可再手改）。
  void _selectUnit(UnitOption u) {
    _unit = u;
    _wC.text = '${ImportUnits.toMm(widget.wMm, u.scale)}';
    _dC.text = '${ImportUnits.toMm(widget.dMm, u.scale)}';
    _hC.text = '${ImportUnits.toMm(widget.hMm, u.scale)}';
    setState(() {});
  }

  int? _mm(TextEditingController c) {
    final v = int.tryParse(c.text.trim());
    if (v == null || v < 1 || v > 50000) return null;
    return v;
  }

  /// 框内校验：返回所有不合法项（空列表 = 可以入库）。
  /// v0.1.45 起不再走底部 snack（4 秒就没了，用户没看见就空白关框），
  /// 改为对话框内常驻红字 + 「入库」置灰。
  List<String> get _errors {
    final errs = <String>[];
    if (_nameC.text.trim().isEmpty) errs.add(t('name_required'));
    const dims = [('W', 0), ('D', 1), ('H', 2)];
    final cs = [_wC, _dC, _hC];
    for (final (label, i) in dims) {
      if (_mm(cs[i]) == null) {
        errs.add(t('dim_range', args: [label]));
      }
    }
    return errs;
  }

  void _ok() {
    final name = _nameC.text.trim();
    final w = _mm(_wC), d = _mm(_dC), h = _mm(_hC);
    if (name.isEmpty || w == null || d == null || h == null) {
      // 按钮本就置灰，这里只是兜底：刷新一下红字行，绝不静默。
      setState(() {});
      return;
    }
    Navigator.pop(
      context,
      _LibDraft(
        name: name,
        cat: _cat,
        subCat: _subCat,
        wMm: w,
        dMm: d,
        hMm: h,
        unitScale: _unit.scale,
      ),
    );
  }

  Widget _mmField(String label, TextEditingController c) => Expanded(
        child: Padding(
          padding: const EdgeInsets.only(right: 6),
          child: TextField(
            controller: c,
            keyboardType: TextInputType.number,
            style: const TextStyle(color: JiajiaColors.text1, fontSize: 13),
            decoration: InputDecoration(
              labelText: label,
              labelStyle: const TextStyle(color: JiajiaColors.text3),
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: JiajiaColors.line),
              ),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final errors = _errors;
    final canSubmit = errors.isEmpty;
    return AlertDialog(
      backgroundColor: JiajiaColors.surface,
      title: Text(
        t('dlg_import_model'),
        style: TextStyle(color: JiajiaColors.text1, fontSize: 16),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _nameC,
              maxLength: 40,
              style: const TextStyle(color: JiajiaColors.text1, fontSize: 13),
              decoration: InputDecoration(
                labelText: t('field_name'),
                labelStyle: const TextStyle(color: JiajiaColors.text3),
                isDense: true,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              widget.units.isEmpty
                  ? t('faces_from_obj', args: [widget.faceCount])
                  : t('faces_scaled', args: [widget.faceCount]),
              style: const TextStyle(color: JiajiaColors.text3, fontSize: 10),
            ),
            if (widget.note != null)
              Padding(
                key: const ValueKey('import_decimate_note'),
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  widget.note!,
                  style: const TextStyle(
                    color: JiajiaColors.accent,
                    fontSize: 10,
                  ),
                ),
              ),
            const SizedBox(height: 8),
            if (widget.cats.length > 1)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final cat in widget.cats)
                    ChoiceChip(
                      label: Text(cat, style: const TextStyle(fontSize: 11)),
                      selected: _cat == cat,
                      onSelected: (_) => setState(() => _cat = cat),
                    ),
                ],
              ),
            if (widget.subCats.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                t('furniture_category', args: [FurnitureTabs.catLabel(_cat)]),
                style: const TextStyle(color: JiajiaColors.text3, fontSize: 10),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final sub in widget.subCats)
                    ChoiceChip(
                      label: Text(sub, style: const TextStyle(fontSize: 11)),
                      selected: _subCat == sub,
                      onSelected: (_) => setState(() => _subCat = sub),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            // 原文件单位（v0.1.45）：只有 OBJ 导入路径传 units；JSON 路径空 → 不显示。
            if (widget.units.isNotEmpty) ...[
              Text(
                t('source_unit'),
                style: const TextStyle(color: JiajiaColors.text3, fontSize: 10),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final u in widget.units)
                    ChoiceChip(
                      key: ValueKey('import_unit_${u.label}'),
                      label: Text(u.label, style: const TextStyle(fontSize: 11)),
                      selected: _unit.scale == u.scale,
                      onSelected: (_) => _selectUnit(u),
                    ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                _mmField('W mm', _wC),
                _mmField('D mm', _dC),
                _mmField('H mm', _hC),
              ],
            ),
            // 框内校验行（尺寸栏正下方，常驻直到改对为止）。
            if (errors.isNotEmpty)
              Padding(
                key: const ValueKey('import_unit_error'),
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final e in errors)
                      Text(
                        e,
                        style: const TextStyle(
                          color: JiajiaColors.err,
                          fontSize: 11,
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('cancel'),
              style: const TextStyle(color: JiajiaColors.text2)),
        ),
        FilledButton(
          // 任一维度/名称非法 → 置灰（onPressed:null 即 M3 禁用态），
          // 用户永远看得见为什么不能入库（v0.1.45 取代 4 秒 snack）。
          onPressed: canSubmit ? _ok : null,
          child: Text(
            t('stock_in'),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}


// ---------------- v0.1.38 模型导入/导出：共用流程与 sheet ----------------

/// 文件名 → 默认模型名（去目录、去 .obj/.json）。SAF 返回的 name 通常只有文件名。
String _baseNameOf(String name) {
  final slash = name.lastIndexOf(RegExp(r'[\\/]'));
  var base = slash >= 0 ? name.substring(slash + 1) : name;
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  base = base.trim();
  return base.isEmpty ? t('lib_model') : base;
}

/// 异常文本截断（平台异常可能带一大段通道信息，SnackBar 只看前 80 字）。
String _shortErr(Object e) {
  final s = e.toString();
  return s.length > 80 ? '${s.substring(0, 80)}…' : s;
}

/// 文本体积（KB，向上取整）——超限文案用，与 300KB 闸同一口径。
int _kbOf(String s) => (s.length / 1024).ceil();

void _snackOf(BuildContext context, String m) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(content: Text(m)));
}

/// 导入流程的**唯一**屏上反馈通道：root ScaffoldMessenger（MaterialApp 级）。
///
/// 旧实现走 sheet 自己的 context：系统文件选择器期间 sheet 被关掉（返回手势 /
/// MIUI 回收后 UI 重建）→ sheet 的 messenger 随 State dispose，提示全丢，
/// 用户看到的仍是「选完文件什么都没发生」。root messenger 只要编辑器页面还在
/// 就有效，sheet 生死无关。
///
/// [nav] 已销毁（连页面都没了）→ 屏幕无处可画，静默跳过；结果仍有 bootLog 行。
/// [duration] 给「正在统计…」这类瞬时进度用；默认 4 秒（同 SnackBar 默认）。
void _rootSnack(NavigatorState nav, String m,
    {Duration duration = const Duration(seconds: 4)}) {
  if (!nav.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(nav.context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(content: Text(m), duration: duration));
}

/// 覆盖确认框：同 id 模型已在库里，问用户是否原地覆盖。
/// 挂在 **root nav**（nav.push + DialogRoute），不用 showDialog：
/// root nav 自身 context 没有 Navigator 祖先，showDialog 会失败。
class _ConfirmOverwriteDialog extends StatelessWidget {
  final String message;

  const _ConfirmOverwriteDialog({required this.message});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: JiajiaColors.surface,
      title: Text(
        t('model_exists_title'),
        style: const TextStyle(color: JiajiaColors.text1, fontSize: 16),
      ),
      content: Text(
        message,
        style: const TextStyle(color: JiajiaColors.text2, fontSize: 13),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(t('cancel'),
              style: const TextStyle(color: JiajiaColors.text2)),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(
            t('overwrite'),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

/// 覆盖确认框（root nav）→ `Future<bool>`：true=覆盖，false/null=取消。
/// [nav] 必须是 root NavigatorState（导入流程在开文件选择器前捕获的）。
Future<bool> _askOverwrite(
  NavigatorState nav, {
  required String message,
}) async {
  if (!nav.mounted) return false;
  final r = await nav.push<bool>(
    DialogRoute<bool>(
      context: nav.context,
      builder: (_) => _ConfirmOverwriteDialog(message: message),
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(nav.context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      useSafeArea: true,
    ),
  );
  return r ?? false;
}

/// 统计所有已存户型里引用库模型 [libId] 的平面 item 数（删除确认框正文用）。
///
/// 逐文件读 plans/*.json（[PlanStore.listFiles] 只给原始文件，解析放在这里，
/// 单个文件读/解析失败 → 跳过不抛：一个坏户型不能让删除功能不可用）；
/// [current]（当前正在编辑的户型）也计入，且同名已存文件被排除 → 同一户型不双计。
/// 存储不可用（单测无 path_provider）→ 只数 [current]。
Future<int> countLibRefsAcrossSavedPlans(
  PlanStore store,
  String libId, {
  FloorPlan? current,
}) async {
  var refs = current == null ? 0 : countLibRefsInPlans([current], libId);
  try {
    final exclude = current?.name;
    for (final f in await store.listFiles()) {
      FloorPlan? p;
      try {
        p = FloorPlan.fromJsonString(await f.readAsString());
      } catch (_) {
        p = null; // 单个文件读/解析失败 → 跳过，不影响其余文件
      }
      if (p == null) continue;
      if (exclude != null && p.name == exclude) continue;
      refs += countLibRefsInPlans([p], libId);
    }
  } catch (_) {
    // path_provider 不可用（单测）/ 目录读不了 → 保留已数到的数量
  }
  return refs;
}

/// 长按用户模型 tile → 操作面板（导出 JSON / 改色 / 删除 / 取消）。
///
/// 面板挂在 **root nav**（nav.push + DialogRoute），不用 showDialog：
/// root nav 自身 context 没有 Navigator 祖先，showDialog 会失败。
/// 面板关掉后：导出 → 调调用方原来的导出逻辑；改色 → [_editLibColors]；
/// 删除 → [_deleteLib]；取消 → 什么都不做。
Future<void> _showLibTileActions(
  NavigatorState nav,
  LibModel m, {
  required Future<void> Function(LibModel) onExport,
  required LibModelsStore libStore,
  required Future<void> Function() onChanged,
}) async {
  if (!nav.mounted) return;
  final r = await nav.push<String>(
    DialogRoute<String>(
      context: nav.context,
      builder: (_) => _LibTileActionsDialog(model: m),
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(nav.context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      useSafeArea: true,
    ),
  );
  switch (r) {
    case 'export':
      await onExport(m);
    case 'color':
      await _editLibColors(nav, m, libStore: libStore, onChanged: onChanged);
    case 'delete':
      await _deleteLib(nav, m, libStore: libStore, onChanged: onChanged);
    default:
      // 取消 / 点屏障关掉 → 什么都不做
      break;
  }
}

/// 模型库改色（v0.2.7）：root nav + DialogRoute 打开改色面板 → 面板返回
/// `(主色, 分色表)` → 落库（[LibModelsStore.updateColors]，只改颜色）→
/// 刷新三处 sheet 与编辑器缓存 → root 提示「已保存改色」。
///
/// 颜色挂在**库条目**上（不是平面 item）⇒ 改色后所有引用该 lib 的件一起变色；
/// 2D 平面画布不受影响（只画剪影/名字）。
Future<void> _editLibColors(
  NavigatorState nav,
  LibModel m, {
  required LibModelsStore libStore,
  required Future<void> Function() onChanged,
}) async {
  if (!nav.mounted) return;
  final r = await nav.push<(int, Map<String, int>)>(
    DialogRoute<(int, Map<String, int>)>(
      context: nav.context,
      builder: (_) => _LibColorDialog(model: m),
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(nav.context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      useSafeArea: true,
    ),
  );
  if (r == null) return; // 取消 → 不落库
  try {
    final ok = await libStore.updateColors(m.id, color: r.$1, mc: r.$2);
    if (!ok) {
      _rootSnack(nav, t('save_failed'));
      return;
    }
  } catch (e) {
    _rootSnack(nav, t('save_failed'));
    return;
  }
  await onChanged();
  _rootSnack(nav, t('lib_color_saved'));
}

/// 删除用户模型：数引用 → root nav 确认框 → remove + forget 名字缓存 →
/// 调用方刷新 sheet 列表与编辑器级缓存 → root 提示「已删除」。
///
/// 只删库条目，**不动平面里的 item**：3D 端已有兜底（lib 找不到 → 占位盒 +
/// 名字 sprite），2D 端的名字靠 [LibModelsStore.forget] 清缓存后回退「库模型」。
Future<void> _deleteLib(
  NavigatorState nav,
  LibModel m, {
  required LibModelsStore libStore,
  required Future<void> Function() onChanged,
}) async {
  if (!nav.mounted) return;
  // ① 引用计数（异步，不阻塞 UI）：当前编辑的户型 + 所有已存户型。
  FloorPlan? current;
  try {
    // Riverpod 3 没有 context.read → 走 containerOf（没有 ProviderScope 祖先会抛，
    // 捕获后只数已存户型）。
    current = ProviderScope.containerOf(nav.context).read(editorDocProvider).plan;
  } catch (_) {
    current = null;
  }
  var refs = 0;
  // 进度提示（v0.2.6）：跨户型统计要逐个解析 plans/*.json，户型多时有停顿，
  // 没有提示用户会以为「点了删除没反应」。扫描完确认框照旧弹出。
  _rootSnack(nav, t('lib_counting_refs'),
      duration: const Duration(seconds: 2));
  try {
    refs = await countLibRefsAcrossSavedPlans(
      PlanStore(),
      m.id,
      current: current,
    );
  } catch (_) {
    refs = 0; // 数不出来 → 走「无法恢复」文案，不拦删除
  }
  // ② 确认框（root nav + DialogRoute，同第 1 轮 _askOverwrite 的写法）：
  //    正文按引用数分两种，标题点名（名字 + id）。
  final body = refs > 0
      ? t('lib_delete_refs_confirm', args: [refs])
      : t('lib_delete_confirm');
  final ok = await _askDeleteLib(
    nav,
    name: m.name,
    id: m.id,
    message: body,
  );
  if (!ok) return; // 取消 → 什么都不做
  // ③ 真删：库条目 + 名字缓存；平面里的 item 保留（渲染退化成占位框）。
  try {
    await libStore.remove(m.id);
  } catch (e) {
    // v0.2.6：不再静默 return —— 删失败必须让用户看见（原来「点了删除什么
    // 都没发生」）。走 root messenger（sheet 可能已被关掉）。
    _rootSnack(nav, t('lib_delete_failed', args: [_shortErr(e)]));
    return;
  }
  LibModelsStore.forget(m.id);
  await onChanged();
  _rootSnack(nav, t('lib_deleted'));
}

/// 删除确认框（root nav）→ `Future<bool>`：true=确认删除，false/null=取消。
/// [nav] 必须是 root NavigatorState（三个 sheet 在长按时就锚好了）。
Future<bool> _askDeleteLib(
  NavigatorState nav, {
  required String name,
  required String id,
  required String message,
}) async {
  if (!nav.mounted) return false;
  final r = await nav.push<bool>(
    DialogRoute<bool>(
      context: nav.context,
      builder: (_) =>
          _ConfirmDeleteDialog(name: name, id: id, message: message),
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(nav.context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      useSafeArea: true,
    ),
  );
  return r ?? false;
}

/// 用户模型 tile 的操作面板：导出 JSON / 删除 / 取消（root nav + DialogRoute）。
class _LibTileActionsDialog extends StatelessWidget {
  final LibModel model;

  const _LibTileActionsDialog({required this.model});

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: JiajiaColors.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              model.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: JiajiaColors.text1,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 10),
            TextButton.icon(
              key: const ValueKey('lib_action_export'),
              onPressed: () => Navigator.pop(context, 'export'),
              icon: const Icon(
                Icons.save_alt,
                size: 16,
                color: JiajiaColors.accent,
              ),
              label: Text(
                t('lib_export_json'),
                style: const TextStyle(fontSize: 14),
              ),
            ),
            TextButton.icon(
              key: const ValueKey('lib_action_color'),
              onPressed: () => Navigator.pop(context, 'color'),
              icon: const Icon(
                Icons.palette,
                size: 16,
                color: JiajiaColors.accent,
              ),
              label: Text(
                t('lib_action_color'),
                style: const TextStyle(fontSize: 14),
              ),
            ),
            TextButton.icon(
              key: const ValueKey('lib_action_delete'),
              onPressed: () => Navigator.pop(context, 'delete'),
              icon: const Icon(
                Icons.delete_outline,
                size: 16,
                color: Color(0xFFE57373),
              ),
              label: Text(
                t('delete'),
                style: const TextStyle(
                  fontSize: 14,
                  color: Color(0xFFE57373),
                ),
              ),
            ),
            TextButton(
              key: const ValueKey('lib_action_cancel'),
              onPressed: () => Navigator.pop(context, 'cancel'),
              child: Text(
                t('cancel'),
                style: const TextStyle(fontSize: 14, color: JiajiaColors.text2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 模型改色面板（v0.2.7）：整件主色 + 按 usemtl 分组的分件上色。
///
/// 口径：mc 为空 ⇒ 整件用主色；mc 非空 ⇒ 按组取色，**组名不在 mc 里 ⇒ 回落
/// 主色**（主色是「兜底色」，所以面板第一行就是它）。
/// 面板不提供改名（改名会牵出 _nameCache 只增不删的坑）。
///
/// 取色器自绘（项目里没有任何 color_picker 依赖，pubspec 不动）：Hex 文本输入
/// + 一行预置色板。输入接受 #RRGGBB / RRGGBB / 0xRRGGBB（大小写皆可）。
class _LibColorDialog extends StatefulWidget {
  final LibModel model;

  const _LibColorDialog({required this.model});

  @override
  State<_LibColorDialog> createState() => _LibColorDialogState();
}

class _LibColorDialogState extends State<_LibColorDialog> {
  late int _base; // 主色 0xRRGGBB（= widget.model.color）
  late Map<String, int> _mc; // usemtl 名 → 色
  final Map<String, TextEditingController> _hexCtl = {};
  final Map<String, String?> _hexErr = {}; // 组名 → 错误文案（null = 无错）
  late final TextEditingController _mainCtl;
  String? _mainErr;

  @override
  void initState() {
    super.initState();
    _base = widget.model.color;
    _mc = Map<String, int>.from(widget.model.mc);
    _mainCtl = TextEditingController(text: _hexOf(_base));
    for (final g in usemtlGroupsOf(widget.model.objText)) {
      _hexCtl[g] = TextEditingController(text: _hexOf(_mc[g] ?? _base));
    }
  }

  @override
  void dispose() {
    _mainCtl.dispose();
    for (final c in _hexCtl.values) {
      c.dispose();
    }
    super.dispose();
  }

  String _hexOf(int v) =>
      '#${(v & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  /// 宽容解析 #RRGGBB / RRGGBB / 0xRRGGBB → int；非法返回 null。
  static int? parseHexInput(String s) {
    var t = s.trim().toUpperCase();
    if (t.startsWith('#')) t = t.substring(1);
    if (t.startsWith('0X')) t = t.substring(2);
    if (t.length != 6) return null;
    return int.tryParse(t, radix: 16);
  }

  void _setBase(int v) {
    setState(() {
      _base = v;
      _mainErr = null;
      _mainCtl.text = _hexOf(v);
      // 跟随主色的组（不在 mc 里）显示新的主色
      for (final g in _hexCtl.keys) {
        if (!_mc.containsKey(g)) _hexCtl[g]!.text = _hexOf(v);
      }
    });
  }

  /// 色板点击 / hex 校验通过 → 写该组当前值。
  void _setGroup(String g, int v) {
    setState(() {
      _mc[g] = v;
      _hexErr[g] = null;
      _hexCtl[g]!.text = _hexOf(v);
    });
  }

  /// 「跟随主色」：该组从 mc 里删掉 ⇒ 3D 端回落主色（与「清空分色」不同：
  /// 单组回落 vs 全表清空）。
  void _resetGroup(String g) => setState(() {
        _mc.remove(g);
        _hexErr[g] = null;
        _hexCtl[g]!.text = _hexOf(_base);
      });

  /// 「清空分色」：mc = {}，主色保留 ⇒ 3D 端整件单色。
  void _clearAll() => setState(() {
        _mc = {};
        for (final g in _hexCtl.keys) {
          _hexErr[g] = null;
          _hexCtl[g]!.text = _hexOf(_base);
        }
      });

  void _onMainHex(String raw) {
    final v = parseHexInput(raw);
    if (v == null) {
      setState(() => _mainErr = t('lib_color_invalid_hex'));
      return; // 不更新当前值（保留上次合法值）
    }
    setState(() {
      _base = v;
      _mainErr = null;
      for (final g in _hexCtl.keys) {
        if (!_mc.containsKey(g)) _hexCtl[g]!.text = _hexOf(v);
      }
    });
  }

  void _onGroupHex(String g, String raw) {
    final v = parseHexInput(raw);
    if (v == null) {
      setState(() => _hexErr[g] = t('lib_color_invalid_hex'));
      return; // 该行不更新当前值（保留上次合法值）
    }
    setState(() {
      _mc[g] = v;
      _hexErr[g] = null;
    });
  }

  Widget _colorBlock(int v) => Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: Color(0xFF000000 | (v & 0xFFFFFF)),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: JiajiaColors.line),
        ),
      );

  Widget _hexField(
    String key,
    TextEditingController c,
    ValueChanged<String> onChanged,
  ) =>
      TextFormField(
        key: ValueKey(key),
        controller: c,
        onChanged: onChanged,
        style: const TextStyle(color: JiajiaColors.text1, fontSize: 13),
        decoration: InputDecoration(
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: JiajiaColors.line),
          ),
        ),
      );

  Widget _errText(String m) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          m,
          style: const TextStyle(color: Color(0xFFE57373), fontSize: 11),
        ),
      );

  Widget _mainRow() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t('lib_color_main'),
            style: const TextStyle(
              color: JiajiaColors.text1,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _colorBlock(_base),
              const SizedBox(width: 8),
              SizedBox(
                width: 96,
                child: _hexField('lib_color_main_hex', _mainCtl, _onMainHex),
              ),
              const Spacer(),
              Text(
                t('lib_color_pick'),
                style:
                    const TextStyle(color: JiajiaColors.text3, fontSize: 11),
              ),
            ],
          ),
          const SizedBox(height: 4),
          _ColorSwatchPicker(rowId: 'main', onPick: _setBase),
          if (_mainErr != null) _errText(_mainErr!),
        ],
      );

  Widget _groupRow(String g) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    g,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: JiajiaColors.text2,
                      fontSize: 12,
                    ),
                  ),
                ),
                _colorBlock(_mc[g] ?? _base),
                const SizedBox(width: 8),
                SizedBox(
                  width: 96,
                  child: _hexField(
                    'lib_color_hex_$g',
                    _hexCtl[g]!,
                    (s) => _onGroupHex(g, s),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  key: ValueKey('lib_color_follow_main_$g'),
                  tooltip: t('lib_color_use_main'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32),
                  icon: const Icon(
                    Icons.format_color_reset,
                    size: 16,
                    color: JiajiaColors.text3,
                  ),
                  onPressed: () => _resetGroup(g),
                ),
              ],
            ),
            const SizedBox(height: 4),
            _ColorSwatchPicker(
              rowId: g,
              onPick: (v) => _setGroup(g, v),
            ),
            if (_hexErr[g] != null) _errText(_hexErr[g]!),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final groups = usemtlGroupsOf(widget.model.objText);
    return Dialog(
      backgroundColor: JiajiaColors.surface,
      child: ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.7),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t('lib_color_title'),
                style: const TextStyle(
                  color: JiajiaColors.text1,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                widget.model.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: JiajiaColors.text2, fontSize: 12),
              ),
              const SizedBox(height: 10),
              _mainRow(),
              if (groups.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    t('lib_color_no_groups'),
                    style: const TextStyle(
                      color: JiajiaColors.text2,
                      fontSize: 12,
                    ),
                  ),
                )
              else ...[
                const SizedBox(height: 12),
                Text(
                  t('lib_color_groups'),
                  style: const TextStyle(
                    color: JiajiaColors.text1,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                for (final g in groups) _groupRow(g),
              ],
              const SizedBox(height: 8),
              if (groups.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    key: const ValueKey('lib_color_reset'),
                    onPressed: _clearAll,
                    child: Text(
                      t('lib_color_reset'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: JiajiaColors.text2,
                      ),
                    ),
                  ),
                ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(
                      t('cancel'),
                      style: const TextStyle(
                        fontSize: 13,
                        color: JiajiaColors.text2,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('lib_color_save'),
                    onPressed: () => Navigator.pop(
                      context,
                      (_base, Map<String, int>.from(_mc)),
                    ),
                    child: Text(
                      t('ok'),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一行预置色板（8 色）：点一下即把该色填进对应行（立即生效，不等「保存」）。
/// 取值直接复用 [ModelLeaves.palette] 再补白/黑两个中性色 ⇒ 零新增常量表。
class _ColorSwatchPicker extends StatelessWidget {
  /// 唯一 id 前缀（主色行 = 'main'，分组行 = usemtl 组名）→ 生成唯一 ValueKey。
  final String rowId;
  final ValueChanged<int> onPick;

  const _ColorSwatchPicker({required this.rowId, required this.onPick});

  static const List<int> swatches = [
    ...ModelLeaves.palette,
    0xFFFFFF,
    0x141414,
  ];

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        for (final c in swatches)
          GestureDetector(
            key: ValueKey(
              'lib_color_swatch_${rowId}_'
              '${c.toRadixString(16).padLeft(6, '0').toUpperCase()}',
            ),
            onTap: () => onPick(c),
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: Color(0xFF000000 | c),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: JiajiaColors.line),
              ),
            ),
          ),
      ],
    );
  }
}

/// 删除确认框：点名（名字 + id）+ 正文（按引用数分两种）；root nav + DialogRoute。
class _ConfirmDeleteDialog extends StatelessWidget {
  final String name;
  final String id;
  final String message;

  const _ConfirmDeleteDialog({
    required this.name,
    required this.id,
    required this.message,
  });

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: JiajiaColors.surface,
      title: Text(
        t('lib_delete_title'),
        style: const TextStyle(color: JiajiaColors.text1, fontSize: 16),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t('lib_delete_target', args: [name, id]),
            style: const TextStyle(
              color: JiajiaColors.text1,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            style: const TextStyle(color: JiajiaColors.text2, fontSize: 13),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('lib_delete_confirm_cancel'),
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            t('cancel'),
            style: const TextStyle(color: JiajiaColors.text2),
          ),
        ),
        FilledButton(
          key: const ValueKey('lib_delete_confirm_ok'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(
            t('delete'),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

/// 导入结果 → 屏上文案（三处调用点共用；null = 用户已取消，流程内已提示过）。
String _importResultText(_ModelImportOutcome out) {
  switch (out.status) {
    case ModelImportStatus.added:
      return t('imported_named_quoted', args: [out.model?.name ?? '']);
    case ModelImportStatus.duplicate:
      return t('already_in_lib', args: [out.model?.name ?? '']);
    case ModelImportStatus.overwritten:
      return t('overwrite_done');
    case ModelImportStatus.rejected:
      return out.message ?? t('import_failed');
  }
}

enum ModelImportStatus { added, duplicate, rejected, overwritten }

class _ModelImportOutcome {
  final ModelImportStatus status;
  final LibModel? model;
  final String? message;

  const _ModelImportOutcome(this.status, {this.model, this.message});
}

/// 导入一个已选文件（.obj 或单件 JSON）：
///   1) 读文本；JSON → 解析 + 闸 + id 去重；OBJ → 闸 + 命名/尺寸对话框；
///   2) 归属以当前菜单为准（cat/subCat 由调用方给），文件里的 cat 不覆盖菜单。
/// 返回 null = 用户取消（关掉命名对话框时已给提示）。
///
/// [nav] 必须是 **root** NavigatorState，且由调用方在打开文件选择器**之前**捕获：
/// 系统文件选择器期间 sheet 可能被关掉（返回手势 / MIUI 后台回收后 UI 重建），
/// sheet 自己的 context 随之 dispose，但 root nav 只要编辑器页面还在就仍然 mounted。
/// 对话框挂 root nav，结果才不会静默丢在已死的 sheet 上。
/// 极端情况 nav 也不 mounted（已退出编辑器/整棵树销毁）→ 跳过命名对话框，
/// 按默认值直接入库，至少模型不丢。
Future<_ModelImportOutcome?> _runModelImportFlow({
  required NavigatorState nav,
  required LibModelsStore store,
  required String cat,
  String? subCat,
  required PlatformFile file,
  /// bootLog 前缀里的菜单名（furniture / 用户素材 …）；缺省用 cat。
  String menu = '',
}) async {
  final tag = menu.isEmpty ? cat : menu;
  // 选完文件立刻上屏一条：「选择器到底有没有返回文件」一眼可判 ——
  // 有这句 = 卡在解析/入库；没这句 = 卡在选文件之前（平台通道/ROM）。
  _rootSnack(nav, t('importing_file', args: [file.name]));
  bootLog.line('model-import($tag): picked ${file.name}');

  String text;
  try {
    text = await ModelFiles.readText(file);
  } catch (e) {
    bootLog.error('model-import($tag): read failed: ${_shortErr(e)}');
    return _ModelImportOutcome(
      ModelImportStatus.rejected,
      message: t('read_file_failed', args: [_shortErr(e)]),
    );
  }

  // ---- 单件模型 JSON（顶层 `{`）----
  if (text.trimLeft().startsWith('{')) {
    ModelTransferItem item;
    try {
      item = ModelTransferCodec.decodeSingle(text);
    } on FormatException catch (e) {
      bootLog.error('model-import($tag): json decode failed: ${e.message}');
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: e.message,
      );
    } catch (e) {
      bootLog.error('model-import($tag): json decode failed: ${_shortErr(e)}');
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('single_json_parse_failed', args: [_shortErr(e)]),
      );
    }
    try {
      final r = await SingleModelImporter.add(
        store,
        item.retarget(cat: cat, subCat: subCat),
      );
      switch (r.status) {
        case SingleImportStatus.added:
          bootLog.line(
            'model-import($tag): added name=${r.model?.name ?? ''} '
            'id=${r.model?.id ?? ''}',
          );
          return _ModelImportOutcome(
            ModelImportStatus.added,
            model: r.model,
          );
        case SingleImportStatus.duplicate:
          bootLog.line(
            'model-import($tag): duplicate name=${r.model?.name ?? ''} '
            'id=${r.model?.id ?? ''}',
          );
          // 同 id 已在库里：问用户是否原地覆盖（root nav，不用 sheet context：
          // 系统文件选择器期间 sheet 可能已被回收，sheet 的 context 已 dispose）。
          final ok = await _askOverwrite(
            nav,
            message: t('overwrite_same_id_ask'),
          );
          if (!ok) {
            bootLog.line('model-import($tag): overwrite cancelled');
            return _ModelImportOutcome(
              ModelImportStatus.duplicate,
              model: r.model,
            );
          }
          // 确认覆盖：真正写库（id 不变 → 平面里的既有引用自动指向新几何）。
          final r2 = await SingleModelImporter.add(
            store,
            item.retarget(cat: cat, subCat: subCat),
            overwrite: true,
          );
          if (r2.status == SingleImportStatus.overwritten) {
            bootLog.line(
              'model-import($tag): overwritten name=${r2.model?.name ?? ''} '
              'id=${r2.model?.id ?? ''}',
            );
            return _ModelImportOutcome(
              ModelImportStatus.overwritten,
              model: r2.model,
            );
          }
          // 覆盖没成功（闸/异常）→ 维持原来的 duplicate 结果，不假装覆盖了。
          bootLog.error(
            'model-import($tag): overwrite failed status=${r2.status.name}',
          );
          return _ModelImportOutcome(
            ModelImportStatus.duplicate,
            model: r.model,
          );
        case SingleImportStatus.overwritten:
          // 首次调用不会走到（overwrite 默认 false），兜底成 added。
          return _ModelImportOutcome(
            ModelImportStatus.overwritten,
            model: r.model,
          );
        case SingleImportStatus.rejected:
          bootLog.error('model-import($tag): gate rejected: ${r.message}');
          return _ModelImportOutcome(
            ModelImportStatus.rejected,
            message: r.message,
          );
      }
    } catch (e) {
      bootLog.error('model-import($tag): json add failed: ${_shortErr(e)}');
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('store_failed', args: [_shortErr(e)]),
      );
    }
  }

  // ---- OBJ ----
  ObjData data;
  try {
    data = ObjParser.parse(text);
  } on ObjParseException catch (e) {
    bootLog.error('model-import($tag): obj parse failed: ${e.message}');
    return _ModelImportOutcome(ModelImportStatus.rejected, message: e.message);
  } catch (e) {
    bootLog.error('model-import($tag): obj parse failed: ${_shortErr(e)}');
    return _ModelImportOutcome(
      ModelImportStatus.rejected,
      message: t('obj_parse_failed', args: [_shortErr(e)]),
    );
  }

  // 超入库闸（>5000 面 或 >300KB）→ 顶点聚类自动减面（v0.1.44）。
  // 用户要的是「太大你可以压缩一下」，不是放宽闸：入库的永远是压缩后的文本。
  // 压缩后再按**同一道闸**复验（面数 + 体积 + 能被再解析），过不了就明确拒。
  var decFrom = 0;
  var decTo = 0;
  if (data.faceCount > ObjParser.maxFaces || text.length > ObjParser.maxChars) {
    DecimatedObj dec;
    try {
      dec = ObjDecimate.tryDecimate(data);
    } catch (e) {
      bootLog.error('model-import($tag): decimate failed: ${_shortErr(e)}');
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('decimate_failed', args: [_shortErr(e)]),
      );
    }
    if (dec.toFaces == 0) {
      bootLog.error('model-import($tag): decimated to 0 faces (${file.name})');
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('decimate_degenerate'),
      );
    }
    try {
      ObjParser.gate(dec.objText);
    } on ObjParseException catch (e) {
      bootLog.error(
        'model-import($tag): decimated still over gate: ${e.message}',
      );
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('decimate_over_limit',
            args: [dec.toFaces, _kbOf(dec.objText)]),
      );
    }
    bootLog.line(
      'model-import($tag): decimated ${file.name} '
      '${dec.fromFaces} -> ${dec.toFaces} faces',
    );
    decFrom = dec.fromFaces;
    decTo = dec.toFaces;
    text = dec.objText;
    data = dec.data;
  }
  final baseName = _baseNameOf(file.name);
  if (!nav.mounted) {
    // 连 root nav 都没了（页面已退出 / 整棵树被销毁）：不弹对话框，按默认值入库。
    bootLog.line('model-import($tag): nav gone auto ($baseName)');
    return _autoImportObj(
      store: store,
      cat: cat,
      subCat: subCat,
      text: text,
      data: data,
      baseName: baseName,
      menu: tag,
    );
  }
  final draft = await nav.push<_LibDraft>(
    DialogRoute<_LibDraft>(
      context: nav.context,
      builder: (_) => _LibModelDialog(
        defaultName: baseName,
        wMm: data.wMm,
        dMm: data.dMm,
        hMm: data.hMm,
        faceCount: data.faceCount,
        cats: [cat],
        initialCat: cat,
        subCats: cat == ModelLeaves.furniture ? FurnitureTabs.cats : const [],
        initialSubCat: subCat,
        // 减面过的模型在对话框里明示（未减面 → null，旧观感不变）
        note: decTo > 0
            ? t('decimate_note', args: [decFrom, decTo])
            : null,
        // 原文件单位（v0.1.45）：OBJ 路径才有。预检规则见 ImportUnits.autoPick —
        // 三边都在 50000 内 → 米；超了就在 dm/cm/mm 里挑**最大**的能过闸单位
        // （japaneseMaple 790330cm 文件 → 0.1 档 79033 仍超 → 落到 cm）；
        // 一个都救不回来 → null（默认米，框内红字 + 「入库」置灰）。
        units: ImportUnits.options,
        initialUnit: ImportUnits.autoPick(data.wMm, data.dMm, data.hMm),
      ),
      barrierDismissible: true,
      // 挂 root nav（不是 sheet context）：sheet 在选择器期间被回收也能弹出来。
      barrierLabel: MaterialLocalizations.of(nav.context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      useSafeArea: true,
    ),
  );
  if (draft == null) {
    // 用户关掉命名对话框：root messenger 给一句可见提示（sheet 若已关也不影响）。
    bootLog.line('model-import($tag): dialog dismissed (cancel)');
    _rootSnack(nav, t('import_cancelled'));
    return null;
  }
  final id = LibModel.newImportId(baseName);
  // 原文件单位换算（v0.1.45）：draft.unitScale != 1（cm/dm/mm 文件）→ 把**入库
  // 那份文本**（可能已减面）的 v 坐标整体 ×s。顺序固定为
  // 减面 → 单位换算 → 闸 → 剪影，保证 3D 和 2D 吃的是同一份几何：
  //   · 减面按原始 bbox 定格宽，先减面再缩放不损失精度；
  //   · 换算只改 v 行且 s ≤ 1，文本只会更短，仍照样过一次 gate 兜底；
  //   · 剪影必须用换算后的文本算，否则 2D 轮廓与 3D 尺寸对不上。
  var objText = text;
  if (draft.unitScale != 1.0) {
    objText = ObjUnit.scaleVertexText(text, draft.unitScale);
    try {
      ObjParser.gate(objText);
    } on ObjParseException catch (e) {
      bootLog.error(
        'model-import($tag): scaled still over gate: ${e.message}',
      );
      return _ModelImportOutcome(
        ModelImportStatus.rejected,
        message: t('scaled_over_limit', args: [_kbOf(objText)]),
      );
    }
    bootLog.line(
      'model-import($tag): scaled ${file.name} by ${draft.unitScale} '
      '(unit=${ImportUnits.labelOf(draft.unitScale)})',
    );
  }
  final model = LibModel(
    id: id,
    name: draft.name,
    cat: draft.cat,
    subCat: draft.subCat,
    wM: draft.wMm / 1000,
    dM: draft.dMm / 1000,
    hM: draft.hMm / 1000,
    color: ModelLeaves.defaultColor(id),
    objText: objText,
    // 闸已过（上面 ObjParser.gate / 减面后复验 / 换算后复验）→ 同法现算 2D
    // 轮廓入库，2D 立刻有轮廓；v0.1.45 起文本是**换算后**的几何，与 3D 一致。
    // 算不出（退化几何）→ null，画布回落 RRect，不阻断导入。
    sil: ModelSilhouette.tryFromObjText(objText),
  );
  try {
    final list = await store.add(model);
    final saved = list.firstWhere(
      (m) => m.id == model.id,
      orElse: () => model,
    );
    bootLog.line(
      'model-import($tag): added name=${saved.name} id=${saved.id} '
      'mm=${draft.wMm}x${draft.dMm}x${draft.hMm} '
      '(raw=${data.wMm}x${data.dMm}x${data.hMm}) sil=${saved.sil != null}',
    );
    return _ModelImportOutcome(ModelImportStatus.added, model: saved);
  } catch (e) {
    bootLog.error('model-import($tag): add failed: ${_shortErr(e)}');
    return _ModelImportOutcome(
      ModelImportStatus.rejected,
      message: t('store_failed', args: [_shortErr(e)]),
    );
  }
}

/// 兜底自动导入（root nav 也死了的极端情况）：
/// 跳过命名对话框，name=文件基名、cat/subCat=菜单传入值、尺寸=OBJ bbox。
/// 入库成功后写一行 bootLog 留痕（复用启动日志通道，不新造错误页）。
Future<_ModelImportOutcome> _autoImportObj({
  required LibModelsStore store,
  required String cat,
  String? subCat,
  required String text,
  required ObjData data,
  required String baseName,
  String menu = '',
}) async {
  final tag = menu.isEmpty ? cat : menu;
  final id = LibModel.newImportId(baseName);
  final model = LibModel(
    id: id,
    name: baseName,
    cat: cat,
    subCat: subCat,
    wM: data.wMm / 1000,
    dM: data.dMm / 1000,
    hM: data.hMm / 1000,
    color: ModelLeaves.defaultColor(id),
    objText: text,
    sil: ModelSilhouette.tryFromObjText(text),
  );
  try {
    final list = await store.add(model);
    final saved = list.firstWhere(
      (m) => m.id == model.id,
      orElse: () => model,
    );
    bootLog.line(
      'model-import($tag): auto added (nav gone) name=${saved.name} cat=$cat '
      'subCat=${subCat ?? '-'} mm=${data.wMm}x${data.dMm}x${data.hMm} '
      'id=${saved.id} sil=${saved.sil != null}',
    );
    return _ModelImportOutcome(ModelImportStatus.added, model: saved);
  } catch (e) {
    bootLog.error('model-import($tag): auto failed ($baseName): ${_shortErr(e)}');
    return _ModelImportOutcome(
      ModelImportStatus.rejected,
      message: t('store_failed', args: [_shortErr(e)]),
    );
  }
}

/// 网格里的「导入」tile（模块各叶子菜单 / 用户素材共用）。
class _ModelImportTile extends StatelessWidget {
  final String cat;
  final String? subCat;
  final bool busy;
  final VoidCallback onTap;

  const _ModelImportTile({
    required this.cat,
    this.subCat,
    required this.busy,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      key: ValueKey('import_tile_${cat}_${subCat ?? ''}'),
      borderRadius: BorderRadius.circular(10),
      onTap: busy ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: JiajiaColors.raised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: JiajiaColors.line),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.add_circle_outline,
                color: JiajiaColors.accent, size: 26),
            const SizedBox(height: 4),
            Text(
              t('import_model_ellipsis'),
              style: const TextStyle(color: JiajiaColors.text1, fontSize: 12),
            ),
            Text(
              'OBJ / JSON',
              style: TextStyle(color: JiajiaColors.text2, fontSize: 9),
            ),
          ],
        ),
      ),
    );
  }
}

/// 模块二级素材网格（门/窗/梁柱/楼梯/特殊墙窗/庭院）。
/// 网格 = 导入 tile + 系统素材 + 同叶子分类的用户模型；长按 tile 导出单件 JSON。
class _ModelMenuSheet extends StatefulWidget {
  final String cat;
  final String? subCat;
  final List<ModelSpec> items;
  final LibModelsStore libStore;
  final ValueChanged<ModelSpec> onPickSpec;
  final ValueChanged<LibModel> onPickLib;
  final VoidCallback onBack;

  /// 模型库变了（导入/覆盖）→ 编辑器级 2D 剪影/名字缓存重读。
  final VoidCallback? onLibsChanged;

  const _ModelMenuSheet({
    required this.cat,
    required this.items,
    required this.libStore,
    required this.onPickSpec,
    required this.onPickLib,
    required this.onBack,
    this.subCat,
    this.onLibsChanged,
  });

  @override
  State<_ModelMenuSheet> createState() => _ModelMenuSheetState();
}

class _ModelMenuSheetState extends State<_ModelMenuSheet> {
  List<LibModel> _libs = const <LibModel>[];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    List<LibModel> out;
    try {
      out = await widget.libStore.load();
    } catch (_) {
      out = const <LibModel>[];
    }
    if (!mounted) return;
    setState(() => _libs = out);
  }

  Future<void> _import() async {
    if (_busy) return;
    // 同家具 sheet：先锚 root nav，再开系统文件选择器（sheet 可能在选择器期间被回收）。
    final nav = Navigator.of(context, rootNavigator: true);
    PlatformFile? file;
    try {
      file = await ModelFiles.pickModelFile(dialogTitle: t('dlg_import_model'));
    } catch (e) {
      bootLog.error('model-import(${widget.cat}): picker failed: ${_shortErr(e)}');
      _rootSnack(nav, t('picker_failed', args: [_shortErr(e)]));
      return;
    }
    if (file == null) {
      bootLog.line('model-import(${widget.cat}): picker null (user cancel / lost)');
      _rootSnack(nav, t('no_file_selected'));
      return;
    }
    if (mounted) setState(() => _busy = true);
    final out = await _runModelImportFlow(
      nav: nav,
      store: widget.libStore,
      cat: widget.cat,
      subCat: widget.subCat,
      file: file,
      menu: widget.cat,
    );
    if (mounted) setState(() => _busy = false);
    // 结果提示走 root messenger：不依赖 sheet 的 mounted。
    if (out != null) _rootSnack(nav, _importResultText(out));
    if (out == null || !mounted) return;
    if (out.status != ModelImportStatus.added &&
        out.status != ModelImportStatus.overwritten) {
      return;
    }
    await _reload();
    // 编辑器级 2D 缓存（剪影/名字）也要重读：覆盖后旧剪影必须换掉。
    widget.onLibsChanged?.call();
  }

  Future<void> _exportSpec(ModelSpec m) async {
    try {
      final item = await ModelExport.forSpec(
        m,
        cat: widget.cat,
        subCat: widget.subCat,
      );
      final where = await ModelExport.save(item);
      if (where == null || !mounted) return;
      _snackOf(context, t('single_exported', args: [item.name, where]));
    } catch (e) {
      _snackOf(context, t('export_failed_reason', args: [_shortErr(e)]));
    }
  }

  Future<void> _exportLibTile(LibModel m) async {
    try {
      final where = await ModelExport.save(ModelExport.forLib(m));
      if (where == null || !mounted) return;
      _snackOf(context, t('single_exported', args: [m.name, where]));
    } catch (e) {
      _snackOf(context, t('export_failed_reason', args: [_shortErr(e)]));
    }
  }

  /// 长按用户模型 tile → 操作面板（导出 JSON / 删除 / 取消），挂 root nav。
  /// 面板里的「导出」走 [_exportLibTile]（原导出逻辑不动）。
  Future<void> _libTileActions(LibModel m) async {
    // 同导入流程：先锚 root nav，sheet 被回收时结果也不会丢。
    final nav = Navigator.of(context, rootNavigator: true);
    await _showLibTileActions(
      nav,
      m,
      onExport: _exportLibTile,
      libStore: widget.libStore,
      onChanged: _afterLibDeleted,
    );
  }

  /// 删除成功后：刷新本 sheet 列表 + 编辑器级 2D 剪影/名字缓存。
  Future<void> _afterLibDeleted() async {
    await _reload();
    widget.onLibsChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final libs = _libs
        .where(
          (m) =>
              m.cat == widget.cat &&
              (widget.subCat == null || m.subCat == widget.subCat),
        )
        .toList(growable: false);
    final total = widget.items.length + libs.length;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      minChildSize: 0.4,
      maxChildSize: 0.9,
      builder: (c, sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(12),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('cat_assets_header',
                      args: [ModelItems.categoryLabel(widget.cat), total]),
                  style: const TextStyle(
                    color: JiajiaColors.text1,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                key: ValueKey('import_btn_${widget.cat}'),
                onPressed: _busy ? null : _import,
                icon: const Icon(Icons.add, size: 14,
                    color: JiajiaColors.accent),
                label: Text(t('import'), style: const TextStyle(fontSize: 12)),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.onBack();
                },
                child: Text(t('back_to_module'), style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 8,
            ),
            itemCount: 1 + total,
            itemBuilder: (_, j) {
              if (j == 0) {
                return _ModelImportTile(
                  cat: widget.cat,
                  subCat: widget.subCat,
                  busy: _busy,
                  onTap: _import,
                );
              }
              final n = j - 1;
              if (n < widget.items.length) {
                final m = widget.items[n];
                return ModelTile(
                  key: ValueKey('spec_tile_${m.id}'),
                  label: m.label,
                  specText: m.specText,
                  iconPath: m.icon,
                  fallbackIcon: m.place == ModelPlace.wall
                      ? Icons.open_in_full
                      : Icons.category,
                  credit: m.credit,
                  onTap: () {
                    Navigator.pop(context);
                    widget.onPickSpec(m);
                  },
                  onLongPress: () => _exportSpec(m),
                );
              }
              final m = libs[n - widget.items.length];
              return ModelTile(
                key: ValueKey('lib_tile_${m.id}'),
                label: m.name,
                specText: _libSpecText(m),
                fallbackIcon: Icons.view_in_ar,
                isUser: true,
                onTap: () {
                  Navigator.pop(context);
                  widget.onPickLib(m);
                },
                onLongPress: () => _libTileActions(m),
              );
            },
          ),
          // CC-BY 素材完整署名（app 无「关于/设置」页，落在素材 sheet 底部）
          if (widget.items.any((m) => m.credit != null)) ...[
            const SizedBox(height: 10),
            const Divider(height: 1, color: JiajiaColors.line),
            const SizedBox(height: 6),
            Text(
              t('credit_line', args: [
                widget.items
                    .where((m) => m.credit != null)
                    .map((m) => '${m.label} — ${m.credit}')
                    .join('；'),
              ]),
              style: const TextStyle(color: JiajiaColors.text2, fontSize: 9),
            ),
          ],
        ],
      ),
    );
  }
}

/// 用户模型尺寸文案（米，一位/两位小数）。
String _libSpecText(LibModel m) {
  String f(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);
  return '${f(m.wM)}×${f(m.dM)}×${f(m.hM)}m';
}

/// 「用户素材」菜单：无分类（cat 空/未知）与 cat=用户素材 的用户模型。
class _UserAssetsSheet extends StatefulWidget {
  final LibModelsStore libStore;
  final ValueChanged<LibModel> onPick;
  final VoidCallback onBack;

  /// 模型库变了（导入/覆盖）→ 编辑器级 2D 剪影/名字缓存重读。
  final VoidCallback? onLibsChanged;

  const _UserAssetsSheet({
    required this.libStore,
    required this.onPick,
    required this.onBack,
    this.onLibsChanged,
  });

  @override
  State<_UserAssetsSheet> createState() => _UserAssetsSheetState();
}

class _UserAssetsSheetState extends State<_UserAssetsSheet> {
  List<LibModel> _libs = const <LibModel>[];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    List<LibModel> out;
    try {
      out = await widget.libStore.load();
    } catch (_) {
      out = const <LibModel>[];
    }
    if (!mounted) return;
    setState(() => _libs = out);
  }

  Future<void> _import() async {
    if (_busy) return;
    // 同家具 sheet：先锚 root nav，再开系统文件选择器（sheet 可能在选择器期间被回收）。
    final nav = Navigator.of(context, rootNavigator: true);
    PlatformFile? file;
    try {
      file = await ModelFiles.pickModelFile(dialogTitle: t('dlg_import_user_assets'));
    } catch (e) {
      bootLog.error('model-import(userAssets): picker failed: ${_shortErr(e)}');
      _rootSnack(nav, t('picker_failed', args: [_shortErr(e)]));
      return;
    }
    if (file == null) {
      bootLog.line('model-import(userAssets): picker null (user cancel / lost)');
      _rootSnack(nav, t('no_file_selected'));
      return;
    }
    if (mounted) setState(() => _busy = true);
    final out = await _runModelImportFlow(
      nav: nav,
      store: widget.libStore,
      cat: ModelLeaves.userAssets,
      file: file,
      menu: 'userAssets',
    );
    if (mounted) setState(() => _busy = false);
    // 结果提示走 root messenger：不依赖 sheet 的 mounted。
    if (out != null) _rootSnack(nav, _importResultText(out));
    if (out == null || !mounted) return;
    if (out.status != ModelImportStatus.added &&
        out.status != ModelImportStatus.overwritten) {
      return;
    }
    await _reload();
    // 编辑器级 2D 缓存（剪影/名字）也要重读：覆盖后旧剪影必须换掉。
    widget.onLibsChanged?.call();
  }

  Future<void> _export(LibModel m) async {
    try {
      final where = await ModelExport.save(ModelExport.forLib(m));
      if (where == null || !mounted) return;
      _snackOf(context, t('single_exported', args: [m.name, where]));
    } catch (e) {
      _snackOf(context, t('export_failed_reason', args: [_shortErr(e)]));
    }
  }

  /// 长按用户模型 tile → 操作面板（导出 JSON / 删除 / 取消），挂 root nav。
  /// 面板里的「导出」走 [_export]（原导出逻辑不动）。
  Future<void> _libTileActions(LibModel m) async {
    // 同导入流程：先锚 root nav，sheet 被回收时结果也不会丢。
    final nav = Navigator.of(context, rootNavigator: true);
    await _showLibTileActions(
      nav,
      m,
      onExport: _export,
      libStore: widget.libStore,
      onChanged: _afterLibDeleted,
    );
  }

  /// 删除成功后：刷新本 sheet 列表 + 编辑器级 2D 剪影/名字缓存。
  Future<void> _afterLibDeleted() async {
    await _reload();
    widget.onLibsChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final libs = LibModelsStore.userAssetsOf(_libs);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      minChildSize: 0.4,
      maxChildSize: 0.9,
      builder: (c, sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(12),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('user_assets_header', args: [libs.length]),
                  style: const TextStyle(
                    color: JiajiaColors.text1,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                key: const ValueKey('import_btn_用户素材'),
                onPressed: _busy ? null : _import,
                icon: const Icon(Icons.add, size: 14,
                    color: JiajiaColors.accent),
                label: Text(t('import'), style: const TextStyle(fontSize: 12)),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.onBack();
                },
                child: Text(t('back_to_module'), style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 8,
            ),
            itemCount: 1 + libs.length,
            itemBuilder: (_, j) {
              if (j == 0) {
                return _ModelImportTile(
                  cat: ModelLeaves.userAssets,
                  busy: _busy,
                  onTap: _import,
                );
              }
              final m = libs[j - 1];
              return ModelTile(
                key: ValueKey('lib_tile_${m.id}'),
                label: m.name,
                specText: _libSpecText(m),
                fallbackIcon: Icons.view_in_ar,
                isUser: true,
                onTap: () {
                  Navigator.pop(context);
                  widget.onPick(m);
                },
                onLongPress: () => _libTileActions(m),
              );
            },
          ),
        ],
      ),
    );
  }
}
