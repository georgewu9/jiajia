// v0.1.38 模型导入导出体系：单件模型 JSON + 用户模型全量 JSON。
//
// 与旧 LibModelsCodec（jiajia_models.json，type=modelLib）的关系：
//   · 旧信封仍保留（家具 sheet 的「导出/导入模型库」按钮没动，兼容旧文件）；
//   · 新单件格式带 cat/subCat/颜色/mm 尺寸，用于「长按 tile 导出」；
//   · 新全量格式 type=userModels，只含用户模型，条目主键叫 libId。
//
// 所有解析都宽容：缺字段的条目跳过并计数，不让一条脏数据毁掉整包。
// 几何闸（5000 面/300KB）不在这里判——由 UserModelMerger 在入库前走 ObjParser。
import 'dart:convert';

import '../domain/floor_plan.dart' show FurnitureCatalog;
import '../domain/model_asset_text.dart';
import '../domain/model_items.dart';
import '../domain/model_leaves.dart';
import '../domain/model_silhouettes.dart';
import '../domain/obj_parse.dart';
import 'lib_models_store.dart';
import '../../../app/i18n.dart';

/// 一件可搬运的模型（单件导出 / 全量导出的公共形状，mm 尺寸）。
class ModelTransferItem {
  final String id;
  final String name;
  final String cat;
  final String? subCat;
  final int wmm;
  final int dmm;
  final int hmm;
  final int color;
  final String objText;

  /// 2D 俯视轮廓（P2）：单件 JSON 的 `sil` 字段；导入时原样入库，
  /// 缺省 → 入库/导出链路用 OBJ 现算（见 [LibModel.withSilhouette]）。
  final ModelSilhouette? sil;

  /// 默认离地高度（mm，JSON 键 'off'）；null = 落地 0。
  /// 与 [FurnitureItem.offFloorMm] / [ModelSpec.offFloorMm] 同名同义。
  final int? offFloorMm;

  /// 按 usemtl 组的分色表（组名 → 0xRRGGBB）；**空 map = 整件单色**。
  final Map<String, int> mc;

  const ModelTransferItem({
    required this.id,
    required this.name,
    required this.cat,
    this.subCat,
    required this.wmm,
    required this.dmm,
    required this.hmm,
    required this.color,
    required this.objText,
    this.sil,
    this.offFloorMm,
    this.mc = const {},
  });

  LibModel toLibModel() => LibModel(
    id: id,
    name: name,
    cat: cat,
    subCat: subCat,
    wM: wmm / 1000,
    dM: dmm / 1000,
    hM: hmm / 1000,
    color: color,
    objText: objText,
    sil: sil,
    offFloorMm: offFloorMm,
    mc: mc,
  );

  /// 导入到某个叶子菜单时，归属以菜单为准（cat/subCat 覆盖文件里的值）。
  ModelTransferItem retarget({required String cat, String? subCat}) =>
      ModelTransferItem(
        id: id,
        name: name,
        cat: cat,
        subCat: subCat,
        wmm: wmm,
        dmm: dmm,
        hmm: hmm,
        color: color,
        objText: objText,
        sil: sil,
        offFloorMm: offFloorMm,
        mc: mc,
      );

  /// 用户库条目 → 可搬运条目：带 sil（条目没算过就现算，导出文件总能带上）。
  static ModelTransferItem fromLibModel(LibModel m) => ModelTransferItem(
    id: m.id,
    name: m.name,
    cat: m.cat,
    subCat: m.subCat,
    wmm: (m.wM * 1000).round(),
    dmm: (m.dM * 1000).round(),
    hmm: (m.hM * 1000).round(),
    color: m.color,
    objText: m.objText,
    sil: m.sil ?? ModelSilhouette.tryFromObjText(m.objText),
    offFloorMm: m.offFloorMm,
    mc: m.mc,
  );

