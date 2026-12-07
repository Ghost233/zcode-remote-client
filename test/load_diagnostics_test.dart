import 'package:flutter_test/flutter_test.dart';
import 'package:zcode_remote_client/widgets/load_diagnostics.dart';

void main() {
  test('shows approved request names and phases', () {
    final record = LoadDiagnosticRecord.parse({
      'id': 1,
      'name': 'session/follow',
      'status': 'firstFrame',
      'duration': 12563,
      'payload': 'not represented in the record',
    });
    expect(record?.stage, '首帧已到');
    expect(record?.elapsed, '12.6 s');
  });

  test('refuses arbitrary route text, status, and invalid durations', () {
    final data = {
      'id': 1,
      'name': 'session/follow',
      'status': 'waiting',
      'duration': 5,
    };
    for (final entry in [
      {'name': 'https://example.net/?token=secret'},
      {'status': 'session body'},
      {'duration': -1},
    ]) {
      expect(LoadDiagnosticRecord.parse({...data, ...entry}), isNull);
    }
  });
}
