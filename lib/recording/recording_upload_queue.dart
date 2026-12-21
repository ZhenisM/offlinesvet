import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:offlinesvet/recording/recording_api.dart';

/// Задача очереди 4sell: открыть консультацию, кусок звука, событие,
/// завершение. Всё уходит СТРОГО по порядку постановки — 4sell требует,
/// чтобы консультация была открыта до кусков, а события шли по event_seq.
class RecordingJob {
  static const formatVersion = 2;

  final String id; // open:<cid> | chunk_id | event_id | complete:<cid>
  final String kind; // open | chunk | event | complete
  final String consultationId;
  final String token; // токен менеджера на момент записи (планшет общий)
  final DateTime at;
  /// Тело запроса 4sell (open / event / complete).
  final Map<String, dynamic>? body;
  /// chunk: JSON-текст metadata и путь к WAV.
  final String? metadata;
  final String? filePath;
  /// Для complete: корзина и ревизия на момент завершения (журнал).
  final String? lastBasketId;
  final int? lastRevision;

  int attempts;
  bool failed;
  String? lastError;

  RecordingJob({
    required this.id,
    required this.kind,
    required this.consultationId,
    required this.token,
    required this.at,
    this.body,
    this.metadata,
    this.filePath,
    this.lastBasketId,
    this.lastRevision,
    this.attempts = 0,
    this.failed = false,
    this.lastError,
  });

  Map<String, dynamic> toJson() => {
        'v': formatVersion,
        'id': id,
        'kind': kind,
        'cid': consultationId,
        'token': token,
        'at': at.toIso8601String(),
        'body': body,
        'metadata': metadata,
        'filePath': filePath,
        'lastBasketId': lastBasketId,
        'lastRevision': lastRevision,
        'attempts': attempts,
        'failed': failed,
        'lastError': lastError,
      };

  factory RecordingJob.fromJson(Map<String, dynamic> j) => RecordingJob(
        id: j['id'] as String,
        kind: j['kind'] as String,
        consultationId: j['cid'] as String,
        token: j['token'] as String? ?? '',
        at: DateTime.parse(j['at'] as String),
        body: (j['body'] as Map?)?.cast<String, dynamic>(),
        metadata: j['metadata'] as String?,
        filePath: j['filePath'] as String?,
        lastBasketId: j['lastBasketId'] as String?,
        lastRevision: (j['lastRevision'] as num?)?.toInt(),
        attempts: j['attempts'] as int? ?? 0,
        failed: j['failed'] as bool? ?? false,
        lastError: j['lastError'] as String?,
      );
}

/// Состояние связи с 4sell — для индикатора.
enum FsLink { ok, retrying, down }

/// Очередь отправки в 4sell — строго по порядку, на диске, переживает
/// плохую сеть и перезапуск приложения. Куски пишутся в
/// `<support>/recording/chunks/`, файл удаляется после приёма.
///
/// При повторе уходят те же идентификаторы, metadata и файл — как просит
/// README 4sell, поэтому повтор не создаёт дублей.
class RecordingUploadQueue {
  RecordingUploadQueue._();
  static final RecordingUploadQueue instance = RecordingUploadQueue._();

  static const _baseRetry = Duration(seconds: 5);
  static const _maxRetry = Duration(minutes: 5);
  static const _keepFailed = Duration(days: 7);

  final _api = RecordingApi();
  final List<RecordingJob> _queue = [];
  bool _restored = false;
  bool _processing = false;
  Timer? _retryTimer;
  int _consecutiveFailures = 0;
  Future<void> _saveChain = Future.value();

  /// Сколько задач ждут отправки — для индикации на кнопке записи.
  final ValueNotifier<int> pendingCount = ValueNotifier(0);

  /// Связь с 4sell: ok — последняя отправка прошла; retrying — повторяем;
  /// down — несколько неудач подряд.
  final ValueNotifier<FsLink> link = ValueNotifier(FsLink.ok);
  final ValueNotifier<String?> lastError = ValueNotifier(null);

