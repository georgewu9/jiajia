/// 庭院照片处理核心（**纯 Dart**，不 import dart:ui，可 dart compile exe）。
///
/// 解码 → EXIF 朝向（由解码器应用）→ 降采样 → JPEG。UI 的原生解码壳见
/// courtyard_photo.dart（CourtyardPhoto.decodeNative）。
///
/// 两条路径（同一条尺寸/质量口径，输出可互换）：
///   · [process]：纯 Dart（package:image）解码 —— 单测/桌面兜底，确定性最强，
///     但 12MP JPEG 纯 Dart 解码实测 ~685ms（AOT），超过 500ms 预算；
///   · [processNative]：先走引擎 `ui.instantiateImageCodec` 原生解码（~80ms），
///     再做 Dart 侧缩放/旋转/编码 —— 真机 UI 路径，实测见
///     tool/courtyard_photo_bench.dart / test 里的 BENCH 行。
///
/// EXIF 朝向：两条解码器（package:image / Skia）都会在解码时应用 Orientation
/// 并剥掉 EXIF；实测注入 APP1 后 decode 直接给出转正后的宽高。本文件保留
/// [CourtyardPhoto.exifOrientationOf] 仅做诊断/测试断言，**不再二次旋转**
/// （再转一次会把 400×800 转回 800×400，属于典型双重纠正 bug）。
///
/// 预算：长边 ≤ [maxSide]（1024px）、JPEG q=[jpegQuality]（80）→ 实测单张
/// 4032×3024 输出 ~140–300KB。
library;

import 'dart:typed_data';
import 'package:image/image.dart' as img;

class CourtyardPhotoPipeline {
  const CourtyardPhotoPipeline._();

  /// 长边上限（px）。
  static const int maxSide = 1024;

  /// JPEG 质量。
  static const int jpegQuality = 80;

  /// 单张输出字节上限的硬预算（测试断言；正常 150–300KB）。
  static const int maxBytes = 500 * 1024;

  /// 纯 Dart 路径（测试 / 无引擎环境兜底）。
  static CourtyardPhotoResult process(Uint8List input) {
    final decoded = img.decodeImage(input);
    if (decoded == null) {
      throw const FormatException('decode_failed');
    }
    return _finish(decoded);
  }

  /// [NativePhoto] → 最终 JPEG（纯 Dart，compute() 安全）。
  static CourtyardPhotoResult finish(NativePhoto p) =>
      finishRgba(p.rgba, p.width, p.height);

  /// 已解出的 RGBA 图 → 朝向 + 降采样 + JPEG（compute() 里也能跑，纯 Dart）。
  static CourtyardPhotoResult finishRgba(
    Uint8List rgba,
    int width,
    int height,
  ) {
    // fromBytes 只吃 ByteBuffer：视图带 offset 时先落成独立缓冲，避免错行
    final buf = (rgba.offsetInBytes == 0 &&
            rgba.lengthInBytes == rgba.buffer.lengthInBytes)
        ? rgba.buffer
        : Uint8List.fromList(rgba).buffer;
    final im = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: buf,
      numChannels: 4,
    );
    return _finish(im);
  }

  static CourtyardPhotoResult _finish(img.Image src) {
    final sourceW = src.width, sourceH = src.height;
    // 先降采样再旋转：旋转只处理 ≤1024 的图（1ms 级），12MP 不参与矩阵运算
    var out = src;
    final longest = src.width > src.height ? src.width : src.height;
    if (longest > maxSide) {
      final scale = maxSide / longest;
      final nw = (src.width * scale).round().clamp(1, maxSide);
      final nh = (src.height * scale).round().clamp(1, maxSide);
      out = img.copyResize(src, width: nw, height: nh,
          interpolation: img.Interpolation.linear);
    }
    final bytes = img.encodeJpg(out, quality: jpegQuality);
    return CourtyardPhotoResult(
      bytes: Uint8List.fromList(bytes),
      width: out.width,
      height: out.height,
      sourceWidth: sourceW,
      sourceHeight: sourceH,
    );
  }

  /// 调试/测试用：直接读 EXIF 朝向（非 JPEG/无 EXIF → 1）。
  static int exifOrientationOf(Uint8List b) => _exifOrientation(b);

  /// 从 JPEG 字节里读 EXIF Orientation（APP1/TIFF IFD0 tag 0x0112）。
  /// 非 JPEG / 无 EXIF / 结构异常 → 1（按未旋转处理，绝不抛）。
  static int _exifOrientation(Uint8List b) {
    try {
      if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return 1;
      var i = 2;
      while (i + 4 <= b.length) {
        if (b[i] != 0xFF) {
          i++;
          continue;
        }
        final marker = b[i + 1];
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
          i += 2;
          continue;
        }
        if (marker == 0xDA || marker == 0xD9) break; // 扫到图像数据，EXIF 必在前
        final len = (b[i + 2] << 8) | b[i + 3];
        if (len < 2 || i + 2 + len > b.length) break;
        if (marker == 0xE1 &&
            i + 10 < b.length &&
            b[i + 4] == 0x45 && b[i + 5] == 0x78 && b[i + 6] == 0x69 &&
            b[i + 7] == 0x66 && b[i + 8] == 0x00 && b[i + 9] == 0x00) {
          final tiff = i + 10;
          final o = _readOrientation(b, tiff, i + 2 + len);
          return o;
        }
        i += 2 + len;
      }
    } catch (_) {}
    return 1;
  }

  static int _readOrientation(Uint8List b, int tiff, int end) {
    if (tiff + 8 > end) return 1;
    final little = b[tiff] == 0x49 && b[tiff + 1] == 0x49;
    int u16(int p) => little ? (b[p] | (b[p + 1] << 8)) : ((b[p] << 8) | b[p + 1]);
    int u32(int p) => little
        ? (b[p] | (b[p + 1] << 8) | (b[p + 2] << 16) | (b[p + 3] << 24))
        : ((b[p] << 24) | (b[p + 1] << 16) | (b[p + 2] << 8) | b[p + 3]);
    final ifd = tiff + u32(tiff + 4);
    if (ifd + 2 > end) return 1;
    final n = u16(ifd);
    for (var k = 0; k < n; k++) {
      final e = ifd + 2 + k * 12;
      if (e + 12 > end) break;
      if (u16(e) == 0x0112) {
        final v = u16(e + 8);
        return (v >= 1 && v <= 8) ? v : 1;
      }
    }
    return 1;
  }
}

/// 原生解码结果（可跨 isolate 传给 [CourtyardPhoto.finish]）。
class NativePhoto {
  final Uint8List rgba;
  final int width, height, orientation;
  const NativePhoto({
    required this.rgba,
    required this.width,
    required this.height,
    required this.orientation,
  });
}

class CourtyardPhotoResult {
  final Uint8List bytes;
  final int width, height;
  /// 朝向纠正前的源尺寸（日志/预算报告用）。
  final int sourceWidth, sourceHeight;

  const CourtyardPhotoResult({
    required this.bytes,
    required this.width,
    required this.height,
    required this.sourceWidth,
    required this.sourceHeight,
  });

  bool get withinBudget => bytes.length <= CourtyardPhotoPipeline.maxBytes;
}
