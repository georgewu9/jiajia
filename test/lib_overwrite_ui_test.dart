// v0.2.5：导入同 ID 模型 → 弹确认框 → 确认则原地覆盖，取消则保持原样。
//
// 场景：用户从「家具」菜单导入一个单件 JSON，里面的 id 与模型库里已有条目
// 相同。老行为：直接报「已在库中」并跳过，用户永远换不了新几何。
// 新行为：弹「模型已存在 / ID 相同，是否覆盖原有模型？」→ 确认 → 原地覆盖
// （id 不变 → 平面里的既有引用自动指向新几何）；取消 → 库里仍是旧几何。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/model_leaves.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/lib_models_store.dart';

/// 1.2 × 0.7 × 0.75 米的盒子（真三维，能算出非空 2D 轮廓）。
String _boxObj({double s = 1.0}) {
  final w = 1.2 * s, d = 0.7 * s, h = 0.75 * s;
  final v = [
    [0.0, 0.0, 0.0], [w, 0.0, 0.0], [w, 0.0, d], [0.0, 0.0, d],
    [0.0, h, 0.0], [w, h, 0.0], [w, h, d], [0.0, h, d],
  ];
  final faces = [
    [1, 4, 3, 2], [5, 6, 7, 8],
    [1, 2, 6, 5], [2, 3, 7, 6], [3, 4, 8, 7], [4, 1, 5, 8],
  ];
  final b = StringBuffer();
  for (final p in v) {
    b.writeln('v ${p[0]} ${p[1]} ${p[2]}');
  }
  for (final f in faces) {
    b.writeln('f ${f[0]} ${f[1]} ${f[2]}');
    b.writeln('f ${f[0]} ${f[2]} ${f[3]}');
  }
  return b.toString();
}

/// 单件模型 JSON（导入端认的扁平 10 键格式）。
String _singleJson({
  required String id,
  required String name,
  required String objText,
  int wmm = 1200,
  int dmm = 700,
  int hmm = 750,
}) =>
    jsonEncode({
      'id': id,
      'name': name,
      'cat': ModelLeaves.furniture,
      'wmm': wmm,
      'dmm': dmm,
      'hmm': hmm,
      'color': 0x8FB7D6,
      'objText': objText,
    });

void main() {
  late _FakeFilePicker picker;
  late FilePickerPlatform previous;

  setUp(() {
    previous = FilePickerPlatform.instance;
    picker = _FakeFilePicker();
    FilePickerPlatform.instance = picker;
  });

  tearDown(() {
    FilePickerPlatform.instance = previous;
  });

  Future<_MemStore> pumpEditor(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
    });
    final store = _MemStore();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: FloorplanEditorPage(libStore: store)),
      ),
    );
    await tester.pump();
    return store;
  }

  Future<void> openFurnitureSheet(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(ActionChip, '模块'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.ancestor(of: find.text('家具'), matching: find.byType(InkWell)).first,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('同 id 导入 → 确认框点「覆盖」→ 库里那条换成新几何',
      (tester) async {
    final store = await pumpEditor(tester);
    // 库里已有一条 id=u_same 的旧模型（旧几何）
    store.models = [
      LibModel(
        id: 'u_same',
        name: '旧桌',
        cat: ModelLeaves.furniture,
        subCat: '卧室',
        wM: 1.2,
        dM: 0.7,
        hM: 0.75,
        color: 0x111111,
        objText: _boxObj(),
      ),
    ];
    await openFurnitureSheet(tester);

    // 选一个**同 id** 的单件 JSON（新几何）
    picker.completer = Completer<PlatformFile?>();
    await tester.tap(find.byKey(const ValueKey('import_obj_tile')));
    await tester.pump();
    picker.completer!.complete(
      _FakePlatformFile(
        '新桌.json',
        Uint8List.fromList(
          utf8.encode(_singleJson(
            id: 'u_same',
            name: '新桌',
            objText: _boxObj(s: 2.0),
            wmm: 2400,
            dmm: 1400,
            hmm: 1500,
          )),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 弹出确认框（标题 + 正文）
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('模型已存在'), findsOneWidget);
    expect(find.text('ID 相同，是否覆盖原有模型？'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 点「覆盖」
    await tester.tap(find.text('覆盖'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // 库里还是一条（长度不变），id 不变，但几何/尺寸/名字都换成新的
    expect(store.models, hasLength(1));
    final m = store.models.single;
    expect(m.id, 'u_same');
    expect(m.objText, contains('v 2.4 0.0 0.0'));
    expect(m.name, '新桌');
    expect(m.wM, closeTo(2.4, 0.001));
    expect(m.dM, closeTo(1.4, 0.001));
    expect(m.hM, closeTo(1.5, 0.001));
    // 结果提示：已覆盖原有模型
    expect(find.text('已覆盖原有模型'), findsOneWidget);
  });

  testWidgets('同 id 导入 → 确认框点「取消」→ 库里保持旧几何',
      (tester) async {
    final store = await pumpEditor(tester);
    store.models = [
      LibModel(
        id: 'u_same',
        name: '旧桌',
        cat: ModelLeaves.furniture,
        subCat: '卧室',
        wM: 1.2,
        dM: 0.7,
        hM: 0.75,
        color: 0x111111,
        objText: _boxObj(),
      ),
    ];
    await openFurnitureSheet(tester);

    picker.completer = Completer<PlatformFile?>();
    await tester.tap(find.byKey(const ValueKey('import_obj_tile')));
    await tester.pump();
    picker.completer!.complete(
      _FakePlatformFile(
        '新桌.json',
        Uint8List.fromList(
          utf8.encode(_singleJson(
            id: 'u_same',
            name: '新桌',
            objText: _boxObj(s: 2.0),
            wmm: 2400,
            dmm: 1400,
            hmm: 1500,
          )),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    // 点「取消」
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // 库里仍是旧几何：没被覆盖
    expect(store.models, hasLength(1));
    final m = store.models.single;
    expect(m.id, 'u_same');
    expect(m.name, '旧桌');
    expect(m.objText, isNot(contains('v 2.4 0.0 0.0')));
    expect(m.wM, closeTo(1.2, 0.001));
    // 结果提示回到「已在库中」
    expect(find.textContaining('已在库中'), findsOneWidget);
  });
}

/// file_picker 平台接口替身：pickFile 挂在一个 Completer 上。
class _FakeFilePicker extends FilePickerPlatform {
  Completer<PlatformFile?>? completer;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) {
    return completer?.future ?? Future<PlatformFile?>.value();
  }
}

/// 内存版 PlatformFile：读字节走内存，不碰磁盘。
final class _FakePlatformFile extends PlatformFile {
  @override
  final String name;

  final Uint8List bytes;

  _FakePlatformFile(this.name, this.bytes);

  @override
  Uri get uri => Uri.parse('file:///tmp/$name');

  @override
  Never get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => bytes.length;

  @override
  Future<int?> length() async => bytes.length;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  Stream<Uint8List> readAsByteStream() => Stream<Uint8List>.value(bytes);
}

/// 内存版模型库：widget 测试里不做真实文件 IO。
class _MemStore extends LibModelsStore {
  List<LibModel> models = [];

  @override
  Future<List<LibModel>> load() async => List.of(models);

  @override
  Future<void> save(List<LibModel> m) async {
    models = List.of(m);
  }
}
