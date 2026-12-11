import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/domain/courtyard_models.dart';
import 'package:jiajia/features/floorplan/domain/floor_plan.dart';
import 'package:jiajia/features/floorplan/domain/model_items.dart';
import 'package:jiajia/features/floorplan/domain/model_silhouettes.dart';
import 'package:jiajia/features/floorplan/domain/obj_parse.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// 庭院 v0.2.4（v2.4）验收：红枫盆景 m_courtyard_momiji（1200×1200×1500）。
///   ① 几何配方：苔藓小岛 + S/之字绞干 + 5 坨压扁云片 + 尖石/叠板/碎石 + 蕨/尖叶；
///   ② bbox 与 spec 0.000mm 偏差（极值落在原语采样点上）；面数落在 2000~2900（特别件授权）；
///   ③ 无悬浮件（连通块落地 + 云片被枝干实体穿透 + 树基嵌进苔藓顶面）；
///   ④ 纯色块：0 vt，八件拍照白名单不变（本件不进）；
///   ⑤ 目录同步：models_ext 71→72、ModelSpec 庭院 22→23、剪影 87→88，老 71 条逐字节不动。
void main() {
  const id = 'm_courtyard_momiji';

  Map<String, dynamic> readExt() {
    final txt = File('assets/web/models_ext.js').readAsStringSync();
    final start = txt.indexOf('{', txt.indexOf('window.JJ_EXT_MODELS'));
    final end = txt.lastIndexOf('}') + 1;
    return jsonDecode(txt.substring(start, end)) as Map<String, dynamic>;
  }

  /// 顶层 `"id":{...}` 的原始文本切片（大括号配平、跳字符串），用于逐字节核验。
  Map<String, String> extRawSpans() {
    final txt = File('assets/web/models_ext.js').readAsStringSync();
    final out = <String, String>{};
    var i = txt.indexOf('{', txt.indexOf('window.JJ_EXT_MODELS'));
    while (i < txt.length) {
      if (txt[i] == '"') {
        final close = txt.indexOf('"', i + 1);
        if (close > i) {
          final key = txt.substring(i + 1, close);
          var k = close + 1;
          while (k < txt.length && txt[k] == ' ') {
            k++;
          }
          if (k < txt.length && txt[k] == ':') {
            k++;
            while (k < txt.length && txt[k] == ' ') {
              k++;
            }
            if (k < txt.length && txt[k] == '{') {
              var depth = 0;
              var inStr = false, esc = false;
              for (var p = k; p < txt.length; p++) {
                final c = txt.codeUnitAt(p);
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
                  if (depth == 0) {
                    out[key] = txt.substring(k, p + 1);
                    i = p;
                    break;
                  }
                }
              }
            }
          }
        }
      }
      i++;
    }
    return out;
  }

  /// FNV-1a 32 位（按 code unit）：跨机器稳定，用来钉死「老条目一个字节没动」。
  int fnv(Iterable<String> parts) {
    var h = 0x811C9DC5;
    for (final s in parts) {
      for (final c in s.codeUnits) {
        h = ((h ^ c) * 16777619) & 0xFFFFFFFF;
      }
    }
    return h;
  }

  /// 解析 OBJ：顶点 + role → 面顶点索引（0-based）。
  (List<List<double>>, Map<String, List<List<int>>>) parseObj(String obj) {
    final vs = <List<double>>[];
    final roles = <String, List<List<int>>>{};
    var cur = 'default';
    for (final line in obj.split('\n')) {
      if (line.startsWith('v ')) {
        vs.add(line.trim().split(RegExp(r'\s+')).skip(1).map(double.parse).toList());
      } else if (line.startsWith('usemtl ')) {
        cur = line.substring(7).trim();
        roles.putIfAbsent(cur, () => []);
      } else if (line.startsWith('f ')) {
        roles.putIfAbsent(cur, () => []).add(line
            .trim()
            .split(RegExp(r'\s+'))
            .skip(1)
            .map((a) => int.parse(a.split('/').first) - 1)
            .toList());
      }
    }
    return (vs, roles);
  }

  /// 某 role 的连通块（共享顶点并查集）。
  List<Set<int>> components(Map<String, List<List<int>>> roles, String role) {
    final parent = <int, int>{};
    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]]!;
        x = parent[x]!;
      }
      return x;
    }

    void union(int a, int b) {
      final ra = find(a), rb = find(b);
      if (ra != rb) parent[ra] = rb;
    }

    final faces = roles[role] ?? const <List<int>>[];
    for (final f in faces) {
      for (final v in f) {
        parent.putIfAbsent(v, () => v);
      }
      union(f[0], f[1]);
      union(f[1], f[2]);
    }
    final groups = <int, Set<int>>{};
    for (final f in faces) {
      groups.putIfAbsent(find(f[0]), () => <int>{}).addAll(f);
    }
    return groups.values.toList();
  }

  bool boxesTouch(Set<int> a, Set<int> b, List<List<double>> vs) {
    double lo(Set<int> s, int k) => s.map((i) => vs[i][k]).reduce(math.min);
    double hi(Set<int> s, int k) => s.map((i) => vs[i][k]).reduce(math.max);
    final eps = 1e-6;
    for (var k = 0; k < 3; k++) {
      if (lo(a, k) > hi(b, k) + eps || lo(b, k) > hi(a, k) + eps) return false;
    }
    return true;
  }

  group('① 几何 / 面数预算 / bbox 铁律', () {
    test('面数 2000~2900（特别件授权）、顶点 ~1200~1500、bbox 与 spec 0.000mm', () {
      final m = buildCourtyardModel(id);
      expect(courtyardDefaultMm[id], (1200, 1200, 1500));
      expect(m.wM, closeTo(1.2, 1e-9));
      expect(m.dM, closeTo(1.2, 1e-9));
      expect(m.hM, closeTo(1.5, 1e-9));

      // 特别件：用户授权用到 ~3000 面以内（常规 400v 习惯线不适用）
      expect(m.triangleCount, greaterThanOrEqualTo(2000));
      expect(m.triangleCount, lessThanOrEqualTo(2900));
      expect(m.vertexCount, greaterThanOrEqualTo(1200));
      expect(m.vertexCount, lessThanOrEqualTo(1600));

      final p = ObjParser.parse(m.objText);
      expect(p.wMm, 1200);
      expect(p.dMm, 1200);
      expect(p.hMm, 1500);
      // 0.000mm 偏差：极值顶点确实落在轴/边界上（不是四舍五入凑出来的）
      expect(p.bboxW - 1.2, 0.0);
      expect(p.bboxD - 1.2, 0.0);
      expect(p.bboxH - 1.5, 0.0);
    });

    test('八 role 面数分布：苔藓岛 1108 / 云片 600 / 主干 248 / 石与配植', () {
      final m = buildCourtyardModel(id);
      final (_, roles) = parseObj(m.objText);
      expect(roles.keys.toSet(),
          {'moss', 'trunk', 'crown', 'cusp', 'slab', 'rubble', 'fern', 'spike'});
      expect(roles['moss']!.length, 1108, reason: '3 丘 dome(16,16)/(14,16)/(8,12)');
      expect(roles['trunk']!.length, 248, reason: '4 段主干 + 3 枝 + 1 细枝');
      expect(roles['crown']!.length, 600, reason: '5 坨 sphere(6,12) ×120');
      expect(roles['cusp']!.length, 48, reason: '尖石两层六面锥');
      expect(roles['slab']!.length, 36, reason: '3 块薄板 ×12');
      expect(roles['rubble']!.length, 96, reason: '2 块碎石 sphere(4,8) ×48');
      expect(roles['fern']!.length, 30, reason: '6 片蕨叶（4+1 面）');
      expect(roles['spike']!.length, 60, reason: '5 根三角锥 ×12');
    });

    test('配方落点：5 坨云片高低错落 + 左枝最远 + 头重脚轻 + 尖石/叠板/配植在位', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      // 5 坨云片各自独立（不互相穿插成糊状）
      expect(components(roles, 'crown').length, 5);
      // 云片中心（mm）：顶 / 中右 / 中左下垂（=左长枝末端所挂，最低）/ 低中 / 小填
      const crowns = <(double, double, double, double)>[
        (118, 1357, 0, 260),
        (370, 1045, 35, 230),
        (-420, 460, 60, 180),
        (0, 640, 30, 210),
        (-150, 1100, -60, 180),
      ];
      for (final c in crowns) {
        // 球心处必有一个「附近」的采样点吗？不——用椭球判定见 ②；这里只看包围盒接触
        final has = vs.any((v) =>
            (v[0] * 1000 - c.$1).abs() <= c.$4 + 1 &&
            (v[2] * 1000 - c.$3).abs() <= c.$4 + 1 &&
            (v[1] * 1000 - c.$2).abs() <= c.$4 * 0.55 + 1);
        expect(has, true, reason: '云片 ${c.$1},${c.$2},${c.$3} 区域空');
      }
      // 头重脚轻：顶坨顶面 = 1500（bbox 顶），最低云片底 ~374.5（中左下垂坨下沿）
      final crownPts = <List<double>>[
        for (final f in roles['crown']!) for (final i in f) vs[i]
      ];
      expect(crownPts.map((v) => v[1]).reduce(math.max) * 1000, closeTo(1500, 0.6));
      expect(crownPts.map((v) => v[1]).reduce(math.min) * 1000, closeTo(361.0, 0.6),
          reason: '最低云片 = 中左下垂坨下沿（460 − 180×0.55）');
      // 左枝伸最远：-x 极值来自中左云片（-600）
      expect(vs.map((v) => v[0]).reduce(math.min) * 1000, closeTo(-600, 0.6));
      // 尖石（左）/ 叠板（中前）/ 蕨（左）/ 尖叶（右）各自连通成件
      expect(components(roles, 'cusp').length, 2, reason: '尖石两层锥');
      expect(components(roles, 'slab').length, 3, reason: '3 块板石');
      expect(components(roles, 'rubble').length, 2, reason: '2 块碎石');
      expect(components(roles, 'fern').length, 6, reason: '6 片蕨叶');
      expect(components(roles, 'spike').length, 5, reason: '5 根尖叶');
    });
  });

  group('② 无悬浮件（0 悬浮）+ 苔藓落地', () {
    test('苔藓三丘落 y=0、顶面 95/115/130，其余件全部坐在顶面或叠在下层件上', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      // 顶面高度函数（mm）与 dome 几何同源
      expect(momijiMossTop(130, 70), closeTo(130, 1e-9));
      expect(momijiMossTop(-140, -180), closeTo(115, 1e-9));
      expect(momijiMossTop(300, 380), closeTo(95, 1e-9));
      // 苔藓底环精确落 0，且没有负 y
      final mossPts = <List<double>>[
        for (final f in roles['moss']!) for (final i in f) vs[i]
      ];
      expect(mossPts.map((v) => v[1]).reduce(math.min), 0.0);
      expect(vs.every((v) => v[1] >= 0.0), true, reason: '不得穿到地面以下');

      // 支撑链：落地（低点 ≤ 苔藓顶面）或与已支撑件的包围盒相交（叠放/串联）
      for (final role in ['cusp', 'slab', 'rubble', 'fern', 'spike', 'trunk']) {
        final comps = components(roles, role);
        // 「落地」判定：件上至少有一个顶点在自己 (x,z) 处的苔藓顶面以下
        // （平板石/斜放件只要求有接触点，不要求整个底面都贴死）。
        final supported = List<bool>.generate(comps.length, (k) {
          return comps[k].any((i) {
            final v = vs[i];
            return v[1] * 1000 <=
                momijiMossTop(v[0] * 1000, v[2] * 1000) + 1e-6;
          });
        });
        var changed = true;
        while (changed) {
          changed = false;
          for (var k = 0; k < comps.length; k++) {
            if (supported[k]) continue;
            for (var j = 0; j < comps.length; j++) {
              if (j == k || !supported[j]) continue;
              if (boxesTouch(comps[k], comps[j], vs)) {
                supported[k] = true;
                changed = true;
                break;
              }
            }
          }
        }
        expect(supported.every((s) => s), true,
            reason: '$role 有悬浮件（${supported.where((s) => !s).length} 块）');
      }
    });

    test('5 坨云片全部被枝干实体穿透（无孤立飘浮叶团）', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      final trunkPts = <List<double>>[
        for (final f in roles['trunk']!) for (final i in f) vs[i]
      ];
      const crowns = <(double, double, double, double)>[
        (118, 1357, 0, 260),
        (370, 1045, 35, 230),
        (-420, 460, 60, 180),
        (0, 640, 30, 210),
        (-150, 1100, -60, 180),
      ];
      for (final c in crowns) {
        final yr = c.$4 * 0.55;
        final hit = trunkPts.where((v) {
          final dx = v[0] * 1000 - c.$1;
          final dy = v[1] * 1000 - c.$2;
          final dz = v[2] * 1000 - c.$3;
          return (dx / c.$4) * (dx / c.$4) +
                  (dy / yr) * (dy / yr) +
                  (dz / c.$4) * (dz / c.$4) <=
              1.0;
        }).length;
        expect(hit, greaterThan(0), reason: '云片 ${c.$1},${c.$2} 没被枝干穿入');
      }
    });
  });

  group('②-b 左长枝水平/下垂（v0.2.4 定点修复）', () {
    /// 左长枝 = role=trunk 里含 -x 极值顶点的那个连通块（cylinderAxis 的两端各
    /// 外伸半个半径 → 每端 8 个环顶点 + 1 个中心点；按 x 排序后前后各半即两端帽）。
    (List<double>, List<double>) leftBranchCaps(
        List<List<double>> vs, Map<String, List<List<int>>> roles) {
      final comps = components(roles, 'trunk');
      final comp = comps.reduce((a, b) {
        final ax = a.map((i) => vs[i][0]).reduce(math.min);
        final bx = b.map((i) => vs[i][0]).reduce(math.min);
        return ax <= bx ? a : b;
      });
      final pts = comp.map((i) => vs[i]).toList()..sort((p, q) => p[0].compareTo(q[0]));
      final half = pts.length ~/ 2;
      List<double> centre(List<List<double>> s) => [
            s.map((p) => p[0]).reduce((a, b) => a + b) / s.length,
            s.map((p) => p[1]).reduce((a, b) => a + b) / s.length,
            s.map((p) => p[2]).reduce((a, b) => a + b) / s.length,
          ];
      return (centre(pts.sublist(0, half)), centre(pts.sublist(half)));
    }

    test('左长枝：分支点 ~0.28~0.35h，末端 y ≤ 分支点 y（水平偏下，不上挑）', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      final (tip, bp) = leftBranchCaps(vs, roles);
      final tipY = tip[1] * 1000, bpY = bp[1] * 1000;
      // 分支点在 0.28~0.35h（420~525mm）
      expect(bpY, greaterThan(420));
      expect(bpY, lessThan(525));
      // 铁律：末端 y ≤ 分支点 y（旧几何 560→796 上挑会挂）
      expect(tipY, lessThanOrEqualTo(bpY),
          reason: '左长枝末端 y=$tipY 不得高于分支点 y=$bpY');
      // 水平跨度必须够长（真·长枝，不是短桩）：≥ 380mm
      final span = (bp[0] - tip[0]).abs() * 1000;
      expect(span, greaterThan(380), reason: '左长枝水平跨度只有 $span mm');
      // 倾角：近水平（≤ 12°），不能是斜上伸
      final deg = math.atan2(bp[1] - tip[1], (bp[0] - tip[0]).abs()) * 180 / math.pi;
      expect(deg.abs(), lessThanOrEqualTo(12),
          reason: '左长枝倾角 ${deg.toStringAsFixed(2)}° 偏离水平');
      // 左长枝伸最远：-x 极值在枝上（不是只有云片伸出去）
      expect(tip[0] * 1000, lessThan(-400),
          reason: '左长枝末端 x=${tip[0] * 1000} 没伸到最左');
    });

    test('末端云片 = 最低云片 = 最左云片（5 坨云片 y 排序钉死）', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      // 每坨云片的球心（bbox 中心）/ 半径
      final blobs = <(double, double, double, double, double)>[];
      for (final comp in components(roles, 'crown')) {
        final p = comp.map((i) => vs[i]).toList();
        final cx = (p.map((q) => q[0]).reduce(math.min) +
                p.map((q) => q[0]).reduce(math.max)) /
            2;
        final cy = (p.map((q) => q[1]).reduce(math.min) +
                p.map((q) => q[1]).reduce(math.max)) /
            2;
        final cz = (p.map((q) => q[2]).reduce(math.min) +
                p.map((q) => q[2]).reduce(math.max)) /
            2;
        final r = (p.map((q) => q[0]).reduce(math.max) -
                p.map((q) => q[0]).reduce(math.min)) /
            2;
        blobs.add((cx * 1000, cy * 1000, cz * 1000, r * 1000,
            p.map((q) => q[1]).reduce(math.min) * 1000));
      }
      expect(blobs.length, 5);
      // 球心 y 升序 → 最低的一坨
      final byY = blobs.toList()..sort((a, b) => a.$2.compareTo(b.$2));
      expect(byY.first.$2, closeTo(460, 0.6), reason: '最低云片球心 y');
      // 同一坨也必须是最左的（末端云片 = 左端云片）
      final byX = blobs.toList()..sort((a, b) => a.$1.compareTo(b.$1));
      expect(byX.first.$1, closeTo(-420, 0.6), reason: '最左云片球心 x');
      expect(byY.first.$1, closeTo(byX.first.$1, 0.001),
          reason: '最低云片必须就是最左那坨');
      // 下沿也最低（垂冠：云片下沿 = 361）
      final byBottom = blobs.toList()..sort((a, b) => a.$5.compareTo(b.$5));
      expect(byBottom.first.$5, closeTo(361.0, 0.6));
      expect(byBottom.first.$1, closeTo(-420, 0.6));
      // 顶坨顶面仍是 1500（头重脚轻，bbox 不超 h）
      final top = blobs.reduce((a, b) => a.$5 > b.$5 ? a : b);
      expect(top.$5, lessThanOrEqualTo(1500.6));
      expect(vs.map((v) => v[1]).reduce(math.max) * 1000, closeTo(1500, 0.6));
    });

    test('左长枝末端坐进最低云片（无悬浮、无脱节）', () {
      final m = buildCourtyardModel(id);
      final (vs, roles) = parseObj(m.objText);
      final (tip, bp) = leftBranchCaps(vs, roles);
      // 最低云片椭球 (cx=-420, cy=460, cz=60, r=180, squashY=0.55)
      const cx = -420.0, cy = 460.0, cz = 60.0, r = 180.0, yr = 180.0 * 0.55;
      double inside(List<double> p) {
        final dx = (p[0] * 1000 - cx) / r;
        final dy = (p[1] * 1000 - cy) / yr;
        final dz = (p[2] * 1000 - cz) / r;
        return dx * dx + dy * dy + dz * dz;
      }
      // 枝干端帽有顶点落进最低云片 → 枝与云片实体相交（不是浮在空中）
      final trunkPts = <List<double>>[
        for (final f in roles['trunk']!) for (final i in f) vs[i]
      ];
      expect(trunkPts.where((v) => inside(v) <= 1.0).length, greaterThan(0),
          reason: '最低云片没被枝干穿入（会读成悬浮）');
      // 分支点与主干折点相接（左长枝不是凭空长出来的）
      expect((bp[0] * 1000 - (-28)).abs(), lessThan(30));
      expect((bp[1] * 1000 - 500).abs(), lessThan(30));
    });
  });

  group('③ 纯色块 / 目录同步', () {
    test('0 vt：每个面都是纯 f a b c，八件拍照白名单不变', () {
      final m = buildCourtyardModel(id);
      expect(m.uvCount, 0);
      expect(m.uvRoles, isEmpty);
      for (final line in m.objText.split('\n')) {
        if (line.startsWith('f ')) {
          expect(line.contains('/'), false, reason: '纯色块不该带 vt: $line');
        }
      }
      expect(CourtyardModels.texRoles.length, 8);
      expect(CourtyardModels.isTexModel(id), false, reason: '本件不进拍照白名单');
      expect(CourtyardModels.texRoleOf(id), isNull);
    });

    test('models_ext.js：模块整理删 5 条 + 内置用户模型 8 条后共 75 条，momiji 十条键 schema、OBJ 与生成器逐字一致', () {
      final ext = readExt();
      expect(ext.length, 75);
      final e = ext[id] as Map<String, dynamic>;
      expect(e.keys.toSet(),
          {'n', 'n_en', 'cat', 'cat_en', 'w', 'd', 'h', 'c', 'o', 'mc'});
      expect(e['n'], '红枫盆景');
      expect(e['n_en'], 'Red Maple Bonsai');
      expect(e['cat'], '庭院');
      expect(e['cat_en'], 'Courtyard');
      expect(e['w'], 1.2);
      expect(e['d'], 1.2);
      expect(e['h'], 1.5);
      expect(e['o'], buildCourtyardModel(id).objText);
      final mc = (e['mc'] as Map<String, dynamic>).cast<String, String>();
      expect(mc['crown'], '0xC23B22');
      expect(mc['trunk'], '0x6E5B4E');
      expect(mc['moss'], '0x5E7A3E');
      expect(mc['cusp'], '0x5A5A58');
      expect(mc['slab'], '0x9A9A94');
      expect(mc['rubble'], '0x7A7A76');
      expect(mc['fern'], '0x6FA050');
      expect(mc['spike'], '0x4E8A4E');
    });

    test('ModelSpec：庭院 25 件、总 104（模块整理删 3 件庭院素材 + 内置用户模型 8 件后）', () {
      expect(ModelItems.ofCategory('庭院').length, 25);
      expect(ModelItems.all.length, 104);
      final s = ModelItems.byId(id)!;
      expect(s.category, '庭院');
      expect(s.label, '红枫盆景');
      expect(s.place, ModelPlace.floor);
      expect(s.floorKind, FurnitureKind.asset);
      expect(s.modelId, id);
      expect(s.specWmm, 1200);
      expect(s.specDmm, 1200);
      expect(s.specHmm, 1500);
      expect(s.specText, '1200×1200×1500');
      expect(AppI18n.t('model_$id'), '红枫盆景');
      final en = AppI18n.t('model_$id', lang: 'en');
      expect(en, 'Red Maple Bonsai');
      expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(en), false, reason: '英文名混入中文');
    });

    test('2D 剪影 87→92：轮廓铺满 0..1 外包（苔藓丘是俯视主体；+内置用户模型 8 条、-4 条已删孤儿）', () {
      expect(modelSilhouettes.length, 92);
      final sil = silhouetteFor(id);
      expect(sil, isNotNull);
      final pts = sil!.outer.expand((l) => l).toList();
      var minU = 1.0, maxU = 0.0, minV = 1.0, maxV = 0.0;
      for (var i = 0; i < pts.length; i += 2) {
        minU = math.min(minU, pts[i]);
        maxU = math.max(maxU, pts[i]);
        minV = math.min(minV, pts[i + 1]);
        maxV = math.max(maxV, pts[i + 1]);
      }
      expect(minU, lessThan(0.02), reason: 'u min');
      expect(minV, lessThan(0.02), reason: 'v min');
      expect(maxU, greaterThan(0.98), reason: 'u max');
      expect(maxV, greaterThan(0.98), reason: 'v max');
    });
  });

  group('④ 老条目 models_ext 逐字节不动（模块整理删 5 改 2 后）', () {
    test('64 条原文拼接的 FNV-1a 与基线一致（任何字节漂移都会挂）', () {
      // 模块整理：删 5 条（frenchDoors/sassafras/garden_tree/maple/frame_vatican）、
      // 改 2 条冰箱（fridge_2/refrigerator）；momiji + 内置用户模型 8 条为新增。
      // 余 64 条须逐字节不动（新增条目另有字段级校验，不进本基线）。
      final spans = extRawSpans();
      const changed = {
        'm_courtyard_momiji',
        'm_furn_fridge_2',
        'm_furn_refrigerator',
        'm_courtyard_bbq_grill',
        'm_furn_cn_round_table',
        'm_courtyard_peach_blossom',
        'm_courtyard_japanese_maple',
        'm_courtyard_momiji_bonsai',
        'm_courtyard_pavilion',
        'm_furn_tv_wall',
        'm_furn_us_vanity_dressing_table',
      };
      final oldIds = spans.keys.where((k) => !changed.contains(k)).toList();
      expect(oldIds.length, 64, reason: '老条目数变了');
      expect(fnv([for (final k in oldIds) spans[k]!]), 0x05771741,
          reason: '老 64 条 models_ext 有字节级改动');
    });

    test('10 件庭院老模型 OBJ 仍与生成器逐字一致（原语未被改坏；garden_tree/maple 已下线跳过）',
        () {
      final ext = readExt();
      for (final oldId in CourtyardModels.all.where(ext.containsKey)) {
        if (oldId == id) continue;
        expect((ext[oldId] as Map<String, dynamic>)['o'],
            buildCourtyardModel(oldId).objText,
            reason: '$oldId OBJ 漂移（原语行为变了？）');
      }
    });
  });

  group('⑤ UI：庭院菜单 25 件（无拍照入口）', () {
    testWidgets('菜单含「红枫盆景」，拍照白名单仍是 8 件', (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ));
      await tester.pump();
      await tester.tap(find.text('模块'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('庭院'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('庭院 · 素材（25 件）'), findsOneWidget);
      expect(find.text('红枫盆景'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('摆放后尺寸面板没有拍照/相册入口（纯色块）', (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1.0;
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ));
      await tester.pump();
      await tester.tap(find.text('建房'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('创建房间'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final plan0 = container.read(editorDocProvider).plan;
      var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
      for (final w in plan0.walls.values) {
        minX = math.min(minX, math.min(w.a.dx, w.b.dx));
        maxX = math.max(maxX, math.max(w.a.dx, w.b.dx));
        minY = math.min(minY, math.min(w.a.dy, w.b.dy));
        maxY = math.max(maxY, w.b.dy);
      }
      final roomC = Vec2((minX + maxX) / 2, (minY + maxY) / 2);
      final iid = plan0.newId('i');
      container.read(editorDocProvider.notifier).mutate((p) {
        p.items[iid] = FurnitureItem(
          id: iid,
          kind: FurnitureKind.asset,
          pos: roomC,
          modelId: id,
        );
      });
      await tester.pump();
      final cRect = tester.getRect(find.byKey(const ValueKey('cv')));
      final mW = maxX - minX + 2, mH = maxY - minY + 2;
      final ppm = math.min(cRect.width / mW, cRect.height / mH);
      final pt = Offset(
            (cRect.width - mW * ppm) / 2 - minX * ppm + roomC.dx * ppm,
            (cRect.height - mH * ppm) / 2 - minY * ppm + roomC.dy * ppm,
          ) +
          cRect.topLeft;
      await tester.tapAt(pt);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('改尺寸'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('courtyard_photo_camera')), findsNothing,
          reason: '纯色块不该有拍照入口');
      expect(find.byKey(const ValueKey('courtyard_photo_gallery')), findsNothing);
      expect(find.text('离地高度 (mm)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
