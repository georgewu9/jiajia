// 模型库：用户导入的外部 OBJ（门窗/家具/庭院/自定义件），存 app 根目录下
// `lib_models.json`（与 `plans/` 同级），全 app 共用一份。
//
// 与户型 JSON 的关系：
//   · FurnitureItem 只记 `lib: <id>`，不把 OBJ 文本塞进每份户型（几 MB 级）；
//   · 3D 端由 [LibModelsStore.payloadForPlan] 收集「本户型引用到的」库模型，
//     随 setPlan 的 `libs` 数组下发；
//   · 库文件单独导出/导入（jiajia_models.json），跨设备搬运模型库。
//
// v0.1.38：条目新增 subCat（家具 tab）/ color（导出带色）；cat 改为叶子分类
// （门/窗/梁柱/楼梯/特殊墙窗/家具/庭院/用户素材，见 ModelLeaves），旧条目的
// 卧室/书房等旧分类按「无分类」处理，进「用户素材」菜单。
//
// 所有读操作都宽容：文件缺失/损坏/字段缺失 → 返回空表或跳过该条，绝不崩。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../domain/floor_plan.dart';
import '../domain/model_leaves.dart';
import '../domain/obj_parse.dart';
import '../domain/silhouette.dart';

/// 一个库模型（OBJ 文本 + 展示/摆放尺寸）。
class LibModel {
  final String id;

  /// 展示名（同一分类内可重名，入库时自动加 (1)）。
  final String name;

  /// 叶子分类（ModelLeaves.all）或旧分类（卧室/书房…，视为无分类）。
  final String cat;

  /// 家具菜单的二级 tab（卧室/客餐厅/书房/厨卫/其他）；非家具为 null。
  final String? subCat;

  /// 宽松尺寸（米）；导出/导入缺失时按 bbox 或 1×0.6×1 兜底。
  final double wM;
  final double dM;
  final double hM;

  /// 导出/3D 兜底色（0xRRGGBB）。用户可改？暂无入口，导入时按 id 散列分配。
  final int color;

  /// 原始 OBJ 文本（3D 端 parseOBJ 直接吃）。
  final String objText;

  /// 2D 俯视轮廓（P2）：导入/导出时用 Dart 算法（[ModelSilhouette.fromObjText]）
  /// 算好存下，0..1 归一化，与内置件 model_silhouettes 同 schema。
  /// 旧文件没有 / 形状坏 → null（2D 回落 RRect，不崩；下次导出/导入会补算）。
  final ModelSilhouette? sil;

  /// 默认离地高度（mm，JSON 键 'off'）；null = 落地 0。
  /// 导入件从单件 JSON 的 'off' 读进来；放置时写进实例的 offFloorMm。
  final int? offFloorMm;

  /// 按 usemtl 组的分色表（组名 → 0xRRGGBB）；**空 map = 整件单色**（走 [color]）。
  /// 非空 map 是为了绕开 copyWith 的 `?? this.x` 语义（nullable 字段没法置回
  /// null，而「清空分色 → 回到整件单色」是改色面板的必需动作；传 {} 即清空）。
  final Map<String, int> mc;

  const LibModel({
    required this.id,
    required this.name,
    required this.cat,
    this.subCat,
    required this.wM,
    required this.dM,
    required this.hM,
    this.color = 0x8FB7D6,
    required this.objText,
    this.sil,
    this.offFloorMm,
    this.mc = const {},
  });

  /// 由 OBJ 文本生成稳定 id：md5 前 10 位（同文件重复导入 → 同 id → 跳过）。
  /// v0.1.38 起新的 .obj 导入改用 `u_<时间戳>_<slug>`（见 [newImportId]），
  /// 这个函数保留给旧数据/测试。
  static String idForText(String objText) => _md5Hex(objText).substring(0, 10);

