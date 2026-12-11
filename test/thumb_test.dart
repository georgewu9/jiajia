// 缩略图防漏测试：每个带 modelId 且 JS 里有 'o' 的 spec 必须有对应缩略图文件。
// 由 tool/thumb_gen.py 生成（assets/models3d/thumb_<modelId>.png）。
// 新增内置模型时跑生成脚本即可，不需要手工维护本测试（按 spec 自动断言）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/model_items.dart';

void main() {
  test('缩略图覆盖所有有 modelId 的 spec（防漏生成）', () {
    final ext = File('assets/web/models_ext.js').readAsStringSync();
    final mod = File('assets/web/models.js').readAsStringSync();
    final missing = <String>[];
    for (final spec in ModelItems.all) {
      final mid = spec.modelId;
      if (mid == null) continue;
      // 检查 JS 里是否有该 id 且带 'o' 字段（裸模型才需要缩略图）
      final inExt = ext.contains('"$mid":{') && ext.contains('"o":"');
      final inMod = mod.contains('"$mid":{') && mod.contains('"o":"');
      if (!inExt && !inMod) continue; // 纯程序化件无 3D 模型，缩略图不生成
      final f = File('assets/models3d/thumb_$mid.png');
      if (!f.existsSync()) {
        missing.add(mid);
      } else if (f.lengthSync() <= 500) {
        missing.add('$mid (文件过小: ${f.lengthSync()}B)');
      }
    }
    expect(missing, isEmpty,
        reason: '缺失缩略图（跑 python3 tool/thumb_gen.py 生成）: $missing');
  });
}
