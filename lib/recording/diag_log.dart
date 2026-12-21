import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Диагностический журнал совместного теста с 4sell
/// (ABIS-Mobile-Diagnostics.md, v1.0 от 17.12.2026).
///
/// Один файл на консультацию: `<support>/recording/diag/abis_<cid>.jsonl`,
/// UTF-8, строка = JSON-объект. Пишется, только если режим включён в
/// Меню → «Диагностика 4sell». В журнал НЕ попадают: ключ API, токены,
/// заголовки, тела запросов, значения полей анкеты, звук, расшифровки.
class DiagLog {
  DiagLog._();
  static final DiagLog instance = DiagLog._();

  static const _prefKey = 'fs_diag_enabled';

  /// Версия сборки — для строки consultation_open.
  static const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0+1');

  final ValueNotifier<bool> enabled = ValueNotifier(false);
  bool _loaded = false;

  final Map<String, int> _seq = {};
  final Map<String, Future<void>> _chains = {};
  final _rnd = Random();
  int _req = 0;
  Directory? _dir;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    enabled.value = prefs.getBool(_prefKey) ?? false;
  }

  Future<void> setEnabled(bool v) async {
    enabled.value = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefKey, v);
  }

  bool get on => enabled.value;

  /// Новый request_id для каждой попытки HTTP-запроса.
  String newRequestId() {
    _req++;
    return 'req-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}-$_req-${_rnd.nextInt(1 << 16).toRadixString(36)}';
  }

  static String ts([DateTime? d]) {
    final u = (d ?? DateTime.now()).toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
        'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}.${u.millisecond.toString().padLeft(3, '0')}Z';
  }

  Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    final d = Directory('${(await getApplicationSupportDirectory()).path}/recording/diag');
    await d.create(recursive: true);
    return _dir = d;
  }

  Future<File> fileFor(String cid) async => File('${(await dir()).path}/abis_$cid.jsonl');

  /// Записать строку журнала. ts берётся в момент вызова.
  void log(String event, String? cid, [Map<String, dynamic> data = const {}]) {
    if (!on || cid == null || cid.isEmpty) return;
    final at = ts();
    final prev = _chains[cid] ?? Future.value();
    _chains[cid] = prev.then((_) async {
      try {
        final f = await fileFor(cid);
        // Журнал этой консультации уже был (перезапуск приложения) —
        // продолжаем нумерацию.
        var n = _seq[cid] ?? (await f.exists() ? (await f.readAsLines()).length : 0);
        n++;
        _seq[cid] = n;
        final row = <String, dynamic>{
          'log_seq': n,
          'ts': at,
          'event': event,
          'consultation_id': cid,
          ...data,
        }..removeWhere((k, v) => v == null);
        await f.writeAsString('${jsonEncode(row)}\n', mode: FileMode.append, flush: true);
      } catch (e) {
        debugPrint('DiagLog: $e');
      }
    });
  }

  /// Файлы журналов, новые сверху.
  Future<List<File>> files() async {
    final d = await dir();
    final list = d.listSync().whereType<File>().where((f) => f.path.endsWith('.jsonl')).toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return list;
  }

  Future<void> deleteAll() async {
    for (final f in await files()) {
      try {
        await f.delete();
      } catch (_) {}
    }
    _seq.clear();
  }

  static String get osInfo => '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';
}
