/// 庭院 P2 · 转台预览：把 [GardenMesh] 的三角形用正交投影画出来，可拖动旋转。
///
/// 为什么不用 WebView：转台只是「看一件物品」，走 Flutter Canvas 可以
///  · 在 widget_test 里真实跑（不依赖 webview 平台实现）；
///  · 与 3D 场景共用同一份 GardenMeshBuilder 几何，口径不分叉；
///  · 离线、零额外资源，打开即用（不需要等 WebView ready）。
///
/// 投影：绕 Y 轴 yaw + 固定俯角 pitch 的正交投影；画家算法按视深排序；
/// 光照 = 视图空间固定方向光的 Lambert 项（双面，背面用 |dot|）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../app/i18n.dart';
import '../../../app/theme.dart';
import '../domain/garden_mesh_builder.dart';

/// 转台预览组件（尺寸由父级给，建议 ≥ 220）。
class GardenTurntable extends StatefulWidget {
  final GardenMesh mesh;

  /// 照片取色的主色：覆盖 mesh 的主色 role（其余 role 保持网格自带色）。
  final Color? tint;

  /// 起始 yaw（度）。
  final double initialYawDeg;

  /// yaw 变化回调（测试/埋点用；UI 不需要）。
  final ValueChanged<double>? onYawChanged;

  const GardenTurntable({
    super.key,
    required this.mesh,
    this.tint,
    this.initialYawDeg = 0,
    this.onYawChanged,
  });

  @override
  State<GardenTurntable> createState() => _GardenTurntableState();
}

class _GardenTurntableState extends State<GardenTurntable> {
  late double _yaw = widget.initialYawDeg;

