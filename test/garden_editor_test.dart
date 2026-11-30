import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/presentation/garden_editor_page.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// v0.2.0 P1 庭院页 UI：区域 / 地面 / 折线步道（吸附+插删点）/ 最小物品添加。
/// 几何逻辑全部在 garden_geometry_test 里钉死；这里只验「手势 → 数据」链路。
void main() {
  setUp(() => AppI18n.lang = AppI18n.zh);

  Future<ProviderContainer> pumpGarden(
    WidgetTester tester, {
    void Function(FloorPlan)? seed,
  }) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    if (seed != null) {
      container.read(editorDocProvider.notifier).mutate(seed, record: false);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: GardenEditorPage()),
      ),
    );
    await tester.pump(); // postFrame fit
    await tester.pump();
    return container;
  }

  Future<Offset> drawArea(WidgetTester tester) async {
    final cv = find.byKey(const ValueKey('garden_cv'));
    final c = tester.getCenter(cv);
    // 从中心左上 → 右下拖 320×240px（≥1m，远离室内墙）
    await tester.dragFrom(c - const Offset(80, 60), const Offset(320, 240));
    await tester.pump();
    return c;
  }

  group('庭院区域', () {
    testWidgets('空庭院提示 + 拖拽画区域（100mm 吸附、默认草坪）', (tester) async {
      final container = await pumpGarden(tester);
      expect(find.text('还没有庭院'), findsOneWidget);
      expect(find.text('草坪'), findsWidgets);

      await drawArea(tester);
      final g = container.read(editorDocProvider).plan.garden;
      expect(g, isNotNull, reason: '拖拽应生成庭院区域');
      expect(g!.ground, GardenGround.lawn);
      for (final v in [g.area.xMm, g.area.yMm, g.area.wMm, g.area.hMm]) {
        expect(v % 100, 0, reason: '区域边应吸附到 100mm 网格');
      }
      expect(g.area.wMm, greaterThanOrEqualTo(1000));
      expect(g.area.hMm, greaterThanOrEqualTo(1000));
      expect(find.text('还没有庭院'), findsNothing);
    });

    testWidgets('地面类型切到铺装（数据落 garden.ground）', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      await tester.tap(find.text('铺装').first);
      await tester.pump();
      expect(
        container.read(editorDocProvider).plan.garden!.ground,
        GardenGround.paving,
      );
    });

    testWidgets('区域压到室内墙线 → 不落库 + 即时告警', (tester) async {
      final container = await pumpGarden(tester, seed: (p) {
        // 一条横穿画布中央的墙：无论从哪拖都会穿过
        p.walls['w1'] = Wall(
          id: 'w1',
          a: const Vec2(0.2, 0.4),
          b: const Vec2(3.0, 0.4),
        );
      });
      await drawArea(tester);
      expect(container.read(editorDocProvider).plan.garden, isNull,
          reason: '冲突区域不能写进户型');
      expect(find.textContaining('压到室内墙线'), findsWidgets);
    });

    testWidgets('清除庭院：garden 与 gardenItems 一起清空', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      container.read(editorDocProvider.notifier).mutate((p) {
        p.gardenItems['g1'] = GardenItem(
          id: 'g1',
          type: GardenItemType.tree,
          lMm: 300,
          wMm: 300,
          hMm: 4500,
          xMm: 1000,
          yMm: 1000,
        );
      });
      await tester.pump();
      await tester.tap(find.text('清除庭院'));
      await tester.pump();
      final p = container.read(editorDocProvider).plan;
      expect(p.garden, isNull);
      expect(p.gardenItems, isEmpty);
    });
  });

  group('步道（自由折线）', () {
    /// 画区域 → 切到步道 → 新建。
    Future<(ProviderContainer, Offset)> startPath(WidgetTester tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      await tester.tap(find.text('步道').first);
      await tester.pump();
      await tester.tap(find.text('新建步道'));
      await tester.pump();
      return (container, tester.getCenter(find.byKey(const ValueKey('garden_cv'))));
    }

    testWidgets('点两点 → 完成 → 生成一条 600mm 宽的步道（顶点吸附）', (tester) async {
      final (container, c) = await startPath(tester);
      await tester.tapAt(c - const Offset(40, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(c + const Offset(60, 40));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('完成'));
      await tester.pump();

      final paths = container.read(editorDocProvider).plan.garden!.paths;
      expect(paths.length, 1);
      expect(paths.first.widthMm, 600);
      expect(paths.first.pts.length, 2);
      for (final pt in paths.first.pts) {
        expect(pt.xMm % 100, 0);
        expect(pt.yMm % 100, 0);
      }
    });

    testWidgets('只有一个点 → 完成被拒（至少两个点）', (tester) async {
      final (container, c) = await startPath(tester);
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('完成'));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden!.paths, isEmpty);
      expect(find.text('步道至少需要两个点'), findsWidgets);
    });

    testWidgets('点已有线段 → 插点（顶点数 +1）；长按顶点 → 删点', (tester) async {
      final (container, c) = await startPath(tester);
      final a = c - const Offset(60, 0);
      final b = c + const Offset(60, 0);
      await tester.tapAt(a);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(b);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('完成'));
      await tester.pump();
      expect(
        container.read(editorDocProvider).plan.garden!.paths.first.pts.length,
        2,
      );

      // 线段中点 = 屏幕中点（相机是线性映射）→ 命中段并插点
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        container.read(editorDocProvider).plan.garden!.paths.first.pts.length,
        3,
      );

      // 长按线段端点 → 删点（剩 2 点）
      await tester.longPressAt(a);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        container.read(editorDocProvider).plan.garden!.paths.first.pts.length,
        2,
      );
    });

    testWidgets('删除步道：选中后点「删除步道」', (tester) async {
      final (container, c) = await startPath(tester);
      await tester.tapAt(c - const Offset(60, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(c + const Offset(60, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('完成'));
      await tester.pump();
      // 点顶点选中该步道
      await tester.tapAt(c - const Offset(60, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('删除步道'));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden!.paths, isEmpty);
    });

    testWidgets('未画区域就新建步道 → 拒绝并提示', (tester) async {
      final container = await pumpGarden(tester);
      await tester.tap(find.text('步道').first);
      await tester.pump();
      await tester.tap(find.text('新建步道'));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden, isNull);
      expect(find.text('先画出庭院区域'), findsWidgets);
    });
  });

  group('庭院物品（无照片，纯色板）', () {
    testWidgets('添加树：类型/形态/LWH/色板 → 落一件 gardenItem', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      await tester.tap(find.text('物品').first);
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();

      expect(find.text('针叶'), findsOneWidget);
      await tester.tap(find.text('阔叶'));
      await tester.pump();
      // 改高 5000
      await tester.enterText(find.byType(TextField).at(2), '5000');
      await tester.pump();
      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();

      final items = container.read(editorDocProvider).plan.gardenItems;
      expect(items.length, 1);
      final it = items.values.first;
      expect(it.type, GardenItemType.tree);
      expect(it.variant, GardenVariants.broad);
      expect(it.hMm, 5000);
      expect(it.mat, GardenMaterial.palette);
      expect(it.matColor, isNotNull);
      // 落点在区域内
      final area = container.read(editorDocProvider).plan.garden!.area;
      expect(area.containsPoint(it.xMm, it.yMm), true);
    });

    testWidgets('物品比庭院还大 → 拒绝落库并提示', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester); // 区域约 4m×3m
      await tester.tap(find.text('物品').first);
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).at(0), '9000');
      await tester.pump();
      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();
      expect(container.read(editorDocProvider).plan.gardenItems, isEmpty);
      expect(find.text('物品尺寸超出庭院区域'), findsWidgets);
    });

    testWidgets('拖动物品：整件仍留在区域内（越界则回弹提示）', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      final area = container.read(editorDocProvider).plan.garden!.area;
      // 预置一件在区域中心
      container.read(editorDocProvider.notifier).mutate((p) {
        p.gardenItems['g1'] = GardenItem(
          id: 'g1',
          type: GardenItemType.hedge,
          lMm: 2000,
          wMm: 400,
          hMm: 800,
          xMm: area.xMm + area.wMm / 2,
          yMm: area.yMm + area.hMm / 2,
          matColor: 0xFF4F7A3A,
        );
      });
      await tester.pump();
      await tester.tap(find.text('物品').first);
      await tester.pump();

      final cv = find.byKey(const ValueKey('garden_cv'));
      final c = tester.getCenter(cv);
      // 从中心大幅拖到画布外方向：物品会被夹到区域内，不丢
      await tester.dragFrom(c, const Offset(400, 300));
      await tester.pump();
      final it = container.read(editorDocProvider).plan.gardenItems['g1']!;
      expect(it.xMm, greaterThanOrEqualTo(area.xMm));
      expect(it.xMm, lessThanOrEqualTo(area.rightMm));
      expect(it.yMm, greaterThanOrEqualTo(area.yMm));
      expect(it.yMm, lessThanOrEqualTo(area.bottomMm));
    });
  });

  group('持久化 / 主画布联动', () {
    testWidgets('画好的庭院经 toJsonString → fromJsonString 原样回来', (tester) async {
      final container = await pumpGarden(tester);
      await drawArea(tester);
      final area = container.read(editorDocProvider).plan.garden!.area;
      container.read(editorDocProvider.notifier).mutate((p) {
        p.garden!.paths.add(GardenPath(id: 'p1', widthMm: 900, pts: [
          GardenPoint(area.xMm, area.yMm),
          GardenPoint(area.rightMm, area.bottomMm),
        ]));
        p.gardenItems['g1'] = GardenItem(
          id: 'g1',
          type: GardenItemType.flowerBed,
          lMm: 1200,
          wMm: 600,
          hMm: 300,
          xMm: area.xMm + 1500,
          yMm: area.yMm + 1500,
          rotDeg: 30,
          mat: GardenMaterial.palette,
          matColor: 0xFFD9534F,
        );
      });
      final json = container.read(editorDocProvider).plan.toJsonString();
      final back = FloorPlan.fromJsonString(json);
      expect(back.garden, isNotNull);
      expect(back.garden!.area.wMm, area.wMm);
      expect(back.garden!.paths.single.widthMm, 900);
      expect(back.garden!.paths.single.pts.length, 2);
      expect(back.gardenItems['g1']!.type, GardenItemType.flowerBed);
      expect(back.gardenItems['g1']!.rotDeg, 30);
      expect(back.gardenItems['g1']!.matColor, 0xFFD9534F);
    });

    testWidgets('主画布渲染庭院剪影不抛异常（旧户型仍零庭院）', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(editorDocProvider.notifier).mutate((p) {
        p.walls['w1'] = Wall(
            id: 'w1', a: const Vec2(0, 0), b: const Vec2(4, 0));
        p.garden = Garden(
          area: const GardenRect(xMm: 0, yMm: 5000, wMm: 8000, hMm: 4000),
          ground: GardenGround.paving,
          paths: [
            GardenPath(id: 'p1', widthMm: 600, pts: [
              const GardenPoint(0, 6000),
              const GardenPoint(6000, 9000),
            ]),
          ],
        );
        p.gardenItems['g1'] = GardenItem(
          id: 'g1',
          type: GardenItemType.tree,
          lMm: 300,
          wMm: 300,
          hMm: 4500,
          xMm: 3000,
          yMm: 7000,
        );
      }, record: false);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('入口 / 语言', () {
    testWidgets('户型编辑器底栏「庭院」入口 → 打开庭院页', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: FloorplanEditorPage()),
        ),
      );
      await tester.pump();
      // 底栏「庭院设计」入口（横向 ListView：先滚到可见再点）
      await tester.ensureVisible(find.text('庭院设计'));
      await tester.pump();
      await tester.tap(find.text('庭院设计'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(GardenEditorPage), findsOneWidget);
    });

    testWidgets('英文界面：庭院页文案走 i18n（无中文残留 / 不抛溢出）', (tester) async {
      AppI18n.lang = AppI18n.en;
      final container = await pumpGarden(tester);
      expect(find.text('Courtyard'), findsOneWidget);
      expect(find.text('Area'), findsOneWidget);
      expect(find.text('Path'), findsOneWidget);
      expect(find.text('Items'), findsOneWidget);
      expect(find.text('Lawn'), findsWidgets);
      expect(tester.takeException(), isNull);

      await drawArea(tester);
      expect(container.read(editorDocProvider).plan.garden, isNotNull);
    });
  });

  test('garden_* 词条 zh/en 双写、英文不含中文、无占位符错配', () {
    final keys = kStrings.keys.where((k) => k.startsWith('garden_')).toList();
    expect(keys.length, greaterThanOrEqualTo(35), reason: '庭院文案应成套');
    final cjk = RegExp(r'[\u4e00-\u9fff]');
    for (final k in keys) {
      final e = kStrings[k]!;
      expect(e.zh.trim().isEmpty, false, reason: '$k 缺中文');
      expect(e.en.trim().isEmpty, false, reason: '$k 缺英文');
      expect(cjk.hasMatch(e.en), false, reason: '$k 英文混入中文：${e.en}');
      final zhSlots = RegExp(r'\{\d\}').allMatches(e.zh).length;
      final enSlots = RegExp(r'\{\d\}').allMatches(e.en).length;
      expect(enSlots, zhSlots, reason: '$k 占位符数量不一致');
    }
    // 关键键必须存在（UI 直接取词，缺了会显示 key 本身）
    for (final k in [
      'garden_tab',
      'garden_tool_area',
      'garden_tool_path',
      'garden_tool_item',
      'garden_ground_lawn',
      'garden_ground_paving',
      'garden_area_conflict',
      'garden_path_hint',
      'garden_item_tree',
      'garden_variant_conifer',
      'garden_place',
    ]) {
      expect(kStrings.containsKey(k), true, reason: '缺 $k');
    }
  });
}
