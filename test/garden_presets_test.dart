import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_presets.dart';

/// v0.2.0 P1：庭院预设（默认 LWH / 色板 / 地面剪影色）——2D 面板与 3D 兜底同源。
void main() {
  test('四型默认尺寸：正数、在合法区间、树 = 设计文档示例 300/300/4500', () {
    for (final t in GardenItemType.values) {
      final d = gardenDefaultDims(t);
      expect(d.lMm, inInclusiveRange(kGardenDimMinMm, kGardenDimMaxMm));
      expect(d.wMm, inInclusiveRange(kGardenDimMinMm, kGardenDimMaxMm));
      expect(d.hMm, inInclusiveRange(kGardenDimMinMm, kGardenDimMaxMm));
    }
    final tree = gardenDefaultDims(GardenItemType.tree);
    expect((tree.lMm, tree.wMm, tree.hMm), (300.0, 300.0, 4500.0));
  });

  test('clampGardenDim 收 0/负值/超大值', () {
    expect(clampGardenDim(0), kGardenDimMinMm);
    expect(clampGardenDim(-100), kGardenDimMinMm);
    expect(clampGardenDim(99999), kGardenDimMaxMm);
    expect(clampGardenDim(1200), 1200);
  });

  test('色板：四型各有 4 色、不透明 ARGB、兜底色 = 首色', () {
    for (final t in GardenItemType.values) {
      final pal = gardenPaletteOf(t);
      expect(pal.length, 4, reason: '$t 应有 4 个色板色');
      for (final c in pal) {
        expect((c >> 24) & 0xFF, 0xFF, reason: '色板色必须不透明');
      }
      expect(gardenFallbackColor(t), pal.first);
    }
  });

  test('色板与设计文档 §④ 一致（草绿/篱绿/叶绿/石灰/木棕/花红黄白）', () {
    expect(gardenPaletteOf(GardenItemType.hedge).first, 0xFF4F7A3A); // 篱绿
    expect(gardenPaletteOf(GardenItemType.lawn).first, 0xFF6B8E4E); // 草绿
    expect(gardenPaletteOf(GardenItemType.tree).first, 0xFF7FA65B); // 叶绿
    expect(gardenPaletteOf(GardenItemType.flowerBed).first, 0xFFD9534F); // 花红
    expect(gardenPaletteOf(GardenItemType.tree), contains(0xFF9A9A94)); // 石灰
    expect(gardenPaletteOf(GardenItemType.flowerBed), contains(0xFF8B6F4E));
  });

  test('地面剪影色：草坪绿 / 铺装米，两种可区分', () {
    expect(gardenGroundFill(GardenGround.lawn), 0xFFC7D8B4);
    expect(gardenGroundFill(GardenGround.paving), 0xFFE2DCCC);
    expect(
      gardenGroundFill(GardenGround.lawn),
      isNot(gardenGroundFill(GardenGround.paving)),
    );
    expect(
      gardenGroundEdge(GardenGround.lawn),
      isNot(gardenGroundEdge(GardenGround.paving)),
    );
  });

  test('gardenRgbOf 截掉 alpha（3D 0xRRGGBB）', () {
    expect(gardenRgbOf(0xFF4F7A3A), 0x4F7A3A);
    expect(gardenRgbOf(0x804F7A3A), 0x4F7A3A);
    expect(gardenRgbOf(8449858), 8449858); // 设计文档示例：6 位 RGB 原值
  });
}