  /// 单模型导入的新 libId：`u_<毫秒时间戳>_<slug>`（slug 由文件名清洗而来）。
  /// [nowMs] 可注入，便于单测钉住格式。
  static String newImportId(String baseName, {int? nowMs}) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final slug = slugOf(baseName);
    return slug.isEmpty ? 'u_$ts' : 'u_${ts}_$slug';
  }

  /// 文件名 → id 尾巴：只留小写字母/数字/下划线，最长 16 字符。
  static String slugOf(String baseName) {
    final s = baseName
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return s.length > 16 ? s.substring(0, 16) : s;
  }

  LibModel copyWith({
    String? name,
    String? cat,
    String? subCat,
    int? color,
    ModelSilhouette? sil,
    int? offFloorMm,
    Map<String, int>? mc,
  }) =>
      LibModel(
        id: id,
        name: name ?? this.name,
        cat: cat ?? this.cat,
        subCat: subCat ?? this.subCat,
        wM: wM,
        dM: dM,
        hM: hM,
        color: color ?? this.color,
        objText: objText,
        sil: sil ?? this.sil,
        offFloorMm: offFloorMm ?? this.offFloorMm,
        // ?? 只对 null 生效：传 {} = 清空分色（回到整件单色），传 null = 不改。
        mc: mc ?? this.mc,
      );

  /// 有轮廓就原样返回；没有就用 objText 现算一份（失败 → 原样，sil 仍 null）。
  /// 导入/导出链路的补算入口：算一次随条目落盘，之后 2D 直接读。
  LibModel withSilhouette() {
    if (sil != null) return this;
    final s = ModelSilhouette.tryFromObjText(objText);
    return s == null ? this : copyWith(sil: s);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'cat': cat,
    if (subCat != null && subCat!.isNotEmpty) 'subCat': subCat,
    'wM': wM,
    'dM': dM,
    'hM': hM,
    'color': color,
    'objText': objText,
    // 旧消费者不认识 sil 也不影响（多一个键而已）；没算过就不写空对象。
    if (sil != null) 'sil': sil!.toJson(),
    // v0.2.7：默认离地（mm）；没设置就不写键（旧文件逐字节兼容）。
    if (offFloorMm != null) 'off': offFloorMm,
    // v0.2.7：分件上色表（usemtl 组名 → '0xRRGGBB'）；空表不写键。
    if (mc.isNotEmpty)
      'mc': {for (final e in mc.entries) e.key: colorHexString(e.value)},
  };

  /// 宽容解析单条：id/name/objText 缺失 → null（跳过该条）；
  /// cat 缺失按空串（无分类，进「用户素材」）；subCat/color 缺失 → null/散列默认。
  /// 尺寸缺失/非法 → 用 bbox，再不行用 1×0.6×1（与 FurnitureKind.lib 默认一致）。
  static LibModel? fromJson(Map<String, dynamic> j) {
    final id = j['id'];
    final name = j['name'];
    final obj = j['objText'];
    if (id is! String || id.trim().isEmpty) return null;
    if (name is! String || name.trim().isEmpty) return null;
    if (obj is! String || obj.trim().isEmpty) return null;
    final catRaw = j['cat'];
    final cat = catRaw is String ? catRaw.trim() : '';
    final subRaw = j['subCat'];
    final subCat =
        (subRaw is String && subRaw.trim().isNotEmpty) ? subRaw.trim() : null;

    ObjData? bbox;
    // 只有尺寸缺失/非法时才解析 bbox：正常入库的条目一定带 wM/dM/hM，
    // 避免 3D 每次推数据都把几百 KB 的 OBJ 重扫一遍。
    double? numOf(Object? v) =>
        (v is num && v.isFinite && v > 0) ? v.toDouble() : null;
    final hasDims =
        numOf(j['wM']) != null &&
        numOf(j['dM']) != null &&
        numOf(j['hM']) != null;
    if (!hasDims) {
      try {
        bbox = ObjParser.parse(obj);
      } catch (_) {
        bbox = null;
      }
    }
    // 尺寸优先级：文件里的值 > bbox 跨度 > 默认（bbox 跨度为 0 也一样要兜底，
    // 平面三角/薄片模型的某一轴本来就是 0）。
    double pick(Object? raw, double bboxVal, double fallback) {
      if (raw is num && raw.isFinite && raw > 0) return raw.toDouble();
      if (bboxVal > 0) return bboxVal;
      return fallback;
    }

    final colorRaw = j['color'];
    final color = parseColorValue(colorRaw) ?? ModelLeaves.defaultColor(id);

    // v0.2.7：默认离地（mm，JSON 键 'off'）—— 缺失/坏值 → null（落地）。
    final offRaw = j['off'];
    final off = (offRaw is num && offRaw.isFinite && offRaw >= 0)
        ? offRaw.round()
        : null;

    // v0.2.7：分件上色表（宽容解析：坏项只丢单项；整体为空 → {} = 整件单色）。
    final mc = parseMcMap(j['mc']);

    // 2D 轮廓：宽容解析，缺失/坏形状 → null（不在这里现算：load 一次可能几十条，
    // 每条几十 ms 会卡启动；补算只发生在导入闸后与导出时）。
    ModelSilhouette? sil;
    final silRaw = j['sil'];
    if (silRaw is Map) {
      try {
        sil = ModelSilhouette.fromJson(Map<String, dynamic>.from(silRaw));
      } catch (_) {
        sil = null;
      }
    }

    return LibModel(
      id: id,
      name: name,
      // 分类不再强制改写：未知/旧分类保留原值，UI 按「无分类」收进用户素材
      cat: cat,
      subCat: subCat,
      wM: pick(j['wM'], bbox?.bboxW ?? 0, 1.0),
      dM: pick(j['dM'], bbox?.bboxD ?? 0, 0.6),
      hM: pick(j['hM'], bbox?.bboxH ?? 0, 1.0),
      color: color,
      objText: obj,
      sil: sil,
      offFloorMm: off,
      mc: mc,
    );
  }
}


