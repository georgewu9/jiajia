// v0.2.7：导入模型（kind=lib）的「离地高度」——
//  ① 放置时按库条目默认离地写 offFloorMm（且不写 elevation，两字段互斥）；
//  ② 双击/操作条「改尺寸」弹窗里出现「离地高度 (mm)」输入 + ±50 步进；
//  ③ 超出上限报 lift_range。
//
// 铁律：同一件只写 off 或 el 之一 —— 本文件同时钉住「离地写 off、elevation 仍为 0」。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/model_leaves.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';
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
  Future<(ProviderContainer, _MemStore)> pumpEditor(
      WidgetTester tester) async {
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
    return (container, store);
  }

  LibModel mkModel({int? off}) => LibModel(
        id: 'u_lift',
        name: '抬高的件',
        cat: ModelLeaves.userAssets,
        wM: 1.2,
        dM: 0.7,
        hM: 0.75,
        objText: _boxObj(),
        offFloorMm: off,
      );

  /// 「模块」→「用户素材」sheet → 点 lib tile → 点画布放下。
  Future<void> placeLib(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(ActionChip, '模块'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('module_user_assets')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('lib_tile_u_lift')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final cRect = tester.getRect(find.byKey(const ValueKey('cv')));
    await tester.tapAt(cRect.center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 放置成功的 toast 会占住 ScaffoldMessenger 的当前 SnackBar（新的提示要等
    // 它退场）→ 让它自然过期，后续「应用」的提示才看得到。
    await tester.pump(const Duration(seconds: 5));
  }

  /// 打开「改尺寸」弹窗（放下后件已被选中 → 底部操作条有「改尺寸」）。
  Future<void> openSizeDialog(WidgetTester tester) async {
    await tester.tap(find.text('改尺寸'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  final liftField = find.byWidgetPredicate(
    (w) =>
        w is TextField &&
        (w.decoration as InputDecoration).labelText == '离地高度 (mm)',
  );

  testWidgets('放置 lib 件：写 offFloorMm（库默认 300），elevation 仍为 0',
      (tester) async {
    final (container, store) = await pumpEditor(tester);
    store.models = [mkModel(off: 300)];
    await placeLib(tester);

    final plan = container.read(editorDocProvider).plan;
    expect(plan.items.length, 1);
    final it = plan.items.values.single;
    expect(it.kind, FurnitureKind.lib);
    expect(it.lib, 'u_lift');
    expect(it.offFloorMm, 300, reason: '放置时按库条目默认离地');
    expect(it.elevation, 0, reason: '同一件只写 off 或 el 之一');
  });

  testWidgets('旧件（库条目无 off）→ 放置落地（off=0），弹窗初值显示 0',
      (tester) async {
    final (container, store) = await pumpEditor(tester);
    store.models = [mkModel()];
    await placeLib(tester);

    final it = container.read(editorDocProvider).plan.items.values.single;
    expect(it.offFloorMm, 0, reason: '无 off 的旧件落地');

    await openSizeDialog(tester);
    expect(liftField, findsOneWidget, reason: 'lib 件也要能改离地高度');
    expect(tester.widget<TextField>(liftField).controller!.text, '0');
  });

  testWidgets('lib 件弹窗：离地高度输入框 + ±50 步进 + 应用写回 offFloorMm',
      (tester) async {
    final (container, store) = await pumpEditor(tester);
    store.models = [mkModel(off: 300)];
    await placeLib(tester);
    await openSizeDialog(tester);

    expect(liftField, findsOneWidget, reason: 'lib 件应显示离地高度输入框');
    expect(find.byKey(const ValueKey('lift_plus')), findsOneWidget);
    expect(find.byKey(const ValueKey('lift_minus')), findsOneWidget);
    expect(tester.widget<TextField>(liftField).controller!.text, '300');

    await tester.tap(find.byKey(const ValueKey('lift_plus')));
    await tester.pump();
    expect(tester.widget<TextField>(liftField).controller!.text, '350');

    await tester.tap(find.text('应用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final it = container.read(editorDocProvider).plan.items.values.single;
    expect(it.offFloorMm, 350, reason: '离地高度写回 mm 整数');
    expect(it.elevation, 0, reason: '不写 elevation（不双重抬高）');
  });

  testWidgets('lib 件离地高度超上限（>3000）→ 报 lift_range，不写回',
      (tester) async {
    final (container, store) = await pumpEditor(tester);
    store.models = [mkModel(off: 300)];
    await placeLib(tester);
    await openSizeDialog(tester);

    await tester.enterText(liftField, '3500');
    await tester.pump();
    await tester.tap(find.text('应用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // SnackBar 入场

    expect(find.text('离地高度需在 0..3000 mm 之间'), findsOneWidget);
    final it = container.read(editorDocProvider).plan.items.values.single;
    expect(it.offFloorMm, 300, reason: '超范围不写回');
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
