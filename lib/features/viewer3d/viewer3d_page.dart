import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../../../app/i18n.dart';
import '../../../app/theme.dart';
import '../../../diag/boot_log.dart' show bootLog;
import '../floorplan/domain/garden_mesh_builder.dart';
import '../floorplan/state/editor_doc.dart';
import '../floorplan/state/lib_models_store.dart';

/// 3D 浏览页：Three.js 跑在本地 WebView（离线资源 assets/web/），
/// 与 2D 编辑器共用同一份户型数据（editorDocProvider），编辑即实时同步。
///
/// 桥协议：
///  Dart → JS：window.jiajia.setPlan(jsonString) / setMode('top'|'orbit'|'first')
///  JS → Dart：channel 'dart' 收 {type:'ready'|'planLoaded'|'mode', ...}
class Viewer3dPage extends ConsumerStatefulWidget {
  /// 仅当所在 tab 激活时才真正创建 WebView（IndexedStack 启动即构建子树，
  /// 避免首帧就碰平台视图）。
  final bool active;
  const Viewer3dPage({super.key, this.active = true});

  @override
  ConsumerState<Viewer3dPage> createState() => _Viewer3dPageState();
}

class _Viewer3dPageState extends ConsumerState<Viewer3dPage> {
  WebViewController? _ctrl;