/// 宽容解析颜色：int（0xRRGGBB）/ '0xRRGGBB' / '#RRGGBB' → 0xRRGGBB。
/// 解析不了（或 <= 0）→ null，调用方回落散列默认色。
///
/// v0.2.7：导入链路的交付文件（glb2transfer.py）写的是**字符串**色值
/// （"color":"0x6B4A2E"），旧解析只认 num ⇒ 颜色被静默丢弃。
int? parseColorValue(Object? raw) {
  if (raw is num) {
    if (!raw.isFinite) return null;
    final v = raw.toInt();
    return v > 0 ? v : null;
  }
  if (raw is String) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('#')) s = s.substring(1);
    if (s.length > 2 && (s.startsWith('0x') || s.startsWith('0X'))) {
      s = s.substring(2);
    }
    final v = int.tryParse(s, radix: 16);
    return (v != null && v > 0) ? v : null;
  }
  return null;
}

/// 颜色 → '0xRRGGBB'（落盘/导出格式，与 models_ext.js 既有约定一致）。
String colorHexString(int v) =>
    '0x${(v & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// 宽容解析分色表：{usemtl 组名: 颜色}；值支持 int / '0x..' / '#..'；
/// **坏项只丢单项**（不毁整条）；整体不是 Map → 空表（= 整件单色）。
Map<String, int> parseMcMap(Object? raw) {
  final out = <String, int>{};
  if (raw is! Map) return out;
  raw.forEach((k, v) {
    if (k is! String) return;
    final name = k.trim();
    if (name.isEmpty) return;
    final c = parseColorValue(v);
    if (c == null) return;
    out[name] = c;
  });
  return out;
}

/// 模型库文件读写。`root` 可注入（单测传临时目录，同 PlanStore 套路）。
class LibModelsStore {
  /// 默认 app 文档目录；lib_models.json 直接放根下（与 plans/ 同级）。
  final Directory? root;

  LibModelsStore({this.root});

  static const String fileName = 'lib_models.json';

  /// 2D 平面图/操作条要同步显示库模型名字 → 读过的名字缓存在这里，
  /// 让 CustomPainter（同步绘制）不用等 IO。
  static final Map<String, String> _nameCache = {};

  static String? nameOf(String? id) => id == null ? null : _nameCache[id];

  static void remember(Iterable<LibModel> models) {
    for (final m in models) {
      _nameCache[m.id] = m.name;
    }
  }

  /// 忘掉某个 id 的名字缓存（覆盖/删除后调用）：_nameCache 只增不删，
  /// 覆盖后旧名会残留在 2D 标注里，落盘时 remember 会写回新名。
  static void forget(String id) {
    _nameCache.remove(id);
  }

  Future<File> _file() async {
    final app = root ?? await getApplicationDocumentsDirectory();
    return File('${app.path}/$fileName');
  }

