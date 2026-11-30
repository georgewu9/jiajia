// 探针载荷生成器：把 Dart 侧 gardenMeshes 载荷落成 JSON（同一条 parseOBJ 管线）。
// 用法：dart run tool/garden_p3_payload.dart <out.json>
import 'dart:convert';
import 'dart:io';

import 'package:jiajia/features/floorplan/domain/garden_data.dart';
import 'package:jiajia/features/floorplan/domain/garden_mesh_builder.dart';

void main(List<String> args) {
  final items = [
    GardenItem(
        id: 'g1',
        type: GardenItemType.water,
        lMm: 2000,
        wMm: 1500,
        hMm: 300,
        xMm: 2000,
        yMm: 2000),
    GardenItem(
        id: 'g2',
        type: GardenItemType.pavilion,
        lMm: 3000,
        wMm: 3000,
        hMm: 3500,
        xMm: 5500,
        yMm: 3000),
    GardenItem(
        id: 'g3',
        type: GardenItemType.fireplace,
        lMm: 1000,
        wMm: 500,
        hMm: 1000,
        xMm: 7000,
        yMm: 5200),
  ];
  final out = {
    'plan': {
      'name': 'P3 probe',
      'walls': <dynamic>[],
      'openings': <dynamic>[],
      'items': <dynamic>[],
      'garden': {
        'area': {'x': 0, 'y': 0, 'w': 8000, 'h': 6000},
        'ground': 'lawn',
        'paths': <dynamic>[],
        'areas': [
          {'x': 1000, 'y': 1000, 'w': 2000, 'h': 1500, 'ground': 'paving'},
          {'x': 4000, 'y': 3500, 'w': 2500, 'h': 1500, 'ground': 'lawn'},
        ],
      },
      'gardenItems': [for (final i in items) i.toJson()],
    },
    'gardenMeshes': gardenMeshPayload(items),
    'vertexCounts': {
      for (final i in items)
        gardenMeshKey(i): buildGardenMeshForItem(i).vertexCount,
    },
  };
  File(args.first).writeAsStringSync(jsonEncode(out));
}