  void _setYaw(double v) {
    final n = v % 360;
    setState(() => _yaw = n);
    widget.onYawChanged?.call(n);
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: t('garden_preview'),
      hint: t('garden_preview_hint'),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => _setYaw(_yaw + d.delta.dx * 0.7),
        onDoubleTap: () => _setYaw(0),
        child: CustomPaint(
          key: const ValueKey('garden_turntable'),
          painter: GardenTurntablePainter(
            mesh: widget.mesh,
            yawDeg: _yaw,
            tint: widget.tint,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

/// 单独暴露 painter：可在纯 widget 测试里直接构造并比较绘制结果。
class GardenTurntablePainter extends CustomPainter {
  final GardenMesh mesh;
  final double yawDeg;
  final Color? tint;

  /// 固定俯角（20°：既有体积感，又不至于把草坪看成一条线）。
  static const double pitchDeg = 20;

  GardenTurntablePainter({
    required this.mesh,
    required this.yawDeg,
    this.tint,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final tris = mesh.triangles();
    if (tris.isEmpty) return;

    final yaw = yawDeg * math.pi / 180;
    final pitch = pitchDeg * math.pi / 180;
    final cy = math.cos(yaw), sy = math.sin(yaw);
    final cp = math.cos(pitch), sp = math.sin(pitch);

    // 1) 全部顶点投影（世界 → 视图 → 屏幕前的归一化坐标）
    final n = mesh.positions.length ~/ 3;
    final px = List<double>.filled(n, 0);
    final py = List<double>.filled(n, 0);
    final pz = List<double>.filled(n, 0);
    var minX = double.infinity, maxX = -double.infinity;
    var minY = double.infinity, maxY = -double.infinity;
    for (var i = 0; i < n; i++) {
      final x = mesh.positions[i * 3];
      final y = mesh.positions[i * 3 + 1];
      final z = mesh.positions[i * 3 + 2];
      final x1 = x * cy - z * sy;
      final z1 = x * sy + z * cy;
      final vy = y * cp - z1 * sp;
      final vz = z1 * cp + y * sp;
      px[i] = x1;
      py[i] = vy;
      pz[i] = vz;
      if (x1 < minX) minX = x1;
      if (x1 > maxX) maxX = x1;
      if (vy < minY) minY = vy;
      if (vy > maxY) maxY = vy;
    }
    final spanX = math.max(0.02, maxX - minX);
    final spanY = math.max(0.02, maxY - minY);
    // 0.82：四周留白 + 底部转台环空间
    final scale = math.min(size.width / spanX, size.height / spanY) * 0.82;
    final ox = size.width / 2 - (minX + maxX) / 2 * scale;
    final oy = size.height / 2 - (minY + maxY) / 2 * scale + size.height * 0.03;
    double sx(double v) => v * scale + ox;
    double sy2(double v) => v * scale + oy;

    // 2) 转台底盘：椭圆 + 随 yaw 转动的刻度（静止时也能看出是「台」）
    final ringRect = Rect.fromCenter(
      center: Offset(size.width / 2, sy2(0) + 6),
      width: spanX * scale * 1.35,
      height: spanX * scale * 0.34,
    );
    canvas.drawOval(
      ringRect,
      Paint()..color = JiajiaColors.line.withValues(alpha: 0.55)..style = PaintingStyle.stroke..strokeWidth = 1,
    );
    final tickPaint = Paint()
      ..color = JiajiaColors.text3.withValues(alpha: 0.45)
      ..strokeWidth = 1.2;
    final ringC = ringRect.center;
    final rx = ringRect.width / 2, ry = ringRect.height / 2;
    for (var k = 0; k < 12; k++) {
      final a = yaw + k * math.pi / 6;
      final inner = Offset(ringC.dx + rx * 0.82 * math.cos(a),
          ringC.dy + ry * 0.82 * math.sin(a));
      final outer = Offset(
          ringC.dx + rx * math.cos(a), ringC.dy + ry * math.sin(a));
      canvas.drawLine(inner, outer, tickPaint);
    }

    // 3) 画家算法：视深大的先画（远 → 近）
    final faces = mesh.faces;
    final order = List<int>.generate(faces.length, (i) => i)
      ..sort((a, b) {
        final fa = faces[a], fb = faces[b];
        final za = (pz[fa.a] + pz[fa.b] + pz[fa.c]) / 3;
        final zb = (pz[fb.a] + pz[fb.b] + pz[fb.c]) / 3;
        return zb.compareTo(za);
      });

    // 视图空间光方向（左上偏前）
    const lx = -0.36, ly = 0.84, lz = -0.42;
    for (final idx in order) {
      final t = tris[idx];
      final f = faces[idx];
      // 法线跟着同一旋转走
      final nx1 = t.nx * cy - t.nz * sy;
      final nz1 = t.nx * sy + t.nz * cy;
      final vy = t.ny * cp - nz1 * sp;
      final vz = nz1 * cp + t.ny * sp;
      final dot = (nx1 * lx + vy * ly + vz * lz).abs();
      final k = 0.58 + 0.52 * (dot > 1 ? 1 : dot);

      final argb = _roleColor(t.role, tint);
      final col = _shade(argb, k);
      final path = Path()
        ..moveTo(sx(px[f.a]), sy2(py[f.a]))
        ..lineTo(sx(px[f.b]), sy2(py[f.b]))
        ..lineTo(sx(px[f.c]), sy2(py[f.c]))
        ..close();
      final fill = Paint()
        ..color = col
        ..style = PaintingStyle.fill;
      canvas.drawPath(path, fill);
      // 同色细描边：遮住相邻三角形之间的抗锯齿缝
      canvas.drawPath(
        path,
        Paint()
          ..color = col
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.7,
      );
    }
  }

  /// 主色 role 用 tint（照片取色），其余用网格自带 role 色。
  int _roleColor(String role, Color? tint) {
    if (tint != null && role == mesh.primaryRole) return tint.toARGB32();
    return mesh.roleColors[role] ?? 0xFF9A9A94;
  }

  /// 按光强缩放 RGB（保留 alpha）。
  Color _shade(int argb, double k) {
    final r = (((argb >> 16) & 0xFF) * k).round().clamp(0, 255);
    final g = (((argb >> 8) & 0xFF) * k).round().clamp(0, 255);
    final b = ((argb & 0xFF) * k).round().clamp(0, 255);
    return Color.fromARGB(255, r, g, b);
  }

  @override
  bool shouldRepaint(covariant GardenTurntablePainter old) =>
      old.yawDeg != yawDeg || old.mesh != mesh || old.tint != tint;
}

/// 转台预览对话框：标题 + 转台 + 规格/色块 + 关闭。
Future<void> showGardenTurntable(
  BuildContext context, {
  required GardenMesh mesh,
  Color? tint,
  String? subtitle,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: JiajiaColors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      contentPadding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      title: Text(t('garden_preview'),
          style: const TextStyle(fontSize: 15, color: JiajiaColors.text1)),
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 260,
              child: GardenTurntable(mesh: mesh, tint: tint),
            ),
            const SizedBox(height: 4),
            Text(
              t('garden_preview_hint'),
              style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 6),
              Text(
                subtitle,
                key: const ValueKey('garden_preview_subtitle'),
                style: const TextStyle(fontSize: 11, color: JiajiaColors.text2),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(t('garden_close')),
        ),
      ],
    ),
  );
}
