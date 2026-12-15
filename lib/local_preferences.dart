import 'dart:convert';
import 'dart:io';

import 'package:path_provider_windows/path_provider_windows.dart';

// Keep the existing shared_preferences_windows file and key format so a
// previous installation and this build can read each other's settings.
class LocalPreferences {
  LocalPreferences._(this._file, this._values);

  final File _file;
  final Map<String, dynamic> _values;
  File get _backup => File('${_file.path}.bak');
  Future<void> _writes = Future.value();
  String? warning;

  static Future<Map<String, dynamic>?> _read(File file) async {
    try {
      final data = jsonDecode(utf8.decode(await file.readAsBytes()));
      if (data is Map<String, dynamic>) return data;
      throw const FormatException('Expected a settings object');
    } on PathNotFoundException {
      return null;
    }
  }

  static Future<LocalPreferences> open(PathProviderWindows provider) async {
    final directory = await provider.getApplicationSupportPath();
    if (directory == null) throw const FileSystemException('No settings path');
    final file = File(
      '$directory${Platform.pathSeparator}shared_preferences.json',
    );
    Map<String, dynamic>? primary;
    var damaged = false;
    try {
      primary = await _read(file);
    } on FormatException {
      damaged = true;
      await file.rename(
        '${file.path}.corrupt-${DateTime.now().microsecondsSinceEpoch}',
      );
    }

    final prefs = LocalPreferences._(file, primary ?? {});
    try {
      Map<String, dynamic>? backup;
      try {
        backup = await _read(prefs._backup);
      } on FormatException {
        // A broken backup must never replace a valid primary file.
      }
      if (primary != null) {
        if (jsonEncode(primary) != jsonEncode(backup)) {
          await _replace(prefs._backup, jsonEncode(primary));
        }
      } else if (backup != null) {
        prefs._values.addAll(backup);
        await _replace(file, jsonEncode(backup));
        prefs.warning = '本地设置已从上次保存的备份恢复。';
      } else if (damaged) {
        prefs.warning = '本地设置文件已损坏，已保留备份并恢复默认设置。';
      }
    } on FileSystemException {
      prefs.warning = '无法同步本地设置备份，请检查文件权限和可用空间。';
    }
    return prefs;
  }

  Object? get(String key) => _values['flutter.$key'];

  Future<void> set(String key, Object value) {
    // Serialize the complete read/modify/write sequence. An interrupted write
    // leaves either the prior file or the flushed replacement available.
    _writes = _writes.then((_) async {
      if (get(key) == value) return;
      final next = {..._values, 'flutter.$key': value};
      final contents = jsonEncode(next);
      try {
        await _replace(_file, contents);
        _values['flutter.$key'] = value;
      } on FileSystemException {
        warning = '设置保存失败，请检查文件权限和可用空间。';
        return;
      }
      try {
        await _replace(_backup, contents);
      } on FileSystemException {
        warning = '设置已保存，但无法更新备份。';
      }
    });
    return _writes;
  }

  static Future<void> _replace(File file, String contents) async {
    final pending = File('${file.path}.tmp');
    await pending.writeAsString(contents, flush: true);
    await pending.rename(file.path);
  }
}