  /// 系统 ModelSpec → 可搬运条目。
  /// [asset] 为 models.js/models_ext.js 里按 modelId 查到的真几何；查不到
  /// （柱/楼梯等程序化件）→ 按规格尺寸生成占位盒 OBJ，仍可导入/渲染。
  static ModelTransferItem fromSpec(
    ModelSpec m, {
    required String cat,
    String? subCat,
    AssetModel? asset,
  }) {
    final (w, d, h) = dimsOfSpec(m);
    final obj = asset?.objText ??
        placeholderBox(wmm: w, dmm: d, hmm: h, name: m.label);
    return ModelTransferItem(
      id: m.modelId ?? m.id,
      name: m.label,
      cat: cat,
      subCat: subCat,
      wmm: w,
      dmm: d,
      hmm: h,
      color: asset?.color ?? colorOfSpec(m),
      objText: obj,
      // 优先查 P1 生成表（内置件与生成器逐点一致）；表里没有（程序化件/
      // 占位盒）再用 Dart 算法对同一份 OBJ 现算。
      sil: silhouetteFor(m.modelId) ?? ModelSilhouette.tryFromObjText(obj),
      // v0.2.7：内置件的默认离地（如遮阳棚 1500 / 梁 2400）随导出带出去。
      offFloorMm: m.offFloorMm,
      // v0.2.7（E3）：内置件的分色表（models.js / models_ext.js 的 'mc'）。
      mc: asset?.mc ?? const {},
    );
  }

  /// 单件文件格式（扁平 10 键，直接给用户看/手改）：
  /// `{id,name,cat,subCat,wmm,dmm,hmm,color,objText,sil}`；subCat 可空时省略、
  /// sil 算不出时省略（导入端会再算）；v0.2.7 起可带 `off`（默认离地 mm）
  /// 与 `mc`（按 usemtl 分组的分色表）。
  Map<String, dynamic> toSingleJson() => {
    'id': id,
    'name': name,
    'cat': cat,
    if (subCat != null && subCat!.isNotEmpty) 'subCat': subCat,
    'wmm': wmm,
    'dmm': dmm,
    'hmm': hmm,
    'color': color,
    'objText': objText,
    if (sil != null) 'sil': sil!.toJson(),
    if (offFloorMm != null) 'off': offFloorMm,
    if (mc.isNotEmpty)
      'mc': {for (final e in mc.entries) e.key: colorHexString(e.value)},
  };

  String encodeSingle() => jsonEncode(toSingleJson());

  /// 宽容解析单件：id/objText 必有；name 缺 → id；cat 缺 → 用户素材；
  /// 尺寸支持 wmm/… 或旧式 wM/…（米）；尺寸缺失 → 0（入库时由 LibModel 走 bbox）。
  static ModelTransferItem? fromJsonMap(Map<String, dynamic> j) {
    final id = j['id'];
    final obj = j['objText'];
    if (id is! String || id.trim().isEmpty) return null;
    if (obj is! String || obj.trim().isEmpty) return null;
    final nameRaw = j['name'];
    final name = (nameRaw is String && nameRaw.trim().isNotEmpty)
        ? nameRaw.trim()
        : id.trim();
    final catRaw = j['cat'];
    final cat = (catRaw is String && catRaw.trim().isNotEmpty)
        ? catRaw.trim()
        : ModelLeaves.userAssets;
    final subRaw = j['subCat'];
    final subCat =
        (subRaw is String && subRaw.trim().isNotEmpty) ? subRaw.trim() : null;

    int mm(Object? raw, Object? meters) {
      if (raw is num && raw.isFinite && raw > 0) return raw.round();
      if (meters is num && meters.isFinite && meters > 0) {
        return (meters * 1000).round();
      }
      return 0;
    }

    final colorRaw = j['color'];
    // v0.2.7（E5）：主色兼容字符串（'0x6B4A2E' / '#RRGGBB'）—— 交付链路
    // （glb2transfer.py）写的就是字符串，旧解析只认 num 会把颜色丢掉。
    final color =
        parseColorValue(colorRaw) ?? ModelLeaves.defaultColor(id.trim());

    // v0.2.7：默认离地（mm，JSON 键 'off'）—— 缺失/坏值 → null（旧文件不变，
    // 放置时按 0 落地）；非整数取整；负数丢弃。
    final offRaw = j['off'];
    final off = (offRaw is num && offRaw.isFinite && offRaw >= 0)
        ? offRaw.round()
        : null;

    // v0.2.7：分件上色表（宽容解析：坏项只丢单项；整体为空 → {} = 整件单色）。
    final mc = parseMcMap(j['mc']);

    // sil：宽容解析（有则原样保留，坏形状当没有；入库时 merge 会补算）。
    ModelSilhouette? sil;
    final silRaw = j['sil'];
    if (silRaw is Map) {
      try {
        sil = ModelSilhouette.fromJson(Map<String, dynamic>.from(silRaw));
      } catch (_) {
        sil = null;
      }
    }

    return ModelTransferItem(
      id: id.trim(),
      name: name,
      cat: cat,
      subCat: subCat,
      wmm: mm(j['wmm'], j['wM']),
      dmm: mm(j['dmm'], j['dM']),
      hmm: mm(j['hmm'], j['hM']),
      color: color,
      objText: obj,
      sil: sil,
      offFloorMm: off,
      mc: mc,
    );
  }