  /// 读全部库模型：文件缺失/JSON 损坏/结构不对 → 空表。
  Future<List<LibModel>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return const <LibModel>[];
      final j = jsonDecode(await f.readAsString());
      if (j is! Map<String, dynamic>) return const <LibModel>[];
      final raw = j['models'];
      if (raw is! List) return const <LibModel>[];
      final out = <LibModel>[];
      for (final e in raw) {
        if (e is! Map<String, dynamic>) continue;
        final m = LibModel.fromJson(e);
        if (m != null) out.add(m);
      }
      remember(out);
      return out;
    } catch (_) {
      return const <LibModel>[];
    }
  }

  /// 覆盖写整库（先建根目录，root 由测试注入时可能还不存在）。
  Future<void> save(List<LibModel> models) async {
    final f = await _file();
    await f.parent.create(recursive: true);
    await f.writeAsString(
      jsonEncode({
        'version': 1,
        'models': models.map((m) => m.toJson()).toList(),
      }),
    );
    remember(models);
  }

  /// 追加一条：id 已存在 → 原样返回（重复导入同一 OBJ 不产生第二条）；
  /// 同分类同名 → 自动加 (1)(2)…（与 PlanStore 的重名规则一致）。
  Future<List<LibModel>> add(LibModel model) async {
    final list = await load();
    final r = merge(list, [model]);
    await save(r.models);
    return r.models;
  }

  /// 删除一条（按 id），返回删除后的整库。
  Future<List<LibModel>> remove(String id) async {
    final list = (await load()).where((m) => m.id != id).toList();
    await save(list);
    return list;
  }

  /// 只改颜色（主色 / 分色表），其余字段（名字/分类/几何/离地）一律不动。
  /// 改色面板落库用：**不走 [merge]**（merge 会走 uniqueName 改名逻辑，
  /// 改色不该改名）。[mc] 传 {} = 清空分色（回到整件单色）；传 null = 不改。
  /// id 不在库里 → false（调用方提示失败）。
  Future<bool> updateColors(
    String id, {
    int? color,
    Map<String, int>? mc,
  }) async {
    final list = await load();
    final idx = list.indexWhere((m) => m.id == id);
    if (idx < 0) return false;
    list[idx] = list[idx].copyWith(color: color, mc: mc);
    await save(list);
    return true;
  }

  /// 同分类内取不重名的名字：base → base(1) → base(2)…
  static String uniqueName(List<LibModel> list, String base, String cat) {
    var name = base;
    var n = 1;
    bool taken(String s) => list.any((m) => m.cat == cat && m.name == s);
    while (taken(name)) {
      name = '$base($n)';
      n++;
    }
    return name;
  }

  /// 合并导入：id 重复 → 跳过计数；同名同分类 → 加 (1)。规则同 PlanIo 重名。
  /// 导入是轮廓补算的唯一闸口：条目自带 sil → 原样保留（不被重算覆盖）；
  /// 旧文件没带 → 这里用 [LibModel.withSilhouette] 现算（失败留 null，仍可入库）。
  ///
  /// [overwriteExisting]=true 时：id 重复 → **原地覆盖**（id 不变、位置不变），
  /// 平面里 `items[].lib` 的既有引用自动指向新几何；名字冲突检查排除被替换
  /// 的那一条自己（否则同 id 同名会被误判成冲突 → 变成「名(1)」）。
  static LibMergeResult merge(
    List<LibModel> existing,
    List<LibModel> incoming, {
    bool overwriteExisting = false,
  }) {
    final out = <LibModel>[...existing];
    var added = 0;
    var skipped = 0;
    var overwritten = 0;
    for (final m in incoming) {
      final idx = out.indexWhere((x) => x.id == m.id);
      if (idx >= 0) {
        if (!overwriteExisting) {
          skipped++;
          continue;
        }
        // 原地覆盖：id 不变（引用不断）、插回原 index（列表顺序不变）。
        // 先摘掉旧条目再定名：唯一性检查要排除「被替换掉的那一条自己」。
        out.removeAt(idx);
        final replaced = LibModel(
          id: m.id,
          name: uniqueName(out, m.name, m.cat),
          cat: m.cat,
          subCat: m.subCat,
          wM: m.wM,
          dM: m.dM,
          hM: m.hM,
          color: m.color,
          objText: m.objText,
          sil: m.sil,
          // v0.2.7：覆盖导入不能丢离地高度 / 分色表。
          offFloorMm: m.offFloorMm,
          mc: m.mc,
        ).withSilhouette();
        out.insert(idx, replaced);
        overwritten++;
        continue;
      }
      out.add(m.withSilhouette().copyWith(name: uniqueName(out, m.name, m.cat)));
      added++;
    }
    return LibMergeResult(
      models: out,
      added: added,
      skipped: skipped,
      overwritten: overwritten,
    );
  }

  /// 给 3D setPlan 用的 `libs` 载荷：只含本户型 items 引用到的库模型（去重）。
  /// 形状：`[{id, n, obj, w, d, h, c, v, mc, mcv}]`（n=名字，占位回退时显示；
  /// c=占位色；v=几何内容短哈希 → 3D 端几何缓存的版本键，同 id 同尺寸换了 OBJ
  /// 也会重算；mc=按 usemtl 分组的分色表；mcv=颜色版本短哈希 → 改色后 3D
  /// 立刻换色；旧载荷没有 v/mc/mcv ⇒ JS 端拼空串，行为与今天逐字符一致）。
  static Future<List<Map<String, dynamic>>> payloadForPlan(
    FloorPlan plan, {
    LibModelsStore? store,
  }) async {
    final ids = <String>{};
    for (final i in plan.items.values) {
      final id = i.lib;
      if (id != null && id.isNotEmpty) ids.add(id);
    }
    if (ids.isEmpty) return const <Map<String, dynamic>>[];
    final all = await (store ?? LibModelsStore()).load();
    final out = <Map<String, dynamic>>[];
    for (final m in all) {
      if (!ids.contains(m.id)) continue;
      out.add({
        'id': m.id,
        'n': m.name,
        'obj': m.objText,
        'w': m.wM,
        'd': m.dM,
        'h': m.hM,
        // v0.1.38：用条目自己的色（导入时定），旧数据也有散列默认色
        'c': m.color,
        // v0.2.5：几何内容短哈希（md5 前 8 位）→ 3D 端 libCache 的版本键。
        // 同 id 同 w/d/h 但换了 objText 时版本变 → 3D 不再复用旧几何。
        'v': _md5Hex(m.objText).substring(0, 8),
        // v0.2.7：分件上色表（usemtl 组名 → 0xRRGGBB）；空表也照发，
        // JS 端 `lib.mc || {}` 兜底 ⇒ 整件单色。
        'mc': Map<String, int>.from(m.mc),
        // v0.2.7：颜色版本（主色 + 分色表）→ 改色后 key 变 → 3D 立刻换色。
        'mcv': _colorVersionOf(m),
      });
    }
    return out;
  }

  /// 「用户素材」网格的数据源：cat 为空/未知/等于「用户素材」的条目。
  static List<LibModel> userAssetsOf(List<LibModel> all) =>
      all.where((m) => ModelLeaves.isUserAsset(m.cat)).toList(growable: false);
}

