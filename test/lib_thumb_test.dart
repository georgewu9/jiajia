// B 步（用户模型运行时缩略图）数值测试：
//  · fnv1a32Hex 已知向量 + thumbFileName 命名
//  · ObjParser 每三角 usemtl 与 tris 同序（分色依据）
//  · renderPngBytes：立方体出图非空、非全透明；双材质件红蓝两色都有像素
//  · generate()：debugRoot 落盘 + 二次命中缓存不重渲 + 改色版本戳重渲
// 无视觉断言（真机观感由用户验收）。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/lib_thumb.dart';
import 'package:jiajia/features/floorplan/domain/obj_parse.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

/// 单位立方体 OBJ（8 顶点 12 三角），可选带 usemtl 分色（前 6 面 red、后 6 面 blue）。
String _cubeObj({bool twoMaterials = false}) {
  const v = '''
v -0.5 -0.5 -0.5
v 0.5 -0.5 -0.5
v 0.5 0.5 -0.5
v -0.5 0.5 -0.5
v -0.5 -0.5 0.5
v 0.5 -0.5 0.5
v 0.5 0.5 0.5
v -0.5 0.5 0.5
''';
  const faces = [
    'f 1 2 3', 'f 1 3 4', // back
    'f 5 8 7', 'f 5 7 6', // front
    'f 1 5 6', 'f 1 6 2', // bottom
    'f 4 3 7', 'f 4 7 8', // top
    'f 1 4 8', 'f 1 8 5', // left
    'f 2 6 7', 'f 2 7 3', // right
  ];
  if (!twoMaterials) return v + faces.join('\n');
  final buf = StringBuffer(v)
    ..writeln('usemtl red')
    ..writeln(faces.sublist(0, 6).join('\n'))
    ..writeln('usemtl blue')
    ..writeln(faces.sublist(6).join('\n'));
  return buf.toString();
}

LibModel _model({
  String id = 'test_cube',
  required String objText,
  int color = 0x808080,
  Map<String, int> mc = const {},
}) =>
    LibModel(
      id: id,
      name: '测试件',
      cat: '庭院',
      wM: 1,
      dM: 1,
      hM: 1,
      color: color,
      objText: objText,
      mc: mc,
    );

