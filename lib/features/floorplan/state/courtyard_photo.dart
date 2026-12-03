/// 庭院照片处理（UI 入口）：原生解码 + 纯 Dart 收尾。
///
/// 纯 Dart 核心在 courtyard_photo_core.dart（可 AOT 单测/基准，不依赖引擎）；
/// 这里只加 [CourtyardPhoto.decodeNative] —— 12MP JPEG 交给 Skia 解码
/// （~80-150ms），缩放/JPEG 编码仍在 Dart（可 compute isolate）。
///
/// EXIF：两条解码器（package:image / Skia）都会在解码时应用 Orientation，
/// 实测注入 APP1 后 decode 直接给出转正后的宽高 → 本层不再二次旋转
/// （再转会 400×800 → 800×400，典型双重纠正 bug）。
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'courtyard_photo_core.dart';

export 'courtyard_photo_core.dart' show CourtyardPhotoResult, NativePhoto;

class CourtyardPhoto {
  const CourtyardPhoto._();

  static const int maxSide = CourtyardPhotoPipeline.maxSide;
  static const int jpegQuality = CourtyardPhotoPipeline.jpegQuality;
  static const int maxBytes = CourtyardPhotoPipeline.maxBytes;

  /// 纯 Dart 路径（测试 / 无引擎环境兜底）。
  static CourtyardPhotoResult process(Uint8List input) =>
      CourtyardPhotoPipeline.process(input);

  /// 已解出的 RGBA 图 → 降采样 + JPEG（compute() 里安全）。
  static CourtyardPhotoResult finishRgba(Uint8List rgba, int width, int height) =>
      CourtyardPhotoPipeline.finishRgba(rgba, width, height);

  /// 原生解码结果 → 最终 JPEG（纯 Dart，compute() 安全）。
  static CourtyardPhotoResult finish(NativePhoto p) =>
      CourtyardPhotoPipeline.finish(p);

  static int exifOrientationOf(Uint8List b) =>
      CourtyardPhotoPipeline.exifOrientationOf(b);

  /// 引擎原生解码路径（UI 用）。
  static Future<CourtyardPhotoResult> processNative(Uint8List input) async =>
      finish(await decodeNative(input));

  /// 只做引擎解码 + RGBA 导出（UI isolate，必须）；缩放/编码交给 [finish]。
  static Future<NativePhoto> decodeNative(Uint8List input) async {
    final orientation = CourtyardPhotoPipeline.exifOrientationOf(input);
    ui.Codec codec;
    try {
      codec = await ui.instantiateImageCodec(input);
    } catch (_) {
      throw const FormatException('decode_failed');
    }
    final frame = await codec.getNextFrame();
    final image = frame.image;
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw const FormatException('decode_failed');
      return NativePhoto(
        rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        width: image.width,
        height: image.height,
        orientation: orientation,
      );
    } finally {
      image.dispose();
      codec.dispose();
    }
  }
}
