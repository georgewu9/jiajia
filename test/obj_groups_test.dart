import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/obj_groups.dart';

/// v0.2.7：从 OBJ 文本提取 usemtl 组名（纯 Dart，零依赖）。
///
/// 规则与 viewer.js 的 parseOBJ 分组键语义一致：Dart 侧列出的组名 =
/// JS 端 parsed.mats 的名字 ⇒ 改色面板给的组名与 3D 端渲染分组一一对应。
void main() {
  test('10 个不同组名：按首次出现顺序返回，不重复', () {
    const groups = [
      'backsplash',
      'base',
      'counter',
      'drawer',
      'firebox',
      'flue',
      'grate',
      'hood',
      'sidelier',
      'sidetop',
    ];
    final b = StringBuffer();
    for (final g in groups) {
      b
        ..writeln('usemtl $g')
        ..writeln('v 0 0 0')
        ..writeln('v 1 0 0')
        ..writeln('v 0 1 0')
        ..writeln('f 1 2 3');
    }
    expect(usemtlGroupsOf(b.toString()), groups);
  });

  test('同名组出现 3 次 → 只出现 1 次（保序）', () {
    const obj = 'usemtl base\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n'
        'usemtl counter\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n'
        'usemtl base\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n'
        'usemtl base\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), ['base', 'counter']);
  });

  test('没有 usemtl 的纯 v/f OBJ → 空列表（不返回 default）', () {
    const obj = 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), isEmpty);
    expect(usemtlGroupsOf(''), isEmpty);
  });

  test('# 注释行里的 usemtl 不计入', () {
    const obj = '# usemtl fake\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n'
        '   # usemtl fake2\nusemtl base\nv 0 0 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), ['base']);
  });

  test('usemtl 行尾没有名字 → 跳过该行', () {
    const obj = 'usemtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n'
        'usemtl   \nusemtl base\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), ['base']);
  });

  test('usemtl 与名字之间多个空格 / tab → 正常解析', () {
    const obj = 'usemtl   base\nv 0 0 0\nf 1 2 3\n'
        'usemtl\tcounter\nv 0 0 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), ['base', 'counter']);
  });

  test('usemtl base extra → 只取第一个 token', () {
    const obj = 'usemtl base extra\nv 0 0 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), ['base']);
  });

  test('行首不是 usemtl 的其它 tag 不误判（如 usemtlX / myusemtl）', () {
    const obj = 'myusemtl base\nv 0 0 0\nf 1 2 3\n'
        'usemtlX counter\nv 0 0 0\nf 1 2 3\n';
    expect(usemtlGroupsOf(obj), isEmpty);
  });
}
