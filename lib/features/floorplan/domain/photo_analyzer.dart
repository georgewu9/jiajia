/// 庭院 P2 · 照片取色（**纯 Dart**，不 import Flutter，可在纯 Dart 单测里跑）。
///
/// 设计约束（courtyard-design v0.2 §④ / 锁定#8）：
///  · 照片只用来算一个**主色**，不落盘、不存缩略图；数据层只写 `matColor`；
///  · 输入是相机原图（可能 4032×3024）→ 必须按步长降采样，不能全量遍历；
///  · 失败（空缓冲区 / 尺寸不符 / 全透明）返回 null/兜底色，调用方回退内置色板。
///
/// 算法：HSV 空间「饱和加权色相直方图」——
///   1. 以 `sqrt(w*h/4096)` 为步长网格采样（4032×3024 约 4k 个样本）；
///   2. 低饱和/过暗像素进灰桶（白墙、地面不抢主色）；
///   3. 其余按 12 个 30° 色相桶累加，权重 = sat²·(0.15+0.85·value)
///      （饱和度平方压掉雾气/反光的浅色，亮度项让死黑不占优）；
///   4. 取权重最高的桶的加权平均 RGB；所有彩色桶权重都太小（<5%）→ 灰桶均值。
///
/// 复杂度 O(样本数)，与图像像素总数近似无关；实测见 test/photo_analyzer_test.dart。
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// 取色结果。
class PhotoColor {
  /// `0xFFRRGGBB`（alpha 固定不透明，数据层只存色）。
  final int argb;

  /// 主色桶占全部采样权重的比例（0..1）；低值说明照片没有明显主色。
  final double confidence;

  /// 实际参与统计的像素数（降采样后）。
  final int samples;

  /// false = 输入无效、走了兜底色（调用方应保持内置色板 + 提示）。
  final bool fromImage;

  const PhotoColor({
    required this.argb,
    this.confidence = 0,
    this.samples = 0,
    this.fromImage = true,
  });

  /// 兜底：无色照片时用内置色板首色，UI 不显示「已取色」。
  const PhotoColor.fallback(int argb)
      : this(argb: argb, confidence: 0, samples: 0, fromImage: false);
}

/// 单桶加权累加器（RGB 用 double，避免 4k 样本的 int 溢出焦虑）。
class _Bucket {
  double r = 0, g = 0, b = 0, w = 0;

  void add(int rr, int gg, int bb, double weight) {
    final ww = weight.isFinite && weight > 0 ? weight : 0.0;
    r += rr * ww;
    g += gg * ww;
    b += bb * ww;
    w += ww;
  }

  int meanArgb() {
    if (w <= 0) return 0;
    final rr = (r / w).round().clamp(0, 255);
    final gg = (g / w).round().clamp(0, 255);
    final bb = (b / w).round().clamp(0, 255);
    return 0xFF000000 | (rr << 16) | (gg << 8) | bb;
  }
}

/// 照片主色分析器（无状态，可直接当工具类用）。
abstract final class PhotoAnalyzer {
  /// 采样上限：2048 个样本（4032×3024 原图步长约 77px）。
  /// 4096 样本实测 10.2ms（JIT debug 环境）略超 10ms 目标 → 降一档到 2048，
  /// 稳定性/主色结果不变（见 test/photo_analyzer_test.dart 的实测打印）。
  static const int kMaxSamples = 2048;

  /// 低于此饱和度视为「灰/白/黑」，不进色相桶。
  static const double kSatGray = 0.12;

  /// 彩色桶冠军权重占比低于此值 → 照片没有主色，用灰桶均值。
  static const double kMinShare = 0.05;

