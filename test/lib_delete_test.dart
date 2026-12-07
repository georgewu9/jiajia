// v0.2.5 第 2 轮：用户模型删除 —— store 层 remove/forget + 引用计数规则。
//
// 引用计数抽成两个可单测的函数：
//   · countLibRefsInPlans（纯函数）：跨 FloorPlan 对象统计 items[].lib 引用；
//   · countLibRefsAcrossSavedPlans（floorplan_editor.dart）：逐文件读已存户型
//     （坏文件跳过不抛、当前编辑户型不双计），删除确认框正文用它分文案。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

void main() {
  const objTri = 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n';

  LibModel mk(String id, String name, String cat) => LibModel(
        id: id,
        name: name,
        cat: cat,
        wM: 1.0,
        dM: 0.6,
        hM: 1.0,
        objText: objTri,
      );

  Future<Directory> tmp() async {
    final dir = await Directory.systemTemp.createTemp('jj_libdelete_');
    addTearDown(() => dir.delete(recursive: true));
    return dir;
  }

  /// 名为 [name]、含 [n] 个引用 [libId] 的 lib item 的户型（无其它 item）。
  FloorPlan planNamed(String name, int n, String libId) {
    final p = FloorPlan()..name = name;
    for (var i = 0; i < n; i++) {
      p.items['$name-i$i'] = FurnitureItem(
        id: '$name-i$i',
        kind: FurnitureKind.lib,
        pos: Vec2(1.0 + i, 1.0),
        lib: libId,
      );
    }
    return p;
  }

  group('store remove / forget（删除链路依赖）', () {
    test('remove：删后该 id 不在、其他条目仍在、返回删后整库', () async {
      final docs = await tmp();
      final store = LibModelsStore(root: docs);
      await store.save([mk('a', 'A', '卧室'), mk('b', 'B', '卧室'), mk('c', 'C', '厨房')]);

      final left = await store.remove('b');

      expect(left.map((m) => m.id), ['a', 'c']); // b 没了，a/c 原样
      // 落盘的也是删后整库（新实例重读）
      final reread = await LibModelsStore(root: docs).load();
      expect(reread.map((m) => m.id), ['a', 'c']);
      // 删不存在的 id → 幂等，整库不变
      expect((await store.remove('nope')).map((m) => m.id), ['a', 'c']);
    });

    test('forget：删除后 nameOf(id) 为 null（2D 标注不再显示旧名）', () async {
      final docs = await tmp();
      await LibModelsStore(root: docs).save([mk('fg1', '椅子', '卧室')]);
      expect(LibModelsStore.nameOf('fg1'), '椅子');

      await LibModelsStore(root: docs).remove('fg1');
      LibModelsStore.forget('fg1');

      expect(LibModelsStore.nameOf('fg1'), isNull);
    });
  });

  group('countLibRefsInPlans（纯函数：跨户型对象统计 items[].lib）', () {
    test('0 引用：空列表 / 无 item / lib 为 null / 别的 lib，全不计', () {
      expect(countLibRefsInPlans(const <FloorPlan>[], 'u_x'), 0);

      final noItems = FloorPlan()..name = 'p0';
      final nullLib = FloorPlan()..name = 'p1';
      nullLib.items['j1'] = FurnitureItem(
        id: 'j1',
        kind: FurnitureKind.sofa,
        pos: const Vec2(1, 1),
      ); // lib 为 null → 不计
      final other = planNamed('p2', 3, 'u_other');
      expect(countLibRefsInPlans(<FloorPlan>[noItems, nullLib, other], 'u_x'), 0);
    });

    test('1 个平面 1 个 item → 1', () {
      expect(countLibRefsInPlans([planNamed('p', 1, 'u_x')], 'u_x'), 1);
    });

    test('多个平面多个 item → 累加（同平面多引用也累加，别的 lib 不计）', () {
      final a = planNamed('a', 2, 'u_x'); // 2
      a.items['a-extra'] = FurnitureItem(
        id: 'a-extra',
        kind: FurnitureKind.lib,
        pos: const Vec2(9, 9),
        lib: 'u_x', // 同一平面第 3 条引用
      );
      final b = planNamed('b', 1, 'u_x'); // 1
      final c = planNamed('c', 2, 'u_y'); // 0
      expect(countLibRefsInPlans([a, b, c], 'u_x'), 4);
      expect(countLibRefsInPlans([a, b, c], 'u_y'), 2);
    });
  });

  group('countLibRefsAcrossSavedPlans（逐文件读已存户型，容错）', () {
    test('2 个好户型（2+1 item）+ 1 个坏文件 → 3；坏文件跳过不抛', () async {
      final docs = await tmp();
      final store = PlanStore(root: docs);
      await store.save(planNamed('P1', 2, 'u_x'));
      await store.save(planNamed('P2', 1, 'u_x'));
      final p3 = FloorPlan()..name = 'P3';
      p3.items['p3-s'] = FurnitureItem(
        id: 'p3-s',
        kind: FurnitureKind.sofa,
        pos: const Vec2(1, 3),
      );
      await store.save(p3);
      // 一个损坏的户型文件不能让整个扫描（进而删除功能）不可用
      File('${docs.path}/plans/坏.json').writeAsStringSync('{not json');

      expect(await countLibRefsAcrossSavedPlans(store, 'u_x'), 3);
      // 不相关 id → 0（不抛异常）
      expect(await countLibRefsAcrossSavedPlans(store, 'u_none'), 0);
    });

    test('当前编辑户型只计一次：同名已存文件被排除，不双计', () async {
      final docs = await tmp();
      final store = PlanStore(root: docs);
      await store.save(planNamed('P1', 1, 'u_x'));
      await store.save(planNamed('P2', 1, 'u_x'));

      // 内存里的 P1（编辑中）同样 1 条引用 → 文件里的 P1 不再重复计
      final current = planNamed('P1', 1, 'u_x');
      expect(
        await countLibRefsAcrossSavedPlans(store, 'u_x', current: current),
        2,
        reason: 'P1 按内存对象计 1 次 + P2 按文件计 1 次',
      );
      // 不给 current → P1 按文件计 1 次
      expect(await countLibRefsAcrossSavedPlans(store, 'u_x'), 2);
    });

    test('没有任何已存户型 → 0', () async {
      final docs = await tmp();
      expect(await countLibRefsAcrossSavedPlans(PlanStore(root: docs), 'u_x'), 0);
    });
  });
}
