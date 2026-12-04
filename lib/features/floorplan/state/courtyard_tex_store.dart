/// 庭院照片素材的落盘/读取（用户素材目录，模式同用户模型文件）。
///
/// 只存**文件名**在户型 JSON（FurnitureItem.tex），文件本体在
/// `<文档目录>/courtyard_tex/<name>.jpg`；导入/导出走 base64 内嵌
/// （见 plan_io 的 tex 附件），文件名保持不变。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../domain/floor_plan.dart';

class CourtyardTexStore {
  const CourtyardTexStore._();

  static const String dirName = 'courtyard_tex';

  /// 测试注入：非空时 root==null 的调用都落到该目录。
  /// widget 测试没有插件注册，getApplicationDocumentsDirectory 会抛
  /// MissingPlatformDirectoryException；生产路径永远为 null（本字段不动）。
  static Directory? debugRoot;

  /// 文件名白名单：只允许字母数字、点、下划线、连字符（防路径穿越）。
  static String safeName(String raw) {
    final base = raw.split(RegExp(r'[\\/]')).last.trim();
    final cleaned = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return '';
    return cleaned.length > 80 ? cleaned.substring(cleaned.length - 80) : cleaned;
  }

  static Future<Directory> directory({Directory? root}) async {
    final base = root ?? debugRoot ?? await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/$dirName');
    if (!await d.exists()) {
      await d.create(recursive: true);
    }
    return d;
  }

  /// 保存一张已处理的 JPEG；返回文件名（不含目录）。
  static Future<String> save(Uint8List jpeg, {Directory? root}) async {
    final d = await directory(root: root);
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    var name = 'tex_$stamp.jpg';
    var i = 0;
    while (await File('${d.path}/$name').exists()) {
      i++;
      name = 'tex_${stamp}_$i.jpg';
    }
    await File('${d.path}/$name').writeAsBytes(jpeg, flush: true);
    return name;
  }

  static Future<Uint8List?> read(String name, {Directory? root}) async {
    final n = safeName(name);
    if (n.isEmpty) return null;
    try {
      final d = await directory(root: root);
      final f = File('${d.path}/$n');
      if (!await f.exists()) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 3D 侧贴图 dataUrl；文件缺失/读失败 → null（走色块）。
  static Future<String?> dataUrl(String name, {Directory? root}) async {
    final bytes = await read(name, root: root);
    if (bytes == null || bytes.isEmpty) return null;
    return 'data:image/jpeg;base64,${base64Encode(bytes)}';
  }

  static Future<bool> remove(String name, {Directory? root}) async {
    final n = safeName(name);
    if (n.isEmpty) return false;
    try {
      final d = await directory(root: root);
      final f = File('${d.path}/$n');
      if (!await f.exists()) return false;
      await f.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 导入：把 base64 附件逐条落盘（文件名不变，同名覆盖）。
  /// 返回成功写出的文件名集合（坏 base64 / 空名跳过，不抛）。
  static Future<Set<String>> adopt(
    Map<String, String> base64ByName, {
    Directory? root,
  }) async {
    final out = <String>{};
    final d = await directory(root: root);
    for (final e in base64ByName.entries) {
      final n = safeName(e.key);
      if (n.isEmpty) continue;
      try {
        final bytes = base64Decode(e.value);
        if (bytes.isEmpty) continue;
        await File('${d.path}/$n').writeAsBytes(bytes, flush: true);
        out.add(n);
      } catch (_) {
        // 坏附件跳过：户型仍能打开，只是该件回退色块
      }
    }
    return out;
  }

  /// 导出：读取一组 tex 文件名 → {文件名: base64}（缺失的跳过）。
  static Future<Map<String, String>> pack(
    Iterable<String> names, {
    Directory? root,
  }) async {
    final out = <String, String>{};
    for (final raw in names.toSet()) {
      final n = safeName(raw);
      if (n.isEmpty) continue;
      final bytes = await read(n, root: root);
      if (bytes == null || bytes.isEmpty) continue;
      out[n] = base64Encode(bytes);
    }
    return out;
  }
}

/// 户型 JSON ↔ 照片附件（顶层键 `texFiles`：{文件名: base64}）。
///
/// 老 app 读新文件：未知顶层键直接忽略（FloorPlan.fromJson 只取已知键）→
/// 兼容铁律不破。导出时把本户型 items 用到的 tex 一并塞进去，单文件即自带
/// 照片；导入时先落盘再解析（照片先就位，3D 首帧就能贴）。
class PlanTexIo {
  const PlanTexIo._();

  static const String key = 'texFiles';

  /// 收集 plan 里 items 引用到的 tex 文件名（去重、去掉坏名）。
  static Set<String> namesOf(FloorPlan plan) {
    final out = <String>{};
    for (final it in plan.items.values) {
      final n = it.tex;
      if (n == null || n.isEmpty) continue;
      final s = CourtyardTexStore.safeName(n);
      if (s.isNotEmpty) out.add(s);
    }
    return out;
  }

  /// 导出文本：plan.toJson + texFiles（缺失文件跳过，不影响导出）。
  static Future<String> encodePlan(FloorPlan plan, {Directory? root}) async {
    final data = plan.toJson();
    final packed = await CourtyardTexStore.pack(namesOf(plan), root: root);
    if (packed.isNotEmpty) data[key] = packed;
    return jsonEncode(data);
  }

  /// v0.2.2：删除物品后回收贴图文件（GC）。
  ///
  /// 调用时机：物品已从 plan 移除之后（此时 plan.items 只剩存活件）。
  /// 规则（保守，不误删）：同一文件名仍被**其他件**引用 → 保留；
  /// 独占（无人引用）→ 删文件。返回 true 表示文件已删除，false 表示
  /// 保留/文件本就不存在/名字非法（调用方不需要区分，静默即可）。
  static Future<bool> releaseTex(FloorPlan plan, String? name,
      {Directory? root}) async {
    final n = name == null ? null : CourtyardTexStore.safeName(name);
    if (n == null || n.isEmpty) return false;
    for (final it in plan.items.values) {
      final t = it.tex;
      if (t == null || t.isEmpty) continue;
      if (CourtyardTexStore.safeName(t) == n) return false; // 共享 → 保留
    }
    return CourtyardTexStore.remove(n, root: root);
  }

  /// 已存文件字节 → 导出文本（main 列表导出走这条；不动原文件）。
  static Future<String> encodeJsonText(String planJson,
      {Directory? root}) async {
    Map<String, dynamic> data;
    try {
      data = jsonDecode(planJson) as Map<String, dynamic>;
    } catch (_) {
      return planJson; // 坏文件原样吐回去，导出流程不背解析责任
    }
    final plan = FloorPlan.fromJsonString(planJson);
    final packed = await CourtyardTexStore.pack(namesOf(plan), root: root);
    if (packed.isNotEmpty) data[key] = packed;
    return jsonEncode(data);
  }

  /// 导入：把文本里的 texFiles 落盘；返回写出的文件名集合。
  static Future<Set<String>> adoptFromJsonText(String text,
      {Directory? root}) async {
    try {
      final data = jsonDecode(text);
      if (data is! Map<String, dynamic>) return const <String>{};
      final raw = data[key];
      if (raw is! Map) return const <String>{};
      final map = <String, String>{};
      raw.forEach((k, v) {
        if (k is String && v is String && v.isNotEmpty) map[k] = v;
      });
      if (map.isEmpty) return const <String>{};
      return await CourtyardTexStore.adopt(map, root: root);
    } catch (_) {
      return const <String>{};
    }
  }
}
