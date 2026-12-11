import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/courtyard_models.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/model_items.dart';
import 'package:jiajia/features/floorplan/domain/model_silhouettes.dart';
import 'package:jiajia/features/floorplan/domain/obj_parse.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// 庭院 v0.2.3（v2.3）验收：两件欧式水景。
///   ① 水墙喷泉 5000×1200×3200：后水墙 + 4 层阶梯拱龛 + 双层半圆盆 + 角部小穹顶；
///   ② 罗马弧形石盆 4000×2000×1400：直背墙 + 拱龛 + 圆孔浮雕板 + Ø4000 半圆盆；
///   ③ 顶点预算 <400、bbox 与 spec 0.000mm 偏差、water/wall/basin/pockmark 全 role UV；
///   ④ 弧形 sweep 原语（cylinderY startAngle/sweep + planeYArc）不改变老件几何；
///   ⑤ 菜单/规格/剪影/拍照入口同步。
void main() {
  const waterIds = [
    CourtyardModels.fountainWall,
    CourtyardModels.romanBasin,
  ];

  Map<String, dynamic> readExt() {
    final txt = File('assets/web/models_ext.js').readAsStringSync();
    final start = txt.indexOf('{', txt.indexOf('window.JJ_EXT_MODELS'));
    final end = txt.lastIndexOf('}') + 1;
    return jsonDecode(txt.substring(start, end)) as Map<String, dynamic>;
  }

  /// 解析 OBJ 文本：顶点列表 + role → 面行。
  (List<List<double>>, Map<String, List<String>>) parseObj(String obj) {
    final vs = <List<double>>[];
    final roles = <String, List<String>>{};
    var cur = 'default';
    for (final line in obj.split('\n')) {
      if (line.startsWith('v ')) {
        vs.add(line
            .trim()
            .split(RegExp(r'\s+'))
            .skip(1)
            .map(double.parse)
            .toList());
      } else if (line.startsWith('usemtl ')) {
        cur = line.substring(7).trim();
        roles.putIfAbsent(cur, () => []);
      } else if (line.startsWith('f ')) {
        roles.putIfAbsent(cur, () => []).add(line);
      }
    }
    return (vs, roles);
  }

  bool hasVertexNear(List<List<double>> vs, double x, double y, double z,
      [double eps = 1e-3]) {
    for (final v in vs) {
      if ((v[0] - x).abs() < eps &&
          (v[1] - y).abs() < eps &&
          (v[2] - z).abs() < eps) {
        return true;
      }
    }
    return false;
  }

  group('① 两件水景几何 / 顶点预算 / bbox 铁律', () {
    test('每件 <400 顶点，bbox 与 spec 0.000mm 偏差（精确相等）', () {
      const dims = {
        CourtyardModels.fountainWall: (5000, 1200, 3200),
        CourtyardModels.romanBasin: (4000, 2000, 1400),
      };
      for (final id in waterIds) {
        final m = buildCourtyardModel(id);
        final d = dims[id]!;
        expect(m.vertexCount, lessThan(400), reason: '$id 顶点超预算');
        expect(m.vertexCount, greaterThan(120), reason: '$id 顶点过少');
        expect(m.wM, closeTo(d.$1 / 1000, 1e-9));
        expect(m.dM, closeTo(d.$2 / 1000, 1e-9));
        expect(m.hM, closeTo(d.$3 / 1000, 1e-9));
        expect(courtyardDefaultMm[id], d);

        final p = ObjParser.parse(m.objText);
        expect(p.wMm, d.$1, reason: '$id 宽 bbox ${p.wMm}');
        expect(p.dMm, d.$2, reason: '$id 深 bbox ${p.dMm}');
        expect(p.hMm, d.$3, reason: '$id 高 bbox ${p.hMm}');
        // 极值顶点落在轴线/边界上（bbox 不是靠 4 位小数凑出来的）
        expect(p.bboxW, closeTo(d.$1 / 1000, 1e-9));
        expect(p.bboxD, closeTo(d.$2 / 1000, 1e-9));
        expect(p.bboxH, closeTo(d.$3 / 1000, 1e-9));
        expect(p.bboxH - d.$3 / 1000, 0.0);
        expect(p.bboxD - d.$2 / 1000, 0.0);
        expect(p.bboxW - d.$1 / 1000, 0.0);
      }
    });

    test('水墙喷泉：后墙满宽/拱龛 4 层/双层半圆盆/角部穹顶/深蓝水面', () {
      final m = buildCourtyardModel(CourtyardModels.fountainWall);
      final (vs, roles) = parseObj(m.objText);
      // 后墙顶 = bbox 顶 3.2m（中央墩柱/过梁），两翼低一档 2.6m；宽满 5m
      expect(hasVertexNear(vs, -2.5, 0.0, -0.6), true, reason: '左后墙角');
      expect(hasVertexNear(vs, -2.5, 2.6, -0.6), true, reason: '左翼墙顶角');
      expect(hasVertexNear(vs, 0.8, 3.2, -0.3), true, reason: '中央过梁顶');
      // 拱龛 4 层（洞口 + 内缩 3 次）→ niche 面数 26（3 层环 ×8 + 龛底 2）
      expect(roles['niche']!.length, 26);
      // 下层盆 Ø2000：前沿落 bbox 前沿 z=0.6，半径点 x=±1.0
      expect(hasVertexNear(vs, 1.0, 0.4, -0.4), true, reason: '下层盆外沿');
      expect(hasVertexNear(vs, 0.0, 0.4, 0.6), true, reason: '盆前沿 = +w/2');
      // 上层盆 Ø1200：外沿 x=±0.6
      expect(hasVertexNear(vs, 0.6, 0.72, -0.4), true, reason: '上层盆外沿');
      // 中柱顶 1.83m + 柱顶钵（立在可见半圆盘中心 z=-0.05）
      expect(hasVertexNear(vs, 0.0, 1.83, -0.05), true, reason: '柱顶钵');
      // 角部穹顶：基座顶 2.70、穹顶顶 2.88（低于墙顶 3.2 → 不改 bbox）
      expect(hasVertexNear(vs, 2.18, 2.7, -0.3), true, reason: '穹顶基座顶角');
      expect(hasVertexNear(vs, 2.0, 2.88, -0.45), true, reason: '穹顶顶点');
      // 水面颜色锁定（静态深蓝，不做 shader）
      expect(m.roleColors['water'], '0x3F7F9A');
      // 墙/盆/水三角数
      expect(roles['wall']!.length, 60, reason: '5 个 UV 墙盒 ×12 三角');
      expect(roles['basin']!.length, 116);
      expect(roles['water']!.length, 22, reason: '水幕 4 + 下层水面 10 + 上层 8');
      expect(m.triangleCount, 352);
    });

    test('罗马石盆：Ø4000 半圆弧盆（半径=宽/2）/ 直背墙 / 圆孔浮雕板', () {
      final m = buildCourtyardModel(CourtyardModels.romanBasin);
      final (vs, roles) = parseObj(m.objText);
      // 盆前沿 z=+1.0、弧端 x=±2.0（与背墙两角相接）
      expect(hasVertexNear(vs, 0.0, 0.8, 1.0), true, reason: '盆前沿');
      expect(hasVertexNear(vs, 2.0, 0.8, -1.0), true, reason: '弧端贴墙右角');
      expect(hasVertexNear(vs, -2.0, 0.8, -1.0), true, reason: '弧端贴墙左角');
      // 背墙顶 = 1.4、檐口沿 bbox 后沿 -1.0（不越界）
      expect(hasVertexNear(vs, 2.0, 1.4, -1.0), true, reason: '檐口右后角');
      expect(hasVertexNear(vs, -2.0, 0.0, -0.7), true, reason: '墩柱前角');
      // 拱龛 4 层 + 三块圆孔浮雕板（6 三角）
      expect(roles['niche']!.length, 26);
      expect(roles['pockmark']!.length, 6);
      // 浅石灰档 / 水面深蓝锁定
      expect(m.roleColors['wall'], '0x9A9A94');
      expect(m.roleColors['water'], '0x3F7F9A');
      expect(roles['wall']!.length, 48, reason: '3 墙盒 + 檐口 = 4×12 三角');
      expect(m.triangleCount, 182);
    });

    test('无悬浮件：上层盆沉在下层水面下 / 穹顶落基座 / 浮雕板贴墙', () {
      final fw = buildCourtyardModel(CourtyardModels.fountainWall);
      final (vs, roles) = parseObj(fw.objText);
      // 上层盆底落地（0）且在下层水面 0.33 以下
      expect(hasVertexNear(vs, 0.6, 0.0, -0.4), true, reason: '上层盆底');
      // 中柱立在可见半圆盘中心（z=-0.05）、柱底落地
      expect(hasVertexNear(vs, 0.1, 0.0, -0.05), true, reason: '中柱底');
      // 基座顶 2.70 与穹顶底环 2.70 同高（同面衔接，无悬空）
      expect(hasVertexNear(vs, 2.18, 2.7, -0.3), true, reason: '基座顶角');
      expect(hasVertexNear(vs, 2.18, 2.7, -0.45), true, reason: '穹顶底环');
      expect(roles['finial']!.length, 48, reason: '两个穹顶 ×24 三角');

      // 罗马石盆浮雕板在墙面前 4mm（贴面，不是悬空）
      final rb = buildCourtyardModel(CourtyardModels.romanBasin);
      final (vs2, _) = parseObj(rb.objText);
      expect(hasVertexNear(vs2, 1.275 - 0.39875, 0.25, -0.696), true,
          reason: '左侧浮雕板下沿（墙前 4mm）');
      // 盆沿底 = 地面 0
      expect(hasVertexNear(vs2, 2.0, 0.0, -1.0), true, reason: '盆底落墙后角');
    });
  });

  group('② UV / 拍照贴图 / 目录同步', () {
    test('贴图 role 每个面都带 vt，非贴图 role 一律不带', () {
      final ext = readExt();
      const uvRolesOf = {
        CourtyardModels.fountainWall: ['wall', 'basin', 'water'],
        CourtyardModels.romanBasin: ['wall', 'basin', 'pockmark', 'water'],
      };
      for (final id in waterIds) {
        final m = buildCourtyardModel(id);
        expect(m.uvRoles, uvRolesOf[id], reason: '$id uvRoles');
        expect(m.uvCount, greaterThan(0));
        final extUv = _uvRolesInExt(ext[id] as Map<String, dynamic>);
        expect(extUv, uvRolesOf[id]!.toSet(),
            reason: '$id models_ext 里的 UV role 与 Dart 不一致');
        final (_, roles) = parseObj(m.objText);
        for (final e in roles.entries) {
          final mustUv = uvRolesOf[id]!.contains(e.key);
          for (final f in e.value) {
            final faceUv = RegExp(r'^f \d+/\d+ \d+/\d+ \d+/\d+$').hasMatch(f);
            if (mustUv) {
              expect(faceUv, true, reason: '$id/${e.key} 贴图面缺 vt: $f');
            } else {
              expect(f.contains('/'), false,
                  reason: '$id/${e.key} 非贴图面不该带 vt: $f');
            }
          }
        }
      }
    });

    test('models_ext.js 75 条：两件 10 键 schema + 老条目抽查（模块整理删 5 条 + 内置 8 条后）', () {
      final ext = readExt();
      expect(ext.length, 75);
      for (final id in waterIds) {
        final e = ext[id] as Map<String, dynamic>?;
        expect(e, isNotNull, reason: '$id 未写入 models_ext.js');
        expect(e!.keys.toSet(),
            {'n', 'n_en', 'cat', 'cat_en', 'w', 'd', 'h', 'c', 'o', 'mc'});
        expect(e['cat'], '庭院');
        expect(e['cat_en'], 'Courtyard');
        expect(e['w'], m2(id).wM);
        expect(e['d'], m2(id).dM);
        expect(e['h'], m2(id).hM);
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(e['n'] as String), true);
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(e['n_en'] as String), false);
        // OBJ 文本与 Dart 生成器逐字一致（models_ext.js 是生成产物）
        expect(e['o'], m2(id).objText);
      }
      // 老条目抽查（含 v0.1.36 CC0 / v0.2.2 两件；garden_tree/maple 已下线单列断言）
      for (final k in [
        'm_courtyard_fountain',
        'm_courtyard_tree',
        'm_courtyard_shrubball',
        'm_courtyard_multiball',
        'm_furn_sofa_large',
      ]) {
        expect(ext.containsKey(k), true, reason: '老条目 $k 丢了');
      }
      expect(ext.containsKey('m_garden_tree'), false);
      expect(ext.containsKey('m_courtyard_maple'), false);
    });

    test('弧形原语不改变老件几何：10 件 objText 与 models_ext 逐字一致（garden_tree/maple 已下线跳过）', () {
      // cylinderY 默认 startAngle=0 / sweep=2π 必须走老路径；任何老件（树冠球 /
      // 遮阳伞锥 / 多球斜杆）坐标变化都会让这里挂。
      final ext = readExt();
      for (final id in CourtyardModels.all.where(ext.containsKey)) {
        expect(ext.containsKey(id), true, reason: '$id 缺条目');
        expect((ext[id] as Map<String, dynamic>)['o'],
            buildCourtyardModel(id).objText,
            reason: '$id OBJ 与生成器输出不一致（弧形原语改了老行为？）');
      }
    });

    test('ModelSpec：两件进「庭院」菜单，拍照白名单命中 water', () {
      expect(ModelItems.ofCategory('庭院').length, 25);
      expect(ModelItems.all.length, 104);
      for (final id in waterIds) {
        final s = ModelItems.byId(id)!;
        expect(s.category, '庭院');
        expect(s.place, ModelPlace.floor);
        expect(s.floorKind, FurnitureKind.asset);
        expect(s.specWmm, courtyardDefaultMm[id]!.$1);
        expect(s.specDmm, courtyardDefaultMm[id]!.$2);
        expect(s.specHmm, courtyardDefaultMm[id]!.$3);
        expect(s.specText,
            '${s.specWmm}×${s.specDmm}×${s.specHmm}');
        expect(CourtyardModels.isTexModel(id), true, reason: '$id 应在拍照白名单');
        expect(CourtyardModels.texRoleOf(id), 'water');
        final en = AppI18n.t('model_$id', lang: 'en');
        expect(en.trim().isNotEmpty, true);
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(en), false,
            reason: '$id 英文名混入中文');
      }
      expect(AppI18n.t('model_${CourtyardModels.fountainWall}'), '水墙喷泉');
      expect(AppI18n.t('model_${CourtyardModels.romanBasin}'), '罗马石盆');
    });

    test('2D 剪影：92 条，两件轮廓都铺满 0..1 外包', () {
      expect(modelSilhouettes.length, 92);
      for (final id in waterIds) {
        final sil = silhouetteFor(id);
        expect(sil, isNotNull, reason: '$id 缺剪影');
        final pts = sil!.outer.expand((l) => l).toList();
        var minU = 1.0, maxU = 0.0, minV = 1.0, maxV = 0.0;
        for (var i = 0; i < pts.length; i += 2) {
          minU = math.min(minU, pts[i]);
          maxU = math.max(maxU, pts[i]);
          minV = math.min(minV, pts[i + 1]);
          maxV = math.max(maxV, pts[i + 1]);
        }
        expect(minU, lessThan(0.02), reason: '$id u min');
        expect(minV, lessThan(0.02), reason: '$id v min');
        expect(maxU, greaterThan(0.98), reason: '$id u max');
        expect(maxV, greaterThan(0.98), reason: '$id v max');
      }
    });
  });

  group('③ UI：菜单 + 拍照入口（全 UV 自动进）', () {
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

    testWidgets('庭院菜单 25 件含两件水景', (tester) async {
      await pumpEditor(tester);
      await tester.tap(find.text('模块'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('庭院'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('庭院 · 素材（25 件）'), findsOneWidget);
      expect(find.text('水墙喷泉'), findsOneWidget);
      expect(find.text('罗马石盆'), findsOneWidget);
    });

    testWidgets('两件水景面板都有拍照入口（water 白名单）+ 离地高度行',
        (tester) async {
      final (container, _) = await pumpEditor(tester);
      await tester.tap(find.text('建房'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('创建房间'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      for (final id in waterIds) {
        final plan0 = container.read(editorDocProvider).plan;
        var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
        for (final w in plan0.walls.values) {
          minX = math.min(minX, math.min(w.a.dx, w.b.dx));
          maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
          minY = math.min(minY, math.min(w.a.dy, w.b.dy));
          maxY = math.max(maxY, w.b.dy);
        }
        final roomC = Vec2((minX + maxX) / 2, (minY + maxY) / 2);
        final iid = plan0.newId('i');
        container.read(editorDocProvider.notifier).mutate((p) {
          p.items[iid] = FurnitureItem(
            id: iid,
            kind: FurnitureKind.asset,
            pos: roomC,
            modelId: id,
          );
        });
        await tester.pump();
        final cRect = tester.getRect(find.byKey(const ValueKey('cv')));
        final mW = maxX - minX + 2, mH = maxY - minY + 2;
        final ppm = math.min(cRect.width / mW, cRect.height / mH);
        final pt = Offset(
              (cRect.width - mW * ppm) / 2 - minX * ppm + roomC.dx * ppm,
              (cRect.height - mH * ppm) / 2 - minY * ppm + roomC.dy * ppm,
            ) +
            cRect.topLeft;
        await tester.tapAt(pt);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('改尺寸'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const ValueKey('courtyard_photo_camera')),
            findsOneWidget, reason: '$id 缺拍照入口');
        expect(find.byKey(const ValueKey('courtyard_photo_gallery')),
            findsOneWidget, reason: '$id 缺相册入口');
        expect(find.text('离地高度 (mm)'), findsOneWidget, reason: id);
        await tester.tap(find.text('删除该件'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
      expect(container.read(editorDocProvider).plan.items.isEmpty, true);
      expect(tester.takeException(), isNull);
    });
  });
}

CourtyardModel m2(String id) => buildCourtyardModel(id);

Set<String> _uvRolesInExt(Map<String, dynamic> e) {
  final out = <String>{};
  var cur = '';
  final obj = e['o'] as String;
  final vtCount = obj.split('\n').where((l) => l.startsWith('vt ')).length;
  if (vtCount == 0) return out;
  for (final line in obj.split('\n')) {
    if (line.startsWith('usemtl ')) {
      cur = line.substring(7).trim();
    } else if (line.startsWith('f ') && line.contains('/')) {
      out.add(cur);
    }
  }
  return out;
}
