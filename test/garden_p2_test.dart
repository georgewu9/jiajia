import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_mesh_builder.dart';
import 'package:jiajia/features/floorplan/domain/photo_analyzer.dart';
import 'package:jiajia/features/floorplan/presentation/garden_editor_page.dart';
import 'package:jiajia/features/floorplan/presentation/garden_turntable.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// P2 UI：拍照取色落 matColor（成功/失败兜底）、转台预览、2D 旋转（rotDeg）。
void main() {
  setUp(() => AppI18n.lang = AppI18n.zh);

  Future<ProviderContainer> pumpGarden(
    WidgetTester tester, {
    void Function(FloorPlan)? seed,
    Future<PhotoColor?> Function()? photoPick,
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
        child: MaterialApp(
            home: GardenEditorPage(photoPick: photoPick)),
      ),
    );
    await tester.pump();
    await tester.pump();
    return container;
  }

  /// 预置庭院区域 + 一件树（区域 = 4m×3m，树在中心）。
  void seedAreaItem(FloorPlan p) {
    p.garden = Garden(
      area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000),
    );
    p.gardenItems['g1'] = GardenItem(
      id: 'g1',
      type: GardenItemType.tree,
      variant: GardenVariants.broad,
      lMm: 1200,
      wMm: 600,
      hMm: 300,
      xMm: 2000,
      yMm: 1500,
      matColor: 0xFF7FA65B,
    );
  }

  group('拍照取色（P2）', () {
    testWidgets('拍照取色成功 → mat=photo + matColor=主色（不存图）', (tester) async {
      final container = await pumpGarden(
        tester,
        seed: seedAreaItem,
        photoPick: () async => const PhotoColor(
            argb: 0xFF336699, confidence: 0.6, samples: 200),
      );
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('garden_photo_pick')));
      await tester.pumpAndSettle();
      // 面板显示取到的 hex（与色板色块区分开）
      expect(find.text('#336699'), findsOneWidget);
      expect(find.textContaining('已从照片取色'), findsWidgets);

      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();

      final items = container.read(editorDocProvider).plan.gardenItems;
      expect(items.length, 2); // 预置 g1 + 新增
      final added = items.values.firstWhere((i) => i.id != 'g1');
      expect(added.mat, GardenMaterial.photo);
      expect(added.matColor, 0xFF336699);
      // JSON 只落色，不落任何图像字段
      final json = added.toJson();
      expect(json['matColor'], 0xFF336699);
      expect(json.keys.any((k) => k.toLowerCase().contains('photo')), false);
      expect(json.keys.any((k) => k.toLowerCase().contains('image')), false);
    });

    testWidgets('取色失败（读图失败）→ 面板提示 + 回退色板色', (tester) async {
      final container = await pumpGarden(
        tester,
        seed: seedAreaItem,
        // P3 起 null = 用户取消（静默）；失败用 fromImage=false 的兜底结果表示
        photoPick: () async => const PhotoColor.fallback(0xFF9A9A94),
      );
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('garden_photo_pick')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garden_photo_failed')), findsOneWidget);
      expect(find.textContaining('取色失败'), findsOneWidget);

      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();
      final added = container
          .read(editorDocProvider)
          .plan
          .gardenItems
          .values
          .firstWhere((i) => i.id != 'g1');
      expect(added.mat, GardenMaterial.palette);
      expect(added.matColor, isNot(0xFF336699));
    });

    testWidgets('取色后再点色板 → mat 回到 palette（语义不串）', (tester) async {
      final container = await pumpGarden(
        tester,
        seed: seedAreaItem,
        photoPick: () async => const PhotoColor(argb: 0xFF336699),
      );
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('garden_photo_pick')));
      await tester.pumpAndSettle();
      // 首页板色块（树：0xFF7FA65B）点一下
      await tester.tap(find.byWidgetPredicate((w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration as BoxDecoration).color == const Color(0xFF7FA65B)));
      await tester.pump();
      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();
      final added = container
          .read(editorDocProvider)
          .plan
          .gardenItems
          .values
          .firstWhere((i) => i.id != 'g1');
      expect(added.mat, GardenMaterial.palette);
      expect(added.matColor, 0xFF7FA65B);
    });
  });

  group('转台预览', () {
    testWidgets('物品栏有转台按钮 → 打开对话框 + 尺寸副标题 + 关闭', (tester) async {
      await pumpGarden(tester, seed: seedAreaItem);
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      expect(find.byKey(const ValueKey('garden_preview_btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('garden_preview_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garden_turntable')), findsOneWidget);
      expect(find.byKey(const ValueKey('garden_preview_subtitle')), findsOneWidget);
      expect(find.textContaining('1200×600×300 mm'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garden_turntable')), findsNothing);
    });

    testWidgets('转台可拖动旋转、双击复位（yaw 回调）', (tester) async {
      final mesh = buildGardenMesh(
          type: GardenItemType.hedge, variant: GardenVariants.round);
      double yaw = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              height: 300,
              child: GardenTurntable(
                mesh: mesh,
                tint: const Color(0xFF336699),
                onYawChanged: (v) => yaw = v,
              ),
            ),
          ),
        ),
      ));
      expect(find.byKey(const ValueKey('garden_turntable')), findsOneWidget);
      await tester.drag(
          find.byKey(const ValueKey('garden_turntable')),
          const Offset(100, 0));
      await tester.pump();
      expect(yaw, greaterThan(20));

      // 双击复位（Flutter 该版本无 tester.doubleTap → 两次短间隔 tapAt 触发）
      final pos = tester.getCenter(
          find.byKey(const ValueKey('garden_turntable')));
      await tester.tapAt(pos);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(pos);
      // 双击识别器会挂 300ms 计时器，pump 过它否则测试结束报 pending Timer
      await tester.pump(const Duration(milliseconds: 400));
      expect(yaw, 0);
    });

    testWidgets('空场景（无物品）不显示转台按钮', (tester) async {
      await pumpGarden(tester);
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      expect(find.byKey(const ValueKey('garden_preview_btn')), findsNothing);
    });
  });

  group('物品旋转 UI（rotDeg）', () {
    testWidgets('选中物品 → 右转 +15° / 左转 -15° 落 rotDeg + 可持久化', (tester) async {
      final container = await pumpGarden(tester, seed: seedAreaItem);
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();

      // 点画布中心选中树（树在区域中心 = 画布中心附近）
      final cv = find.byKey(const ValueKey('garden_cv'));
      await tester.tapAt(tester.getCenter(cv));
      await tester.pump();
      expect(find.byKey(const ValueKey('garden_rotate_right')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('garden_rotate_right')));
      await tester.pump();
      expect(
          container.read(editorDocProvider).plan.gardenItems['g1']!.rotDeg, 15);
      expect(find.textContaining('旋转 15°'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('garden_rotate_left')));
      await tester.pump();
      expect(
          container.read(editorDocProvider).plan.gardenItems['g1']!.rotDeg, 0);

      // 逆时针越过 0 → 345（不出现负角）
      await tester.tap(find.byKey(const ValueKey('garden_rotate_left')));
      await tester.pump();
      final rot =
          container.read(editorDocProvider).plan.gardenItems['g1']!.rotDeg;
      expect(rot, 345);

      // JSON 往返保留 rot
      final plan = container.read(editorDocProvider).plan;
      final back = FloorPlan.fromJsonString(plan.toJsonString());
      expect(back.gardenItems['g1']!.rotDeg, 345);
    });
  });
}