/// 统计 [plans] 里有多少个平面 item 引用库模型 [libId]（`items[].lib == libId`
/// 累加；lib 为 null 的 item 不计）。纯函数：删除流程用它定确认框文案
/// （0 → 「无法恢复」；>0 → 「被 N 处引用，将显示占位框」），单测直接钉住。
int countLibRefsInPlans(Iterable<FloorPlan> plans, String libId) {
  var n = 0;
  for (final p in plans) {
    for (final i in p.items.values) {
      if (i.lib == libId) n++;
    }
  }
  return n;
}

/// 合并结果（供 SnackBar 报「导入 X 条，跳过 Y 条重复」）。
class LibMergeResult {
  final List<LibModel> models;
  final int added;
  final int skipped;

  /// 覆盖导入时**原地替换**掉的条目数（默认 0 = 没走覆盖路径）。
  final int overwritten;

  const LibMergeResult({
    required this.models,
    required this.added,
    required this.skipped,
    this.overwritten = 0,
  });
}

/// 模型库文件（jiajia_models.json）的导出/导入信封。
class LibModelsCodec {
  const LibModelsCodec._();

  /// 导出信封：`{app:'jiajia', type:'modelLib', version:1, exportedAt, models:[...]}`。
  /// 每条带 `sil`（旧条目没算过 → 导出时现算；算不出就不写，导入端会再试）。
  static String encodeExport(List<LibModel> models) => jsonEncode({
    'app': 'jiajia',
    'type': 'modelLib',
    'version': 1,
    'exportedAt': DateTime.now().toUtc().toIso8601String(),
    'models': [for (final m in models) m.withSilhouette().toJson()],
  });