  /// 全量文件里的一条：主键 libId（兼容 id）。
  static ModelTransferItem? fromAllEntry(Map<String, dynamic> j) {
    final libId = j['libId'] ?? j['id'];
    if (libId is! String || libId.trim().isEmpty) return null;
    final merged = <String, dynamic>{...j, 'id': libId};
    return fromJsonMap(merged);
  }

  /// 系统 ModelSpec 的尺寸（mm）：门窗 = 宽×150×高；floor = 显式规格 >
  /// 家具目录 > 600 占位。
  static (int, int, int) dimsOfSpec(ModelSpec m) {
    if (m.place == ModelPlace.wall) {
      return (m.defaultWmm, 150, m.heightMm);
    }
    final w = m.specWmm, d = m.specDmm, h = m.specHmm;
    if (w != null && d != null && h != null) return (w, d, h);
    final k = m.floorKind;
    final s = k == null ? null : FurnitureCatalog.spec[k];
    if (s != null) {
      return ((s.$1 * 1000).round(), (s.$2 * 1000).round(), (s.$3 * 1000).round());
    }
    return (600, 600, 600);
  }

  /// 系统 ModelSpec 的颜色：模型包 c > 家具目录占位色 > 灰。
  static int colorOfSpec(ModelSpec m) {
    final k = m.floorKind;
    final s = k == null ? null : FurnitureCatalog.spec[k];
    return s?.$4 ?? 0x8B93A5;
  }

  /// 12 面长方体占位 OBJ（米制坐标，xyz 与 bbox 语义一致）。
  static String placeholderBox({
    required int wmm,
    required int dmm,
    required int hmm,
    String name = 'placeholder',
  }) {
    String f(double v) {
      final s = v.toStringAsFixed(4);
      return s.endsWith('.0000') ? s.substring(0, s.length - 5) : s;
    }

    final x = f(wmm / 1000);
    final z = f(dmm / 1000);
    final y = f(hmm / 1000);
    final safeName = name.replaceAll(RegExp(r'\s+'), '_');
    return '# jiajia placeholder box ${wmm}x${dmm}x${hmm}mm\n'
        'o $safeName\n'
        'v 0 0 0\nv $x 0 0\nv $x 0 $z\nv 0 0 $z\n'
        'v 0 $y 0\nv $x $y 0\nv $x $y $z\nv 0 $y $z\n'
        'f 1 2 3\nf 1 3 4\nf 5 6 7\nf 5 7 8\n'
        'f 1 2 6\nf 1 6 5\nf 2 3 7\nf 2 7 6\n'
        'f 3 4 8\nf 3 8 7\nf 4 1 5\nf 4 5 8\n';
  }
}

