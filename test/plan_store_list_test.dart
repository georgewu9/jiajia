// v0.2.6：PlanStore.list() 逐文件容错 —— 一个坏户型文件不能让整个列表消失。
//
// 旧实现：整个 for 循环包在一个 try 里，坏文件 jsonDecode 抛异常 → 外层 catch
// 吞掉 → 坏文件之后的户型全部不显示（用户「我的户型」凭空少几条，无提示）。
// 新实现：每个文件单独 try/catch，坏文件跳过不中断，其余照常返回。
//
// 注意：listFiles()（只列原始文件不解析）本轮不改，测的是 list()。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

void main() {
  late Directory dir;
  late PlanStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jj_planlist_');
    store = PlanStore(root: dir);
    // plans/ 由 PlanStore._dir() 懒建；这里先建好，直接往里扔坏文件。
    Directory('${dir.path}/plans').createSync(recursive: true);
  });

  tearDown(() async {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('1 个好户型 + 1 个坏文件 → 好的那条仍出现（不抛、不中断）', () async {
    await store.save(FloorPlan()..name = '好的户型');
    File('${dir.path}/plans/坏文件.json').writeAsStringSync('{not json');

    final list = await store.list();

    expect(list.length, 1);
    expect(list.first.name, '好的户型');
  });

  test('多个好户型 + 坏文件 → 好户型一个不少（坏文件之后的也不丢）', () async {
    await store.save(FloorPlan()..name = 'A');
    await store.save(FloorPlan()..name = 'B');
    await store.save(FloorPlan()..name = 'C');
    // 半截 JSON（截断写入的典型形态）
    File('${dir.path}/plans/坏文件.json').writeAsStringSync('{"name": "坏",');

    final list = await store.list();

    expect(list.map((e) => e.name).toSet(), {'A', 'B', 'C'});
  });

  test('全是坏文件 → 空表，不抛', () async {
    File('${dir.path}/plans/坏1.json').writeAsStringSync('{not json');
    File('${dir.path}/plans/坏2.json').writeAsStringSync('');

    expect(await store.list(), isEmpty);
  });
}
