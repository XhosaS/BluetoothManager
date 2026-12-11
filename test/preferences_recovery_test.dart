import 'dart:io';

import 'package:bluetooth_audio_manager/app_controller.dart';
import 'package:bluetooth_audio_manager/bluetooth_audio_platform.dart';
import 'package:bluetooth_audio_manager/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_windows/shared_preferences_windows.dart';

class _TestPathProvider extends PathProviderWindows {
  _TestPathProvider(this.path);

  final String? path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _TestAudioPlatform extends BluetoothAudioPlatform {
  int scans = 0;

  @override
  Stream<BluetoothAudioStatus> get statusEvents => const Stream.empty();

  @override
  Future<List<BluetoothAudioDevice>> listDevices() async {
    scans++;
    return const [];
  }

  @override
  Future<void> clearWatch() async {}
}

void main() {
  late Directory directory;
  late File settings;
  late _TestAudioPlatform audio;

  AppController makeController({bool recoveryPathAvailable = true}) {
    final controller = AppController(
      platform: audio,
      registerStartupOnInitialize: false,
      preferencesPathProvider: _TestPathProvider(
        recoveryPathAvailable ? directory.path : null,
      ),
    );
    addTearDown(controller.dispose);
    return controller;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bluetooth-preferences-');
    settings = File(
      '${directory.path}${Platform.pathSeparator}shared_preferences.json',
    );
    audio = _TestAudioPlatform();
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = SharedPreferencesWindows()
      ..pathProvider = _TestPathProvider(directory.path);
  });

  tearDown(() async {
    SharedPreferences.setMockInitialValues({});
    await directory.delete(recursive: true);
  });

  for (final (description, bytes) in [
    ('NUL-filled JSON', List<int>.filled(160, 0)),
    ('invalid UTF-8', [0xff, 0xfe, 0xff]),
  ]) {
    test('backs up $description and starts with defaults', () async {
      await settings.writeAsBytes(bytes);
      final controller = makeController();

      await controller.initialize();

      expect(controller.loading, isFalse);
      expect(audio.scans, 1);
      expect(controller.desiredMode, BluetoothAudioMode.a2dp);
      expect(controller.audioPageMessage, contains('已保留备份'));
      final backup = await directory.list().single as File;
      expect(backup.path, startsWith('${settings.path}.corrupt-'));
      expect(await backup.readAsBytes(), bytes);
      expect(await settings.exists(), isFalse);

      await controller.setDarkTheme(false);
      expect(
        await settings.readAsString(),
        contains('"flutter.dark_theme":false'),
      );
      expect(await backup.readAsBytes(), bytes);
    });
  }

  test('uses existing valid preferences without moving the file', () async {
    const contents =
        '{"flutter.dark_theme":false,"flutter.desired_mode":"hfp"}';
    await settings.writeAsString(contents);
    final controller = makeController();

    await controller.initialize();

    expect(controller.loading, isFalse);
    expect(controller.darkThemeEnabled, isFalse);
    expect(controller.desiredMode, BluetoothAudioMode.hfp);
    expect(controller.audioPageMessage, isNull);
    expect(await settings.readAsString(), contents);
    expect((await directory.list().single).path, settings.path);
  });

  test('finishes loading and preserves the file if recovery fails', () async {
    final bytes = List<int>.filled(160, 0);
    await settings.writeAsBytes(bytes);
    final controller = makeController(recoveryPathAvailable: false);

    await controller.initialize();

    expect(controller.loading, isFalse);
    expect(audio.scans, 1);
    expect(controller.audioPageMessage, contains('设置更改无法保存'));
    await controller.setDarkTheme(false);
    expect(await settings.readAsBytes(), bytes);
    expect((await directory.list().single).path, settings.path);
  });
}