/// 单件文件解析（顶层必须是一个 JSON 对象）。
class ModelTransferCodec {
  const ModelTransferCodec._();

  static ModelTransferItem decodeSingle(String text) {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) {
      throw FormatException(t('not_single_model_file'));
    }
    if (j['models'] is List) {
      throw FormatException(t('is_full_model_file'));
    }
    final item = ModelTransferItem.fromJsonMap(j);
    if (item == null) {
      throw FormatException(t('single_model_missing_fields'));
    }
    return item;
  }
}

/// 用户模型全量导出信封：`{app, type:'userModels', version:1, exportedAt, models}`。
class UserModelExportCodec {
  const UserModelExportCodec._();

  static const String type = 'userModels';
  static const String fileName = '用户模型_全量.json';

  /// 全量导出：每条带 `sil`（旧条目没算过 → 导出时现算；算不出省略）。
  /// v0.2.7：同时带 `off`（默认离地 mm）与 `mc`（分件上色表）。
  static String encodeAll(List<LibModel> models) => jsonEncode({
    'app': 'jiajia',
    'type': type,
    'version': 1,
    'exportedAt': DateTime.now().toUtc().toIso8601String(),
    'models': [
      for (final m in models.map((x) => x.withSilhouette()))
        {
          'libId': m.id,
          'name': m.name,
          'cat': m.cat,
          if (m.subCat != null && m.subCat!.isNotEmpty) 'subCat': m.subCat,
          'wmm': (m.wM * 1000).round(),
          'dmm': (m.dM * 1000).round(),
          'hmm': (m.hM * 1000).round(),
          'color': m.color,
          'objText': m.objText,
          if (m.sil != null) 'sil': m.sil!.toJson(),
          if (m.offFloorMm != null) 'off': m.offFloorMm,
          if (m.mc.isNotEmpty)
            'mc': {
              for (final e in m.mc.entries) e.key: colorHexString(e.value),
            },
        },
    ],
  });
}

/// 全量文件解析结果：合格条目 + 被跳过的脏条目数。
class UserModelImportPayload {
  final List<LibModel> models;
  final int invalid;

  const UserModelImportPayload({required this.models, required this.invalid});
}

class UserModelImportCodec {
  const UserModelImportCodec._();

  static UserModelImportPayload decode(String text) {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) {
      throw FormatException(t('not_user_model_file'));
    }
    if (j['type'] != UserModelExportCodec.type) {
      throw FormatException(t('bad_user_model_type'));
    }
    final raw = j['models'];
    if (raw is! List) {
      throw FormatException(t('user_model_missing_models'));
    }
    final out = <LibModel>[];
    var invalid = 0;
    for (final e in raw) {
      if (e is! Map<String, dynamic>) {
        invalid++;
        continue;
      }
      final item = ModelTransferItem.fromAllEntry(e);
      if (item == null) {
        invalid++;
        continue;
      }
      out.add(item.toLibModel());
    }
    return UserModelImportPayload(models: out, invalid: invalid);
  }
}

/// 入库结果（供 SnackBar 报「导入 N 件，跳过 M 件」）。
class UserModelMergeResult {
  final List<LibModel> models;
  final int added;

  /// 重复 id + 无效条目（解析失败/缺字段/超闸）。
  final int skipped;
  final int invalid;

  /// 覆盖导入时**原地替换**掉的条目数（默认 0 = 没走覆盖路径）。
  final int overwritten;

  const UserModelMergeResult({
    required this.models,
    required this.added,
    required this.skipped,
    required this.invalid,
    this.overwritten = 0,
  });
}

/// 入库动作：几何闸 + 去重 + 落盘（UI 与单测共用）。
class UserModelMerger {
  const UserModelMerger._();

