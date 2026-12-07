import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zcode_remote_client/services/device_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const devices = [
    {'id': 'a', 'url': 'https://first.example.invalid/'},
    {'id': 'b', 'url': 'https://second.example.invalid/'},
  ];

  Future<DeviceStore> load({String? current, bool? restore}) async {
    SharedPreferences.setMockInitialValues({
      'devices_v1': jsonEncode(devices),
      'current_device_id': ?current,
      'restore_session_on_launch': ?restore,
    });
    return DeviceStore();
  }

  test('cold start restores only the saved device', () async {
    final store = await load(current: 'b');
    await store.load();
    expect(store.hasLoaded, isTrue);
    expect(store.startupSessionId, 'b');
  });

  test('missing and deleted ids never open a different site', () async {
    for (final id in <String?>[null, 'deleted']) {
      final store = await load(current: id);
      await store.load();
      expect(store.currentId, 'a');
      expect(store.startupSessionId, isNull);
    }
  });

  test('closing the last tab opts out until reopening it', () async {
    final store = await load(current: 'a');
    await store.load();
    await store.setRestoreSessionOnLaunch(false);
    final closed = DeviceStore();
    await closed.load();
    expect(closed.startupSessionId, isNull);
    await closed.setRestoreSessionOnLaunch(true);
    final reopened = DeviceStore();
    await reopened.load();
    expect(reopened.startupSessionId, 'a');
  });
}