  /// 惰性创建（测试环境没有 webview 平台实现 → 返回 null，页面降级为占位）。
  WebViewController? _getCtrl() {
    final existing = _ctrl;
    if (existing != null) return existing;
    WebViewController c;
    try {
      bootLog.line('webview-creating');
      c = WebViewController()
        ..addJavaScriptChannel('dart', onMessageReceived: _onJsMessage)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (url) {
              bootLog.line('webview-nav: $url');
            },
            onPageFinished: (url) {
              bootLog.line('webview-loaded: $url');
            },
            onWebResourceError: (err) {
              bootLog.error('webview-resource-error: ${err.description}'
                  ' url=${err.url}');
              if (mounted) {
                setState(() => _status = t('resource_load_failed', args: [
                      err.description,
                      err.errorType == WebResourceErrorType.fileNotFound
                          ? t('resource_missing')
                          : '',
                    ]));
              }
            },
          ),
        );
      (c.platform as AndroidWebViewController)
          .setJavaScriptMode(JavaScriptMode.unrestricted);
      // 资产在 APK 内是 flutter_assets/assets/web/…（pubspec 声明的是
      // assets/web/ 目录），loadFlutterAsset 需要带完整逻辑路径，
      // 写成 'web/viewer.html' 会 404 → 白板。
      c.loadFlutterAsset('assets/web/viewer.html');
    } catch (e) {
      bootLog.error('webview-failed: $e');
      return null; // 平台不可用（widget 测试环境）
    }
    _ctrl = c;
    bootLog.line('webview-created');
    return c;
  }
  bool _jsReady = false;
  String _mode = 'orbit';
  String _status = t('loading_3d');

  /// v0.2.0 P3：3D 侧选中的庭院件（JS postMessage gardenSelected/Deselected 同步）。
  /// 删除入口放在本页浮层（不进顶栏 —— 360 宽 EN 下顶栏已满，见 appbar_title_test）。
  String? _selGardenId;
  String? _selGardenType;

  void _onJsMessage(JavaScriptMessage msg) {
    Map<String, dynamic> j;
    try {
      j = jsonDecode(msg.message) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (j['type']) {
      case 'ready':
        setState(() {
          _jsReady = true;
          _status = t('ready_syncing');
        });
        _pushLang(); // v0.1.50：初始化先把 3D 覆盖层语言带上
        _pushPlan();
      case 'planLoaded':
        // v0.2.0：viewer.js 新版本会带上庭院件数（旧 JS 无此键 → 原状态文案不变）。
        final gardenN = j['garden'];
        setState(() {
          _status = gardenN is num && gardenN > 0
              ? t('loaded_summary_garden',
                  args: [j['walls'], j['items'], gardenN])
              : t('loaded_summary', args: [j['walls'], j['items']]);
        });
      case 'mode':
        // JS 侧确认视角切换
        break;
      // v0.2.0 P3：庭院物品点选 / 拖动回写
      case 'gardenSelected':
        final id = j['id'];
        if (id is String && id.isNotEmpty) {
          setState(() {
            _selGardenId = id;
            _selGardenType =
                j['itemType'] is String ? j['itemType'] as String : null;
          });
        }
      case 'gardenDeselected':
        setState(() {
          _selGardenId = null;
          _selGardenType = null;
        });
      case 'gardenMoved':
        // JS 已按占地 AABB 夹过一次；Dart 再夹一次（数据侧最后一道）后写回文档。
        final gid = j['id'];
        final gx = j['x'], gy = j['y'];
        if (gid is String && gx is num && gy is num) {
          var ok = false;
          ref.read(editorDocProvider.notifier).mutate((p) {
            ok = p.moveGardenItemInArea(gid, gx.toDouble(), gy.toDouble());
          });
          bootLog.line('garden-3d-move: $gid -> ${gx.round()},${gy.round()} '
              'ok=$ok');
          _pushPlan(); // 把 Dart 侧夹后的最终坐标回推 3D
        }
      // 预留：JS 侧若直接发删除（当前删除入口在 Dart 浮层，不发这条）
      case 'gardenDelete':
        final did = j['id'];
        if (did is String && did.isNotEmpty) {
          ref
              .read(editorDocProvider.notifier)
              .mutate((p) => p.gardenItems.remove(did));
          bootLog.line('garden-3d-delete(js): $did');
          _pushPlan();
        }
      default:
        break;
    }
  }

  Future<void> _pushPlan() async {
    final c = _ctrl;
    if (c == null || !_jsReady) return;
    final plan = ref.read(editorDocProvider).plan;
    final data = plan.toJson();
    // P2：庭院参数化低模（JJ_MODELS 形状条目，按 type|variant|尺寸 去重）。
    // 只含实际用到的组合；空庭院 = 空 map，viewer.js 回退 P1 占位图元。
    data['gardenMeshes'] = gardenMeshPayload(plan.gardenItems.values);
    // 模型库：只下发本户型 items 引用到的条（OBJ 文本可达 MB 级，不能全量塞）。
    // 读库失败/库缺失 → 空数组，viewer.js 对 kind=lib 回退占位盒 + 名字。
    try {
      data['libs'] = await LibModelsStore.payloadForPlan(plan);
    } catch (_) {
      data['libs'] = const <Map<String, dynamic>>[];
    }
    final json = jsonEncode(data);
    // 第二参 lang：JS 侧 3D 文案/图例随语言重建（旧 viewer.js 忽略多余参数）。
    await c.runJavaScript(
        "window.jiajia.setPlan(${_jsStringLiteral(json)}, "
        "${_jsStringLiteral(ref.read(languageProvider))})");
  }

  /// 语言切换通道：JS 侧重建提示条/滑杆名/占位盒名字贴图。
  Future<void> _pushLang() async {
    final c = _ctrl;
    if (c == null || !_jsReady) return;
    await c.runJavaScript(
        'window.jiajia.setLang(${_jsStringLiteral(ref.read(languageProvider))})');
  }

  /// Dart 字符串 → JS 字符串字面量（双引号包裹 + 全量转义）。
  static String _jsStringLiteral(String s) {
    final e = s
        .replaceAll('\\', '\\\\')
        .replaceAll('"', '\\"')
        .replaceAll('\n', '\\n')
        .replaceAll('\r', '\\r');
    return '"$e"';
  }

  Future<void> _setMode(String m) async {
    setState(() => _mode = m);
    final c = _ctrl;
    if (c == null || !_jsReady) return;
    await c.runJavaScript("window.jiajia.setMode('$m')");
  }

  @override
  Widget build(BuildContext context) {
    // 2D 侧数据变了就同步给 3D
    ref.listen(editorDocProvider, (prev, next) => _pushPlan());

    ref.watch(languageProvider); // 切语言 → 状态文案/按钮重建
    // 切语言 → 同步给 3D 覆盖层（viewer.js STRINGS 重建）
    ref.listen(languageProvider, (prev, next) => _pushLang());
    final plan = ref.watch(editorDocProvider).plan;
    // 只有本页激活时才真正创建 WebView 平台视图（避免隐藏态下建平台视图）
    final ctrl = widget.active ? _getCtrl() : null;
    // 横屏可视高度矮：顶栏压到 36、底部视角条内边距收紧，把空间还给 3D 画布。
    // 竖屏保持原有尺寸（toolbarHeight/style 传 null = 走主题默认），不引入回归。
    final compact = MediaQuery.orientationOf(context) == Orientation.landscape;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: compact ? 36 : null,
        titleSpacing: compact ? 12 : null,
        // 36 高的 toolbar 里 24px 图标会被压扁 → 横屏统一 20px（8+20+8=36）
        iconTheme: compact ? const IconThemeData(size: 20) : null,
        title: Text(
          t('viewer3d_title'),
          style: compact ? const TextStyle(fontSize: 13, letterSpacing: 1) : null,
        ),
        actions: [
          Text(_status,
              style: TextStyle(
                  fontSize: compact ? 10 : 11, color: JiajiaColors.text3)),
          SizedBox(width: compact ? 8 : 12),
        ],
      ),
      body: Stack(
        children: [
          if (ctrl != null)
            WebViewWidget(controller: ctrl)
          else
            Center(
              child: Text(
                  t('engine_unavailable',
                      args: [plan.walls.length, plan.items.length]),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: JiajiaColors.text2)),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              key: const Key('viewer3d_mode_bar'),
              color: JiajiaColors.surface,
              child: SafeArea(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: compact ? 12 : 16,
                      vertical: compact ? 4 : 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _modeChip(t('mode_top'), 'top', compact: compact),
                      _modeChip(t('mode_orbit'), 'orbit', compact: compact),
                      _modeChip(t('mode_first'), 'first', compact: compact),
                      IconButton(
                        icon: const Icon(Icons.refresh, size: 20),
                        tooltip: t('sync_2d'),
                        onPressed: _pushPlan,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // v0.2.0 P3：3D 选中庭院件 → 删除入口（浮层，不进顶栏）
          if (_selGardenId != null &&
              plan.gardenItems.containsKey(_selGardenId))
            Positioned(
              left: 12,
              right: 12,
              bottom: compact ? 46 : 56,
              child: _gardenSelBar(compact: compact),
            ),
        ],
      ),
    );
  }

  /// 选中庭院件的浮层：类型名 + 删除（删除后 3D 场景随 plan 重推重建）。
  Widget _gardenSelBar({bool compact = false}) {
    return Material(
      color: JiajiaColors.surface,
      elevation: 3,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 10, vertical: compact ? 2 : 4),
        child: Row(
          children: [
            const Icon(Icons.touch_app_outlined,
                size: 16, color: JiajiaColors.accent),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                _gardenTypeLabel(_selGardenType),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: compact ? 11 : 12, color: JiajiaColors.text1),
              ),
            ),
            TextButton.icon(
              key: const ValueKey('garden_3d_delete'),
              onPressed: _deleteSelectedGarden,
              icon: const Icon(Icons.delete_outline,
                  size: 16, color: JiajiaColors.err),
              label: Text(
                t('garden_delete_item'),
                style: const TextStyle(fontSize: 12, color: JiajiaColors.err),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 类型名走词表（未知类型回退原字符串，不崩）。
  String _gardenTypeLabel(String? type) => switch (type) {
        'lawn' => t('garden_item_lawn'),
        'hedge' => t('garden_item_hedge'),
        'tree' => t('garden_item_tree'),
        'flowerBed' => t('garden_item_flower_bed'),
        'water' => t('garden_item_water'),
        'pavilion' => t('garden_item_pavilion'),
        'fireplace' => t('garden_item_fireplace'),
        _ => type ?? t('garden_tool_item'),
      };

  /// 删除选中庭院件：改同一份 editorDoc（撤销栈可回退），再推 3D。
  void _deleteSelectedGarden() {
    final id = _selGardenId;
    if (id == null) return;
    ref.read(editorDocProvider.notifier).mutate((p) => p.gardenItems.remove(id));
    setState(() {
      _selGardenId = null;
      _selGardenType = null;
    });
    bootLog.line('garden-3d-delete: $id');
    _pushPlan();
  }

  /// 测试注入口：widget 测试环境没有 WebView 平台实现 → JS 通道不存在，
  /// 直接复现「JS 发来 gardenSelected」后的 UI 状态（真实通道逻辑见 _onJsMessage）。
  @visibleForTesting
  void debugSelectGarden(String? id, {String? type}) {
    setState(() {
      _selGardenId = id;
      _selGardenType = type;
    });
  }

  Widget _modeChip(String label, String m, {bool compact = false}) {
    final active = _mode == m;
    return ActionChip(
      label: Text(label),
      backgroundColor: active ? JiajiaColors.accentSoft : JiajiaColors.raised,
      side: BorderSide(
          color: active ? JiajiaColors.accent : JiajiaColors.line),
      labelStyle: TextStyle(
          color: active ? JiajiaColors.accent : JiajiaColors.text1,
          fontSize: compact ? 12 : 13),
      onPressed: () => _setMode(m),
    );
  }
}
