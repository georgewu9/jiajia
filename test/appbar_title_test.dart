import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:jiajia/app/i18n.dart';
import 'package:jiajia/features/floorplan/presentation/floorplan_editor.dart';
import 'package:jiajia/features/floorplan/state/editor_doc.dart';

/// 回归：AppBar 长标题（v0.2.0 P1 在底栏加了「庭院」入口后，360 宽 EN 下顶栏
/// 宽度余量已经见底）。plan.name 一旦变长（用户自定义名 / 打开历史户型），
/// 裸 Text 会按固有宽度撑开，把 actions 挤出 24px → RenderFlex overflow，
/// 由 tester.takeException() 抓到变红。
///
/// 修法：title 包 Flexible(fit: loose) + maxLines 1 + ellipsis。
/// 这条用例在干净进程里单独跑就能钉住，不依赖「前面用例泄漏了长计划名」。
void main() {
  setUp(() => AppI18n.lang = AppI18n.zh);

  /// 20+ 字的真实场景长名（中英混排，宽度远超 360 顶栏可用空间）。
  const longName = '我的超长户型名称 2026 客厅卧室厨房阳台全屋改造方案 v3';

  Future<ProviderContainer> pumpEditor(WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FloorplanEditorPage()),
      ),
    );
    await tester.pump();
    return container;
  }

  for (final lang in const ['zh', 'en']) {
    testWidgets('360 宽 + $lang：超长计划名不撑爆 AppBar（单行 + ellipsis）',
        (tester) async {
      final container = await pumpEditor(tester);
      await container.read(languageProvider.notifier).set(lang);

      container.read(editorDocProvider.notifier).mutate((p) {
        p.name = longName;
      });
      await tester.pump();
      await tester.pump();

      expect(find.byType(AppBar), findsOneWidget);
      expect(find.text(longName, findRichText: true), findsOneWidget,
          reason: '标题仍应渲染（只是被 ellipsis 截断，不是被丢弃）');

      // 标题必须真的被约束在顶栏内：不能比 AppBar 本身还宽。
      final appBarWidth = tester.getSize(find.byType(AppBar)).width;
      final titleWidth = tester.getSize(find.text(longName, findRichText: true)).width;
      expect(titleWidth, lessThanOrEqualTo(appBarWidth),
          reason: '长标题应被 Flexible 收窄，而不是按固有宽度溢出');

      // 溢出会以 FlutterError 形式进 takeException → 这条是真正的红线。
      expect(tester.takeException(), isNull, reason: '$lang 长标题不应溢出');

      // 顶栏 actions 仍完整（修复不能靠隐藏/挪走按钮）。
      for (final icon in const [
        Icons.post_add,
        Icons.auto_stories,
        Icons.undo,
        Icons.redo,
        Icons.save,
        Icons.rotate_90_degrees_cw,
        Icons.view_in_ar,
      ]) {
        expect(find.byIcon(icon), findsOneWidget, reason: 'actions 应完整保留');
      }
    });
  }
}