  /// 导入解析：type 必须为 modelLib；逐条 schema（id/name/cat/objText 必有）
  /// 不合格的行跳过并计入 [LibImportPayload.invalid]，不因单条脏数据整份失败。
  static LibImportPayload decodeImport(String text) {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) {
      throw const FormatException('不是模型库文件：顶层应为 JSON 对象');
    }
    if (j['type'] != 'modelLib') {
      throw const FormatException('不是模型库文件：type 应为 modelLib');
    }
    final raw = j['models'];
    if (raw is! List) {
      throw const FormatException('模型库文件缺少 models 数组');
    }
    final out = <LibModel>[];
    var invalid = 0;
    for (final e in raw) {
      if (e is! Map<String, dynamic>) {
        invalid++;
        continue;
      }
      final m = LibModel.fromJson(e);
      if (m == null) {
        invalid++;
        continue;
      }
      out.add(m);
    }
    return LibImportPayload(models: out, invalid: invalid);
  }
}

/// 模型库文件解析结果。
class LibImportPayload {
  final List<LibModel> models;

  /// schema 不合格被跳过的条数。
  final int invalid;

  const LibImportPayload({required this.models, required this.invalid});
}

// ---------------- MD5（只在入库 id 用；不新增 pubspec 依赖） ----------------

/// 颜色版本短哈希：主色 + **按 key 排序后**的分色表 ⇒ 8 位 hex。
///
/// v0.2.7：3D 端 libCache 的 key = id|w|d|h|v（v 只哈希 objText）⇒ 改了颜色
/// 但没改几何时会命中旧缓存、颜色不变（实测复现）。这里把「颜色」单独做成
/// 一个版本键 mcv，JS 端把它拼到缓存 key 末尾 ⇒ 改任一颜色都必然换 key。
/// 排序是必须的：Dart Map 迭代序 = 插入序，同样内容不同插入序要同哈希。
String _colorVersionOf(LibModel m) {
  final b = StringBuffer()..write(m.color.toRadixString(16));
  final keys = m.mc.keys.toList()..sort();
  for (final k in keys) {
    b
      ..write('|')
      ..write(k)
      ..write('=')
      ..write(m.mc[k]!.toRadixString(16));
  }
  return _md5Hex(b.toString()).substring(0, 8);
}

const List<int> _md5K = [
  0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, //
  0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
  0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
  0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
  0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
  0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
  0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
  0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
  0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
  0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
  0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
  0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
  0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
  0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
  0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
  0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

const List<int> _md5S = [
  7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, //
  5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
  4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
  6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const int _u32 = 0xFFFFFFFF;

String _md5Hex(String input) {
  final src = utf8.encode(input);
  final bitLen = src.length * 8;
  final zeroPad = (56 - (src.length + 1) % 64 + 64) % 64;
  final msg = Uint8List(src.length + 1 + zeroPad + 8);
  msg.setRange(0, src.length, src);
  msg[src.length] = 0x80;
  var len = bitLen;
  final lenAt = msg.length - 8;
  for (var i = 0; i < 8; i++) {
    msg[lenAt + i] = len & 0xff;
    len >>= 8;
  }

  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  int rotl(int x, int c) => ((x << c) | (x >> (32 - c))) & _u32;

  final words = List<int>.filled(16, 0);
  for (var off = 0; off < msg.length; off += 64) {
    for (var i = 0; i < 16; i++) {
      final p = off + i * 4;
      words[i] =
          msg[p] | (msg[p + 1] << 8) | (msg[p + 2] << 16) | (msg[p + 3] << 24);
    }
    var a = a0, b = b0, c = c0, d = d0;
    for (var i = 0; i < 64; i++) {
      int f;
      int g;
      if (i < 16) {
        f = (b & c) | ((~b & _u32) & d);
        g = i;
      } else if (i < 32) {
        f = (d & b) | ((~d & _u32) & c);
        g = (5 * i + 1) % 16;
      } else if (i < 48) {
        f = b ^ c ^ d;
        g = (3 * i + 5) % 16;
      } else {
        f = c ^ (b | (~d & _u32));
        g = (7 * i) % 16;
      }
      f = (f + a + _md5K[i] + words[g]) & _u32;
      a = d;
      d = c;
      c = b;
      b = (b + rotl(f, _md5S[i])) & _u32;
    }
    a0 = (a0 + a) & _u32;
    b0 = (b0 + b) & _u32;
    c0 = (c0 + c) & _u32;
    d0 = (d0 + d) & _u32;
  }

  final out = StringBuffer();
  for (final w in [a0, b0, c0, d0]) {
    for (var i = 0; i < 4; i++) {
      out.write(((w >> (8 * i)) & 0xff).toRadixString(16).padLeft(2, '0'));
    }
  }
  return out.toString();
}
