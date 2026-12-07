// v0.2.5 第 2 轮：用户模型删除 UI —— 长按 lib tile → 操作面板（导出 JSON / 删除 /
// 取消，root nav + DialogRoute）→ 删除确认框（点名 name+id，按引用数分文案）→
// 确认 → 库条目消失 + root 提示「已删除」；任一步取消 → 库里条目仍在。
//
// 场景：「用户素材」sheet 里长按一个用户模型 tile。旧行为：长按直接导出 JSON、
// 没有删除入口；新行为：长按弹操作面板，删除必须过确认框。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/model_leaves.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

/// 1.2 × 0.7 × 0.75 米的盒子（真三维，能算出非空 2D 轮廓）。
String _boxObj() {
  final w = 1.2, d = 0.7, h = 0.75;
  final v = [
    [0.0, 0.0, 0.0],
    [w, 0.0, 0.0],
    [w, 0.0, d],
    [0.0, 0.0, d],
    [0.0, h, 0.0],
    [w, h, 0.0],
    [w, h, d],
    [0.0, h, d],
  ];
  final faces = [
    [1, 4, 3, 2],
    [5, 6, 7, 8],
    [1, 2, 6, 5],
    [2, 3, 7, 6],
    [3, 4, 8, 7],
    [4, 1, 5, 8],
  ];
  final b = StringBuffer();
  for (final p in v) {
    b.writeln('v ${p[0]} ${p[1]} ${p[2]}');
  }
  for (final f in faces) {
    b.writeln('f ${f[0]} ${f[1]} ${f[2]}');
    b.writeln('f ${f[0]} ${f[2]} ${f[3]}');
  }
  return b.toString();
}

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

  /// path_provider mock 到一个空临时目录：删除流程要读「已存户型」目录，
  /// 真机上 path_provider 走平台通道；widget 测试里不 mock 的话 Linux 端会
  /// 真拉子进程（xdg-user-dir），fake-async 里永远等不到 → 确认框不出现。
  Future<void> mockPathProvider(WidgetTester tester) async {
    final docs = await tester
        .runAsync(() => Directory.systemTemp.createTemp('jj_libdel_'));
    const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsPath') return docs?.path;
      return null;
    });
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, null);
      tester.runAsync(() async {
        if (docs != null) await docs.delete(recursive: true);
      });
    });
  }

  /// 让真实事件循环跑一段（删除流程里的真实文件 IO 在 fake-async 外完成），
  /// 再走一帧把确认框画出来。
  Future<void> settleRealAsync(WidgetTester tester) async {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)));
    await tester.pump(const Duration(milliseconds: 300));
  }

  LibModel mkModel() => LibModel(
        id: 'u_del',
        name: '测试椅',
        cat: ModelLeaves.userAssets,
        wM: 1.2,
        dM: 0.7,
        hM: 0.75,
        objText: _boxObj(),
      );

  /// 「模块」→「用户素材」sheet（用户模型 tile 在这里）。
  Future<void> openUserAssetsSheet(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(ActionChip, '模块'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('module_user_assets')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 打开 sheet + 长按 lib tile → 操作面板（root nav + DialogRoute）。
  Future<void> openPanel(WidgetTester tester) async {
    await openUserAssetsSheet(tester);
    await tester.longPress(find.byKey(const ValueKey('lib_tile_u_del')));
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('长按 lib tile → 面板「删除」→ 确认框点确认 → 条目消失 +「已删除」提示',
      (tester) async {
    await mockPathProvider(tester);
    final store = await pumpEditor(tester);
    store.models = [mkModel()];
    await openPanel(tester);

    // 操作面板：模型名 + 三个动作（导出 JSON / 删除 / 取消）
    expect(find.byKey(const ValueKey('lib_action_export')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_action_delete')), findsOneWidget);
    expect(find.byKey(const ValueKey('lib_action_cancel')), findsOneWidget);
    expect(find.text('测试椅'), findsWidgets); // tile 标签 + 面板标题

    // 点「删除」→ 确认框：点名（name + id）。测试环境无已存户型 → 0 引用文案。
    await tester.tap(find.byKey(const ValueKey('lib_action_delete')));
    await settleRealAsync(tester);
    expect(find.text('删除模型'), findsOneWidget);
    expect(find.text('将删除「测试椅」（ID u_del）'), findsOneWidget);
    expect(find.text('删除后无法恢复，确定删除？'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 确认删除
    await tester.tap(find.byKey(const ValueKey('lib_delete_confirm_ok')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 库条目消失（_MemStore 内存态）
    expect(store.models, isEmpty);
    // root messenger 的「已删除」提示
    expect(find.text('已删除'), findsOneWidget);
    // sheet 列表也刷新：tile 没了
    expect(find.byKey(const ValueKey('lib_tile_u_del')), findsNothing);
  });

  testWidgets('面板「取消」→ 面板关闭，库里条目仍在', (tester) async {
    final store = await pumpEditor(tester);
    store.models = [mkModel()];
    await openPanel(tester);
    expect(find.byKey(const ValueKey('lib_action_cancel')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('lib_action_cancel')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('lib_action_delete')), findsNothing);
    expect(store.models, hasLength(1));
    expect(find.text('已删除'), findsNothing);
  });

  testWidgets('确认框「取消」→ 库里条目仍在', (tester) async {
    await mockPathProvider(tester);
    final store = await pumpEditor(tester);
    store.models = [mkModel()];
    await openPanel(tester);

    await tester.tap(find.byKey(const ValueKey('lib_action_delete')));
    await settleRealAsync(tester);
    expect(find.text('删除模型'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('lib_delete_confirm_cancel')));
    await tester.pumpAndSettle();

    expect(find.text('删除模型'), findsNothing);
    expect(store.models, hasLength(1));
    expect(find.text('已删除'), findsNothing);
  });
}

/// 内存版模型库：widget 测试里不做真实文件 IO（load/save 即 remove 的底座）。
class _MemStore extends LibModelsStore {
  List<LibModel> models = [];

  @override
  Future<List<LibModel>> load() async => List.of(models);

  @override
  Future<void> save(List<LibModel> m) async {
    models = List.of(m);
  }
}
