import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_mesh_builder.dart';

/// viewer.js 侧 P2 接线：参数化低模入口存在、key 取整口径与 Dart 一致、
/// 3D 庭院色板 GCOL 保持「比 2D 暗一档」的刻意差异（不许被顺手同步）。
void main() {
  final js = File('assets/web/viewer.js').readAsStringSync();

  test('viewer.js 接入 gardenMeshes：运行表 + parseOBJ 管线 + 主色 role 覆盖', () {
    expect(js.contains('plan.gardenMeshes'), true,
        reason: 'Dart 下发的参数化低模没被消费');
    expect(js.contains('var gardenMeshTable = {};'), true);
    expect(js.contains('function gardenMeshGeometry(key, def)'), true);
    expect(js.contains("parseOBJ(def.o)"), true,
        reason: '必须复用同一条 OBJ 管线（schema 对齐 JJ_MODELS）');
    expect(js.contains('GARDEN_PRIMARY_ROLE'), true);
    expect(js.contains('gardenPrimary'), true, reason: 'matColor 只染主色 role');
    expect(js.contains('debugGarden: function'), true,
        reason: '缺自动化探针（顶点数/材质 role 断言用）');
    // 查询失败必须回退 P1 占位图元（不能空白）
    expect(js.contains('if (mdef) {'), true);
  });

  test('key 取整口径 Dart↔JS 一致（round，否则查不到回退占位）', () {
    final it = GardenItem(
      id: 'g1',
      type: GardenItemType.tree,
      variant: GardenVariants.conifer,
      lMm: 300.4,
      wMm: 300.6,
      hMm: 4499.5,
    );
    expect(gardenMeshKey(it), 'tree|conifer|300|301|4500');
    // JS 侧同公式：Math.round(i.l || 0) 等
    expect(js.contains('Math.round(i.l || 0)'), true);
    expect(js.contains('Math.round(i.w || 0)'), true);
    expect(js.contains('Math.round(i.h || 0)'), true);
  });

  test('3D 庭院色板 GCOL 保持刻意暗一档（与 2D garden_presets 不同值）', () {
    // P1 handoff：scene ambient .72 + sun .85 会打爆浅色，GCOL 是曝光副本。
    // 若有人把 GCOL「修正」成 2D 值，这条会红 —— 提醒先读注释。
    expect(js.contains('lawn: 0x7d9a5c'), true);
    expect(js.contains('paving: 0x9a9080'), true);
    expect(js.contains('tree: 0x7fa65b'), true);
    expect(js.contains('trunk: 0x8b6f4e'), true);
    expect(js.contains('3D 副本与 2D garden_presets') ||
        js.contains('与 Dart garden_presets.dart 同源'), true);
  });

  test('payload 条目可直接被 JS parseOBJ 消费（o 有 o/v/usemtl/f 行）', () {
    final items = [
      GardenItem(id: 'a', type: GardenItemType.flowerBed, lMm: 1200, wMm: 600, hMm: 300),
    ];
    final payload = gardenMeshPayload(items);
    final entry = payload.values.first as Map<String, dynamic>;
    final obj = entry['o'] as String;
    expect(obj.startsWith('o garden_'), true);
    expect(RegExp(r'^v ', multiLine: true).hasMatch(obj), true);
    expect(RegExp(r'^usemtl ', multiLine: true).hasMatch(obj), true);
    expect(RegExp(r'^f ', multiLine: true).hasMatch(obj), true);
    expect((entry['mc'] as Map).length, greaterThanOrEqualTo(2),
        reason: '花境至少 frame/bed/dot 三档色（这里只要求 ≥2）');
  });
}
