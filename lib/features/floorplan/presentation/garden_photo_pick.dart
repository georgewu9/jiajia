/// 庭院 P2 · 拍照取色（UI 层薄封装）：系统相册/相机选图 → 解码 → 取主色。
///
/// 为什么单独一层：领域层 [PhotoAnalyzer] 只吃 RGBA 缓冲（纯 Dart 可测），
/// 这里负责平台选图与解码；解码时直接 `targetWidth: 96` 降采样，避免把
/// 12MP 原图的 RGBA（~48MB）搬进 Dart 堆 —— 取色只需要颜色分布，不需要细节。
///
/// image_picker 走系统 intent（ACTION_GET_CONTENT / 相机 app），不需要
/// CAMERA 权限；权限 UI 属于 P3，不在本层处理。
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image_picker/image_picker.dart';

import '../domain/photo_analyzer.dart';

/// 解码宽度：96px 足够稳定取主色，且 RGBA 缓冲仅 96×高×4 ≈ 几十 KB。
const int kGardenPhotoDecodeWidth = 96;

/// 打开系统选图（相册或相机）并取主色。
///
/// 返回口径（P3 明确区分，UI 据此决定「静默」还是「提示」）：
///  · `null` = **用户取消选图**（pickImage 返回 null）→ 调用方静默保持色板色；
///  · [PhotoColor.fromImage] == false = 选了图但读不出/取色失败 → 面板内提示。
/// [source] 默认相册（相机在真机没有 CAMERA 权限也能拉起系统相机 app，
/// 但为免误触，UI 只暴露相册入口；需要拍照时把 source 传 camera）。
Future<PhotoColor?> pickGardenPhotoColor({
  ImageSource source = ImageSource.gallery,
  ImagePicker? picker,
  int targetWidth = kGardenPhotoDecodeWidth,
}) async {
  final p = picker ?? ImagePicker();
  XFile? file;
  try {
    file = await p.pickImage(source: source);
  } catch (_) {
    return PhotoColor.fallback(kGardenPhotoFailArgb); // 通道异常 = 失败，不是取消
  }
  if (file == null) return null; // 用户取消 → 静默
  try {
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) return PhotoColor.fallback(kGardenPhotoFailArgb);
    final got = await analyzeImageBytes(bytes, targetWidth: targetWidth);
    return got ?? PhotoColor.fallback(kGardenPhotoFailArgb);
  } catch (_) {
    return PhotoColor.fallback(kGardenPhotoFailArgb);
  }
}

/// 取色失败的占位色：`fromImage=false`，UI 不会把它写进 `matColor`
/// （只用来区分「取消」与「失败」两种 null/无色结果）。
const int kGardenPhotoFailArgb = 0xFF9A9A94;

/// 编码图（JPEG/PNG/HEIC 引擎能解的）→ 主色。异常一律 null。
///
/// 单独暴露给测试/其他入口（如「从相册重选」），不依赖 image_picker。
Future<PhotoColor?> analyzeImageBytes(Uint8List bytes,
    {int targetWidth = kGardenPhotoDecodeWidth}) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
    final frame = await codec.getNextFrame();
    image = frame.image;
    final w = image.width, h = image.height;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    return PhotoAnalyzer.tryAnalyze(data.buffer.asUint8List(), w, h);
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}