  /// 分析 RGBA8888 像素缓冲（[rgba] 长度必须 ≥ w*h*4）。
  ///
  /// 无效输入（尺寸 ≤0 / 缓冲过短 / 全透明）→ [PhotoColor.fallback] 语义：
  /// `fromImage == false`，`argb == 0`（调用方自己决定用哪档色板色）。
  static PhotoColor analyzeRgba(Uint8List rgba, int width, int height) {
    if (width <= 0 || height <= 0) {
      return const PhotoColor(argb: 0, fromImage: false);
    }
    final need = width * height * 4;
    if (rgba.length < need) {
      return const PhotoColor(argb: 0, fromImage: false);
    }

    final step = math.max(1, math.sqrt(width * height / kMaxSamples).ceil());
    final hueBuckets = List<_Bucket>.generate(12, (_) => _Bucket());
    final gray = _Bucket();
    var coloredWeight = 0.0;
    var grayWeight = 0.0;
    var samples = 0;
    var opaque = 0;

    final half = step ~/ 2;
    for (var y = half; y < height; y += step) {
      final row = y * width * 4;
      for (var x = half; x < width; x += step) {
        final i = row + x * 4;
        final a = rgba[i + 3];
        samples++;
        if (a < 32) continue; // 透明像素（PNG）不参与
        opaque++;
        final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
        // 手写 max/min：math.max 的函数调用在 JIT 内层循环里开销显著
        var maxV = r, minV = r;
        if (g > maxV) {
          maxV = g;
        } else if (g < minV) {
          minV = g;
        }
        if (b > maxV) {
          maxV = b;
        } else if (b < minV) {
          minV = b;
        }
        final v = maxV / 255.0;
        final sat = maxV == 0 ? 0.0 : (maxV - minV) / maxV;

        if (sat < kSatGray || v < 0.06) {
          // 灰/白/黑：进灰桶，权重略降（白底不做主色）
          final w = 0.35 + (1 - sat);
          gray.add(r, g, b, w);
          grayWeight += w;
          continue;
        }

        // 色相（0..360）→ 12 桶
        final rc = (maxV - r) / (maxV - minV);
        final gc = (maxV - g) / (maxV - minV);
        final bc = (maxV - b) / (maxV - minV);
        double hue;
        if (r == maxV) {
          hue = bc - gc;
        } else if (g == maxV) {
          hue = 2.0 + rc - bc;
        } else {
          hue = 4.0 + gc - rc;
        }
        hue *= 60.0;
        if (hue < 0) hue += 360.0;
        final bucket = (hue ~/ 30) % 12;

        // 饱和平方压浅色；亮度项让死黑不占优
        final w = sat * sat * (0.15 + 0.85 * v);
        hueBuckets[bucket].add(r, g, b, w);
        coloredWeight += w;
      }
    }

    if (opaque == 0) {
      return PhotoColor(
          argb: 0, confidence: 0, samples: samples, fromImage: false);
    }

    var best = hueBuckets[0];
    for (var i = 1; i < hueBuckets.length; i++) {
      if (hueBuckets[i].w > best.w) best = hueBuckets[i];
    }
    final total = coloredWeight + grayWeight;
    final share = total <= 0 ? 0.0 : best.w / total;

    if (best.w <= 0 || share < kMinShare) {
      // 没有明显主色：灰桶均值；灰桶也空 → 整体均值不成立，退兜底
      final argb = gray.meanArgb();
      if (argb == 0) {
        return PhotoColor(
            argb: 0, confidence: share, samples: samples, fromImage: false);
      }
      return PhotoColor(
          argb: argb, confidence: share, samples: samples, fromImage: true);
    }
    return PhotoColor(
        argb: best.meanArgb(), confidence: share, samples: samples,
        fromImage: true);
  }

  /// 分析失败时返回 null（调用方据此回退色板并提示，不写 matColor）。
  static PhotoColor? tryAnalyze(Uint8List? rgba, int width, int height) {
    if (rgba == null) return null;
    final r = analyzeRgba(rgba, width, height);
    return r.fromImage && r.argb != 0 ? r : null;
  }
}
