// 模型 tile 的统一外观（v0.1.38）：所有菜单网格共用这一处。
//
// 颜色区分（需求 6）：
//   · 系统模型（ModelSpec 目录来的）→ 现状：raised 底 + line 细边 + 无角标；
//   · 用户模型（LibModelsStore 来的）→ 翡翠绿边框（JiajiaColors.accent）+
//     右上角「用户」角标（accentSoft 底 / accent 字）。
// 长按任意 tile = 导出单件模型 JSON（回调由各 sheet 提供）。
// 图标三级回退：3D 缩略图（thumbPath，离线预渲染）→ 2D 图标（iconPath）→
// fallbackIcon 占位图标；图片均为 64×64。
import 'package:flutter/material.dart';

import '../../../app/i18n.dart';
import '../../../app/theme.dart';

class ModelTile extends StatelessWidget {
  final String label;
  final String specText;

  /// 原 app 2D 图标（assets/models2d/…）；null → 用 [fallbackIcon]。
  final String? iconPath;

  /// 离线预渲染的 3D 缩略图（assets/models3d/thumb_&lt;modelId&gt;.png，
  /// 由 tool/thumb_gen.py 生成）；非空时优先于 [iconPath] 显示，
  /// 加载失败回退 [iconPath]，再失败回退 [fallbackIcon]。
  /// 用户模型（lib）不传，保持现状（B 步留口）。
  final String? thumbPath;
  final IconData fallbackIcon;

  /// B 步：用户缩略图的最高优先级覆盖（非空时直接替代整段图片区），
  /// editor 侧用小 widget（[_LibThumbImage]）异步解析缓存 File 后传进来。
  /// 与 [thumbPath] 三级链不交叉：override 非空 → 只看它，失败时由
  /// widget 内部回退到 [fallbackIcon] 占位（保持「生成中/失败 → 占位」
  /// 语义，ModelTile 这边不关心是资产图还是文件图）。
  final Widget? leadingOverride;

  /// 是否用户模型（LibModelsStore）；true → 翡翠绿边 + 「用户」角标。
  final bool isUser;

  /// CC-BY 署名角标（系统素材 fountain 等）。
  final String? credit;

  final VoidCallback? onTap;

  /// 长按导出单件 JSON；null = 不可导出（导入 tile 等）。
  final VoidCallback? onLongPress;

  const ModelTile({
    super.key,
    required this.label,
    required this.specText,
    required this.fallbackIcon,
    this.iconPath,
    this.thumbPath,
    this.leadingOverride,
    this.isUser = false,
    this.credit,
    this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final borderColor = isUser ? JiajiaColors.accent : JiajiaColors.line;
    // 三级回退：thumbPath → iconPath → fallbackIcon（图片 64×64）。
    Widget fallback({required bool fromError}) => Icon(
          fallbackIcon,
          color: fromError ? JiajiaColors.text2 : JiajiaColors.accent,
          size: 26,
        );
    Widget imageOr(String path, Widget Function() onError) => Image.asset(
          path,
          width: 64,
          height: 64,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => onError(),
        );
    final Widget leading;
    if (leadingOverride != null) {
      // B 步：用户缩略图 widget 最高优先级（生成中/失败的占位回退在它内部）。
      leading = leadingOverride!;
    } else if (thumbPath != null) {
      leading = imageOr(
        thumbPath!,
        () => iconPath != null
            ? imageOr(iconPath!, () => fallback(fromError: true))
            : fallback(fromError: true),
      );
    } else if (iconPath != null) {
      leading = imageOr(iconPath!, () => fallback(fromError: true));
    } else {
      leading = fallback(fromError: false);
    }
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: JiajiaColors.raised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: borderColor,
            width: isUser ? 1.4 : 1.0,
          ),
        ),
        child: Stack(
          children: [
            Column(
              children: [
                leading,
                const SizedBox(height: 4),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: JiajiaColors.text1,
                    fontSize: 12,
                  ),
                ),
                Text(
                  specText,
                  style: const TextStyle(
                    color: JiajiaColors.text2,
                    fontSize: 9,
                  ),
                ),
                if (credit != null)
                  Container(
                    margin: const EdgeInsets.only(top: 2),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: JiajiaColors.accentSoft,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: const Text(
                      'CC-BY',
                      style: TextStyle(
                        color: JiajiaColors.accent,
                        fontSize: 8,
                        height: 1.1,
                      ),
                    ),
                  ),
              ],
            ),
            if (isUser)
              Positioned(
                top: 0,
                right: 2,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: JiajiaColors.accentSoft,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: JiajiaColors.accent, width: 0.6),
                  ),
                  child: Text(
                    t('user_badge'),
                    style: const TextStyle(
                      color: JiajiaColors.accent,
                      fontSize: 8,
                      height: 1.1,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
