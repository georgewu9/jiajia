import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/courtyard_models.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/model_items.dart';
import 'package:jiajia/features/floorplan/domain/model_silhouettes.dart';
import 'package:jiajia/features/floorplan/domain/obj_parse.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/courtyard_tex_store.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// 庭院 v0.2.2（v2.2）验收：
///   ① 灌木球 / 多球造型 / 枫树：顶点预算、bbox=spec、球冠 UV、菜单/剪影/配色；
///   ② 离地高度：_usesMmFloorLift 通用门控覆盖新三件（顺带 v0.2.1 六件），
///      改 500mm 后 offFloorMm / setPlan payload off=500；
///   ③ 贴图 GC：删除物品回收独占 tex，共享文件保留（单元 + 面板删除实测）。
void main() {
  const newIds = [
    CourtyardModels.shrubBall,
    CourtyardModels.multiBall,
    CourtyardModels.maple,
  ];

  Map<String, dynamic> readExt() {
    final txt = File('assets/web/models_ext.js').readAsStringSync();
    final start = txt.indexOf('{', txt.indexOf('window.JJ_EXT_MODELS'));
    final end = txt.lastIndexOf('}') + 1;
    return jsonDecode(txt.substring(start, end)) as Map<String, dynamic>;
  }

  group('① 三件新低模：顶点预算 / bbox / UV / 剪影', () {
    test('每件 <800 顶点，bbox 与 spec 偏差 ≤5mm，crown 全带 vt', () {
      for (final id in newIds) {
        final m = buildCourtyardModel(id);
        final dims = courtyardDefaultMm[id]!;
        expect(m.vertexCount, lessThan(800), reason: '$id 顶点超预算');
        expect(m.vertexCount, greaterThan(8), reason: '$id 顶点过少');
        expect(m.wM, closeTo(dims.$1 / 1000, 1e-9));
        expect(m.dM, closeTo(dims.$2 / 1000, 1e-9));
        expect(m.hM, closeTo(dims.$3 / 1000, 1e-9));

        final parsed = ObjParser.parse(m.objText);
        expect((parsed.wMm - dims.$1).abs(), lessThanOrEqualTo(5),
            reason: '$id 宽 bbox=${parsed.wMm}');
        expect((parsed.dMm - dims.$2).abs(), lessThanOrEqualTo(5),
            reason: '$id 深 bbox=${parsed.dMm}');
        expect((parsed.hMm - dims.$3).abs(), lessThanOrEqualTo(5),
            reason: '$id 高 bbox=${parsed.hMm}');

        // 球冠 UV：贴图 role 的每个面都带 a/ua 引用
        expect(m.uvRoles, ['crown'], reason: '$id UV role');
        expect(m.uvCount, greaterThan(0), reason: '$id 缺 vt');
        var inCrown = false;
        var crownFaces = 0;
        var trunkFaces = 0;
        for (final line in m.objText.split('\n')) {
          if (line.startsWith('usemtl ')) {
            inCrown = line.substring(7) == 'crown';
          } else if (line.startsWith('f ')) {
            if (inCrown) {
              crownFaces++;
              expect(RegExp(r'^f \d+/\d+ \d+/\d+ \d+/\d+$').hasMatch(line), true,
                  reason: '$id 球冠面缺 vt: $line');
            } else {
              trunkFaces++;
              expect(line.contains('/'), false,
                  reason: '$id 树干面不该带 vt: $line');
            }
          }
        }
        expect(crownFaces, greaterThan(0), reason: '$id 无球冠面');
        expect(trunkFaces, greaterThan(0), reason: '$id 无树干面');
      }
    });

    test('多球造型重做：1000×1000×2600 / 267v / 三杆五球纵向错落 / 俯视近圆', () {
      final id = CourtyardModels.multiBall;
      final m = buildCourtyardModel(id);
      // 尺寸：瘦高 1.0×1.0×2.6（旧版 1.2×1.2×1.8）
      expect(m.wM, closeTo(1.0, 1e-9));
      expect(m.dM, closeTo(1.0, 1e-9));
      expect(m.hM, closeTo(2.6, 1e-9));
      // 顶点/三角/UV 实测（5 球 lat4×lon8 = 45v 各 + 3 杆 seg6 含端盖 14v 各）
      expect(m.vertexCount, 267);
      expect(m.triangleCount, 312);
      expect(m.uvCount, 225); // 全部球冠顶点带 vt
      expect(m.uvRoles, ['crown']);

      // bbox 与 spec 0.000mm 偏差（铁律）
      final parsed = ObjParser.parse(m.objText);
      expect(parsed.wMm, 1000);
      expect(parsed.dMm, 1000);
      expect(parsed.hMm, 2600);

      // 球心高度表：低球 0.35h 档、两球在 0.55~0.65h、顶点球顶面 = h
      final vs = <double>[];
      for (final line in m.objText.split('\n')) {
        if (!line.startsWith('v ')) continue;
        vs.add(double.parse(line.split(RegExp(r'\s+'))[2]));
      }
      bool hasY(double v) => vs.any((y) => (y - v).abs() < 3e-3);
      // 五个球的顶面（cy + r）：0.367h / 0.55h / 0.631h / 0.723h / 顶点
      expect(hasY(1.2292), true, reason: '低球顶面（cy=0.367h, 径 550）');
      expect(hasY(1.6750), true, reason: '中球顶面（cy=0.55h, 径 490）');
      expect(hasY(1.8856), true, reason: '中高球顶面（cy=0.631h, 径 490）');
      expect(hasY(2.1148), true, reason: '高球顶面（cy=0.723h, 径 470）');
      expect(hasY(2.6), true, reason: '最高球顶面必须精确 = h');
      expect(hasY(0.6792), true, reason: '低球底面（0.26h，冠下留裸杆）');

      // 俯视剪影：外包铺满 0..1，轮廓是圆润团块（非细长条）
      final sil = silhouetteFor(id)!;
      final pts = sil.outer.expand((l) => l).toList();
      var minU = 1.0, maxU = 0.0, minV = 1.0, maxV = 0.0;
      for (var i = 0; i < pts.length; i += 2) {
        minU = math.min(minU, pts[i]);
        maxU = math.max(maxU, pts[i]);
        minV = math.min(minV, pts[i + 1]);
        maxV = math.max(maxV, pts[i + 1]);
      }
      expect(minU, lessThan(0.001));
      expect(minV, lessThan(0.001));
      expect(maxU, greaterThan(0.999));
      expect(maxV, greaterThan(0.999));
      // 面积 ≥ 0.55（0..1 方形口径；v0.2.2 旧版 0.59，新版实测 0.624）
      var area = 0.0;
      for (var k = 0; k < pts.length; k += 2) {
        final x1 = pts[k], y1 = pts[k + 1];
        final x2 = pts[(k + 2) % pts.length], y2 = pts[(k + 3) % pts.length];
        area += x1 * y2 - x2 * y1;
      }
      area = (area / 2).abs();
      expect(area, greaterThan(0.55), reason: '俯视轮廓面积偏小（可能退化成细条/碎块）');

      // i18n：名称/分类不变
      final spec = ModelItems.byId(id)!;
      expect(spec.label, '多球造型');
      expect(spec.category, '庭院');
      expect(AppI18n.t('model_$id', lang: 'en').contains('Multi-ball'), true);
    });

    test('models_ext.js：66→71→72 条，三条 10 键 schema + cat=庭院', () {
      final ext = readExt();
      expect(ext.length, 72, reason: 'v0.2.3 +2 水景 / v0.2.4 +1 红枫盆景后总条目数');
      for (final id in newIds) {
        final e = ext[id] as Map<String, dynamic>?;
        expect(e, isNotNull, reason: '$id 未写入 models_ext.js');
        expect(e!.keys.toSet(),
            {'n', 'n_en', 'cat', 'cat_en', 'w', 'd', 'h', 'c', 'o', 'mc'});
        expect(e['cat'], '庭院');
        expect(e['cat_en'], 'Courtyard');
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(e['n'] as String), true);
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(e['n_en'] as String), false);
      }
      // 旧 66 条一条不少
      expect(ext.containsKey('m_garden_tree'), true);
      expect(ext.containsKey('m_courtyard_fountain'), true);
    });

    test('ModelSpec：三件进「庭院」菜单，photo 白名单按 crown 命中', () {
      for (final id in newIds) {
        final s = ModelItems.byId(id);
        expect(s, isNotNull, reason: '$id 缺 ModelSpec');
        expect(s!.category, '庭院');
        expect(s.place, ModelPlace.floor);
        expect(s.floorKind, FurnitureKind.asset);
        expect(CourtyardModels.isTexModel(id), true, reason: '$id 应在拍照白名单');
        expect(CourtyardModels.texRoleOf(id), 'crown');
        final dims = courtyardDefaultMm[id]!;
        expect(s.specWmm, dims.$1);
        expect(s.specDmm, dims.$2);
        expect(s.specHmm, dims.$3);
        // 词表：中文名走后缀键（缺键会回落 labelZh，这里钉死英文一侧）
        expect(AppI18n.t('model_$id', lang: 'en').trim().isNotEmpty, true);
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(
                AppI18n.t('model_$id', lang: 'en')),
            false,
            reason: '$id 英文名混入中文');
      }
      // 枫树默认秋红档（crown 主色为红色系）
      final maple = buildCourtyardModel(CourtyardModels.maple);
      final c = int.parse(maple.roleColors['crown']!.substring(2), radix: 16);
      final r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF;
      expect(r, greaterThan(g), reason: '枫树主色应偏红');
      expect(r, greaterThan(b), reason: '枫树主色应偏红');
    });

    test('2D 剪影：生成器 87→88 条，三件都有非空外轮廓', () {
      expect(modelSilhouettes.length, 88);
      for (final id in newIds) {
        final sil = silhouetteFor(id);
        expect(sil, isNotNull, reason: '$id 缺剪影');
        expect(sil!.outer.isNotEmpty, true);
      }
    });
  });

  group('② 离地高度（_usesMmFloorLift 通用门控）', () {
    Future<(ProviderContainer, WidgetTester)> pumpEditor(
        WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ));
      await tester.pump();
      return (container, tester);
    }

    Offset worldToCanvas(Rect cRect, FloorPlan plan, Vec2 p) {
      var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
      for (final w in plan.walls.values) {
        minX = math.min(minX, math.min(w.a.dx, w.b.dx));
        maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
        minY = math.min(minY, math.min(w.a.dy, w.b.dy));
        maxY = math.max(maxY, w.b.dy);
      }
      final mW = maxX - minX + 2, mH = maxY - minY + 2;
      final ppm = math.min(cRect.width / mW, cRect.height / mH);
      return Offset(
        (cRect.width - mW * ppm) / 2 - minX * ppm + p.dx * ppm,
        (cRect.height - mH * ppm) / 2 - minY * ppm + p.dy * ppm,
      );
    }

    /// 建一个房间，返回房间中心（米）。
    Future<Vec2> makeRoom(
        WidgetTester tester, ProviderContainer container) async {
      await tester.tap(find.text('建房'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('创建房间'));
      await tester.pump();
      // 建房 SnackBar 会盖住底栏 4 秒
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final plan0 = container.read(editorDocProvider).plan;
      var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
      for (final w in plan0.walls.values) {
        minX = math.min(minX, math.min(w.a.dx, w.b.dx));
        maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
        minY = math.min(minY, math.min(w.a.dy, w.b.dy));
        maxY = math.max(maxY, w.b.dy);
      }
      expect(plan0.walls.isNotEmpty, true, reason: '建房应产生墙体');
      return Vec2((minX + maxX) / 2, (minY + maxY) / 2);
    }

    Future<String> addItemAndOpen(
        WidgetTester tester, ProviderContainer container, String modelId,
        Vec2 roomC) async {
      final plan0 = container.read(editorDocProvider).plan;
      final iid = plan0.newId('i');
      container.read(editorDocProvider.notifier).mutate((p) {
        p.items[iid] = FurnitureItem(
          id: iid,
          kind: FurnitureKind.asset,
          pos: roomC,
          modelId: modelId,
        );
      });
      await tester.pump();
      final cRect = tester.getRect(find.byKey(const ValueKey('cv')));
      final pt = worldToCanvas(cRect, plan0, roomC) + cRect.topLeft;
      await tester.tapAt(pt);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('改尺寸'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return iid;
    }

    testWidgets('新建 m_courtyard_maple：面板有离地高度，改 500mm → off=500 入 payload',
        (tester) async {
      final (container, _) = await pumpEditor(tester);
      final roomC = await makeRoom(tester, container);
      final iid = await addItemAndOpen(
          tester, container, CourtyardModels.maple, roomC);

      // 面板「离地高度」行可见（±50 步进按钮 + 输入框 label）
      expect(find.byKey(const ValueKey('lift_plus')), findsOneWidget);
      expect(find.byKey(const ValueKey('lift_minus')), findsOneWidget);
      expect(find.text('离地高度 (mm)'), findsOneWidget);

      final field = find.widgetWithText(TextFormField, '离地高度 (mm)');
      expect(field, findsOneWidget);
      await tester.enterText(field, '500');
      await tester.pump();
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();

      final it = container.read(editorDocProvider).plan.items[iid]!;
      expect(it.offFloorMm, 500);

      // 3D setPlan payload：viewer3d_page 就是把 plan.toJson() 喂给 setPlan
      final payload = container.read(editorDocProvider).plan.toJson();
      final row = (payload['items'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((e) => e['id'] == iid);
      expect(row['off'], 500, reason: 'setPlan payload 缺 off=500');
      expect(row['model'], CourtyardModels.maple);

      // viewer 侧确实按 off/1000 抬高
      final js = File('assets/web/viewer.js').readAsStringSync();
      expect(js.contains('i.off / 1000'), true);
      expect(File('lib/features/viewer3d/viewer3d_page.dart')
          .readAsStringSync()
          .contains('final data = plan.toJson();'), true);
    });

    testWidgets('新三件面板出现拍照入口（crown 白名单自动生效）', (tester) async {
      final (container, _) = await pumpEditor(tester);
      final roomC = await makeRoom(tester, container);
      for (final id in newIds) {
        await addItemAndOpen(tester, container, id, roomC);
        expect(find.byKey(const ValueKey('courtyard_photo_camera')),
            findsOneWidget, reason: '$id 缺拍照入口');
        expect(find.byKey(const ValueKey('courtyard_photo_gallery')),
            findsOneWidget, reason: '$id 缺相册入口');
        await tester.tap(find.text('删除该件'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('十一件实模（v0.2.1 六件 + 新五件）都有离地高度行', (tester) async {
      final (container, _) = await pumpEditor(tester);
      final roomC = await makeRoom(tester, container);
      for (final id in CourtyardModels.all) {
        await addItemAndOpen(tester, container, id, roomC);
        expect(find.byKey(const ValueKey('lift_plus')), findsOneWidget,
            reason: '$id 缺离地高度行');
        expect(find.text('离地高度 (mm)'), findsOneWidget, reason: id);
        // 关掉面板（删除该件会顺手走一次 tex=null 的 GC，应当无副作用）
        await tester.tap(find.text('删除该件'));
        await tester.pumpAndSettle();
        // 等删除 SnackBar 散掉，避免挡住下一次「改尺寸」
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('③ 贴图文件 GC（删除物品回收独占 tex）', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('jj_tex_gc_');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    FurnitureItem item(String id, String? tex) => FurnitureItem(
          id: id,
          kind: FurnitureKind.asset,
          pos: const Vec2(0, 0),
          modelId: CourtyardModels.maple,
          tex: tex,
        );

    test('独占删 → 文件没了；共享删 → 文件还在；删到最后一支才回收', () async {
      final bytes = Uint8List.fromList([0xFF, 0xD8, 9, 9, 9]);
      final name = await CourtyardTexStore.save(bytes, root: tmp);
      final shared = await CourtyardTexStore.save(bytes, root: tmp);

      final p = FloorPlan();
      p.items['a'] = item('a', name);
      p.items['b'] = item('b', shared);
      p.items['c'] = item('c', shared);

      // 独占件删除：plan 里已无引用 → 文件删除
      p.items.remove('a');
      expect(await PlanTexIo.releaseTex(p, name, root: tmp), true);
      expect(await CourtyardTexStore.read(name, root: tmp), isNull);

      // 共享件还活着 → 保留
      p.items.remove('b');
      expect(await PlanTexIo.releaseTex(p, shared, root: tmp), false);
      expect(await CourtyardTexStore.read(shared, root: tmp), isNotNull);

      // 最后一支删除 → 回收
      p.items.remove('c');
      expect(await PlanTexIo.releaseTex(p, shared, root: tmp), true);
      expect(await CourtyardTexStore.read(shared, root: tmp), isNull);
    });

    test('空名/坏名/文件不存在 → false，不抛', () async {
      final p = FloorPlan();
      expect(await PlanTexIo.releaseTex(p, null, root: tmp), false);
      expect(await PlanTexIo.releaseTex(p, '', root: tmp), false);
      expect(await PlanTexIo.releaseTex(p, '../x.jpg', root: tmp), false);
      expect(await PlanTexIo.releaseTex(p, 'nope.jpg', root: tmp), false);
    });

    testWidgets('面板「删除该件」→ 独占 tex 回收，共享 tex 保留', (tester) async {
      final docs = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('jj_tex_gc_ui_')))!;
      // widget 测试无插件注册：把贴图根目录注入到临时目录
      CourtyardTexStore.debugRoot = docs;
      addTearDown(() {
        CourtyardTexStore.debugRoot = null;
        try {
          docs.deleteSync(recursive: true);
        } catch (_) {}
      });

      final bytes = Uint8List.fromList([0xFF, 0xD8, 7, 7]);
      final mine =
          (await tester.runAsync(() => CourtyardTexStore.save(bytes)))!;
      final shared =
          (await tester.runAsync(() => CourtyardTexStore.save(bytes)))!;

      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ));
      await tester.pump();

      await tester.tap(find.text('建房'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('创建房间'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final plan0 = container.read(editorDocProvider).plan;
      var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
      for (final w in plan0.walls.values) {
        minX = math.min(minX, math.min(w.a.dx, w.b.dx));
        maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
        minY = math.min(minY, math.min(w.a.dy, w.b.dy));
        maxY = math.max(maxY, w.b.dy);
      }
      final roomC = Vec2((minX + maxX) / 2, (minY + maxY) / 2);
      // 三件小占地，分开放：居中那件独占，右侧两件共享同一文件。
      FurnitureItem small(String id, Vec2 pos, String tex) => FurnitureItem(
            id: id,
            kind: FurnitureKind.asset,
            pos: pos,
            modelId: CourtyardModels.maple,
            sizeW: 0.6,
            sizeD: 0.6,
            sizeH: 1.0,
            tex: tex,
          );
      final ids = [plan0.newId('i'), plan0.newId('i'), plan0.newId('i')];
      container.read(editorDocProvider.notifier).mutate((p) {
        p.items[ids[0]] = small(ids[0], roomC, mine);
        // 两件共享同一文件，放在房间外远处（不进命中测试，仍算「被引用」）
        p.items[ids[1]] = small(ids[1], roomC + const Vec2(9, 0), shared);
        p.items[ids[2]] = small(ids[2], roomC + const Vec2(11, 0), shared);
      });
      await tester.pump();

      final cRect = tester.getRect(find.byKey(const ValueKey('cv')));
      final mW = maxX - minX + 2, mH = maxY - minY + 2;
      final ppm = math.min(cRect.width / mW, cRect.height / mH);
      Offset at(Vec2 p) => Offset(
                (cRect.width - mW * ppm) / 2 - minX * ppm + p.dx * ppm,
                (cRect.height - mH * ppm) / 2 - minY * ppm + p.dy * ppm,
              ) +
          cRect.topLeft;

      // 删除独占件（居中）
      await tester.tapAt(at(roomC));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('改尺寸'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(container.read(editorDocProvider).plan.items.length, 3,
          reason: '面板打开时不该删件');
      await tester.tap(find.text('删除该件'));
      await tester.pumpAndSettle();

      final texy = '${docs.path}/courtyard_tex';
      // unawaited 的 GC 在测试 fake-async zone 里跑：真实 IO 完成后还要 pump
      // 让 zone 继续 → 交错 runAsync(真实等待) + pump，最多 40×25ms。
      var mineExists = true;
      for (var i = 0; i < 40 && mineExists; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
        mineExists =
            (await tester.runAsync(() => File('$texy/$mine').exists()))!;
      }
      final sharedExists =
          (await tester.runAsync(() => File('$texy/$shared').exists()))!;
      expect(mineExists, false, reason: '独占 tex 应被回收');
      expect(sharedExists, true, reason: '共享 tex 不该被删');
      expect(container.read(editorDocProvider).plan.items.length, 2);
      expect(tester.takeException(), isNull);
    });
  });
}