/// PNG 字节 → RGBA 像素（160×160 与渲染画布一致）。
Future<Uint8List> _decodeRgba(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  final data = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
  frame.image.dispose();
  codec.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('哈希与命名', () {
    test('fnv1a32Hex 已知向量', () {
      expect(LibThumb.fnv1a32Hex(''), '811c9dc5');
      expect(LibThumb.fnv1a32Hex('a'), 'e40c292c');
    });

    test('thumbFileName = thumb_<libId>_<8 hex>.png', () {
      final name = LibThumb.thumbFileName('my_model', 'v 0 0 0');
      expect(RegExp(r'^thumb_my_model_[0-9a-f]{8}\.png$').hasMatch(name), isTrue);
      // 几何变 → 文件名变；几何同 → 文件名同。
      expect(LibThumb.thumbFileName('m', 'x'), LibThumb.thumbFileName('m', 'x'));
      expect(LibThumb.thumbFileName('m', 'x'), isNot(LibThumb.thumbFileName('m', 'y')));
    });

    test('colorVersionOf：同色同表同戳，改主色戳变', () {
      final a = LibThumb.colorVersionOf(color: 0xFF0000, mc: const {'a': 1, 'b': 2});
      final b = LibThumb.colorVersionOf(color: 0xFF0000, mc: const {'b': 2, 'a': 1});
      final c = LibThumb.colorVersionOf(color: 0x00FF00, mc: const {'a': 1, 'b': 2});
      expect(a, b);
      expect(a, isNot(c));
    });
  });

  group('ObjParser 面材质', () {
    test('usemtl 与 tris 同序记录', () {
      final d = ObjParser.parse(_cubeObj(twoMaterials: true));
      expect(d.tris.length, 36); // 12 三角
      expect(d.faceMtls.length, 12);
      expect(d.faceMtls.sublist(0, 6), everyElement('red'));
      expect(d.faceMtls.sublist(6), everyElement('blue'));
    });

    test('无 usemtl → 全 null（回落主色）', () {
      final d = ObjParser.parse(_cubeObj());
      expect(d.faceMtls, everyElement(isNull));
    });
  });

  group('渲染', () {
    test('单色立方体：PNG 非空且非全透明', () async {
      final m = _model(objText: _cubeObj(), color: 0xC06030);
      final png = await LibThumb.renderPng(m);
      expect(png, isNotNull);
      expect(png!.length, greaterThan(100));
      final rgba = await _decodeRgba(png);
      var visible = 0;
      for (var i = 3; i < rgba.length; i += 4) {
        if (rgba[i] > 0) visible++;
      }
      // 立方体投影应覆盖画布相当一块（边距 12% → 理论 ~30%+），保守下限 5%。
      expect(visible, greaterThan(LibThumb.kSize * LibThumb.kSize * 0.05));
    });

    test('双材质立方体：红蓝两色像素都存在', () async {
      final m = _model(
        objText: _cubeObj(twoMaterials: true),
        mc: const {'red': 0xFF2020, 'blue': 0x2020FF},
      );
      final png = await LibThumb.renderPng(m);
      expect(png, isNotNull);
      final rgba = await _decodeRgba(png!);
      var redPx = 0, bluePx = 0;
      for (var i = 0; i + 3 < rgba.length; i += 4) {
        if (rgba[i + 3] == 0) continue;
        if (rgba[i] > rgba[i + 2] + 30) redPx++;
        if (rgba[i + 2] > rgba[i] + 30) bluePx++;
      }
      expect(redPx, greaterThan(50), reason: '红色面应有可见像素');
      expect(bluePx, greaterThan(50), reason: '蓝色面应有可见像素');
    });

    test('坏 OBJ（无面）→ null 不抛', () async {
      final m = _model(objText: 'v 0 0 0\nv 1 0 0\n');
      expect(await LibThumb.renderPng(m), isNull);
    });
  });

  group('generate 缓存', () {
    late Directory tmp;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('lib_thumb_test_');
      LibThumb.debugRoot = tmp;
    });
    tearDown(() {
      LibThumb.debugRoot = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('首次生成落盘；二次命中缓存；改色重渲', () async {
      final m = _model(objText: _cubeObj(), color: 0xC06030);
      final f1 = await LibThumb.generate(m);
      expect(f1, isNotNull);
      expect(await f1!.exists(), isTrue);
      expect(f1.path, contains('thumb_test_cube_'));
      final bytes1 = await f1.readAsBytes();

      // 二次：同几何同色 → 命中缓存（文件不重写，字节一致）。
      final f2 = await LibThumb.generate(m);
      expect(f2!.path, f1.path);
      expect(await f2.readAsBytes(), bytes1);

      // 改主色 → 版本戳失配 → 重渲覆盖同名文件，字节应不同。
      final m2 = _model(objText: _cubeObj(), color: 0x3060C0);
      final f3 = await LibThumb.generate(m2);
      expect(f3!.path, f1.path);
      expect(await f3.readAsBytes(), isNot(bytes1));
    });

    test('坏几何 → null 且不落盘', () async {
      final m = _model(objText: 'v 0 0 0\n');
      expect(await LibThumb.generate(m), isNull);
      // _dir 会先建 thumb/ 目录，但不该有任何 PNG 落盘。
      final dir = Directory('${tmp.path}/thumb');
      final pngs = dir.existsSync()
          ? dir.listSync().whereType<File>().where((f) => f.path.endsWith('.png')).toList()
          : const <File>[];
      expect(pngs, isEmpty);
    });
  });
}
