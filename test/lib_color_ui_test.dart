// v0.2.7：模型库长按 → 改色面板（主色 + 按 usemtl 分组的分件上色）。
//
// 流程：长按 lib tile → 操作面板（root nav + DialogRoute）→「改色」→
// 改色面板（Hex 输入 + 预置色板 + 跟随主色 + 清空分色）→ 保存 →
// 库里落库（mc / color 更新）+ root 提示「已保存改色」；取消 → 库里不变。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/model_leaves.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

/// 两个 usemtl 组的盒子（base / counter）。
const String _twoGroupObj =
    'usemtl base\n'
    'v 0 0 0\n'
    'v 1 0 0\n'
    'v 0 1 0\n'
    'f 1 2 3\n'
    'usemtl counter\n'
    'v 0 0 0\n'
    'v 1 0 0\n'
    'v 0 1 0\n'
    'f 1 2 3\n';

/// 没有 usemtl 的盒子（纯 v/f）。
const String _plainObj =
    'v 0 0 0\n'
    'v 1 0 0\n'
    'v 0 1 0\n'
    'f 1 2 3\n';

void main() {
  Future<_MemStore> pumpEditor(WidgetTester tester) async {
    // 本项目已知坑：sheet 内容常落在 y>600 点不到 → 视口拉高到 1200。
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
    });
    final store = _MemStore();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: FloorplanEditorPage(libStore: store)),
      ),
    );
    await tester.pump();
    return store;
  }

  LibModel mkModel({
    String id = 'u_col',
    String obj = _twoGroupObj,
    Map<String, int> mc = const {},
    int color = 0x8FB7D6,
  }) =>
      LibModel(
        id: id,
        name: '分色件',
        cat: ModelLeaves.userAssets,
        wM: 1.0,
        dM: 0.6,
        hM: 1.0,
        color: color,
        objText: obj,
        mc: mc,
      );

  /// 「模块」→「用户素材」sheet → 长按 lib tile → 操作面板。
  Future<void> openPanel(WidgetTester tester, String id) async {
    await tester.tap(find.widgetWithText(ActionChip, '模块'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('module_user_assets')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.longPress(find.byKey(ValueKey('lib_tile_$id')));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 操作面板 → 点「改色」→ 改色面板。
  Future<void> openColorDialog(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('lib_action_color')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('长按 lib tile → 面板有「改色」→ 改色面板 → 选色保存 → 落库 + 提示',
      (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85})];
    await openPanel(tester, 'u_col');

    // 操作面板：导出 / 改色 / 删除 / 取消
    expect(find.byKey(const ValueKey('lib_action_export')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_action_color')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_action_delete')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_action_cancel')), findsOneWidget);

    await openColorDialog(tester);
    // 改色面板：标题 + 主色行 + 两个 usemtl 组
    expect(find.text('模型改色'), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_color_main_hex')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_color_hex_base')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_color_hex_counter')), findsOneWidget);
    expect(find.text('base'), findsOneWidget);
    expect(find.text('counter'), findsOneWidget);

    // 改主色 + 改一个分件（另一个组跟随主色）
    await tester.enterText(
        find.byKey(const ValueKey('lib_color_main_hex')), '#112233');
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('lib_color_hex_counter')), '#A6ADB2');
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('lib_color_save')));
    await tester.pumpAndSettle();

    final m = store.models.single;
    expect(m.color, 0x112233, reason: '主色写回库');
    expect(m.mc['counter'], 0xA6ADB2, reason: '分件色写回库');
    expect(m.mc['base'], 0x8C8C85, reason: '没动过的分件保持原值');
    expect(find.text('已保存改色'), findsOneWidget);
  });

  testWidgets('「跟随主色」→ 该组从 mc 里删掉（回落主色）', (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85, 'counter': 0xA6ADB2})];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);

    await tester.tap(find.byKey(const ValueKey('lib_color_follow_main_counter')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('lib_color_save')));
    await tester.pumpAndSettle();

    final m = store.models.single;
    expect(m.mc.containsKey('counter'), false, reason: '该组回落主色');
    expect(m.mc['base'], 0x8C8C85, reason: '别的组不受影响');
  });

  testWidgets('「清空分色」→ mc 变空、主色保留', (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85, 'counter': 0xA6ADB2})];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);

    await tester.enterText(
        find.byKey(const ValueKey('lib_color_main_hex')), '#112233');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('lib_color_reset')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('lib_color_save')));
    await tester.pumpAndSettle();

    final m = store.models.single;
    expect(m.mc, isEmpty, reason: '清空分色 → 整件单色');
    expect(m.color, 0x112233, reason: '主色保留');
  });

  testWidgets('改色面板「取消」→ 库里不变', (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85})];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);

    await tester.enterText(
        find.byKey(const ValueKey('lib_color_hex_base')), '#FFFFFF');
    await tester.pump();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    final m = store.models.single;
    expect(m.mc['base'], 0x8C8C85, reason: '取消不落库');
    expect(find.byKey(const ValueKey('lib_color_main_hex')), findsNothing);
  });

  testWidgets('非法 hex → 显示错误提示且该行值不变', (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85})];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);

    await tester.enterText(find.byKey(const ValueKey('lib_color_hex_base')), 'ZZ');
    await tester.pump();
    expect(find.text('颜色格式不对，请填 6 位十六进制，如 #8FB7D6'),
        findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('lib_color_save')));
    await tester.pumpAndSettle();
    expect(store.models.single.mc['base'], 0x8C8C85,
        reason: '非法值不写入该行');
  });

  testWidgets('窄屏（360 宽）打开改色面板：不溢出（RenderFlex overflow）',
      (tester) async {
    // 窄屏是溢出高发宽度：面板内容必须能收窄（色板另起一行）。
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
    });
    final store = await pumpEditor(tester);
    store.models = [mkModel(mc: const {'base': 0x8C8C85})];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);
    expect(find.byKey(const ValueKey('lib_color_hex_base')), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '360 宽改色面板不应溢出');
  });

  testWidgets('无 usemtl 的模型 → 只显示主色行 + 提示（无分件区块）',
      (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel(obj: _plainObj)];
    await openPanel(tester, 'u_col');
    await openColorDialog(tester);

    expect(find.text('该模型没有分件（只有整件颜色）'), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_color_main_hex')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_color_reset')), findsNothing);
    expect(find.text('分件颜色（按 usemtl 分组）'), findsNothing);
  });
}

/// 内存版模型库：widget 测试里不做真实文件 IO。
class _MemStore extends LibModelsStore {
  List<LibModel> models = [];

  @override
  Future<List<LibModel>> load() async => List.of(models);

  @override
  Future<void> save(List<LibModel> m) async {
    models = List.of(m);
  }
}
