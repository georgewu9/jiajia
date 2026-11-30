import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_mesh_builder.dart';
import 'package:jiajia/features/floorplan/domain/garden_presets.dart';

/// P2 参数化低模：顶点预算表 + JJ_MODELS schema 对齐 + OBJ 可被同一条
/// parseOBJ 管线消费（索引/材质/分组闭合）。
void main() {
  /// 所有 (type, variant) 组合（含「无 variant」的草坪/花境）。
  final combos = <(GardenItemType, String?)>[
    for (final t in GardenItemType.values)
      if ((GardenVariants.byType[t] ?? const <String>[]).isEmpty)
        (t, null)
      else
        for (final v in GardenVariants.byType[t]!) (t, v),
  ];

  test('顶点预算表：每型每 variant 顶点数 <800（并打印全表）', () {
    final rows = <String>[];
    for (final (t, v) in combos) {
      final m = buildGardenMesh(type: t, variant: v);
      rows.add('${t.name}${v == null ? '-' : '/$v'}  verts=${m.vertexCount} '
          'tris=${m.triangleCount}  lwh=${m.lM}×${m.wM}×${m.hM}m');
      expect(m.vertexCount, lessThan(800),
          reason: '${t.name}/$v 顶点 ${m.vertexCount} 超预算');
      expect(m.triangleCount, greaterThan(0));
      expect(m.triangleCount, lessThan(1600));
    }
    // ignore: avoid_print
    print('[mesh] 顶点预算表（P2 4 型 × variant）:\n${rows.join('\n')}');
  });

  test('schema 与 JJ_MODELS 条目 key 集完全一致（不多不少）', () {
    // JJ_MODELS 单条实际使用的 key（见 assets/web/models.js 第 2 行）：
    for (final (t, v) in combos) {
      final j = buildGardenMesh(type: t, variant: v).toJson();
      expect(j.keys.toSet(), {
        'n', 'n_en', 'cat', 'cat_en', 'w', 'd', 'h', 'c', 'o', 'mc',
      }, reason: '${t.name}/$v schema 漂移');
      expect(j['cat'], '庭院');
      expect(j['cat_en'], 'Courtyard');
      expect(j['n'], isNotEmpty);
      expect(j['n_en'], isNotEmpty);
      expect(j['c'], isA<int>());
      expect((j['c'] as int) & 0xFF000000, 0, reason: 'c 必须是 0xRRGGBB');
      expect(j['mc'], isA<Map>());
      final mc = (j['mc'] as Map).cast<String, dynamic>();
      for (final e in mc.entries) {
        expect(e.key, isNotEmpty);
        expect(e.value, isA<String>());
        expect((e.value as String).startsWith('0x'), true,
            reason: 'viewer.js parseHexColor 认 0x 前缀');
      }
      // OBJ 里出现的每个 usemtl 都必须在 mc 里有颜色，否则 JS 回退 model.c
      final obj = j['o'] as String;
      final mats = RegExp(r'^usemtl (\S+)$', multiLine: true)
          .allMatches(obj)
          .map((m) => m.group(1)!)
          .toSet();
      expect(mats, isNotEmpty);
      expect(mats.difference(mc.keys.toSet()), isEmpty,
          reason: '${t.name}/$v OBJ 材质在 mc 里缺色');
    }
  });

  test('尺寸口径：mm 进 → 米 出（w/d/h 与输入一致，OBJ 顶点在尺寸盒内）', () {
    final m = buildGardenMesh(
      type: GardenItemType.hedge,
      variant: GardenVariants.square,
      lMm: 2400,
      wMm: 500,
      hMm: 900,
    );
    final j = m.toJson();
    expect(j['w'], 2.4);
    expect(j['d'], 0.5);
    expect(j['h'], 0.9);
    // 顶点包围盒不超过声明尺寸（±1cm 容差，压条/收顶不越界太多）
    var maxX = -1e9, minX = 1e9, maxY = -1e9, maxZ = -1e9, minZ = 1e9;
    for (var i = 0; i < m.positions.length; i += 3) {
      maxX = maxX > m.positions[i] ? maxX : m.positions[i];
      minX = minX < m.positions[i] ? minX : m.positions[i];
      maxY = maxY > m.positions[i + 1] ? maxY : m.positions[i + 1];
      maxZ = maxZ > m.positions[i + 2] ? maxZ : m.positions[i + 2];
      minZ = minZ < m.positions[i + 2] ? minZ : m.positions[i + 2];
    }
    expect(maxX - minX, closeTo(2.4, 0.06));
    expect(maxZ - minZ, closeTo(0.5, 0.06));
    expect(minX, closeTo(-1.2, 0.03));
    expect(maxY, closeTo(0.9, 0.03));
  });

  test('OBJ 结构：v 数 = 顶点数，f 索引全部 1..N 且每面 3 点', () {
    for (final (t, v) in combos) {
      final m = buildGardenMesh(type: t, variant: v);
      final obj = m.objText;
      final vLines = RegExp(r'^v ', multiLine: true).allMatches(obj).length;
      expect(vLines, m.vertexCount, reason: '${t.name}/$v v 行数');
      final fLines = RegExp(r'^f .*$', multiLine: true).allMatches(obj).toList();
      expect(fLines.length, m.triangleCount, reason: '${t.name}/$v f 行数');
      for (final f in fLines) {
        final parts = f.group(0)!.split(' ').skip(1).toList();
        expect(parts.length, 3, reason: '只发三角形');
        for (final p in parts) {
          final idx = int.parse(p);
          expect(idx, inInclusiveRange(1, m.vertexCount));
        }
      }
      expect(obj.startsWith('o garden_'), true);
    }
  });

  test('role 颜色与色板同源：主色 role 的 mc = 该型色板首色', () {
    for (final t in GardenItemType.values) {
      final m = buildGardenMesh(type: t);
      final j = m.toJson();
      final mc = (j['mc'] as Map).cast<String, dynamic>();
      final primary = mc[m.primaryRole]! as String;
      final expectHex = gardenRgbOf(gardenFallbackColor(t))
          .toRadixString(16)
          .toUpperCase()
          .padLeft(6, '0');
      expect(primary, '0x$expectHex', reason: '${t.name} 主色应 = 色板首色');
      expect(j['c'], gardenRgbOf(gardenFallbackColor(t)));
    }
  });

  test('未知 variant 降级：几何按默认形态生成，不抛', () {
    final m = buildGardenMesh(
        type: GardenItemType.tree, variant: 'nope_未来的形态');
    expect(m.variant, isNull);
    expect(m.vertexCount, greaterThan(0));
    // 与默认（阔叶）几何等价
    final d = buildGardenMesh(type: GardenItemType.tree);
    expect(m.vertexCount, d.vertexCount);
    expect(m.triangleCount, d.triangleCount);
  });

  test('payload：按 type|variant|l|w|h 去重，只含实际用到的组合', () {
    final items = [
      GardenItem(id: 'a', type: GardenItemType.tree, variant: 'conifer',
          lMm: 300, wMm: 300, hMm: 4500),
      GardenItem(id: 'b', type: GardenItemType.tree, variant: 'conifer',
          lMm: 300, wMm: 300, hMm: 4500), // 同几何 → 复用
      GardenItem(id: 'c', type: GardenItemType.lawn, lMm: 1500, wMm: 1500, hMm: 60),
    ];
    final payload = gardenMeshPayload(items);
    expect(payload.length, 2);
    expect(payload.keys, contains('tree|conifer|300|300|4500'));
    expect(payload['tree|conifer|300|300|4500'], isA<Map>());
    expect(payload['lawn||1500|1500|60'], isA<Map>());
  });

  test('三角形面法线单位化（转台预览光照稳定）', () {
    final m = buildGardenMesh(type: GardenItemType.tree, variant: 'broad');
    final tris = m.triangles();
    expect(tris.length, m.triangleCount);
    for (final t in tris) {
      final n = t.nx * t.nx + t.ny * t.ny + t.nz * t.nz;
      expect(n, closeTo(1.0, 0.01));
    }
  });
}
