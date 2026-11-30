import 'package:flutter_test/flutter_test.dart';
import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_geometry.dart';

/// v0.2.0 P1：庭院编辑几何纯函数（吸附/区域合法性/折线插删点/物品占地）。
/// UI 只负责「px → mm → 调这些函数 → 写回 Garden」，行为全钉在这里。
void main() {
  GardenPath path(List<(double, double)> pts,
          {String id = 'p1', double w = 600}) =>
      GardenPath(id: id, widthMm: w, pts: [
        for (final (x, y) in pts) GardenPoint(x, y),
      ]);

  group('吸附与拖拽矩形', () {
    test('snapMm 就近吸附到 100mm，边界四舍五入', () {
      expect(snapMm(0), 0);
      expect(snapMm(49), 0);
      expect(snapMm(50), 100);
      expect(snapMm(1234), 1200);
      expect(snapMm(1250), 1300);
      expect(snapMm(-1250), -1300);
    });

    test('grid<=0 不吸附（原样返回，防调用方传 0 时全归零）', () {
      expect(snapMm(1234, grid: 0), 1234);
    });

    test('snapPoint 两轴独立吸附', () {
      final p = snapPoint(const GardenPoint(1049, 1151));
      expect((p.xMm, p.yMm), (1000.0, 1200.0));
    });

    test('反向拖拽也得到 w/h 恒正的矩形', () {
      final r = gardenRectFromDrag(
        const GardenPoint(3000, 2500),
        const GardenPoint(1000, 800),
      );
      expect((r.xMm, r.yMm, r.wMm, r.hMm), (1000.0, 800.0, 2000.0, 1700.0));
    });

    test('拖得过小 → 补到最小一格（不出 0 面积区域）', () {
      final r = gardenRectFromDrag(
        const GardenPoint(1000, 1000),
        const GardenPoint(1010, 1005),
      );
      expect(r.wMm, kGardenSnapMm);
      expect(r.hMm, kGardenSnapMm);
    });
  });

  group('线段 × 矩形（区域与室内墙冲突）', () {
    const r = GardenRect(xMm: 0, yMm: 0, wMm: 2000, hMm: 2000);

    test('穿过框的线段命中', () {
      expect(
        segmentHitsRect(
            const GardenPoint(-500, 1000), const GardenPoint(2500, 1000), r),
        true,
      );
    });

    test('整段在框内命中（含起点终点都在内）', () {
      expect(
        segmentHitsRect(
            const GardenPoint(200, 200), const GardenPoint(800, 800), r),
        true,
      );
    });

    test('框被线段完全包住（线段在框外两侧）命中', () {
      expect(
        segmentHitsRect(
            const GardenPoint(-3000, 1000), const GardenPoint(3000, 1000), r),
        true,
      );
    });

    test('贴边也算相交（区域压墙线，不放行）', () {
      expect(
        segmentHitsRect(
            const GardenPoint(0, -500), const GardenPoint(0, 2500), r),
        true,
      );
    });

    test('平行且在外侧 / 斜着擦不到 → 不命中', () {
      expect(
        segmentHitsRect(
            const GardenPoint(-500, -200), const GardenPoint(2500, -200), r),
        false,
      );
      expect(
        segmentHitsRect(
            const GardenPoint(2100, 2100), const GardenPoint(3000, 1200), r),
        false,
      );
    });
  });

  group('gardenAreaConflicts：墙线段 + 房间质心', () {
    const area = GardenRect(xMm: 3000, yMm: 0, wMm: 4000, hMm: 3000);

    test('墙线穿过区域 → 冲突', () {
      expect(
        gardenAreaConflicts(area, [
          (const GardenPoint(2000, 1500), const GardenPoint(8000, 1500)),
        ]),
        true,
      );
    });

    test('墙线都在区域外 → 不冲突（庭院可贴外墙）', () {
      expect(
        gardenAreaConflicts(area, [
          (const GardenPoint(0, 0), const GardenPoint(3000, 0)),
          (const GardenPoint(3000, 0), const GardenPoint(3000, 3000)),
        ]),
        false,
      );
    });

    test('房间质心落在区域内 → 冲突（整间房被圈进庭院）', () {
      expect(
        gardenAreaConflicts(
          area,
          const [],
          interiorPoints: const [GardenPoint(4000, 1000)],
        ),
        true,
      );
    });

    test('区域与房间边界完全重合（墙线只在边上）→ 靠质心判据拦住', () {
      const room = GardenRect(xMm: 3000, yMm: 0, wMm: 4000, hMm: 3000);
      const ring = [
        (GardenPoint(3000, 0), GardenPoint(7000, 0)),
        (GardenPoint(7000, 0), GardenPoint(7000, 3000)),
        (GardenPoint(7000, 3000), GardenPoint(3000, 3000)),
        (GardenPoint(3000, 3000), GardenPoint(3000, 0)),
      ];
      // 只给墙线：贴边不算穿入 → false（几何上确实没穿）
      expect(gardenAreaConflicts(room, ring), false);
      // 真实调用永远带房间质心 → true
      expect(
        gardenAreaConflicts(
          room,
          ring,
          interiorPoints: const [GardenPoint(5000, 1500)],
        ),
        true,
      );
    });

    test('空墙表（还没画户型）→ 不冲突', () {
      expect(gardenAreaConflicts(area, const []), false);
    });
  });

  group('折线顶点命中 / 插点 / 删点 / 移动', () {
    final p = path([(0, 0), (6000, 0), (6000, 4000)]);

    test('nearestVertex 命中容差内的最近点，容差外返回 null', () {
      final hit = nearestVertex(p, const GardenPoint(6100, 100));
      expect(hit?.index, 1);
      expect(hit?.distMm, closeTo(141.42, 0.1));
      expect(nearestVertex(p, const GardenPoint(3000, 1000)), isNull);
    });

    test('nearestSegment 返回段号 + 段上投影（100mm 吸附在 UI 侧）', () {
      final hit = nearestSegment(p, const GardenPoint(3000, 60));
      expect(hit?.seg, 0);
      expect(hit!.proj.xMm, closeTo(3000, 0.001));
      expect(hit.proj.yMm, closeTo(0, 0.001));
      expect(hit.distMm, closeTo(60, 0.001));
    });

    test('插点只多一个顶点、顺序正确、原对象不变', () {
      final next = insertVertex(p, 0, const GardenPoint(3000, 0));
      expect(next.pts.length, 4);
      expect(next.pts[1].xMm, 3000);
      expect(next.pts[2].xMm, 6000);
      expect(p.pts.length, 3, reason: '原路径不被就地修改');
      expect(next.widthMm, p.widthMm);
      expect(next.id, p.id);
    });

    test('删点：剩余 ≥2 时生效，剩 2 点拒绝', () {
      final next = removeVertex(p, 1);
      expect(next.pts.length, 2);
      expect(next.pts.last.xMm, 6000);
      final two = path([(0, 0), (1000, 0)]);
      expect(removeVertex(two, 0).pts.length, 2, reason: '至少保留两个点');
      expect(removeVertex(p, 99).pts.length, 3, reason: '越界下标原样返回');
    });

    test('moveVertex 只改目标点', () {
      final next = moveVertex(p, 2, const GardenPoint(6200, 4100));
      expect(next.pts[2].xMm, 6200);
      expect(next.pts[0].xMm, 0);
    });

    test('宽度夹到 300–2000mm', () {
      expect(clampPathWidth(100), kGardenPathWidthMinMm);
      expect(clampPathWidth(9999), kGardenPathWidthMaxMm);
      expect(clampPathWidth(900), 900);
    });
  });

  group('物品占地 / 放置校验', () {
    const area = GardenRect(xMm: 0, yMm: 0, wMm: 4000, hMm: 3000);

    GardenItem item(double x, double y,
            {double l = 300, double w = 300, double rot = 0}) =>
        GardenItem(
            id: 'g1', type: GardenItemType.tree, lMm: l, wMm: w, xMm: x,
            yMm: y, rotDeg: rot);

    test('正放占地 = 中心 ± 半长宽', () {
      final r = itemFootprintAabb(item(1000, 1000));
      expect((r.xMm, r.yMm, r.wMm, r.hMm), (850.0, 850.0, 300.0, 300.0));
    });

    test('旋转 90° 后长宽互换（AABB 仍正确）', () {
      final r = itemFootprintAabb(item(1000, 1000, l: 600, w: 200, rot: 90));
      expect(r.wMm, closeTo(200, 0.001));
      expect(r.hMm, closeTo(600, 0.001));
    });

    test('整件在区域内 → 可放；半个头出界 → 拒绝', () {
      expect(gardenItemFitsArea(item(1000, 1000), area), true);
      expect(gardenItemFitsArea(item(100, 1000), area), false);
      expect(gardenItemFitsArea(item(3950, 1000), area), false);
    });

    test('旋转后 AABB 出界也被拦住（斜放贴边）', () {
      // 45° 的 600×600 树 → AABB 约 848mm，中心离边 400 → 出界
      expect(
        gardenItemFitsArea(item(400, 1000, l: 600, w: 600, rot: 45), area),
        false,
      );
    });
  });
}
