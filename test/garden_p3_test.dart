import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_geometry.dart';
import 'package:jiajia/features/floorplan/domain/garden_mesh_builder.dart';
import 'package:jiajia/features/floorplan/domain/garden_presets.dart';
import 'package:jiajia/features/floorplan/domain/photo_analyzer.dart';
import 'package:jiajia/features/floorplan/presentation/garden_editor_page.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';
import 'package:jiajia/features/viewer3d/viewer3d_page.dart';

/// v0.2.0 P3：3D 点选/移动/删除 + 三新类型 + 混铺 + 拍照取消静默。
///
/// 分工（与 P0/P1/P2 同一套路）：
///  · 数据/几何口径 = 纯函数，本文件直接断言；
///  · JS 侧接线 = 静态断言 + node 实跑 parseOBJ（3 份 payload）；
///  · Dart bridge = FloorPlan.moveGardenItemInArea + 3D 页删除浮层；
///  · UI = widget 测试（混铺绘制链路 / 取消静默 / 360 宽 EN 不溢出）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final js = File('assets/web/viewer.js').readAsStringSync();

  /// node 是否可用（本机 CI 装了 node 才跑「实跑 parseOBJ」用例；
  /// 没装 → skip，不把环境差异变成红灯）。
  bool hasNode() {
    try {
      return Process.runSync('node', ['-v']).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// 一份带庭院（4m×3m）+ 三新类型件的户型。
  FloorPlan seedPlan() {
    final p = FloorPlan()..name = 'P3';
    p.garden = Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
    p.gardenItems['g1'] = GardenItem(
      id: 'g1',
      type: GardenItemType.water,
      lMm: 2000,
      wMm: 1500,
      hMm: 300,
      xMm: 1200,
      yMm: 1000,
    );
    p.gardenItems['g2'] = GardenItem(
      id: 'g2',
      type: GardenItemType.pavilion,
      lMm: 3000,
      wMm: 3000,
      hMm: 3500,
      xMm: 2000,
      yMm: 1500,
    );
    p.gardenItems['g3'] = GardenItem(
      id: 'g3',
      type: GardenItemType.fireplace,
      lMm: 1000,
      wMm: 500,
      hMm: 1000,
      xMm: 3200,
      yMm: 2400,
    );
    return p;
  }

  // ---------------------------------------------------------------------------
  // ① 数据：新类型 / 老版本跳过 / 混铺序列化
  // ---------------------------------------------------------------------------
  group('P3 数据：三新类型', () {
    test('water/pavilion/fireplace parse 与 LWH 往返', () {
      for (final (name, t) in [
        ('water', GardenItemType.water),
        ('pavilion', GardenItemType.pavilion),
        ('fireplace', GardenItemType.fireplace),
      ]) {
        expect(GardenItemType.parse(name), t);
        final it = GardenItem.tryParse({
          'id': 'x1',
          'type': name,
          'l': 2000,
          'w': 1500,
          'h': 300,
          'x': 800,
          'y': 900,
          'rot': 0,
          'mat': 'palette',
        });
        expect(it, isNotNull, reason: '$name 应可解析');
        expect(it!.type, t);
        // 序列化再解析：类型/尺寸/mm 坐标不变
        final back = GardenItem.tryParse(it.toJson())!;
        expect(back.type, t);
        expect((back.lMm, back.wMm, back.hMm), (it.lMm, it.wMm, it.hMm));
        expect((back.xMm, back.yMm), (it.xMm, it.yMm));
      }
    });

    test('老版本行为：未知类型 → null 跳过该件（不崩、不猜几何）', () {
      // P2 及更早版本的 enum 里没有 water/pavilion/fireplace：
      // 同一份 tryParse 逻辑下这些名字必须解析成 null（调用方 continue）。
      for (final unknown in ['greenhouse', 'water2', 'WATER', '']) {
        expect(GardenItemType.parse(unknown), isNull, reason: unknown);
      }
      final plan = FloorPlan.fromJsonString(jsonEncode({
        'name': '旧版读新文件',
        'walls': <dynamic>[],
        'openings': <dynamic>[],
        'items': <dynamic>[],
        'garden': {
          'area': {'x': 0, 'y': 0, 'w': 4000, 'h': 3000},
          'ground': 'lawn',
          'paths': <dynamic>[],
        },
        'gardenItems': [
          {'id': 'g1', 'type': 'water', 'l': 2000, 'w': 1500, 'h': 300},
          {'id': 'g9', 'type': 'greenhouse', 'l': 1000, 'w': 1000, 'h': 2000},
        ],
      }));
      expect(plan.gardenItems.length, 1, reason: '未知类型件应被跳过');
      expect(plan.gardenItems['g1']!.type, GardenItemType.water);
      // 室内部分不受影响
      expect(plan.walls, isEmpty);
    });

    test('三型默认尺寸 / 色板 4 色 / 主色 role（2D presets 单一事实源）', () {
      expect(gardenDefaultDims(GardenItemType.water),
          (lMm: 2000.0, wMm: 1500.0, hMm: 300.0));
      expect(gardenDefaultDims(GardenItemType.pavilion),
          (lMm: 3000.0, wMm: 3000.0, hMm: 3500.0));
      expect(gardenDefaultDims(GardenItemType.fireplace),
          (lMm: 1000.0, wMm: 500.0, hMm: 1000.0));
      for (final t in [
        GardenItemType.water,
        GardenItemType.pavilion,
        GardenItemType.fireplace
      ]) {
        expect(gardenPaletteOf(t).length, 4);
        expect((gardenPaletteOf(t).first >> 24) & 0xFF, 0xFF);
        expect(gardenFallbackColor(t), gardenPaletteOf(t).first);
        final mesh = buildGardenMesh(type: t);
        expect(mesh.primaryRole, isNotEmpty);
        expect(mesh.roleColors[mesh.primaryRole], gardenPaletteOf(t).first,
            reason: '${t.name} 主色 role 必须 = 色板首色（matColor 只染这一档）');
      }
    });
  });

  group('P3 数据：混铺 areas', () {
    test('有数据才写键：无 areas 的庭院输出不含 areas，字节级可回环', () {
      final p = FloorPlan()..name = '无混铺';
      p.addRoom(at: const Vec2(0, 0), l: 4, w: 3);
      p.garden = Garden(
        area: const GardenRect(xMm: -6000, yMm: 0, wMm: 12000, hMm: 8000),
        ground: GardenGround.paving,
        paths: [
          GardenPath(id: 'p1', widthMm: 600, pts: const [
            GardenPoint(0, 0),
            GardenPoint(3000, 0),
          ]),
        ],
      );
      final s1 = p.toJsonString();
      expect(s1.contains('"areas"'), false, reason: '空 areas 不得写键（P0 铁律）');
      final again = FloorPlan.fromJsonString(s1).toJsonString();
      expect(again, s1, reason: '无混铺庭院必须字节级回环');
    });

    test('混铺序列化：扁平 {x,y,w,h,ground} + 顺序保留 + 回环', () {
      final p = FloorPlan()..name = '混铺';
      p.garden = Garden(
        area: const GardenRect(xMm: 0, yMm: 0, wMm: 8000, hMm: 6000),
        areas: [
          GardenArea(
            rect: const GardenRect(xMm: 1000, yMm: 1000, wMm: 3000, hMm: 2000),
            ground: GardenGround.paving,
          ),
          GardenArea(
            rect: const GardenRect(xMm: 4000, yMm: 1000, wMm: 2000, hMm: 2000),
            ground: GardenGround.lawn,
          ),
        ],
      );
      final j = p.toJson()['garden'] as Map<String, dynamic>;
      final areas = j['areas'] as List<dynamic>;
      expect(areas.length, 2);
      final a0 = areas[0] as Map<String, dynamic>;
      expect(a0.keys.toSet(), {'x', 'y', 'w', 'h', 'ground'},
          reason: '子区域必须是扁平矩形键（与主 area 同口径）');
      expect(a0['ground'], 'paving');
      expect((areas[1] as Map)['ground'], 'lawn', reason: '顺序 = 绘制顺序，必须保留');

      final back = FloorPlan.fromJsonString(p.toJsonString()).garden!;
      expect(back.areas.length, 2);
      expect(back.areas[0].ground, GardenGround.paving);
      expect(back.areas[0].rect.xMm, 1000);
      expect(back.areas[1].rect.xMm, 4000);
    });

    test('宽容解析：坏块跳过 / 未知 ground 降级 lawn / 非列表忽略', () {
      final g = Garden.tryParse({
        'area': {'x': 0, 'y': 0, 'w': 8000, 'h': 6000},
        'ground': 'lawn',
        'areas': [
          {'x': 0, 'y': 0, 'w': 1000, 'h': 1000, 'ground': 'paving'},
          {'x': 0, 'w': 1000, 'h': 1000}, // 缺 y → 丢
          {'x': 0, 'y': 0, 'w': 0, 'h': 1000}, // 零尺寸 → 丢
          'not-a-map', // 非对象 → 丢
          {'x': 0, 'y': 0, 'w': 500, 'h': 500, 'ground': 'lava'}, // 未知 → lawn
          {'x': 0, 'y': 0, 'w': 500, 'h': 500}, // 缺 ground → lawn
        ],
      })!;
      expect(g.areas.length, 3);
      expect(g.areas[0].ground, GardenGround.paving);
      expect(g.areas[1].ground, GardenGround.lawn);
      expect(g.areas[2].ground, GardenGround.lawn);

      final noList = Garden.tryParse({
        'area': {'x': 0, 'y': 0, 'w': 1000, 'h': 1000},
        'areas': 'oops',
      })!;
      expect(noList.areas, isEmpty);
    });

    test('GardenGround 未知值降级 lawn（主 ground 与子 ground 同口径）', () {
      expect(GardenGround.parse('lava'), GardenGround.lawn);
      expect(GardenGround.parse(null), GardenGround.lawn);
      final g = Garden.tryParse({
        'area': {'x': 0, 'y': 0, 'w': 1000, 'h': 1000},
        'ground': 'gravel',
      })!;
      expect(g.ground, GardenGround.lawn);
    });
  });

  group('P3 数据：3D 拖拽回写（Dart 侧最后一道夹）', () {
    test('moveGardenItemInArea 夹进主区域（旋转件按 AABB）', () {
      final p = seedPlan();
      // 拖到很远（右上角外）→ 夹回区域内
      expect(p.moveGardenItemInArea('g3', 99999, -500), isTrue);
      final moved = p.gardenItems['g3']!;
      expect(gardenItemFitsArea(moved, p.garden!.area), isTrue,
          reason: '回写后整件必须仍在主区域内');
      // 树 45° 旋转时按 AABB 夹（比中心夹更严）
      p.gardenItems['g4'] = GardenItem(
        id: 'g4',
        type: GardenItemType.tree,
        variant: GardenVariants.broad,
        lMm: 1200,
        wMm: 600,
        hMm: 2500,
        xMm: 2000,
        yMm: 1500,
        rotDeg: 45,
      );
      p.moveGardenItemInArea('g4', 0, 0);
      final g4 = p.gardenItems['g4']!;
      expect(gardenItemFitsArea(g4, p.garden!.area), isTrue);
      expect(g4.xMm, greaterThan(0), reason: '不能贴到 x=0（旋转后半个 AABB 出界）');
    });

    test('未知 id / 无庭院 → false，不写坏数据', () {
      final p = seedPlan();
      expect(p.moveGardenItemInArea('nope', 100, 100), isFalse);
      final empty = FloorPlan();
      expect(empty.moveGardenItemInArea('g1', 0, 0), isFalse);
      // 区域比件还小 → false（不落半件）
      final small = FloorPlan()
        ..garden = Garden(
            area: const GardenRect(xMm: 0, yMm: 0, wMm: 300, hMm: 300));
      small.gardenItems['g'] = GardenItem(
          id: 'g', type: GardenItemType.water, lMm: 2000, wMm: 1500, hMm: 300);
      expect(small.moveGardenItemInArea('g', 150, 150), isFalse);
      expect(small.gardenItems['g']!.xMm, 0, reason: '失败时保持原值');
    });

    test('clampGardenItemCenter 纯函数：区域内不动 / 区域外夹回', () {
      const area = GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000);
      final it = GardenItem(
          id: 'a', type: GardenItemType.fireplace, lMm: 1000, wMm: 500, hMm: 1000);
      final same = clampGardenItemCenter(it.movedTo(2000, 1500), area);
      expect((same.xMm, same.yMm), (2000.0, 1500.0));
      final clamped = clampGardenItemCenter(it.movedTo(-100, 99999), area);
      expect(clamped.xMm, 500, reason: '半个长 = 500 是最左合法中心');
      expect(clamped.yMm, 2750, reason: '半个宽 = 250 → 最下合法中心 2750');
    });
  });

  // ---------------------------------------------------------------------------
  // ② 低模：顶点预算 + schema + node 实跑 parseOBJ
  // ---------------------------------------------------------------------------
  group('P3 低模', () {
    test('三新型顶点 <800、schema 对齐、mc 覆盖 OBJ 材质', () {
      final rows = <String>[];
      for (final t in [
        GardenItemType.water,
        GardenItemType.pavilion,
        GardenItemType.fireplace
      ]) {
        final m = buildGardenMesh(type: t);
        rows.add('${t.name} verts=${m.vertexCount} tris=${m.triangleCount}');
        expect(m.vertexCount, lessThan(800));
        expect(m.triangleCount, greaterThan(0));
        final j = m.toJson();
        expect(j.keys.toSet(),
            {'n', 'n_en', 'cat', 'cat_en', 'w', 'd', 'h', 'c', 'o', 'mc'});
        expect(j['n'], isNotEmpty);
        expect(j['n_en'], isNotEmpty);
        expect(j['cat'], '庭院');
        expect(j['cat_en'], 'Courtyard');
        expect((j['c'] as int) & 0xFF000000, 0);
        final mc = (j['mc'] as Map).cast<String, dynamic>();
        final mats = RegExp(r'^usemtl (\S+)$', multiLine: true)
            .allMatches(j['o'] as String)
            .map((e) => e.group(1)!)
            .toSet();
        expect(mats.difference(mc.keys.toSet()), isEmpty);
        // 几何必须落在声明尺寸盒内（±6cm：池沿/出檐/炉台的造型余量）
        var maxX = -1e9, minX = 1e9, maxY = -1e9, maxZ = -1e9, minZ = 1e9;
        for (var i = 0; i < m.positions.length; i += 3) {
          maxX = maxX > m.positions[i] ? maxX : m.positions[i];
          minX = minX < m.positions[i] ? minX : m.positions[i];
          maxY = maxY > m.positions[i + 1] ? maxY : m.positions[i + 1];
          maxZ = maxZ > m.positions[i + 2] ? maxZ : m.positions[i + 2];
          minZ = minZ < m.positions[i + 2] ? minZ : m.positions[i + 2];
        }
        expect(maxX - minX, closeTo(m.lM, m.lM * 0.06 + 0.02),
            reason: '${t.name} 长向');
        expect(maxZ - minZ, closeTo(m.wM, m.wM * 0.06 + 0.02),
            reason: '${t.name} 宽向');
        expect(maxY, closeTo(m.hM, 0.06), reason: '${t.name} 顶到声明高度');
        expect(minZ, lessThanOrEqualTo(0.02), reason: '落地');
      }
      // ignore: avoid_print
      print('[P3 mesh] ${rows.join(' | ')}');
    });

    test('node 实跑 viewer.js parseOBJ 吃 3 份 payload', () {
      final start = js.indexOf('function parseOBJ(txt) {');
      final end = js.indexOf('// v0.1.32：mc 里的颜色');
      expect(start > 0 && end > start, true, reason: 'viewer.js 结构变了，取不到 parseOBJ');
      final fn = js.substring(start, end);

      final payload = gardenMeshPayload([
        GardenItem(id: 'w', type: GardenItemType.water, lMm: 2000, wMm: 1500, hMm: 300),
        GardenItem(
            id: 'p', type: GardenItemType.pavilion, lMm: 3000, wMm: 3000, hMm: 3500),
        GardenItem(
            id: 'f', type: GardenItemType.fireplace, lMm: 1000, wMm: 500, hMm: 1000),
      ]);
      expect(payload.length, 3);

      final dir = Directory.systemTemp.createTempSync('jj_garden_p3_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final payloadFile = File('${dir.path}/payload.json')
        ..writeAsStringSync(jsonEncode(payload));
      final script = File('${dir.path}/check.js')
        ..writeAsStringSync('''
const fs = require('fs');
$fn
const p = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const out = {};
Object.keys(p).forEach(function (k) {
  const r = parseOBJ(p[k].o);
  out[k] = {
    verts: r.verts.length,
    mats: r.mats,
    groups: Object.keys(r.groups),
    schema: Object.keys(p[k]).sort()
  };
});
console.log(JSON.stringify(out));
''');
      final res = Process.runSync('node', [script.path, payloadFile.path]);
      expect(res.exitCode, 0, reason: 'node 执行失败: ${res.stderr}');
      final out = jsonDecode(res.stdout as String) as Map<String, dynamic>;
      expect(out.length, 3);
      for (final e in payload.entries) {
        final r = out[e.key] as Map<String, dynamic>;
        final def = e.value as Map<String, dynamic>;
        expect(r['verts'], greaterThan(0));
        expect(r['mats'], isNotEmpty);
        expect((r['groups'] as List).toSet(), (r['mats'] as List).toSet());
        expect(r['schema'], def.keys.toList()..sort(),
            reason: 'JS 拿到的条目 key 集必须与 Dart 一致');
        // v 行数 == parseOBJ 顶点数（没有重复/丢行）
        final vLines =
            RegExp(r'^v ', multiLine: true).allMatches(def['o'] as String).length;
        expect(r['verts'], vLines, reason: '${e.key} 顶点行数对不上');
      }
    },
        skip: hasNode() ? false : 'node 不可用（本机 CI 未装 node）');
  });

  // ---------------------------------------------------------------------------
  // ③ viewer.js 接线（选择/移动/删除 + 混铺 z 阶梯）
  // ---------------------------------------------------------------------------
  group('P3 viewer.js 接线', () {
    test('选择/拖动事件接线：raycast + 高亮 + 100mm 吸附 + 主区域夹', () {
      expect(js.contains('function gardenPickRay(clientX, clientY)'), true);
      expect(js.contains('function gardenOnPointerDown(e)'), true);
      expect(js.contains('function gardenOnPointerMove(e)'), true);
      expect(js.contains('function gardenOnPointerUp(e)'), true);
      expect(js.contains("addEventListener('pointerdown'"), true);
      expect(js.contains('GARDEN_SEL_TINT = 0x00a88f'), true,
          reason: '高亮必须是强调色 #00A88F');
      expect(js.contains('emissiveIntensity = 0.45'), true);
      expect(js.contains('GARDEN_SNAP_MM = 100'), true);
      expect(js.contains('Math.round(xMm / GARDEN_SNAP_MM)'), true);
      expect(js.contains('function gardenClampCenter(i, xMm, yMm)'), true);
      expect(js.contains("type: 'gardenMoved'"), true);
      expect(js.contains("type: 'gardenSelected'"), true);
      expect(js.contains("type: 'gardenDeselected'"), true);
      // 第一视角不抢转向手势
      expect(js.contains("if (mode === 'first') return false;"), true);
      // 命中只算 mesh（EdgesGeometry 线框会误抢）
      expect(js.contains('rc.params.Line.threshold = 0'), true);
    });

    test('三新类型 3D 色板 GCOL 保持比 2D 暗一档 + 主色 role 齐', () {
      expect(js.contains('water: 0x3f7f9a'), true);
      expect(js.contains('pavilion: 0x7d7a72'), true);
      expect(js.contains('fireplace: 0x9a9a94'), true);
      expect(js.contains("water: 'water', pavilion: 'roof', fireplace: 'body'"),
          true);
      // 2D 值不能被「同步」进 JS
      expect(js.contains('water: 0x3f8fb0'), false,
          reason: 'GCOL 是刻意暗一档的副本，别拿 2D 值覆盖');
    });

    test('混铺子 rect：z 阶梯 0.002m + 顺序绘制 + 未知地面降级', () {
      expect(js.contains('0.012 + 0.002 * (idx + 1)'), true,
          reason: '子区域必须逐块抬 2mm 防 z-fighting');
      expect(js.contains('(g.areas || []).forEach'), true);
      expect(js.contains("sub: true"), true);
      // ground 判定沿用 gardenGroundMat（未知值 → lawn 分支）
      expect(js.contains('function gardenGroundMat(ground)'), true);
    });
  });

  // ---------------------------------------------------------------------------
  // ④ Dart bridge：viewer3d_page 事件 + 删除浮层
  // ---------------------------------------------------------------------------
  group('P3 Dart bridge', () {
    test('viewer3d_page 接四类消息 + 删除浮层键', () {
      final src = File('lib/features/viewer3d/viewer3d_page.dart')
          .readAsStringSync();
      for (final k in [
        "case 'gardenSelected'",
        "case 'gardenDeselected'",
        "case 'gardenMoved'",
        "case 'gardenDelete'",
        'moveGardenItemInArea',
        "ValueKey('garden_3d_delete')",
      ]) {
        expect(src.contains(k), true, reason: '缺 $k');
      }
      // 删除入口不进顶栏：必须在 body Stack 内（浮层）
      expect(src.contains('bottom: compact ? 46 : 56'), true);
    });

    testWidgets('选中庭院件 → 浮层出现 → 删除写回文档并消失', (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(editorDocProvider.notifier).mutate((p) {
        p.garden =
            Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
        p.gardenItems['g1'] = GardenItem(
            id: 'g1', type: GardenItemType.water, lMm: 2000, wMm: 1500, hMm: 300);
      }, record: false);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Viewer3dPage()),
        ),
      );
      await tester.pump();

      // 没有 WebView 平台实现：页面降级为占位；删除浮层不出现
      expect(find.byKey(const ValueKey('garden_3d_delete')), findsNothing);

      final state = tester.state(find.byType(Viewer3dPage)) as dynamic;
      state.debugSelectGarden('g1', type: 'water');
      await tester.pump();
      expect(find.byKey(const ValueKey('garden_3d_delete')), findsOneWidget);
      expect(find.text('水景'), findsOneWidget, reason: '浮层显示类型名');

      await tester.tap(find.byKey(const ValueKey('garden_3d_delete')));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.gardenItems, isEmpty,
          reason: '删除必须写回同一份文档');
      expect(find.byKey(const ValueKey('garden_3d_delete')), findsNothing);

      // 撤销栈不崩（注：EditorDoc.mutate 在改后再快照，撤销恢复的是「改后」
      // 状态——既有语义，P3 不在这里改它）
      container.read(editorDocProvider.notifier).undo();
      expect(container.read(editorDocProvider).plan.garden, isNotNull);
    });
  });

  // ---------------------------------------------------------------------------
  // ⑤ UI：新增类型 chips / 混铺绘制 / 拍照取消静默 / 360 EN
  // ---------------------------------------------------------------------------
  group('P3 庭院页 UI', () {
    Future<ProviderContainer> pumpGarden(
      WidgetTester tester, {
      Size size = const Size(800, 1200),
      void Function(FloorPlan)? seed,
      Future<PhotoColor?> Function()? photoPick,
    }) async {
      tester.view.physicalSize = size;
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
          child: MaterialApp(home: GardenEditorPage(photoPick: photoPick)),
        ),
      );
      await tester.pump();
      await tester.pump();
      return container;
    }

    testWidgets('添加物品面板出现 7 个类型 chips（手动 chips，无 ML）', (tester) async {
      final container = await pumpGarden(tester, seed: (p) {
        p.garden =
            Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 6000, hMm: 5000));
      });
      expect(container.read(editorDocProvider).plan.garden, isNotNull);
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();
      for (final label in ['草坪', '绿篱', '树', '花境', '水景', '茶亭', '壁炉']) {
        expect(find.widgetWithText(ChoiceChip, label), findsWidgets,
            reason: '缺类型 chip: $label');
      }
      // 选水景 → 默认尺寸进输入框
      await tester.tap(find.widgetWithText(ChoiceChip, '水景'));
      await tester.pump();
      expect(find.widgetWithText(TextField, '长 (mm)'), findsOneWidget);
      expect(find.text('2000'), findsOneWidget, reason: '水景默认长 2000mm');
      expect(find.text('1500'), findsOneWidget);
    });

    testWidgets('混铺：拖出子区域（默认铺装）→ 选中改草坪 → 删除', (tester) async {
      final container = await pumpGarden(tester, seed: (p) {
        p.garden =
            Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
      });
      await tester.tap(find.byKey(const ValueKey('garden_sub_toggle')));
      await tester.pump();
      final cv = find.byKey(const ValueKey('garden_cv'));
      final c = tester.getCenter(cv);
      await tester.dragFrom(c - const Offset(60, 40), const Offset(160, 100));
      await tester.pump();

      final g = container.read(editorDocProvider).plan.garden!;
      expect(g.areas.length, 1, reason: '子区域应写入 garden.areas');
      expect(g.areas.first.ground, GardenGround.paving, reason: '子区域默认铺装');
      expect(g.area.containsRect(g.areas.first.rect), isTrue,
          reason: '子区域必须整块在主区域内');

      // 点中子块 → 改成草坪
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('garden_sub_delete')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('garden_sub_ground_lawn')));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden!.areas.first.ground,
          GardenGround.lawn);

      await tester.tap(find.byKey(const ValueKey('garden_sub_delete')));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden!.areas, isEmpty);
    });

    testWidgets('子区域拖到主区域外 → 不写入 + 告警', (tester) async {
      final container = await pumpGarden(tester, seed: (p) {
        p.garden =
            Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
      });
      await tester.tap(find.byKey(const ValueKey('garden_sub_toggle')));
      await tester.pump();
      final cv = find.byKey(const ValueKey('garden_cv'));
      final r = tester.getRect(cv);
      // 从区域右上角附近往外拖（超出主区域右边）
      await tester.dragFrom(r.center + const Offset(150, -80),
          const Offset(260, 120));
      await tester.pump();
      expect(container.read(editorDocProvider).plan.garden!.areas, isEmpty,
          reason: '越界子区域必须拒绝');
      expect(find.text('子区域必须完整落在主区域内'), findsWidgets);
    });

    testWidgets('拍照取消（null）→ 静默：不亮红字、不改色、无 toast', (tester) async {
      final container = await pumpGarden(
        tester,
        // 面板现在有 7 个类型 chips，竖屏 1200 高时底部按钮可能落在视口外
        size: const Size(800, 1600),
        seed: (p) {
          p.garden =
              Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
        },
        photoPick: () async => null,
      );
      await tester.tap(find.widgetWithText(ActionChip, '物品'));
      await tester.pump();
      await tester.tap(find.text('添加物品'));
      await tester.pumpAndSettle();
      final before = find.byKey(const ValueKey('garden_photo_pick'));
      expect(before, findsOneWidget);
      await tester.tap(before);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('garden_photo_failed')), findsNothing,
          reason: '取消不是失败，不能亮红字');
      expect(find.byType(SnackBar), findsNothing, reason: '取消不加 toast 噪音');
      expect(find.textContaining('已从照片取色'), findsNothing);

      await tester.tap(find.text('放入庭院'));
      await tester.pumpAndSettle();
      final added = container.read(editorDocProvider).plan.gardenItems.values.first;
      expect(added.mat, GardenMaterial.palette, reason: '取消后保持色板语义');
      expect(added.matColor, gardenFallbackColor(added.type));
    });

    testWidgets('360 宽 EN：庭院页 + 添加面板 + 混铺 chip 不溢出', (tester) async {
      AppI18n.lang = AppI18n.en;
      addTearDown(() => AppI18n.lang = AppI18n.zh);
      await pumpGarden(
        tester,
        size: const Size(360, 1200),
        seed: (p) {
          p.garden =
              Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
        },
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.widgetWithText(ActionChip, 'Items'));
      await tester.pump();
      await tester.tap(find.text('Add item'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '7 个 EN chips 在 360 宽不得溢出');
      for (final label in [
        'Water feature',
        'Tea pavilion',
        'Fireplace',
      ]) {
        expect(find.widgetWithText(ChoiceChip, label), findsWidgets);
      }
    });
  });

  // ---------------------------------------------------------------------------
  // ⑥ i18n：新键 zh/en 双写（布局另由 i18n_test 整文件覆盖）
  // ---------------------------------------------------------------------------
  group('P3 i18n', () {
    setUp(() => AppI18n.lang = AppI18n.zh);
    tearDown(() => AppI18n.lang = AppI18n.zh);

    test('新增键 zh/en 对称、英文无中文、占位符一致', () {
      const keys = [
        'garden_item_water',
        'garden_item_pavilion',
        'garden_item_fireplace',
        'garden_sub_area',
        'garden_sub_hint',
        'garden_sub_outside',
        'garden_sub_added',
        'garden_sub_deleted',
        'garden_sub_delete',
      ];
      final cjk = RegExp(r'[\u4e00-\u9fff]');
      for (final k in keys) {
        final zh = t(k);
        AppI18n.lang = AppI18n.en;
        final en = t(k);
        AppI18n.lang = AppI18n.zh;
        expect(zh, isNot(k), reason: 'zh 缺词: $k');
        expect(en, isNot(k), reason: 'en 缺词: $k');
        expect(cjk.hasMatch(zh), true, reason: 'zh[$k] 应为中文');
        expect(cjk.hasMatch(en), false, reason: 'en[$k] 混入中文: $en');
      }
      // 带占位符的键两语一致
      AppI18n.lang = AppI18n.en;
      expect(t('garden_sub_count', args: [2]), '2 sub-area(s)');
      expect(t('garden_item_water'), 'Water feature');
      expect(t('garden_item_pavilion'), 'Tea pavilion');
      expect(t('garden_item_fireplace'), 'Fireplace');
    });
  });
}
