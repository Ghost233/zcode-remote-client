import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcode_remote_client/widgets/load_diagnostics.dart';
import 'package:zcode_remote_client/widgets/load_diagnostics_panel.dart';

void main() {
  testWidgets(
    'diagnostic toolbar reserves space and hides without replacing the page',
    (tester) async {
      final enabled = ValueNotifier(true);
      final snapshot = ValueNotifier(const DiagnosticSnapshot(attached: true));
      addTearDown(enabled.dispose);
      addTearDown(snapshot.dispose);
      const page = Key('webview-slot');
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: enabled,
              builder: (_, shown, _) => DiagnosticViewport(
                toolbar: shown
                    ? DiagnosticToolbar(
                        progress: 1,
                        snapshot: snapshot,
                        onTap: () {},
                      )
                    : null,
                child: Align(
                  key: page,
                  alignment: Alignment.topCenter,
                  child: TextButton(
                    onPressed: () => taps++,
                    child: const Text('网页顶部操作'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final element = tester.element(find.byKey(page));
      final bottom = tester.getBottomLeft(find.byType(DiagnosticToolbar)).dy;
      expect(bottom, greaterThan(0));
      expect(tester.getTopLeft(find.byKey(page)).dy, bottom);
      await tester.tap(find.text('网页顶部操作'));
      expect(taps, 1);
      enabled.value = false;
      await tester.pump();
      expect(find.byType(DiagnosticToolbar), findsNothing);
      expect(tester.getTopLeft(find.byKey(page)).dy, 0);
      expect(tester.element(find.byKey(page)), same(element));
      enabled.value = true;
      await tester.pump();
      expect(tester.element(find.byKey(page)), same(element));
      expect(tester.getTopLeft(find.byKey(page)).dy, bottom);
    },
  );

  testWidgets(
    'diagnostics remains openable at page completion and sheet updates live',
    (tester) async {
      final value = ValueNotifier(const DiagnosticSnapshot());
      addTearDown(value.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: DiagnosticToolbar(
                progress: 1,
                snapshot: value,
                onTap: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (_) => DiagnosticDetail(snapshot: value),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('加载诊断 · 正在连接当前网页'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('加载诊断 · 正在连接当前网页'));
      await tester.pumpAndSettle();
      expect(find.text('正在连接当前网页…'), findsOneWidget);
      value.value = const DiagnosticSnapshot(attached: true);
      await tester.pump();
      expect(find.text('暂无可识别请求'), findsOneWidget);
      value.value = const DiagnosticSnapshot(
        attached: true,
        recent: [
          LoadDiagnosticRecord(
            1,
            'session/follow',
            'firstFrame',
            11900,
            frameBytes: 1234567,
          ),
        ],
      );
      await tester.pump();
      expect(find.text('session/follow'), findsOneWidget);
      expect(find.text('11.9 s'), findsOneWidget);
      expect(find.textContaining('首帧（解压后） 1.23 MB'), findsOneWidget);
    },
  );
}