  /// Задача принята 4sell (2xx). Сервис записи по open начинает опрос
  /// результатов, по complete — узнаёт итоговый статус.
  void Function(RecordingJob job, FsResponse response)? onDelivered;

  /// Задача отклонена окончательно — для журнала/индикации.
  void Function(RecordingJob job, String error)? onRejected;

  Directory? _dir;

  Future<Directory> _baseDir() async {
    if (_dir != null) return _dir!;
    final d = Directory('${(await getApplicationSupportDirectory()).path}/recording');
    await Directory('${d.path}/chunks').create(recursive: true);
    return _dir = d;
  }

  Future<String> chunkPath(String chunkId) async => '${(await _baseDir()).path}/chunks/$chunkId.wav';

  Future<File> _queueFile() async => File('${(await _baseDir()).path}/queue.json');

  bool hasPendingFor(String consultationId) =>
      _queue.any((j) => !j.failed && j.consultationId == consultationId);

  Future<void> restore() async {
    if (_restored) return;
    _restored = true;
    try {
      final f = await _queueFile();
      if (await f.exists()) {
        final list = jsonDecode(await f.readAsString()) as List<dynamic>;
        final restored = <RecordingJob>[];
        for (final e in list) {
          final m = (e as Map).cast<String, dynamic>();
          if (m['v'] != RecordingJob.formatVersion) {
            // Куски старого тестового приёмника (rec_test) 4sell не примет.
            final p = m['filePath'] as String?;
            if (p != null) {
              try { await File(p).delete(); } catch (_) {}
            }
            continue;
          }
          restored.add(RecordingJob.fromJson(m));
        }
        // Добавляем ПЕРЕД тем, что успело встать в очередь за время чтения.
        _queue.insertAll(0, restored);
      }
      // Застрявшие отклонённые задачи старше недели — убираем вместе с файлами.
      final cutoff = DateTime.now().subtract(_keepFailed);
      final stale = _queue.where((j) => j.failed && j.at.isBefore(cutoff)).toList();
      for (final j in stale) {
        _queue.remove(j);
        if (j.filePath != null) {
          try { await File(j.filePath!).delete(); } catch (_) {}
        }
      }
      await _persist();
    } catch (e) {
      debugPrint('RecordingUploadQueue.restore: не удалось прочитать очередь ($e)');
    }
    unawaited(_processNext());
  }

  void _updateCount() => pendingCount.value = _queue.where((j) => !j.failed).length;

  /// Запись на диск последовательно (tmp + rename), чтобы файл очереди
  /// не побился, если приложение закроют посреди записи.
  Future<void> _persist() {
    _updateCount();
    final snapshot = jsonEncode(_queue.map((j) => j.toJson()).toList());
    _saveChain = _saveChain.then((_) async {
      try {
        final f = await _queueFile();
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(snapshot, flush: true);
        await tmp.rename(f.path);
      } catch (e) {
        debugPrint('RecordingUploadQueue: не удалось сохранить очередь ($e)');
      }
    });
    return _saveChain;
  }

  Future<void> add(RecordingJob job) async {
    if (_queue.any((j) => j.id == job.id)) return;
    _queue.add(job);
    await _persist();
    unawaited(_processNext());
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    // 5 с, 10, 20, 40 … максимум 5 минут.
    final factor = 1 << (_consecutiveFailures.clamp(1, 7) - 1);
    final delay = _baseRetry * factor;
    _retryTimer = Timer(delay > _maxRetry ? _maxRetry : delay, _processNext);
  }

  /// Принудительно попробовать сейчас (например, появилась сеть).
  void kick() {
    _consecutiveFailures = 0;
    unawaited(_processNext());
  }

