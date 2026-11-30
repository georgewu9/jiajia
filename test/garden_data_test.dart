import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// v0.2.0 庭院 P0：数据模型 + 序列化对称 + 持久化 + 旧文件回归。
///
/// 红线：现有户型 JSON 夹具（无 `garden`/`gardenItems`）解析后**零行为变化**，
/// 且重新序列化的字节与 v0.1.51 完全一致 —— 见「旧文件回归」两组。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  FloorPlan indoorPlan() {
    final p = FloorPlan()..name = '纯室内';
    p.addRoom(at: const Vec2(0, 0), l: 4, w: 3, withDoor: true);
    return p;
  }

  /// 与设计文档 §③ 示例同为一份「带庭院」户型（mm）。
  FloorPlan courtyardPlan() {
    final p = indoorPlan()..name = '带庭院';
    p.garden = Garden(
      area: const GardenRect(xMm: -6000, yMm: 0, wMm: 12000, hMm: 8000),
      ground: GardenGround.paving,
      paths: [
        GardenPath(
          id: 'p1',
          widthMm: 600,
          pts: const [
            GardenPoint(0, 2000),
            GardenPoint(6000, 2000),
            GardenPoint(6000, 8000),
          ],
        ),
      ],
    );
    p.gardenItems['g1'] = GardenItem(
      id: 'g1',
      type: GardenItemType.tree,
      variant: GardenVariants.conifer,
      lMm: 300,
      wMm: 300,
      hMm: 4500,
      xMm: 3000,
      yMm: 4000,
      mat: GardenMaterial.photo,
      matColor: 8449858,
    );
    p.gardenItems['g2'] = GardenItem(
      id: 'g2',
      type: GardenItemType.hedge,
      variant: GardenVariants.round,
      lMm: 4000,
      wMm: 600,
      hMm: 1200,
      xMm: 2000,
      yMm: 6000,
    );
    return p;
  }

  group('庭院模型：几何约束（mm）', () {
    test('区域包含判定：边界含、整件包含更严', () {
      const a = GardenRect(xMm: 0, yMm: 0, wMm: 12000, hMm: 8000);
      expect(a.containsPoint(0, 0), isTrue);
      expect(a.containsPoint(12000, 8000), isTrue, reason: '边界算在框内');
      expect(a.containsPoint(-1, 0), isFalse);
      expect(a.containsRect(const GardenRect(xMm: 100, yMm: 100, wMm: 1000, hMm: 1000)),
          isTrue);
      expect(
          a.containsRect(
              const GardenRect(xMm: 11500, yMm: 100, wMm: 1000, hMm: 1000)),
          isFalse,
          reason: '右边缘出框');
      expect(a.areaMm2, 12000 * 8000);
    });

    test('件放置约束：中心落在区域内；步道长按折线求和', () {
      const a = GardenRect(xMm: 0, yMm: 0, wMm: 12000, hMm: 8000);
      final it = GardenItem(
          id: 'g1', type: GardenItemType.tree, xMm: 3000, yMm: 4000);
      expect(it.centerInside(a), isTrue);
      it.xMm = 20000;
      expect(it.centerInside(a), isFalse);

      final path = GardenPath(id: 'p1', widthMm: 600, pts: const [
        GardenPoint(0, 2000),
        GardenPoint(6000, 2000),
        GardenPoint(6000, 8000),
      ]);
      expect(path.lengthMm, closeTo(6000 + 6000, 1e-6));
      expect(path.widthMm, 600);
    });
  });

  group('序列化对称', () {
    test('完整庭院：写→读→再写逐字节一致，键名与设计文档 §③ 一致', () {
      final src = courtyardPlan();
      final raw = src.toJsonString();
      final back = FloorPlan.fromJsonString(raw);

      expect(back.garden, isNotNull);
      expect(back.garden!.area.xMm, -6000);
      expect(back.garden!.area.wMm, 12000);
      expect(back.garden!.ground, GardenGround.paving);
      expect(back.garden!.paths, hasLength(1));
      expect(back.garden!.paths.single.widthMm, 600);
      expect(back.garden!.paths.single.pts.map((p) => p.xMm), [0, 6000, 6000]);

      expect(back.gardenItems.keys, ['g1', 'g2']);
      final t = back.gardenItems['g1']!;
      expect(t.type, GardenItemType.tree);
      expect(t.variant, GardenVariants.conifer);
      expect(t.lMm, 300);
      expect(t.hMm, 4500);
      expect(t.xMm, 3000);
      expect(t.yMm, 4000);
      expect(t.rotDeg, 0);
      expect(t.mat, GardenMaterial.photo);
      expect(t.matColor, 8449858, reason: '只存主色，颜色值不丢');
      expect(back.gardenItems['g2']!.matColor, isNull, reason: '未取色 → 不写键');

      expect(back.toJsonString(), raw, reason: '解析后再序列化应逐字节一致');

      // 键名钉死：给 P1 viewer/编辑器用的 schema 就是这一份
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final g = j['garden'] as Map<String, dynamic>;
      expect(g.keys.toSet(), {'area', 'ground', 'paths'});
      expect((g['area'] as Map).keys.toSet(), {'x', 'y', 'w', 'h'});
      expect(g['ground'], 'paving');
      final path = (g['paths'] as List).single as Map;
      expect(path.keys.toSet(), {'id', 'w', 'pts'});
      expect(path['pts'], [
        [0, 2000],
        [6000, 2000],
        [6000, 8000],
      ], reason: 'pts = [x,y] 二元组数组（mm 整数写法）');
      final g1 = (j['gardenItems'] as List).first as Map;
      expect(g1.keys.toSet(),
          {'id', 'type', 'variant', 'l', 'w', 'h', 'x', 'y', 'rot', 'mat', 'matColor'},
          reason: '锁定#8：不落任何图像/缩略图字段');
      expect(g1['type'], 'tree');
      expect(g1['variant'], 'conifer');
      expect(g1['mat'], 'photo');
    });

    test('可选项缺省：无 variant / 无 matColor / 无 paths 时不写键', () {
      final p = FloorPlan()..name = '极简庭院';
      p.garden = Garden(area: const GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000));
      p.gardenItems['g1'] =
          GardenItem(id: 'g1', type: GardenItemType.lawn, lMm: 2000, wMm: 1500);

      final j = jsonDecode(p.toJsonString()) as Map<String, dynamic>;
      expect((j['garden'] as Map).keys.toSet(), {'area', 'ground', 'paths'});
      expect((j['garden'] as Map)['paths'], isEmpty);
      final item = (j['gardenItems'] as List).single as Map;
      expect(item.containsKey('variant'), isFalse);
      expect(item.containsKey('matColor'), isFalse);
      expect(item['mat'], 'palette');

      final back = FloorPlan.fromJsonString(p.toJsonString());
      expect(back.gardenItems['g1']!.variant, isNull);
      expect(back.gardenItems['g1']!.matColor, isNull);
      expect(back.toJsonString(), p.toJsonString());
    });
  });

  group('旧文件回归（红线：字节级零变化）', () {
    test('空户型：输出与 v0.1.51 逐字节一致（不多任何键）', () {
      final p = FloorPlan()..name = 'x';
      expect(p.toJsonString(), '{"name":"x","walls":[],"openings":[],"items":[]}');
    });

    test('纯室内户型：无 garden 键 → garden=null / 空表，房间行为不变', () {
      final src = indoorPlan();
      final raw = src.toJsonString();
      final j = jsonDecode(raw) as Map<String, dynamic>;
      expect(j.containsKey('garden'), isFalse);
      expect(j.containsKey('gardenItems'), isFalse);

      final back = FloorPlan.fromJsonString(raw);
      expect(back.garden, isNull);
      expect(back.gardenItems, isEmpty);
      expect(back.walls.length, 4);
      expect(back.items, isEmpty);
      expect(back.roomLoops(), hasLength(1), reason: '房间闭合不受影响');
      expect(back.toJsonString(), raw, reason: '重序列化字节不变');
    });

    test('真实事故夹具 plan_tail_corrupt.json：garden=null，重序列化与干净头部逐字节一致',
        () {
      final f = File('test/testdata/plan_tail_corrupt.json');
      expect(f.existsSync(), isTrue, reason: '夹具缺失');
      final text = f.readAsStringSync();

      var dropped = 0;
      final plan = FloorPlan.fromJsonString(text, onRepaired: (n) => dropped = n);
      final head = text.substring(0, text.length - dropped);
      expect(head.length, 8291, reason: '截断点仍是首个顶层值闭合处');

      expect(plan.garden, isNull);
      expect(plan.gardenItems, isEmpty);
      expect(plan.walls, hasLength(32));
      expect(plan.items, hasLength(35));
      // 字节级：v0.2.0 的序列化器对旧数据必须输出同一串字节
      expect(plan.toJsonString(), head);
      expect(utf8.encode(plan.toJsonString()).length,
          utf8.encode(head).length);
      expect((jsonDecode(head) as Map).containsKey('garden'), isFalse);
    });
  });

  group('向前兼容 / 宽容解析', () {
    test('未知键宽容：顶层 / garden / 件内未知键被忽略，已知字段照常', () {
      final src = courtyardPlan().toJsonString();
      final j = jsonDecode(src) as Map<String, dynamic>;
      j['schemaVersion'] = 2; // 未来顶层键
      (j['garden'] as Map<String, dynamic>)['shader'] = 'water'; // 未来庭院键
      ((j['gardenItems'] as List).first as Map<String, dynamic>)['lod'] = 3;

      final back = FloorPlan.fromJsonString(jsonEncode(j));
      expect(back.garden!.ground, GardenGround.paving);
      expect(back.gardenItems, hasLength(2));
      expect(jsonEncode(back.toJson()), src,
          reason: '未知键不参与模型 → 重序列化回到原字节（不抛、不崩）');
    });

    test('未来版本新 type：跳过该件，其余件与室内不受影响', () {
      final j = jsonDecode(courtyardPlan().toJsonString()) as Map<String, dynamic>;
      (j['gardenItems'] as List)
          .add({'id': 'g3', 'type': 'pond', 'x': 0, 'y': 0});
      final back = FloorPlan.fromJsonString(jsonEncode(j));
      expect(back.gardenItems.keys.toSet(), {'g1', 'g2'});
      expect(back.gardenItems.containsKey('g3'), isFalse);
      expect(back.walls, hasLength(4));
    });

    test('未知 variant 原样保留；未知 ground 降级 lawn（不崩）', () {
      final j = jsonDecode(courtyardPlan().toJsonString()) as Map<String, dynamic>;
      ((j['gardenItems'] as List).first as Map)['variant'] = 'spiral';
      (j['garden'] as Map)['ground'] = 'mix'; // P2 的混铺，P1 不认识

      final back = FloorPlan.fromJsonString(jsonEncode(j));
      expect(back.gardenItems['g1']!.variant, 'spiral',
          reason: 'P2 换自动分类时不丢用户选的形态');
      expect(back.garden!.ground, GardenGround.lawn);
      final out = jsonDecode(back.toJsonString()) as Map<String, dynamic>;
      expect((out['gardenItems'] as List).first['variant'], 'spiral');
      expect(GardenVariants.isKnown(GardenItemType.tree, 'spiral'), isFalse);
      expect(GardenVariants.isKnown(GardenItemType.tree, GardenVariants.conifer),
          isTrue);
    });

    test('坏 garden 块：丢庭院、室内照常打开（一条脏数据不毁整份户型）', () {
      for (final bad in <Object?>[
        'oops',
        null,
        42,
        <String, dynamic>{
          'area': {'x': 0, 'y': 0, 'w': 1000}
        }, // 缺 h
        <String, dynamic>{
          'area': {'x': 0, 'y': 0, 'w': 0, 'h': 8000}
        }, // 非正宽
      ]) {
        final j = jsonDecode(indoorPlan().toJsonString()) as Map<String, dynamic>;
        j['garden'] = bad;
        final back = FloorPlan.fromJsonString(jsonEncode(j));
        expect(back.garden, isNull, reason: '坏块 $bad → 视为无庭院');
        expect(back.walls, hasLength(4), reason: '室内必须照常');
      }
    });

    test('坏 paths / 坏件条目：逐条跳过，其余保留', () {
      final j = jsonDecode(courtyardPlan().toJsonString()) as Map<String, dynamic>;
      final paths = (j['garden'] as Map)['paths'] as List;
      paths.add({
        'id': 'p2',
        'w': 600,
        'pts': [
          [0, 0]
        ]
      }); // 顶点不足 2
      paths.add({
        'w': 600,
        'pts': [
          [0, 0],
          [10, 10]
        ]
      }); // 缺 id
      final items = j['gardenItems'] as List;
      items.add({'type': 'tree'}); // 缺 id
      items.add({'id': 'g4', 'type': 'tree', 'x': 'oops', 'y': 100}); // x 类型错

      final back = FloorPlan.fromJsonString(jsonEncode(j));
      expect(back.garden!.paths, hasLength(1));
      expect(back.gardenItems.keys.toSet(), {'g1', 'g2', 'g4'});
      expect(back.gardenItems['g4']!.xMm, 0, reason: '坏数值取默认 0');
      expect(back.gardenItems['g4']!.yMm, 100);
    });
  });

  group('持久化', () {
    test('PlanStore 落盘 → 读回：庭院/步道/件完整（文件级 round-trip）', () async {
      final dir = await Directory.systemTemp.createTemp('jj_garden_store_');
      addTearDown(() => dir.delete(recursive: true));

      final store = PlanStore(root: dir);
      final src = courtyardPlan();
      final path = await store.save(src);
      expect(path, endsWith('带庭院.json'));

      final back = await store.load('带庭院');
      expect(back, isNotNull);
      expect(back!.garden!.ground, GardenGround.paving);
      expect(back.garden!.paths.single.pts[1].xMm, 6000);
      expect(back.gardenItems['g1']!.matColor, 8449858);
      expect(back.gardenItems['g2']!.variant, GardenVariants.round);

      // 落盘内容 = 内存序列化结果（持久化层不二次加工）
      expect(File(path).readAsStringSync(), src.toJsonString());

      // 列表页扫描不因庭院崩，且名字正确
      final names = (await store.list()).map((e) => e.name).toList();
      expect(names, contains('带庭院'));
    });

    test('id 序列：解析回来的庭院件不撞号（g7 → 新 id g8）', () {
      final p = FloorPlan();
      p.gardenItems['g7'] =
          GardenItem(id: 'g7', type: GardenItemType.flowerBed, lMm: 500, wMm: 300);
      final back = FloorPlan.fromJsonString(p.toJsonString());
      expect(back.newId('g'), 'g8');
    });
  });
}
