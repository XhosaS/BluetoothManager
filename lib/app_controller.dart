import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bluetooth_audio_platform.dart';
import 'models.dart';

class AppController extends ChangeNotifier {
  AppController({
    this.platform = const BluetoothAudioPlatform(),
    this.registerStartupOnInitialize = true,
    this.preferencesPathProvider,
  });
  final bool registerStartupOnInitialize;

  static const _selectedDeviceKey = 'selected_device_id';
  static const _desiredModeKey = 'desired_mode';
  static const _launchAtStartupKey = 'launch_at_startup';
  static const _darkThemeKey = 'dark_theme';

  final BluetoothAudioPlatform platform;
  final PathProviderWindows? preferencesPathProvider;
  SharedPreferences? _preferences;
  Timer? _watchdogTimer;
  StreamSubscription<BluetoothAudioStatus>? _statusSubscription;
  bool _refreshing = false;
  bool _applyingMode = false;
  bool reconnecting = false;

  List<BluetoothAudioDevice> devices = const [];
  BluetoothAudioDevice? selectedDevice;
  BluetoothAudioStatus status = BluetoothAudioStatus.offline;
  BluetoothAudioMode desiredMode = BluetoothAudioMode.a2dp;
  bool launchAtStartupEnabled = true;
  bool darkThemeEnabled = true;
  bool loading = true;
  String? error;
  String? _preferencesWarning;

  String? get audioPageMessage => error ?? _preferencesWarning;
  bool get applyingMode => _applyingMode;
  BluetoothAudioMode get effectiveMode => status.effectiveMode(desiredMode);
  String get effectiveModeLabel {
    if (desiredMode != BluetoothAudioMode.automatic || !status.connected) {
      return status.mode.label;
    }
    return status.hfpActive ? '自动 · HFP 通话' : '自动 · A2DP 高音质';
  }