  /// Корзина/ревизия задачи — для диагностического журнала.
  static Map<String, dynamic> _diagCtx(RecordingJob job) {
    Map<String, dynamic>? m = job.body;
    if (job.kind == 'chunk' && job.metadata != null) {
      try {
        m = (jsonDecode(job.metadata!) as Map).cast<String, dynamic>();
      } catch (_) {}
    }
    return {
      'basket_id': m?['basket_id'] ?? job.lastBasketId,
      'context_revision': m?['context_revision'] ?? (job.kind == 'open' ? 1 : job.lastRevision),
      'attempt': job.attempts,
    };
  }

  Future<FsResponse> _send(RecordingJob job) async {
    final diag = _diagCtx(job);
    switch (job.kind) {
      case 'open':
        return _api.open(token: job.token, body: job.body!, diag: diag);
      case 'chunk':
        final path = job.filePath;
        if (path == null || !await File(path).exists()) {
          throw RecordingApiException('Файл куска пропал с устройства', permanent: true);
        }
        return _api.chunk(
          token: job.token,
          consultationId: job.consultationId,
          metadata: job.metadata!,
          filePath: path,
          chunkId: job.id,
          diag: diag,
        );
      case 'event':
        return _api.event(token: job.token, consultationId: job.consultationId, body: job.body!, diag: diag);
      case 'complete':
        return _api.complete(token: job.token, consultationId: job.consultationId, body: job.body!, diag: diag);
    }
    throw RecordingApiException('Неизвестный тип задачи ${job.kind}', permanent: true);
  }

  /// Ответ 4sell: повторять ли. 401 (ключ на прокси), 429, 5xx — временно.
  static bool _retryable(FsResponse r) => r.status == 401 || r.status == 429 || r.status >= 500 || r.status == 0;

  void _noteFailure(String error) {
    lastError.value = error;
    link.value = _consecutiveFailures >= 3 ? FsLink.down : FsLink.retrying;
  }

  Future<void> _processNext() async {
    if (_processing) return;
    final idx = _queue.indexWhere((j) => !j.failed);
    if (idx < 0) return;

    _processing = true;
    _retryTimer?.cancel();
    final job = _queue[idx];
    var again = false;

    try {
      job.attempts++;
      final r = await _send(job);
      if (r.ok) {
        if (job.kind == 'chunk' && job.filePath != null) {
          try { await File(job.filePath!).delete(); } catch (_) {}
        }
        _queue.remove(job);
        _consecutiveFailures = 0;
        link.value = FsLink.ok;
        await _persist();
        try {
          onDelivered?.call(job, r);
        } catch (e) {
          debugPrint('RecordingUploadQueue.onDelivered: $e');
        }
        again = true;
      } else if (_retryable(r)) {
        throw RecordingApiException('4sell: $r', status: r.status);
      } else {
        // 404/409/413/415/422 — 4sell не примет и при повторе. Не блокируем
        // очередь: помечаем, идём дальше. Файл куска хранится неделю.
        job.lastError = '4sell: $r';
        job.failed = true;
        debugPrint('4sell: ${job.kind} ${job.id} отклонён (${job.lastError})');
        lastError.value = job.lastError;
        await _persist();
        try {
          onRejected?.call(job, job.lastError!);
        } catch (_) {}
        again = true;
      }
    } on RecordingApiException catch (e) {
      job.lastError = e.toString();
      if (e.permanent) {
        debugPrint('4sell: ${job.kind} ${job.id} отклонён прокси ($e)');
        job.failed = true;
        lastError.value = job.lastError;
        await _persist();
        try {
          onRejected?.call(job, job.lastError!);
        } catch (_) {}
        again = true;
      } else {
        debugPrint('4sell: ${job.kind} ${job.id} не ушёл, повторю ($e)');
        _consecutiveFailures++;
        _noteFailure(e.message);
        await _persist();
        _scheduleRetry();
      }
    } catch (e) {
      job.lastError = e.toString();
      debugPrint('4sell: ${job.kind} ${job.id} ошибка, повторю ($e)');
      _consecutiveFailures++;
      _noteFailure(e.toString());
      await _persist();
      _scheduleRetry();
    } finally {
      _processing = false;
      if (again) unawaited(_processNext());
    }
  }
}
