/// 庭院 P1 预设：物品默认尺寸 + 内置色板 + 地面/剪影配色（**纯 Dart**，只出 int）。
///
/// 为什么放在 domain：2D 剪影、添加物品面板、3D 兜底色三处必须同源，
/// 但都不该 import Flutter。颜色一律 ARGB int，UI 侧转 `Color(v)`。
///
/// 色板取自设计文档 §④ garden 色板（草绿/篱绿/叶绿/石灰/木棕/花红·黄·白），
/// 3D viewer.js 里有一份对应的 hex 副本（同一组值，改这里要同步 JS）。
library;

import 'garden_data.dart';

/// 物品默认尺寸（mm）：按类型预填 LWH 输入框，用户可改。
///
/// 尺寸口径与 [GardenItem] 一致：长×宽×高（高 = 离地总高）。
({double lMm, double wMm, double hMm}) gardenDefaultDims(GardenItemType t) =>
    switch (t) {
      // 草坪：1.5m 方片、6cm 厚（贴地）
      GardenItemType.lawn => (lMm: 1500, wMm: 1500, hMm: 60),
      // 绿篱：2m 长、40cm 宽、80cm 高（单人腰高）
      GardenItemType.hedge => (lMm: 2000, wMm: 400, hMm: 800),
      // 树：30cm 树干占位、4.5m 高（设计文档示例值）
      GardenItemType.tree => (lMm: 300, wMm: 300, hMm: 4500),
      // 花境：1.2m×60cm 种植带、30cm 高
      GardenItemType.flowerBed => (lMm: 1200, wMm: 600, hMm: 300),
      // P3 水景：2m×1.5m 水池、30cm 带沿（池沿高 = 高）
      GardenItemType.water => (lMm: 2000, wMm: 1500, hMm: 300),
      // P3 茶亭：3m×3m 四柱、3.5m 到顶（坡顶最高点）
      GardenItemType.pavilion => (lMm: 3000, wMm: 3000, hMm: 3500),
      // P3 壁炉：1m 宽×50cm 深、1m 高（户外落地壁炉）
      GardenItemType.fireplace => (lMm: 1000, wMm: 500, hMm: 1000),
    };

/// 尺寸输入合法区间（mm）：UI 校验收敛在这里，避免 0/负值进模型。
const double kGardenDimMinMm = 50;
const double kGardenDimMaxMm = 20000;

double clampGardenDim(double mm) =>
    mm.clamp(kGardenDimMinMm, kGardenDimMaxMm);

/// 各类型的内置色板（ARGB，4 色/型）。`matColor` 为空时的兜底 = 首色。
const Map<GardenItemType, List<int>> kGardenPalette = {
  // 叶绿 / 草绿 / 篱绿 / 石灰（树：常绿到灰绿）
  GardenItemType.tree: [0xFF7FA65B, 0xFF6B8E4E, 0xFF4F7A3A, 0xFF9A9A94],
  // 篱绿 / 草绿 / 叶绿 / 石灰
  GardenItemType.hedge: [0xFF4F7A3A, 0xFF6B8E4E, 0xFF7FA65B, 0xFF9A9A94],
  // 草绿 / 叶绿 / 篱绿 / 木棕（草坪：木棕当边缘枯草）
  GardenItemType.lawn: [0xFF6B8E4E, 0xFF7FA65B, 0xFF4F7A3A, 0xFF8B6F4E],
  // 花红 / 花黄 / 花白 / 木棕（花境：花色三档 + 边框木色）
  GardenItemType.flowerBed: [
    0xFFD9534F,
    0xFFE5C15A,
    0xFFF2F2F2,
    0xFF8B6F4E,
  ],
  // P3 水景：水蓝 / 浅水蓝 / 石灰(池沿) / 深水蓝
  GardenItemType.water: [0xFF3F8FB0, 0xFF6FA8C4, 0xFF9A9A94, 0xFF2F6F8A],
  // P3 茶亭：瓦灰(顶·主色) / 木棕(柱) / 深木 / 石灰(台基)
  GardenItemType.pavilion: [0xFF7D7A72, 0xFF8B6F4E, 0xFF6E5439, 0xFF9A9A94],
  // P3 壁炉：石灰(炉体) / 砖红 / 深灰(火膛) / 木棕
  GardenItemType.fireplace: [0xFF9A9A94, 0xFFA3573F, 0xFF5F5B56, 0xFF8B6F4E],
};

/// 该类型色板。
List<int> gardenPaletteOf(GardenItemType t) =>
    kGardenPalette[t] ?? const [0xFF7FA65B];

/// 未取色时的兜底主色（= 色板首色）。
int gardenFallbackColor(GardenItemType t) => gardenPaletteOf(t).first;

/// 2D 地面填充色：草坪 #C7D8B4 / 铺装 #E2DCCC（薄荷底上都能辨出）。
int gardenGroundFill(GardenGround g) =>
    g == GardenGround.paving ? 0xFFE2DCCC : 0xFFC7D8B4;

/// 2D 地面描边色：草坪深一档绿 / 铺装石灰。
int gardenGroundEdge(GardenGround g) =>
    g == GardenGround.paving ? 0xFFB9B2A2 : 0xFF9FB98A;

/// 2D 步道填充色 #CFC5B2（铺装步道，比庭院铺装深一档以便分层）。
const int kGardenPathFill = 0xFFCFC5B2;

/// 2D 步道描边 #A79C87。
const int kGardenPathEdge = 0xFFA79C87;

/// 颜色 → 3D 用的 `0xRRGGBB` 整数（ARGB 取低 24 位）。
///
/// `matColor` 可能来自照片取色（带 alpha 的 ARGB）或色板（已是不透明），
/// 统一截低 24 位，three.js 的 `new THREE.Color(0x...)` 才不会把 alpha 当色值。
int gardenRgbOf(int argb) => argb & 0xFFFFFF;
