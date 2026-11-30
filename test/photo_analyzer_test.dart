import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/photo_analyzer.dart';

/// P2 照片取色：合成 4032×3024 原图（12.2MP）实测耗时 + 算法正确性 + 失败兜底。
///
/// 性能口径：只测 [PhotoAnalyzer.analyzeRgba]（解码不在本层；生产解码走
/// `instantiateImageCodec(targetWidth: 96)`，见 garden_photo_pick.dart）。
/// 目标 < 10ms；实测值打印在测试输出里（报告用它，不靠自我宣称）。
void main() {
  /// 合成一张 w×h RGBA 图：[paint] 返回 (r,g,b,a)。
  Uint8List synthetic(int w, int h, (int, int, int, int) Function(int x, int y) paint) {
    final bytes = Uint8List(w * h * 4);
    var i = 0;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final (r, g, b, a) = paint(x, y);
        bytes[i++] = r;
        bytes[i++] = g;
        bytes[i++] = b;
        bytes[i++] = a;
      }
    }
    return bytes;
  }

  test('4032×3024 合成原图：主色正确 + 实测耗时 <10ms', () {
    // 画面：70% 草绿（带亮度纹理）+ 20% 白墙 + 10% 木棕
    final img = synthetic(4032, 3024, (x, y) {
      final band = y * 3 ~/ 3024; // 0..2
      if (band == 0) {
        final v = 110 + ((x ~/ 7 + y ~/ 5) % 40); // 绿纹理
        return (60 + v ~/ 3, v + 30, 45, 255);
      }
      if (band == 1) return (238, 238, 234, 255); // 白墙
      return (139, 111, 78, 255); // 木棕
    });

    // 首次调用含 JIT 编译开销（debug 环境特有；AOT release 无）→ 单独记录，
    // 稳态（同一进程第二次起）才是算法真实成本，也是 <10ms 目标的判据。
    final swFirst = Stopwatch()..start();
    PhotoAnalyzer.analyzeRgba(img, 4032, 3024);
    swFirst.stop();

    final sw = Stopwatch()..start();
    final r = PhotoAnalyzer.analyzeRgba(img, 4032, 3024);
    sw.stop();
    // ignore: avoid_print
    print('[photo] 4032×3024 analyzeRgba = ${sw.elapsedMicroseconds / 1000.0} ms '
        '(first-call JIT=${swFirst.elapsedMicroseconds / 1000.0} ms, '
        'samples=${r.samples}, confidence=${r.confidence.toStringAsFixed(3)})');

    expect(r.fromImage, true);
    expect(sw.elapsedMicroseconds / 1000.0, lessThan(10),
        reason: '取色必须 <10ms（超标就降采样再测）');
    // 主色应是绿色系：G 最大且明显高于 R/B
    final rr = (r.argb >> 16) & 0xFF;
    final gg = (r.argb >> 8) & 0xFF;
    final bb = r.argb & 0xFF;
    expect(gg, greaterThan(rr + 20), reason: '主色 G=$gg 应高于 R=$rr');
    expect(gg, greaterThan(bb + 20), reason: '主色 G=$gg 应高于 B=$bb');
    expect(r.samples, lessThanOrEqualTo(PhotoAnalyzer.kMaxSamples + 200));
  });

  test('色相分桶：纯红/纯蓝各取各的主色（不受灰底干扰）', () {
    final red = synthetic(800, 600, (x, y) => y < 450 ? (220, 40, 40, 255) : (245, 245, 245, 255));
    final r1 = PhotoAnalyzer.analyzeRgba(red, 800, 600);
    expect((r1.argb >> 16) & 0xFF, greaterThan(150));
    expect((r1.argb >> 8) & 0xFF, lessThan(90));

    final blue = synthetic(800, 600, (x, y) => y < 450 ? (40, 70, 210, 255) : (245, 245, 245, 255));
    final r2 = PhotoAnalyzer.analyzeRgba(blue, 800, 600);
    expect(r2.argb & 0xFF, greaterThan(150));
    expect((r2.argb >> 16) & 0xFF, lessThan(90));
  });

  test('无彩色照片（纯灰）→ 返回灰均值而不是失败', () {
    final gray = synthetic(400, 300, (x, y) => (128, 128, 128, 255));
    final r = PhotoAnalyzer.analyzeRgba(gray, 400, 300);
    expect(r.fromImage, true);
    expect((r.argb >> 16) & 0xFF, inInclusiveRange(120, 136));
  });

  test('失败兜底：缓冲过短 / 尺寸非法 / 全透明 → fromImage=false 且 argb=0', () {
    final short = Uint8List(10);
    expect(PhotoAnalyzer.analyzeRgba(short, 100, 100).fromImage, false);
    expect(PhotoAnalyzer.analyzeRgba(short, 100, 100).argb, 0);
    expect(PhotoAnalyzer.analyzeRgba(Uint8List(0), 0, 0).fromImage, false);
    expect(PhotoAnalyzer.analyzeRgba(Uint8List(4), -1, 5).fromImage, false);

    final transparent = synthetic(64, 64, (x, y) => (10, 200, 10, 0));
    final t = PhotoAnalyzer.analyzeRgba(transparent, 64, 64);
    expect(t.fromImage, false);
    expect(PhotoAnalyzer.tryAnalyze(transparent, 64, 64), isNull);
    expect(PhotoAnalyzer.tryAnalyze(null, 64, 64), isNull);
  });

  test('确定性：同图两次结果一致；样本数与面积无关（降采样生效）', () {
    final a = synthetic(4032, 3024, (x, y) => (60, 140, 60, 255));
    final b = synthetic(64, 48, (x, y) => (60, 140, 60, 255));
    final ra1 = PhotoAnalyzer.analyzeRgba(a, 4032, 3024);
    final ra2 = PhotoAnalyzer.analyzeRgba(a, 4032, 3024);
    final rb = PhotoAnalyzer.analyzeRgba(b, 64, 48);
    expect(ra1.argb, ra2.argb);
    expect(rb.argb, ra1.argb);
    expect(ra1.samples, lessThan(a.length ~/ 16)); // 12MP 只碰 ~2k 像素
  });

  test('置信度：单色图高、均匀彩色混合低', () {
    final solid = synthetic(200, 200, (x, y) => (30, 160, 60, 255));
    final mixed = synthetic(200, 200, (x, y) {
      final h = (x + y) % 3;
      return h == 0 ? (220, 40, 40, 255) : (h == 1 ? (40, 40, 220, 255) : (60, 180, 60, 255));
    });
    final a = PhotoAnalyzer.analyzeRgba(solid, 200, 200);
    final b = PhotoAnalyzer.analyzeRgba(mixed, 200, 200);
    expect(a.confidence, greaterThan(b.confidence));
    expect(math.max(a.confidence, b.confidence), lessThanOrEqualTo(1.0));
  });
}