  Future<void> initialize() async {
    try {
      try {
        _preferences = await _loadPreferences();
      } catch (exception) {
        final detail = exception is FormatException
            ? exception.message
            : exception.toString();
        debugPrint('Unable to load local preferences: $detail');
        _preferencesWarning = '无法读取或恢复本地设置。本次使用默认设置，设置更改无法保存。';
      }
      final preferences = _preferences;
      final savedMode = preferences?.get(_desiredModeKey);
      if (savedMode is String) {
        final mode = BluetoothAudioModeText.fromWire(savedMode);
        if (mode == BluetoothAudioMode.hfp ||
            mode == BluetoothAudioMode.automatic) {
          desiredMode = mode;
        }
      }
      final startup = preferences?.get(_launchAtStartupKey);
      if (startup is bool) launchAtStartupEnabled = startup;
      final darkTheme = preferences?.get(_darkThemeKey);
      if (darkTheme is bool) darkThemeEnabled = darkTheme;

      _statusSubscription = platform.statusEvents.listen(
        _handleNativeStatus,
        onError: (Object exception) {
          error = exception.toString();
          notifyListeners();
        },
      );
      await refresh(reapplyDesiredMode: preferences != null);
      if (preferences != null &&
          launchAtStartupEnabled &&
          registerStartupOnInitialize) {
        await _setStartupRegistration(true, reportError: true);
      }
    } catch (exception) {
      error = '无法初始化蓝牙音频：$exception';
    } finally {
      loading = false;
      notifyListeners();
    }
    // Core Audio callbacks drive normal updates. This low-frequency watchdog
    // only repairs state after unusual driver, sleep, or resume failures.
    _watchdogTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => refresh(reapplyDesiredMode: true),
    );
  }

  Future<SharedPreferences> _loadPreferences() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (exception) {
      if (exception is! FormatException && exception is! FileSystemException) {
        rethrow;
      }
      final directory = await (preferencesPathProvider ?? PathProviderWindows())
          .getApplicationSupportPath();
      if (directory == null) rethrow;

      // Use the same Windows support directory and file as the preferences
      // plugin. Confirm corruption before moving the file.
      final file = File(
        '$directory${Platform.pathSeparator}shared_preferences.json',
      );
      final bytes = await file.readAsBytes();
      try {
        jsonDecode(utf8.decode(bytes));
      } on FormatException {
        final timestamp = DateTime.now().microsecondsSinceEpoch;
        await file.rename('${file.path}.corrupt-$timestamp');
        final preferences = await SharedPreferences.getInstance();
        _preferencesWarning = '本地设置文件已损坏，已保留备份并恢复默认设置。';
        return preferences;
      }
      rethrow;
    }
  }

  Future<void> _handleNativeStatus(BluetoothAudioStatus nextStatus) async {
    if (_applyingMode) return;
    final connectionChanged = status.connected != nextStatus.connected;
    status = nextStatus;
    error = null;
    notifyListeners();
    if (connectionChanged || nextStatus.recheckMode) {
      await refresh(
        reapplyDesiredMode: true,
        afterResume: nextStatus.recheckMode,
      );
    }
  }

  Future<void> refresh({
    bool reapplyDesiredMode = false,
    bool afterResume = false,
  }) async {
    if (_refreshing || _applyingMode) return;
    _refreshing = true;
    try {
      final previousConnected = selectedDevice?.connected ?? false;
      devices = await platform.listDevices();
      final savedId = _preferences?.get(_selectedDeviceKey);
      final selectedId =
          selectedDevice?.id ?? (savedId is String ? savedId : null);
      selectedDevice =
          _findDevice(selectedId) ?? (devices.isEmpty ? null : devices.first);
      final device = selectedDevice;
      if (device == null) {
        await platform.clearWatch();
        status = BluetoothAudioStatus.offline;
      } else {
        await _preferences?.setString(_selectedDeviceKey, device.id);
        status = await platform.getStatus(device.id);
        await platform.watchDevice(device.id);
        if (reapplyDesiredMode &&
            (!previousConnected || afterResume) &&
            device.connected &&
            !status.isCompatibleWith(desiredMode)) {
          _refreshing = false;
          await setMode(desiredMode);
          return;
        }
      }
      error = null;
    } catch (exception) {
      error = exception.toString();
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }

  BluetoothAudioDevice? _findDevice(String? id) {
    if (id == null) return null;
    for (final device in devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  Future<void> selectDevice(String? id) async {
    if (_applyingMode) return;
    final device = _findDevice(id);
    if (device == null) return;
    selectedDevice = device;
    await _preferences?.setString(_selectedDeviceKey, device.id);
    await refresh();
  }

  Future<void> setMode(BluetoothAudioMode mode) async {
    if (_applyingMode ||
        (mode != BluetoothAudioMode.a2dp &&
            mode != BluetoothAudioMode.hfp &&
            mode != BluetoothAudioMode.automatic)) {
      return;
    }
    desiredMode = mode;
    await _preferences?.setString(_desiredModeKey, mode.wireName);
    final device = selectedDevice;
    if (device == null || !status.connected) {
      status = BluetoothAudioStatus.offline;
      notifyListeners();
      return;
    }
    _applyingMode = true;
    error = null;
    notifyListeners();
    try {
      status = await platform.setMode(device.id, mode);
    } catch (exception) {
      error = exception.toString();
    } finally {
      _applyingMode = false;
      notifyListeners();
    }
  }

  Future<void> setLaunchAtStartup(bool enabled) async {
    launchAtStartupEnabled = enabled;
    await _preferences?.setBool(_launchAtStartupKey, enabled);
    await _setStartupRegistration(enabled, reportError: true);
    notifyListeners();
  }

  Future<void> reconnect() async {
    final device = selectedDevice;
    if (_applyingMode || device == null || !status.connected) return;
    if (status.hfpActive) {
      error = '耳机话筒正在使用，请结束通话后重新连接。';
      notifyListeners();
      return;
    }
    _applyingMode = true;
    reconnecting = true;
    error = null;
    notifyListeners();
    try {
      status = await platform.reconnect(device.id, desiredMode);
    } catch (exception) {
      error = exception.toString();
    } finally {
      reconnecting = false;
      _applyingMode = false;
      notifyListeners();
    }
    // Refresh on success and failure, retaining the error from the operation.
    final operationError = error;
    await refresh();
    error = operationError ?? error;
    notifyListeners();
  }

  Future<void> setDarkTheme(bool enabled) async {
    if (darkThemeEnabled == enabled) return;
    darkThemeEnabled = enabled;
    await _preferences?.setBool(_darkThemeKey, enabled);
    notifyListeners();
  }

  Future<void> _setStartupRegistration(
    bool enabled, {
    required bool reportError,
  }) async {
    try {
      await platform.setLaunchAtStartup(enabled);
    } catch (exception) {
      if (reportError) error = '无法修改开机启动设置：$exception';
    }
  }

  @override
  void dispose() {
    _watchdogTimer?.cancel();
    _statusSubscription?.cancel();
    super.dispose();
  }
}
