// ignore_for_file: avoid_print
/// 照片处理性能基准（AOT 实测，不是 JIT 测试环境）。
///
/// 构造 4032×3024 RGBA 源图（主流手机主摄量级）→ 跑 CourtyardPhoto.process
/// 5 次取中位，打印耗时 / 输出尺寸 / 字节数。目标 <500ms（AOT release 口径）。
///
/// 用法：
///   dart compile exe tool/courtyard_photo_bench.dart -o /tmp/photo_bench
///   /tmp/photo_bench
library;

import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:jiajia/features/floorplan/state/courtyard_photo_core.dart';

Uint8List _synth(int w, int h) {
  final im = img.Image(width: w, height: h, numChannels: 4);
  img.fill(im, color: img.ColorRgba8(40, 140, 70, 255));
  // 加一点纹理噪声，避免纯色导致 JPEG 压缩过快（逼近真实照片体积）
  for (var y = 0; y < h; y += 7) {
    for (var x = 0; x < w; x += 7) {
      final v = ((x * 31 + y * 17) % 60).toInt();
      img.fillRect(im,
          x1: x, y1: y, x2: x + 4, y2: y + 4,
          color: img.ColorRgba8(40 + v, 120 + v, 60 + v, 255));
    }
  }
  return Uint8List.fromList(img.encodeJpg(im, quality: 92));
}

void main() {
  final sw0 = Stopwatch()..start();
  final src = _synth(4032, 3024);
  sw0.stop();
  print('synth ${4032}x3024 src=${src.length ~/ 1024}KB '
      '(${sw0.elapsedMilliseconds}ms)');
  CourtyardPhotoPipeline.process(src); // 预热
  final times = <int>[];
  CourtyardPhotoResult? last;
  for (var i = 0; i < 5; i++) {
    final sw = Stopwatch()..start();
    last = CourtyardPhotoPipeline.process(src);
    sw.stop();
    times.add(sw.elapsedMilliseconds);
  }
  times.sort();
  final r = last!;
  print('out=${r.width}x${r.height} bytes=${r.bytes.length ~/ 1024}KB '
      'median=${times[times.length ~/ 2]}ms all=$times');
}
