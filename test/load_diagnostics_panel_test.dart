import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zcode_remote_client/widgets/load_diagnostics.dart';
import 'package:zcode_remote_client/widgets/load_diagnostics_panel.dart';

void main() {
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
            frameChars: 1200000,
          ),
        ],
      );
      await tester.pump();
      expect(find.text('session/follow'), findsOneWidget);
      expect(find.text('11.9 s'), findsOneWidget);
      expect(find.textContaining('1200000'), findsOneWidget);
    },
  );
}