  /// 批量：逐条走 ObjParser 闸（5000 面/300KB），失败计入 invalid；
  /// id 已存在 → 跳过；同名同分类 → 名字加 (1)（LibModelsStore.merge 规则）。
  /// [overwriteExisting]=true 时：id 已存在 → 原地覆盖（id 不变、位置不变）。
  static Future<UserModelMergeResult> merge(
    LibModelsStore store,
    List<LibModel> incoming, {
    int invalid = 0,
    bool overwriteExisting = false,
  }) async {
    final existing = await store.load();
    var bad = invalid;
    final ok = <LibModel>[];
    for (final m in incoming) {
      try {
        ObjParserGate.check(m.objText);
        ok.add(m);
      } catch (_) {
        bad++;
      }
    }
    final r = LibModelsStore.merge(
      existing,
      ok,
      overwriteExisting: overwriteExisting,
    );
    if (r.overwritten > 0) {
      // 2D 名字缓存是只增的静态表 → 覆盖的 id 先忘掉旧名（save 会写回新名）。
      for (final m in ok) {
        if (existing.any((x) => x.id == m.id)) {
          LibModelsStore.forget(m.id);
        }
      }
    }
    await store.save(r.models);
    return UserModelMergeResult(
      models: r.models,
      added: r.added,
      skipped: r.skipped + bad,
      invalid: bad,
      overwritten: r.overwritten,
    );
  }
}

/// 单件入库结果。
enum SingleImportStatus { added, duplicate, rejected, overwritten }

class SingleImportResult {
  final SingleImportStatus status;
  final LibModel? model;
  final String? message;

  const SingleImportResult(this.status, {this.model, this.message});
}

/// 单件入库：先过闸，再按 id 去重（撞已有 id 跳过）。
class SingleModelImporter {
  const SingleModelImporter._();

  /// [overwrite]=true 时：id 已存在 → **原地覆盖**那条（id 不变，平面里的引用
  /// 自动指向新几何），返回 [SingleImportStatus.overwritten] + 覆盖后的 model。
  /// overwrite=false（默认）→ 行为不变：返回 duplicate，**不写库**。
  static Future<SingleImportResult> add(
    LibModelsStore store,
    ModelTransferItem item, {
    bool overwrite = false,
  }) async {
    try {
      ObjParserGate.check(item.objText);
    } on ObjParseException catch (e) {
      return SingleImportResult(
        SingleImportStatus.rejected,
        message: e.message,
      );
    }
    final existing = await store.load();
    if (existing.any((m) => m.id == item.id)) {
      if (!overwrite) {
        return SingleImportResult(
          SingleImportStatus.duplicate,
          model: existing.firstWhere((m) => m.id == item.id),
        );
      }
      // 覆盖：走 merge 的原地替换路径（id/位置不变，名字冲突排除自己）。
      final r = LibModelsStore.merge(
        existing,
        [item.toLibModel()],
        overwriteExisting: true,
      );
      // 2D 名字缓存是只增的静态表 → 覆盖后忘掉旧名（save 会写回新名）。
      LibModelsStore.forget(item.id);
      await store.save(r.models);
      final saved = r.models.firstWhere(
        (m) => m.id == item.id,
        orElse: () => item.toLibModel(),
      );
      return SingleImportResult(SingleImportStatus.overwritten, model: saved);
    }
    final list = await store.add(item.toLibModel());
    final saved = list.firstWhere(
      (m) => m.id == item.id,
      orElse: () => item.toLibModel(),
    );
    return SingleImportResult(SingleImportStatus.added, model: saved);
  }
}

/// 5000 面 / 300KB 闸的直通口（不放宽）。单独包一层是为了让测试和 UI
/// 都只说「过闸」，不重复拼 ObjParser 调用。
///
/// v0.1.44：闸从 `parse` 拆到 [ObjParser.gate] —— `parse` 现在能吃 10MB 大文件
/// （OBJ 流程要先收进来再减面），只有「直接入库」（单件/全量 JSON）还走这道闸。
class ObjParserGate {
  const ObjParserGate._();

  static void check(String objText) => ObjParser.gate(objText);
}
