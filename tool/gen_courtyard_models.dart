/// 把 6 件庭院 v2 参数化低模写进 assets/web/models_ext.js（window.JJ_EXT_MODELS）。
///
/// 只做**文本拼接**：不动既有条目的一个字节（旧条目是生成器产物，数字格式
/// 如 2.10 / 0.91 被测试逐字钉死；整体 jsonDecode→jsonEncode 会把 2.10 变
/// 2.1，属于无意义回归）。已存在的 garden 条目按大括号配平整段替换，可重复跑。
///
/// 用法：
///   dart run tool/gen_courtyard_models.dart            # 写入
///   dart run tool/gen_courtyard_models.dart --check    # 只打印，不写盘
library;

import 'dart:convert';
import 'dart:io';

import 'package:jiajia/features/floorplan/domain/courtyard_models.dart';

/// 顶点预算：常规件 800（历史习惯线）。红枫盆景是特别件——
/// 用户授权用到 ~3000 面以内做富细节（云片/苔藓/尖石分段数拉高），
/// 顶点随之到 ~1500，单独放宽预算并记录在案。
const Map<String, int> _vertexBudget = {'m_courtyard_momiji': 1700};

void main(List<String> args) {
  final check = args.contains('--check');
  final path = 'assets/web/models_ext.js';
  var txt = File(path).readAsStringSync();
  final marker = txt.indexOf('window.JJ_EXT_MODELS');
  if (marker < 0) {
    stderr.writeln('models_ext.js 里找不到 window.JJ_EXT_MODELS');
    exit(1);
  }

  final models = buildAllCourtyardModels();
  stdout.writeln('${'id'.padRight(22)}${'verts'.padLeft(7)}'
      '${'tris'.padLeft(7)}${'vt'.padLeft(6)}  roles');
  for (final m in models) {
    final roles = RegExp(r'^usemtl (\S+)$', multiLine: true)
        .allMatches(m.objText)
        .map((x) => x.group(1))
        .whereType<String>()
        .toList();
    stdout.writeln('${m.id.padRight(22)}${m.vertexCount.toString().padLeft(7)}'
        '${m.triangleCount.toString().padLeft(7)}${m.uvCount.toString().padLeft(6)}'
        '  ${roles.join(',')}');
    if (m.vertexCount > (_vertexBudget[m.id] ?? 800)) {
      stderr.writeln('顶点超预算: ${m.id} = ${m.vertexCount}');
      exit(2);
    }
    final entry = '"${m.id}":${jsonEncode(m.toJson())}';
    final span = _entrySpan(txt, m.id);
    if (span != null) {
      txt = txt.substring(0, span.$1) + entry + txt.substring(span.$2);
    } else {
      // 每次追加后整体长度变化 → objEnd 必须按**当前** txt 重算，
      // 否则第二条新条目会插进上一条的文本中间（静默写坏 JSON）。
      final objEnd = _matchBrace(txt, txt.indexOf('{', marker));
      final head = txt.substring(0, objEnd).replaceFirst(RegExp(r',\s*$'), '');
      final tail = txt.substring(objEnd);
      txt = '$head,$entry$tail';
    }
  }
  final count = RegExp(r'"m_(?:garden|courtyard)_[a-z]+":').allMatches(txt).length;
  stdout.writeln('courtyard entries=$count bytes=${txt.length} '
      '(${(txt.length / 1024).toStringAsFixed(1)} KB)');
  if (check) return;
  File(path).writeAsStringSync(txt);
  stdout.writeln('written: $path');
}

/// 从 [open]（必须是 `{`）起找配对大括号的闭括号下标（跳字符串/转义）。
int _matchBrace(String s, int open) {
  var depth = 0;
  var inStr = false;
  var esc = false;
  for (var i = open; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == 0x5C) {
        esc = true;
      } else if (c == 0x22) {
        inStr = false;
      }
      continue;
    }
    if (c == 0x22) {
      inStr = true;
    } else if (c == 0x7B) {
      depth++;
    } else if (c == 0x7D) {
      depth--;
      if (depth == 0) return i;
    }
  }
  throw StateError('大括号不配平');
}

/// `"id":{...}` 在原文里的 [start, end)（含值对象，不含逗号）。
(int, int)? _entrySpan(String s, String id) {
  final key = '"$id":';
  final i = s.indexOf(key);
  if (i < 0) return null;
  final open = s.indexOf('{', i);
  if (open < 0) return null;
  return (i, _matchBrace(s, open) + 1);
}
