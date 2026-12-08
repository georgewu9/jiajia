// 从 OBJ 文本提取 usemtl 组名（纯 Dart、零依赖、可单测）。
//
// 用途：模型库长按 → 改色面板要给用户列出「分件（usemtl 组）」清单，
// Dart 侧此前没有任何读 usemtl 的能力（ObjParser 只数 v/f，减面器直接丢掉
// usemtl），JS 侧 viewer.js 的 parseOBJ 才按组切面 ⇒ 这里补一份最小实现，
// 语义与 viewer.js 的 parseOBJ 分组键对齐（行首 usemtl + 第一个空白分隔 token）。
//
// 三条边界（面板据此提示用户）：
//  ① 没有 usemtl 的 OBJ 返回**空列表**（不是 ['default']）：JS 端 cur 的初值
//     'default' 是隐式组（没有 usemtl 行的面都归它），不是用户可选的分组名；
//     面板对这类件只显示「整件主色」一行。
//  ② 被自动减面过的导入件**没有 usemtl**（obj_decimate.dart 只写 v/f）→
//     同样是空列表，只能改整件主色。
//  ③ 组名**大小写敏感**（'Base' 与 'base' 是两组），与 JS 端一致。
//
// 解析规则：逐行 trim → 跳过空行与 '#' 开头的注释行 → 行首匹配 'usemtl'
// （且其后必须是空白或行尾，避免把 'usemtlX' 误当组名）→ 取其后第一个
// 空白分隔 token 为组名 → 名字为空则跳过 → 结果去重且保序（首次出现顺序）。
List<String> usemtlGroupsOf(String objText) {
  final out = <String>[];
  for (final raw in objText.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (!line.startsWith('usemtl')) continue;
    // 'usemtl' 后必须跟空白（或行尾）：'usemtlX' 不是 usemtl 指令。
    if (line.length > 6 && !_isSpace(line[6])) continue;
    final rest = line.substring(6).trim();
    if (rest.isEmpty) continue;
    final name = rest.split(RegExp(r'\s+')).first;
    if (name.isEmpty) continue;
    if (!out.contains(name)) out.add(name);
  }
  return out;
}

bool _isSpace(String c) => c == ' ' || c == '\t' || c == '\r';
