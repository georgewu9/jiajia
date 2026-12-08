import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

/// P2/P3：模型库存储（临时目录注入，不依赖 path_provider 通道）+ 导出/导入信封。
void main() {
  const objTri = 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n';
  const objQuad = 'v 0 0 0\nv 2 0 0\nv 2 0 1\nv 0 0 1\nf 1 2 3\nf 1 3 4\n';

  LibModel mk(
    String id,
    String name,
    String cat, {
    String obj = objTri,
    double w = 1.0,
    double d = 0.6,
    double h = 1.0,
  }) {
    return LibModel(
      id: id,
      name: name,
      cat: cat,
      wM: w,
      dM: d,
      hM: h,
      objText: obj,
    );
  }

  Future<Directory> tmp() async {
    final dir = await Directory.systemTemp.createTemp('jj_libmodels_');
    addTearDown(() => dir.delete(recursive: true));
    return dir;
  }

  test('store 存读 round-trip：lib_models.json 在根下（与 plans/ 同级）', () async {
    final docs = await tmp();
    final store = LibModelsStore(root: docs);
    final a = mk('aaa111', '椅子', '卧室', obj: objQuad, w: 2, d: 1, h: 0.9);
    final b = mk('bbb222', '冰箱', '厨房');
    await store.save([a, b]);

    final file = File('${docs.path}/lib_models.json');
    expect(file.existsSync(), true);
    expect(File('${docs.path}/plans/lib_models.json').existsSync(), false);

    // 用新实例读（模拟重启 app）
    final back = await LibModelsStore(root: docs).load();
    expect(back.length, 2);
    final ra = back.firstWhere((m) => m.id == 'aaa111');
    expect(ra.name, '椅子');
    expect(ra.cat, '卧室');
    expect(ra.wM, closeTo(2, 1e-9));
    expect(ra.dM, closeTo(1, 1e-9));
    expect(ra.hM, closeTo(0.9, 1e-9));
    expect(ra.objText, objQuad);
    // 名字缓存给 2D 标注用
    expect(LibModelsStore.nameOf('aaa111'), '椅子');
    expect(LibModelsStore.nameOf('nope'), isNull);
  });

  test('add：同 id 跳过；同分类同名自动 (1)', () async {
    final docs = await tmp();
    final store = LibModelsStore(root: docs);
    final base = mk('id1', '置物架', '书房');
    final list1 = await store.add(base);
    expect(list1.length, 1);

    // 同一 OBJ 再导一次 → id 相同 → 不新增
    final dup = await store.add(mk('id1', '置物架', '书房'));
    expect(dup.length, 1);

    // 不同 id、同分类同名 → 名字加 (1)
    final list3 = await store.add(mk('id2', '置物架', '书房'));
    expect(list3.length, 2);
    expect(list3.map((m) => m.name), containsAll(['置物架', '置物架(1)']));

    // 第三个同名 → (2)
    final list4 = await store.add(mk('id3', '置物架', '书房'));
    expect(list4.map((m) => m.name), contains('置物架(2)'));
    // 不同分类同名不冲突
    final list5 = await store.add(mk('id4', '置物架', '厨房'));
    expect(list5.map((m) => m.name), contains('置物架'));
    expect(list5.length, 4);
  });

  test('remove 按 id 删除并落盘', () async {
    final docs = await tmp();
    final store = LibModelsStore(root: docs);
    await store.save([mk('a', 'A', '卧室'), mk('b', 'B', '卧室')]);
    final left = await store.remove('a');
    expect(left.map((m) => m.id), ['b']);
    expect((await LibModelsStore(root: docs).load()).length, 1);
  });

  test('文件缺失 / 损坏 → 空列表，不崩', () async {
    final docs = await tmp();
    final store = LibModelsStore(root: docs);
    expect(await store.load(), isEmpty); // 缺失
    File('${docs.path}/lib_models.json').writeAsStringSync('{not json');
    expect(await store.load(), isEmpty); // 损坏
    File('${docs.path}/lib_models.json').writeAsStringSync('[1,2,3]');
    expect(await store.load(), isEmpty); // 结构不对
    File('${docs.path}/lib_models.json')
        .writeAsStringSync('{"models":[{"id":"x"}]}');
    expect(await store.load(), isEmpty); // 条目字段不全 → 跳过（不是崩）
  });

  test('merge：id 重复跳过计数 + 同名 (1)', () {
    final existing = [mk('id1', '椅子', '卧室')];
    final incoming = [
      mk('id1', '椅子', '卧室'), // 重复 id → 跳过
      mk('id2', '椅子', '卧室'), // 同名 → (1)
      mk('id3', '床', '卧室'),
    ];
    final r = LibModelsStore.merge(existing, incoming);
    expect(r.added, 2);
    expect(r.skipped, 1);
    expect(r.models.length, 3);
    expect(r.models.map((m) => m.name), containsAll(['椅子', '椅子(1)', '床']));
  });

  test('merge overwriteExisting=true：同 id 原地替换（id/位置/长度不变）', () {
    final existing = [
      mk('id1', '椅子', '卧室', obj: objTri, w: 1.0, d: 0.6, h: 1.0),
      mk('id2', '桌子', '卧室'),
      mk('id3', '床', '卧室'),
    ];
    final incoming = [
      mk(
        'id1',
        '椅子',
        '卧室',
        obj: objQuad,
        w: 2.0,
        d: 1.0,
        h: 0.9,
      ),
    ];
    final r = LibModelsStore.merge(existing, incoming, overwriteExisting: true);
    expect(r.overwritten, 1);
    expect(r.added, 0);
    expect(r.skipped, 0);
    // 长度不变、位置不变（id1 仍在第 0 位）
    expect(r.models.length, 3);
    expect(r.models.map((m) => m.id), ['id1', 'id2', 'id3']);
    final m = r.models.first;
    expect(m.id, 'id1');
    expect(m.objText, objQuad); // 几何换成新的
    expect(m.wM, closeTo(2.0, 1e-9));
    expect(m.dM, closeTo(1.0, 1e-9));
    expect(m.hM, closeTo(0.9, 1e-9));
    // 轮廓重算（incoming 没带 sil → 用新几何现算）
    expect(m.sil, isNotNull);
  });

  test('merge overwriteExisting=true：被替换的自己不算重名冲突（不加 (1)）', () {
    final existing = [mk('id1', '置物架', '书房')];
    final incoming = [mk('id1', '置物架', '书房', obj: objQuad)];
    final r = LibModelsStore.merge(existing, incoming, overwriteExisting: true);
    expect(r.overwritten, 1);
    expect(r.models.length, 1);
    expect(r.models.single.name, '置物架'); // 不是「置物架(1)」
  });

  test('merge overwriteExisting=true：另一个不同 id 的同名条目仍加 (1)', () {
    // 覆盖 id1 时新名字与 **另一个 id**（id2）撞名 → 走 uniqueName → 加 (1)
    final existing = [
      mk('id1', '椅子', '卧室'),
      mk('id2', '桌子', '卧室'),
    ];
    final incoming = [mk('id1', '桌子', '卧室', obj: objQuad)];
    final r = LibModelsStore.merge(existing, incoming, overwriteExisting: true);
    expect(r.overwritten, 1);
    expect(r.models.length, 2);
    expect(r.models.firstWhere((m) => m.id == 'id1').name, '桌子(1)');
    expect(r.models.firstWhere((m) => m.id == 'id2').name, '桌子');
  });

  test('merge overwriteExisting=true：新 id（不同 id）同名也照旧加 (1)', () {
    final existing = [mk('id1', '置物架', '书房')];
    final incoming = [
      mk('id1', '置物架', '书房', obj: objQuad), // 覆盖（自己不算冲突）
      mk('id2', '置物架', '书房', obj: objTri), // 新增（撞 id1 的名字 → (1)）
    ];
    final r = LibModelsStore.merge(existing, incoming, overwriteExisting: true);
    expect(r.overwritten, 1);
    expect(r.added, 1);
    expect(r.models.length, 2);
    expect(r.models.firstWhere((m) => m.id == 'id1').name, '置物架');
    expect(r.models.firstWhere((m) => m.id == 'id2').name, '置物架(1)');
  });

  test('merge overwriteExisting=false（默认）：id 重复仍跳过，行为不变', () {
    final existing = [mk('id1', '椅子', '卧室', obj: objTri)];
    final incoming = [mk('id1', '椅子', '卧室', obj: objQuad)];
    final r = LibModelsStore.merge(existing, incoming);
    expect(r.overwritten, 0);
    expect(r.added, 0);
    expect(r.skipped, 1);
    expect(r.models.length, 1);
    // 库里的几何没被动过
    expect(r.models.single.objText, objTri);
  });

  test('forget：清掉某个 id 的名字缓存（覆盖后旧名不残留）', () {
    LibModelsStore.remember([mk('forget1', '旧名', '卧室')]);
    expect(LibModelsStore.nameOf('forget1'), '旧名');
    LibModelsStore.forget('forget1');
    expect(LibModelsStore.nameOf('forget1'), isNull);
  });

  test('导出/导入信封：type 校验 + 逐条 schema + 尺寸 bbox 兜底', () {
    final models = [
      mk('id1', '椅子', '卧室', obj: objQuad, w: 2, d: 1, h: 0.9),
      mk('id2', '冰箱', '厨房'),
    ];
    final text = LibModelsCodec.encodeExport(models);
    final j = jsonDecode(text) as Map<String, dynamic>;
    expect(j['app'], 'jiajia');
    expect(j['type'], 'modelLib');
    expect(j['version'], 1);
    expect(j['exportedAt'], isA<String>());
    expect((j['models'] as List).length, 2);

    final payload = LibModelsCodec.decodeImport(text);
    expect(payload.models.length, 2);
    expect(payload.invalid, 0);
    expect(payload.models.first.objText, objQuad);

    // type 不对 → 明确拒绝
    expect(
      () => LibModelsCodec.decodeImport('{"type":"plan","models":[]}'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('modelLib'),
        ),
      ),
    );
    // models 缺失 → 拒绝
    expect(
      () => LibModelsCodec.decodeImport('{"type":"modelLib"}'),
      throwsA(isA<FormatException>()),
    );

    // 逐条 schema：缺 objText 的条跳过并计数；尺寸缺失 → bbox 兜底（三角 1×1×0 → d 0.6）
    const partial = '''
{"app":"jiajia","type":"modelLib","version":1,"models":[
  {"id":"a1","name":"三角","cat":"其他","objText":"v 0 0 0\\nv 1 0 0\\nv 0 1 0\\nf 1 2 3\\n"},
  {"id":"a2","name":"坏的","cat":"其他"}
]}
''';
    final p2 = LibModelsCodec.decodeImport(partial);
    expect(p2.models.length, 1);
    expect(p2.invalid, 1);
    final m = p2.models.single;
    expect(m.wM, closeTo(1.0, 1e-9));
    expect(m.hM, closeTo(1.0, 1e-9));
    expect(m.dM, closeTo(0.6, 1e-9)); // 0 跨度 → 默认深
  });

  test('payloadForPlan：只含本户型引用的库模型（去重）+ 契约形状', () async {
    final docs = await tmp();
    final store = LibModelsStore(root: docs);
    await store.save([
      mk('libA', '椅子', '卧室', obj: objQuad, w: 2, d: 1, h: 0.9),
      mk('libB', '冰箱', '厨房'),
      mk('libC', '没用到的', '其他'),
    ]);

    final plan = FloorPlan()..name = 'p';
    plan.items['i1'] = FurnitureItem(
      id: 'i1',
      kind: FurnitureKind.lib,
      pos: const Vec2(1, 1),
      lib: 'libA',
      sizeW: 2,
      sizeD: 1,
      sizeH: 0.9,
    );
    plan.items['i2'] = FurnitureItem(
      id: 'i2',
      kind: FurnitureKind.lib,
      pos: const Vec2(2, 1),
      lib: 'libA', // 重复引用 → 只下发一条
    );
    plan.items['i3'] = FurnitureItem(
      id: 'i3',
      kind: FurnitureKind.lib,
      pos: const Vec2(3, 1),
      lib: 'libB',
    );
    plan.items['i4'] = FurnitureItem(
      id: 'i4',
      kind: FurnitureKind.sofa,
      pos: const Vec2(4, 1),
    );

    final payload = await LibModelsStore.payloadForPlan(plan, store: store);
    expect(payload.length, 2);
    expect(payload.map((e) => e['id']), containsAll(['libA', 'libB']));
    expect(payload.any((e) => e['id'] == 'libC'), false);
    for (final e in payload) {
      expect(
        e.keys.toSet(),
        containsAll(<String>['id', 'n', 'obj', 'w', 'd', 'h', 'c']),
      );
      expect(e['obj'], isA<String>());
      expect(e['w'], isA<num>());
      expect(e['c'], isA<int>());
    }

    // 没有 lib 物品 → 空数组（不读库）
    final plain = FloorPlan()
      ..items['x'] = FurnitureItem(
        id: 'x',
        kind: FurnitureKind.bed,
        pos: const Vec2(0, 0),
      );
    expect(await LibModelsStore.payloadForPlan(plain, store: store), isEmpty);
  });

  group('v0.2.7：离地高度 off + 分件上色 mc', () {
    test('toJson/fromJson 往返：off(mm 整数) + mc(0x%06X 字符串形态)', () {
      final m = LibModel(
        id: 'u_mc',
        name: '分色件',
        cat: '用户素材',
        wM: 1.8,
        dM: 0.918,
        hM: 1.0,
        color: 0x8FB7D6,
        objText: 'usemtl base\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n',
        offFloorMm: 300,
        mc: const {'base': 0x8C8C85, 'counter': 0xA6ADB2},
      );
      final j = m.toJson();
      expect(j['off'], 300);
      expect(j['mc'], {'base': '0x8C8C85', 'counter': '0xA6ADB2'});

      final back = LibModel.fromJson(Map<String, dynamic>.from(j));
      expect(back, isNotNull);
      expect(back!.offFloorMm, 300);
      expect(back.mc, {'base': 0x8C8C85, 'counter': 0xA6ADB2});
    });

    test('旧 json（无 off/mc）→ off=null、mc={}（零回归，仍是整件单色）', () {
      final m = LibModel.fromJson(const {
        'id': 'u_old',
        'name': '老件',
        'objText': 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n',
      });
      expect(m, isNotNull);
      expect(m!.offFloorMm, isNull);
      expect(m.mc, isEmpty);
      // 空 mc 不写键（老文件逐字节兼容）
      expect(m.toJson().containsKey('mc'), false);
      expect(m.toJson().containsKey('off'), false);
    });

    test('坏 mc 项只丢单项；颜色值支持 int / 0x 串 / # 串；主色也兼容字符串', () {
      final m = LibModel.fromJson(const {
        'id': 'u_bad',
        'name': '脏分色',
        'color': '0x6B4A2E',
        'objText': 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n',
        'mc': {
          'base': 0x8C8C85,
          'counter': '0xA6ADB2',
          'drawer': '#141414',
          'bad': 'zzz',
          'alsoBad': 0, // 非正数不是合法颜色
        },
      });
      expect(m, isNotNull);
      expect(m!.color, 0x6B4A2E, reason: '主色字符串（E5）要被采纳');
      expect(m.mc, {'base': 0x8C8C85, 'counter': 0xA6ADB2, 'drawer': 0x141414});
    });

    test('merge overwriteExisting=true：覆盖后 off/mc 不丢', () {
      final existing = [
        mk('id1', '椅子', '卧室'),
      ];
      final incoming = [
        LibModel(
          id: 'id1',
          name: '椅子',
          cat: '卧室',
          wM: 1,
          dM: 0.6,
          hM: 1,
          objText: objQuad,
          offFloorMm: 300,
          mc: const {'base': 0x8C8C85},
        ),
      ];
      final r = LibModelsStore.merge(existing, incoming, overwriteExisting: true);
      expect(r.overwritten, 1);
      final m = r.models.single;
      expect(m.offFloorMm, 300);
      expect(m.mc, {'base': 0x8C8C85});
    });

    test('payloadForPlan：载荷含 mc(usemtl→int) 与 mcv(颜色版本)', () async {
      final docs = await tmp();
      final store = LibModelsStore(root: docs);
      await store.save([
        LibModel(
          id: 'libM',
          name: '分色件',
          cat: '用户素材',
          wM: 1.8,
          dM: 0.918,
          hM: 1.0,
          color: 0x8FB7D6,
          objText: objQuad,
          mc: const {'base': 0x8C8C85},
        ),
      ]);
      final plan = FloorPlan()..name = 'p';
      plan.items['i1'] = FurnitureItem(
        id: 'i1',
        kind: FurnitureKind.lib,
        pos: const Vec2(1, 1),
        lib: 'libM',
      );
      final payload = await LibModelsStore.payloadForPlan(plan, store: store);
      final e = payload.single;
      expect(e['mc'], {'base': 0x8C8C85});
      expect(e['mcv'], isA<String>());
      expect((e['mcv'] as String).length, 8);
    });

    test('mcv：随 mc 变 / 随 color 变 / 内容不变则不变 / 插入序不同则相同', () async {
      final docs = await tmp();
      final store = LibModelsStore(root: docs);
      final plan = FloorPlan()..name = 'p';
      plan.items['i1'] = FurnitureItem(
        id: 'i1',
        kind: FurnitureKind.lib,
        pos: const Vec2(1, 1),
        lib: 'libM',
      );

      Future<String?> mcvOf(LibModel m) async {
        await store.save([m]);
        final p = await LibModelsStore.payloadForPlan(plan, store: store);
        return p.single['mcv'] as String?;
      }

      final base = LibModel(
        id: 'libM',
        name: '件',
        cat: '用户素材',
        wM: 1,
        dM: 1,
        hM: 1,
        color: 0x111111,
        objText: objQuad,
      );
      final v0 = await mcvOf(base);
      final v1 = await mcvOf(base.copyWith(mc: const {'a': 0x222222}));
      final v2 = await mcvOf(base.copyWith(mc: const {'a': 0x333333}));
      final v3 = await mcvOf(base.copyWith(color: 0x999999));
      // 内容相同但插入序不同 → 同一个 mcv（排序保证）
      final v4 = await mcvOf(base.copyWith(mc: const {'b': 0x444444, 'a': 0x222222}));
      final v5 = await mcvOf(base.copyWith(mc: const {'a': 0x222222, 'b': 0x444444}));

      expect(v0, isNotNull);
      expect(v1, isNot(v0), reason: '改分色 → mcv 变');
      expect(v2, isNot(v1), reason: '改分色值 → mcv 变');
      expect(v3, isNot(v0), reason: '改主色 → mcv 变');
      expect(v4, v5, reason: '同内容不同插入序 → mcv 相同');
    });

    test('updateColors：只改颜色，其余字段不变；id 不存在返回 false', () async {
      final docs = await tmp();
      final store = LibModelsStore(root: docs);
      await store.save([
        LibModel(
          id: 'u_c',
          name: '原名',
          cat: '用户素材',
          wM: 1.8,
          dM: 0.918,
          hM: 1.0,
          color: 0x111111,
          objText: objQuad,
          offFloorMm: 300,
          mc: const {'base': 0x8C8C85},
        ),
      ]);
      final ok = await store.updateColors(
        'u_c',
        color: 0x222222,
        mc: const {'base': 0xA6ADB2},
      );
      expect(ok, true);
      final m = (await store.load()).single;
      expect(m.color, 0x222222);
      expect(m.mc, {'base': 0xA6ADB2});
      // 其余字段不动（不改名、不改几何、不改离地）
      expect(m.name, '原名');
      expect(m.objText, objQuad);
      expect(m.offFloorMm, 300);
      expect(m.wM, closeTo(1.8, 1e-9));

      // 清空分色（传空 map）→ mc 变空，主色保留
      final ok2 = await store.updateColors('u_c', mc: const {});
      expect(ok2, true);
      final m2 = (await store.load()).single;
      expect(m2.mc, isEmpty);
      expect(m2.color, 0x222222);

      // id 不存在 → false，库不变
      expect(await store.updateColors('nope', color: 0x333333), false);
      expect((await store.load()).single.color, 0x222222);
    });
  });

  test('FurnitureItem lib 字段：JSON 写入/读回/旧数据宽容', () {
    final plan = FloorPlan()..name = 'p';
    plan.items['i1'] = FurnitureItem(
      id: 'i1',
      kind: FurnitureKind.lib,
      pos: const Vec2(1.5, 2.5),
      rotationDeg: 90,
      lib: 'abc123',
      sizeW: 1.1,
      sizeD: 0.7,
      sizeH: 0.8,
    );
    final j = jsonDecode(plan.toJsonString()) as Map<String, dynamic>;
    final item = (j['items'] as List).single as Map<String, dynamic>;
    expect(item['lib'], 'abc123');

    final back = FloorPlan.fromJsonString(plan.toJsonString());
    final it = back.items['i1']!;
    expect(it.kind, FurnitureKind.lib);
    expect(it.lib, 'abc123');
    expect(it.sizeW, closeTo(1.1, 1e-9));
    expect(it.rotationDeg, 90);

    // 旧数据无 lib 键 → null，且 toJson 不写空键
    const old =
        '{"name":"old","walls":[],"openings":[],'
        '"items":[{"id":"i1","kind":"sofa","x":1,"y":2,"rot":0}]}';
    final oldPlan = FloorPlan.fromJsonString(old);
    expect(oldPlan.items['i1']!.lib, isNull);
    final oldItem =
        (jsonDecode(oldPlan.toJsonString())['items'] as List).single
            as Map<String, dynamic>;
    expect(oldItem.containsKey('lib'), false);
  });
}
