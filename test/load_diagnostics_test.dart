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

  test('distinguishes local JS reuse, revalidation and transfer', () {
    for (final entry in {
      'jsLocal': '未产生网络传输',
      'jsValidated': '304 缓存校验',
      'jsTransferred': '有网络传输',
    }.entries) {
      final record = LoadDiagnosticRecord.parse({
        'id': 1,
        'name': 'JS 资源',
        'status': entry.key,
        'duration': 18,
      });
      expect(record?.stage, entry.value);
    }
  });

  test(
    'formats actual bytes to two decimals and keeps the byte sources separate',
    () {
      expect(LoadDiagnosticRecord.formatBytes(0), '0.00 B');
      expect(LoadDiagnosticRecord.formatBytes(1500), '1.50 KB');
      expect(LoadDiagnosticRecord.formatBytes(7480436), '7.48 MB');
      expect(LoadDiagnosticRecord.formatBytes(1600000000), '1.60 GB');
      final cache = LoadDiagnosticRecord.parse({
        'id': 1,
        'name': 'JS 资源',
        'status': 'jsLocal',
        'duration': 13,
        'transferBytes': 0,
        'bodyBytes': 128765,
        'frameBytes': 123,
      });
      expect(cache?.sizeDetails, ['网络传输（含响应头） 0.00 B', '响应体（解压后） 128.77 KB']);
      final ws = LoadDiagnosticRecord.parse({
        'id': 2,
        'name': 'workspace/follow',
        'status': 'firstFrame',
        'duration': 10,
        'frameBytes': 14631,
        'transferBytes': 5,
      });
      expect(ws?.sizeDetails, ['首帧（解压后） 14.63 KB']);
    },
  );

  test('an asynchronously measured size changes an existing record', () {
    const pendingSize = LoadDiagnosticRecord(
      1,
      'session/follow',
      'firstFrame',
      9,
    );
    const measured = LoadDiagnosticRecord(
      1,
      'session/follow',
      'firstFrame',
      9,
      frameBytes: 7480436,
    );
    expect(pendingSize, isNot(measured));
    expect(
      measured,
      const LoadDiagnosticRecord(
        1,
        'session/follow',
        'firstFrame',
        9,
        frameBytes: 7480436,
      ),
    );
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
