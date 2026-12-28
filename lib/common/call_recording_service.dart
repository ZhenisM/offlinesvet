import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:offlinesvet/customer/customer_storage.dart';
import 'package:offlinesvet/customer/models/customer_model.dart';
import 'package:offlinesvet/foursell/foursell_upload_queue.dart' show newUuidV4;
import 'package:offlinesvet/recording/consultation_results.dart';
import 'package:offlinesvet/recording/diag_log.dart';
import 'package:offlinesvet/recording/foursell_field_specs.dart';
import 'package:offlinesvet/recording/foursell_fields.dart';
import 'package:offlinesvet/recording/recording_config.dart';
import 'package:offlinesvet/recording/recording_upload_queue.dart';

/// Состояние одного поля анкеты в консультации 4sell.
class FsFieldState {
  FsFieldState({this.value, this.version = 1, this.source = 'unknown', this.author});
  Object? value;
  int version;
  /// unknown | auto | manual | confirmed
  String source;
  String? author;

  bool get isManual => source == 'manual' || source == 'confirmed';

  FsFieldState copy() => FsFieldState(value: value, version: version, source: source, author: author);

  Map<String, dynamic> toApi() => {
        'value': value,
        'field_version': version,
        'source': source,
        if (author != null) 'author': author,
      };

  Map<String, dynamic> toJson() => toApi();

  factory FsFieldState.fromJson(Map<String, dynamic> j) => FsFieldState(
        value: j['value'],
        version: (j['field_version'] as num?)?.toInt() ?? 1,
        source: j['source'] as String? ?? 'unknown',
        author: j['author'] as String?,
      );
}

/// Поток кусков одной корзины внутри консультации.
class _Stream {
  _Stream(this.basketId, this.streamId);
  final String basketId;
  final String streamId;
  int lastSeq = 0;
  Map<String, dynamic> toJson() => {'basket_id': basketId, 'stream_id': streamId, 'last_seq': lastSeq};
}

/// Одна непрерывная запись консультации для 4sell «Свет» v1.
///
/// Консультация = запись от старта до остановки. Внутри неё:
/// - потоки кусков по корзинам (stream_id = s<ревизия>, seq с 1);
/// - смена корзины / нового клиента — событие basket_changed (новая
///   ревизия контекста), микрофон при этом не останавливается;
/// - события по порядку (event_seq с 1): правка поля, этап, состояние записи;
/// - снимок 83 полей анкеты с версиями: ручная правка повышает версию,
///   по ней 4sell понимает, что менеджер уже поменял значение.
///
/// Старт: кнопка «Записать разговор», микрофон в нижнем меню, открытие
/// анкеты лида / некачественного лида. Остановка: заказ, кнопка, 30 минут
/// без касаний, отправка некачественного лида, закрытие анкеты, которая
/// сама начала запись. После остановки — complete, и ещё
/// [RecordingConfig.resultsAfterStop] забираем итоговые результаты.
///
/// ID консультации пишется в ORIGIN_ID лида (ORIGINATOR_ID = '4sell').
class CallRecordingService {
  CallRecordingService._() {
    // Любое касание в любом месте приложения — признак активности.
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onGlobalPointerEvent);
    _inactivityChecker = Timer.periodic(const Duration(seconds: 30), (_) => _checkInactivity());
    _queue.onDelivered = (job, r) {
      if (job.kind == 'open') ConsultationResults.instance.watch(job.consultationId, job.token);
      // API 1.1: после 202 на событие сразу запрашиваем результаты, не
      // дожидаясь периодического опроса.
      if (job.kind == 'event') ConsultationResults.instance.pollNow();
      if (job.kind == 'complete') {
        ConsultationResults.instance.onCompleted(job.consultationId, r.body);
        final b = job.body ?? const {};
        DiagLog.instance.log('consultation_closed', job.consultationId, {
          'basket_id': job.lastBasketId,
          'context_revision': job.lastRevision,
          'status': r.body['status'],
          'streams': b['streams'],
          'last_event_seq': b['last_event_seq'],
          'acknowledged_cursor': ConsultationResults.instance.ackedCursor(job.consultationId),
          'stream_progress': r.body['stream_progress'],
        });
      }
    };
    _queue.onRejected = _onQueueRejected;
  }

  static final CallRecordingService instance = CallRecordingService._();

  void _onQueueRejected(RecordingJob job, String error) {
    // 409/422 на событие: 4sell не принял правку или решение — перечитываем
    // состояние (review_state), чтобы экран не расходился с сервером.
    if (job.kind == 'event') ConsultationResults.instance.pollNow();
  }

  static const _activeKey = 'fs_active_consultation';

  final _recorder = AudioRecorder();
  final _queue = RecordingUploadQueue.instance;

  final ValueNotifier<bool> isRecording = ValueNotifier(false);
  final ValueNotifier<Duration> elapsed = ValueNotifier(Duration.zero);

  /// Меняется при каждом изменении полей консультации (для экрана подсказок).
  final ValueNotifier<int> fieldsRev = ValueNotifier(0);

  DateTime _lastActivityAt = DateTime.now();
  Timer? _inactivityChecker;
  Timer? _ticker;

  // --- консультация
  String? _cid;
  String _token = '';
  String _employeeId = 'unknown';
  DateTime? _startedAt;
  int _revision = 1;
  String _basketId = '';
  String _customerId = 'unknown';
  String? _cartId; // настоящая корзина (null — ещё не выбрана)
  final List<_Stream> _streams = [];
  int _eventSeq = 0;
  final Map<String, Map<String, FsFieldState>> _fieldsByBasket = {};
  /// Клиент каждой корзины консультации. При возврате к корзине (Р3:
  /// А → Б → А) уходит тот же customer_id, что и в первый раз: 4sell
  /// связывает корзину с клиентом и иначе отвечает 409 context_conflict.
  final Map<String, String> _customerByBasket = {};
  String? _stage;
  int _chunkSeconds = RecordingConfig.defaultChunkSeconds;
  int _chunkBytes = 0;
  bool _starting = false;
  bool _stopping = false;
  /// Консультация открыта в режиме подтверждений API 1.1.
  bool _proposalWorkflow = false;

  // --- поток и нарезка
  StreamSubscription<Uint8List>? _sub;
  Completer<void>? _streamDone;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  /// Время первого записанного сэмпла. Начало куска = _audioStartAt +
  /// длительность уже нарезанного звука консультации — метки встык.
  DateTime? _audioStartAt;
  int _totalBytes = 0;
  Future<void> _writeChain = Future.value();

  /// ID консультации — он же ORIGIN_ID лида. null, если запись не идёт.
  String? get currentCommunicationId => isRecording.value ? _cid : null;

  /// Корзина, к которой сейчас относится запись.
  String? get recordingCartId => isRecording.value ? _cartId : null;

  /// Текущая корзина консультации (настоящая или временная pending-N).
  String? get currentBasketId => isRecording.value ? _basketId : null;
  int get contextRevision => _revision;
  String get employeeId => _employeeId;

  /// Текущая консультация в режиме подтверждений (API 1.1,
  /// proposal_workflow=true): решения менеджера — proposal_decided.
  bool get proposalWorkflow => isRecording.value && _proposalWorkflow;

  /// Поля анкеты текущей корзины (только чтение).
  Map<String, FsFieldState> get fieldStates =>
      Map.unmodifiable(_fieldsByBasket[_basketId] ?? const <String, FsFieldState>{});

  Future<bool> hasPermission() => _recorder.hasPermission();

  void _onGlobalPointerEvent(PointerEvent event) {
    _lastActivityAt = DateTime.now();
  }

  Future<void> _checkInactivity() async {
    if (!isRecording.value) return;
    if (DateTime.now().difference(_lastActivityAt) < RecordingConfig.inactivityTimeout) return;
    debugPrint('CallRecordingService: 30 минут без активности — останавливаю запись');
    await stop(reason: 'timeout');
  }

  // ===================================================================
  // Утилиты
  // ===================================================================

  static String _iso(DateTime d) {
    final u = d.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
        'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}.${u.millisecond.toString().padLeft(3, '0')}Z';
  }

  static Map<String, FsFieldState> _initialFields() =>
      {for (final f in fsFieldSpecs) f.key: FsFieldState()};

  Map<String, FsFieldState> get _fields => _fieldsByBasket.putIfAbsent(_basketId, _initialFields);

  Map<String, dynamic> _fieldsApi(Map<String, FsFieldState> m) => {for (final e in m.entries) e.key: e.value.toApi()};

  _Stream get _curStream => _streams.last;

  String _pendingBasket() => 'pending-$_revision';

  static String _customerKey(Customer? c) {
    final k = c?.storageKey;
    if (k == null || k.endsWith('_null') || !RegExp(r'^[A-Za-z0-9._~-]{1,128}$').hasMatch(k)) return 'unknown';
    return k;
  }

  static String _safeId(String? v, String fallback) {
    if (v == null || v.isEmpty) return fallback;
    final s = v.replaceAll(RegExp(r'[^A-Za-z0-9._~-]'), '_');
    return s.length > 128 ? s.substring(0, 128) : s;
  }

  // ===================================================================
  // Старт / стоп
  // ===================================================================

  /// Начинает новую консультацию. true — запись начал именно этот вызов.
  ///
  /// [trigger]: button | lead_form | bad_lead_form | bottom_menu | checkout
  Future<bool> start({required String trigger, String? cartId, String? stage}) async {
    if (isRecording.value || _starting) return false;
    _starting = true;
    try {
      if (!await _recorder.hasPermission()) return false;

      final prefs = await SharedPreferences.getInstance();
      _token = prefs.getString('auth_token') ?? '';
      _employeeId = _safeId((await CustomerStorage.currentManagerId())?.toString(), 'unknown');
      _chunkSeconds = await RecordingConfig.chunkSeconds();
      _chunkBytes = _chunkSeconds * RecordingConfig.bytesPerSecond;

      _cid = newUuidV4();
      _proposalWorkflow = RecordingConfig.proposalWorkflow;
      _startedAt = DateTime.now();
      _revision = 1;
      _cartId = (cartId != null && cartId.isNotEmpty) ? cartId : null;
      final customer = _cartId != null ? await CustomerStorage.loadActive() : null;
      _basketId = _cartId != null ? _safeId(_cartId, _pendingBasket()) : _pendingBasket();
      _customerId = _cartId != null ? _customerKey(customer) : 'unknown';
      _streams
        ..clear()
        ..add(_Stream(_basketId, 's$_revision'));
      _eventSeq = 0;
      _fieldsByBasket
        ..clear()
        ..[_basketId] = _initialFields();
      _customerByBasket
        ..clear()
        ..[_basketId] = _customerId;
      _stage = stage ?? (trigger.contains('lead_form') ? stageClientData : null);
      _buf.clear();
      _audioStartAt = null;
      _totalBytes = 0;
      _lastActivityAt = DateTime.now();

      final stream = await _recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: RecordingConfig.sampleRate,
        numChannels: RecordingConfig.numChannels,
      ));
      _streamDone = Completer<void>();
      _sub = stream.listen(
        _onPcm,
        onError: (Object e) {
          debugPrint('CallRecordingService: ошибка потока микрофона ($e)');
          unawaited(stop(reason: 'error'));
        },
        onDone: () {
          if (!(_streamDone?.isCompleted ?? true)) _streamDone!.complete();
        },
        cancelOnError: false,
      );

      isRecording.value = true;
      elapsed.value = Duration.zero;
      _ticker?.cancel();
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        final s = _startedAt;
        if (s != null) elapsed.value = DateTime.now().difference(s);
      });

      ConsultationResults.instance.begin(_cid!);
      _enqueue(RecordingJob(
        id: 'open:$_cid',
        kind: 'open',
        consultationId: _cid!,
        token: _token,
        at: DateTime.now(),
        body: {
          'consultation_id': _cid,
          'customer_id': _customerId,
          'basket_id': _basketId,
          'employee_id': _employeeId,
          'direction': 'light',
          'questionnaire_version': fsQuestionnaireVersion,
          'stage': _apiStage(_stage) ?? 'start',
          'recording_state': 'recording',
          'fields': _fieldsApi(_fields),
          if (_proposalWorkflow) 'proposal_workflow': true,
        },
      ));
      await _saveActive();
      DiagLog.instance.log('consultation_open', _cid, {
        'basket_id': _basketId,
        'context_revision': _revision,
        'app_version': DiagLog.appVersion,
        'os': DiagLog.osInfo,
        'direction': 'light',
        'questionnaire_version': fsQuestionnaireVersion,
        'stage': _apiStage(_stage) ?? 'start',
        'recording_state': 'recording',
        'trigger': trigger,
        'stream_id': _curStream.streamId,
        'proposal_workflow': _proposalWorkflow,
      });
      debugPrint('4sell: консультация $_cid открыта ($trigger), корзина $_basketId');
      return true;
    } catch (e) {
      debugPrint('CallRecordingService.start: $e');
      try { await _recorder.stop(); } catch (_) {}
      await _resetState();
      return false;
    } finally {
      _starting = false;
    }
  }

  /// Автостарт при открытии анкеты. true — запись начала анкета (тогда при
  /// закрытии без отправки анкета сама её остановит).
  ///
  /// Анкета — это всегда НОВЫЙ покупатель. Если запись уже идёт и привязана
  /// к корзине прежнего клиента — basket_changed на временную корзину с
  /// чистой анкетой, микрофон не останавливается.
  Future<bool> startForLeadForm({bool badLead = false}) async {
    final trigger = badLead ? 'bad_lead_form' : 'lead_form';
    if (isRecording.value) {
      if (_cartId != null && !_stopping) {
        await _switchBasket(null, carryFields: false, carryStage: false);
      }
      return false;
    }
    return start(trigger: trigger);
  }

  /// Останавливает запись: последний кусок, состояние «stopped», complete.
  /// Возвращает ID завершённой консультации.
  ///
  /// [reason]: manual | order | order_queued | timeout | bad_lead |
  /// lead_form_closed | error
  Future<String?> stop({String reason = 'manual'}) async {
    if (!isRecording.value || _stopping) return null;
    _stopping = true;
    final cid = _cid;
    try {
      _ticker?.cancel();
      try {
        await _recorder.stop();
      } catch (e) {
        debugPrint('CallRecordingService.stop: $e');
      }
      // Ждём, пока поток отдаст последние байты.
      try {
        await _streamDone?.future.timeout(const Duration(seconds: 2));
      } catch (_) {}
      await _sub?.cancel();
      _sub = null;

      final tail = _buf.takeBytes();
      final minTail = RecordingConfig.bytesPerSecond * RecordingConfig.minTail.inMilliseconds ~/ 1000;
      if (tail.length >= minTail || (_totalBytes == 0 && tail.isNotEmpty)) {
        _emitChunk(tail.length.isOdd ? tail.sublist(0, tail.length - 1) : tail);
      }

      _event('recording_state_changed', {'recording_state': 'stopped'},
          diag: {'prev_recording_state': 'recording', 'new_recording_state': 'stopped', 'reason': reason});
      _enqueueComplete();
      await _writeChain;
      debugPrint('4sell: консультация $cid завершена ($reason)');
      if (cid != null) ConsultationResults.instance.stopWatching(cid);
      return cid;
    } finally {
      await _resetState();
      _stopping = false;
    }
  }

  void _enqueueComplete() {
    final cid = _cid;
    if (cid == null) return;
    final versions = <String, Map<String, int>>{
      for (final e in _fieldsByBasket.entries)
        e.key: {for (final f in e.value.entries) f.key: f.value.version},
    };
    final body = <String, dynamic>{
      'streams': _streams.map((s) => s.toJson()).toList(),
      'last_event_seq': _eventSeq,
      if (versions.length <= 1)
        'final_field_versions': versions.isEmpty ? <String, int>{} : versions.values.first
      else
        'final_field_versions_by_basket': versions,
    };
    _enqueue(RecordingJob(
      id: 'complete:$cid',
      kind: 'complete',
      consultationId: cid,
      token: _token,
      at: DateTime.now(),
      body: body,
      lastBasketId: _basketId,
      lastRevision: _revision,
    ));
  }

  Future<void> _resetState() async {
    _ticker?.cancel();
    await _sub?.cancel();
    _sub = null;
    _buf.clear();
    _cid = null;
    _startedAt = null;
    _cartId = null;
    _basketId = '';
    _customerId = 'unknown';
    _streams.clear();
    _eventSeq = 0;
    _fieldsByBasket.clear();
    _customerByBasket.clear();
    _totalBytes = 0;
    _audioStartAt = null;
    _stage = null;
    _proposalWorkflow = false;
    isRecording.value = false;
    fieldsRev.value++;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_activeKey);
  }

  // ===================================================================
  // Нарезка
  // ===================================================================

  void _onPcm(Uint8List data) {
    if (data.isEmpty || _cid == null) return;
    if (_audioStartAt == null) {
      // Первый звук консультации: сейчас минус длительность пришедших байт.
      final ms = data.length * 1000 ~/ RecordingConfig.bytesPerSecond;
      _audioStartAt = DateTime.now().subtract(Duration(milliseconds: ms));
    }
    _buf.add(data);
    while (_buf.length >= _chunkBytes) {
      final all = _buf.takeBytes();
      _emitChunk(Uint8List.sublistView(all, 0, _chunkBytes));
      if (all.length > _chunkBytes) {
        final rest = Uint8List.fromList(Uint8List.sublistView(all, _chunkBytes));
        _buf.add(rest);
      }
    }
  }

  /// Кусок уходит в ТЕКУЩИЙ поток (корзину). Синхронно назначаем seq и
  /// метаданные, файл пишется в цепочке — порядок сохраняется.
  void _emitChunk(Uint8List pcm) {
    final cid = _cid;
    if (cid == null || pcm.isEmpty || _streams.isEmpty) return;
    final stream = _curStream;
    final seq = ++stream.lastSeq;
    final base = _audioStartAt ?? DateTime.now();
    final startedAt = base.add(Duration(milliseconds: _totalBytes * 1000 ~/ RecordingConfig.bytesPerSecond));
    _totalBytes += pcm.length;
    final durationMs = pcm.length * 1000 ~/ RecordingConfig.bytesPerSecond;
    final endedAt = startedAt.add(Duration(milliseconds: durationMs < 1 ? 1 : durationMs));
    final chunkId = '$cid-${stream.streamId}-$seq';
    final metadata = jsonEncode({
      'consultation_id': cid,
      'customer_id': _customerId,
      'basket_id': stream.basketId,
      'chunk_id': chunkId,
      'stream_id': stream.streamId,
      'seq': seq,
      'context_revision': _revision,
      'started_at': _iso(startedAt),
      'ended_at': _iso(endedAt),
    });
    final token = _token;
    final bytes = Uint8List.fromList(pcm); // своя копия — буфер переиспользуется
    DiagLog.instance.log('chunk_ready', cid, {
      'basket_id': stream.basketId,
      'context_revision': _revision,
      'stream_id': stream.streamId,
      'seq': seq,
      'chunk_id': chunkId,
      'started_at': _iso(startedAt),
      'ended_at': _iso(endedAt),
      'bytes': bytes.length + 44,
    });

    _writeChain = _writeChain.then((_) async {
      try {
        final path = await _queue.chunkPath(chunkId);
        final sink = File(path).openWrite();
        sink.add(_wavHeader(bytes.length));
        sink.add(bytes);
        await sink.close();
        await _queue.add(RecordingJob(
          id: chunkId,
          kind: 'chunk',
          consultationId: cid,
          token: token,
          at: startedAt,
          metadata: metadata,
          filePath: path,
        ));
        await _saveActive();
      } catch (e) {
        debugPrint('CallRecordingService: не удалось сохранить кусок $chunkId ($e)');
      }
    });
  }

  static Uint8List _wavHeader(int dataSize) {
    const rate = RecordingConfig.sampleRate;
    const ch = RecordingConfig.numChannels;
    const bps = RecordingConfig.bytesPerSample;
    final b = ByteData(44);
    void str(int o, String s) {
      for (var i = 0; i < 4; i++) {
        b.setUint8(o + i, s.codeUnitAt(i));
      }
    }
    str(0, 'RIFF');
    b.setUint32(4, 36 + dataSize, Endian.little);
    str(8, 'WAVE');
    str(12, 'fmt ');
    b.setUint32(16, 16, Endian.little);
    b.setUint16(20, 1, Endian.little); // PCM
    b.setUint16(22, ch, Endian.little);
    b.setUint32(24, rate, Endian.little);
    b.setUint32(28, rate * ch * bps, Endian.little);
    b.setUint16(32, ch * bps, Endian.little);
    b.setUint16(34, bps * 8, Endian.little);
    str(36, 'data');
    b.setUint32(40, dataSize, Endian.little);
    return b.buffer.asUint8List();
  }

  // ===================================================================
  // События (строго по event_seq)
  // ===================================================================

  void _enqueue(RecordingJob job) {
    _writeChain = _writeChain.then((_) => _queue.add(job)).catchError((Object e) {
      debugPrint('CallRecordingService: не удалось поставить ${job.kind} в очередь ($e)');
    });
  }

  /// Событие консультации. event_seq назначается синхронно — в порядке
  /// вызовов; в очередь встаёт после уже нарезанных кусков.
  void _event(String type, Map<String, dynamic> fields, {Map<String, dynamic>? diag}) {
    final cid = _cid;
    if (cid == null) return;
    final seq = ++_eventSeq;
    final body = <String, dynamic>{
      'event_id': '$cid-e$seq',
      'event_seq': seq,
      'context_revision': _revision,
      'basket_id': _basketId,
      'type': type,
      ...fields,
    };
    // В журнал как смена контекста — только этап, корзина и запись;
    // правки и решения менеджера пишутся как field_changed.
    if (const {'stage_changed', 'basket_changed', 'recording_state_changed'}.contains(type)) {
      DiagLog.instance.log('context_changed', cid, {
        'basket_id': _basketId,
        'context_revision': _revision,
        'api_event': type,
        'event_id': body['event_id'],
        'event_seq': seq,
        ...?diag,
      });
    }
    _enqueue(RecordingJob(
      id: body['event_id'] as String,
      kind: 'event',
      consultationId: cid,
      token: _token,
      at: DateTime.now(),
      body: body,
    ));
    unawaited(_saveActive());
  }

  // ===================================================================
  // Корзины
  // ===================================================================

  /// Вызывать после смены активной корзины (и после setActive клиента).
  ///
  /// - Запись шла без корзины (кнопка до выбора клиента, анкета до создания
  ///   лида) — это тот же покупатель: basket_changed на настоящую корзину,
  ///   анкета переносится.
  /// - Другая корзина посреди записи — другой покупатель: basket_changed с
  ///   чистой анкетой. Текущий кусок обрезается и уходит в прежний поток,
  ///   чтобы один кусок не смешивал двух покупателей.
  Future<void> onActiveCartChanged(String newCartId) async {
    if (!isRecording.value || newCartId.isEmpty || newCartId == _cartId || _stopping) return;
    // Запись шла без корзины (анкета нового клиента) и выбрана корзина,
    // которой ещё не было в консультации, — это тот же покупатель, анкета
    // переносится. Возврат к корзине, уже бывшей в консультации (Р3:
    // А → анкета Б → А), — это другой покупатель, анкета Б не переносится.
    final seen = _customerByBasket.containsKey(_safeId(newCartId, _pendingBasket()));
    final bind = _cartId == null && !seen;
    await _switchBasket(newCartId, carryFields: bind, carryStage: true);
  }

  Future<void> _switchBasket(String? newCartId, {required bool carryFields, required bool carryStage}) async {
    if (_cid == null) return;
    final customer = newCartId != null ? await CustomerStorage.loadActive() : null;
    if (_cid == null || !isRecording.value) return;

    // Синхронно: хвост — в прежний поток, дальше _onPcm пишет в новый.
    final tail = _buf.takeBytes();
    if (tail.isNotEmpty) {
      _emitChunk(tail.length.isOdd ? tail.sublist(0, tail.length - 1) : tail);
    }
    final oldFields = _fields;
    final oldStage = _stage;

    _revision++;
    _cartId = newCartId;
    _basketId = newCartId != null ? _safeId(newCartId, _pendingBasket()) : _pendingBasket();
    final freshCustomer = newCartId != null ? _customerKey(customer) : 'unknown';
    final knownCustomer = _customerByBasket[_basketId];
    _customerId = knownCustomer ?? freshCustomer;
    _customerByBasket[_basketId] = _customerId;
    // Даже возврат к прежней корзине — новый поток (новая ревизия контекста).
    _streams.add(_Stream(_basketId, 's$_revision'));
    // Возврат к корзине, которая уже была в этой консультации (Р3: А → Б → А):
    // берём её прежние поля и версии, а не пустую анкету — иначе 4sell
    // получит версии 1 для полей, которые у него уже выше.
    _fieldsByBasket[_basketId] = carryFields
        ? {for (final e in oldFields.entries) e.key: e.value.copy()}
        : (_fieldsByBasket[_basketId] ?? _initialFields());
    _stage = carryStage ? oldStage : null;

    _event('basket_changed', {
      'customer_id': _customerId,
      'fields': _fieldsApi(_fields),
    }, diag: {
      'prev_basket_id': _streams.length > 1 ? _streams[_streams.length - 2].basketId : null,
      'new_basket_id': _basketId,
      'new_context_revision': _revision,
      'new_stream_id': _curStream.streamId,
      'fields_carried': carryFields,
      'basket_seen_before': knownCustomer != null,
      if (knownCustomer != null) 'customer_changed_since': knownCustomer != freshCustomer,
    });
    if (_stage != null) {
      _event('stage_changed', {'stage': _apiStage(_stage)}, diag: {'prev_stage': null, 'new_stage': _apiStage(_stage)});
    }
    fieldsRev.value++;
    ConsultationResults.instance.onContextChanged();
    await _saveActive();
    debugPrint('4sell: basket_changed → $_basketId (rev $_revision, ${carryFields ? 'та же анкета' : 'новый клиент'})');
  }

  // ===================================================================
  // Этап консультации
  // ===================================================================

  static const stageClientData = 'client_data'; // 1. Данные клиента
  static const stageNeeds = 'needs';            // 2. Выявление потребности
  static const stageCatalog = 'catalog';        // 3. Работа с каталогом
  static const stageCart = 'cart';              // 4. Корзина
  static const stageCheckout = 'checkout';      // оформление заказа

  String? get currentStage => isRecording.value ? _stage : null;

  Future<void> setStage(String stage, {String? reason}) async {
    if (!isRecording.value) return;
    // Запись начата без корзины, а менеджер уже в корзине / оформлении —
    // привязываем текущую корзину.
    if (_cartId == null && (stage == stageCart || stage == stageCheckout)) {
      final active = await CustomerStorage.getActiveCartId();
      if (active != null && active.isNotEmpty) await onActiveCartChanged(active);
    }
    if (_stage == stage || !isRecording.value) return;
    final prevApi = _apiStage(_stage);
    _stage = stage;
    final api = _apiStage(stage);
    // client_data и needs у 4sell — один этап «questionnaire»: повторно не шлём.
    if (api == prevApi) return;
    _event('stage_changed', {'stage': api}, diag: {'prev_stage': prevApi, 'new_stage': api, 'app_stage': stage});
  }

  /// Этап для API 4sell. По их просьбе (диагностика v1.0, 17.12.2026) на
  /// экране анкеты передаём «questionnaire»; выключить:
  /// --dart-define=FS_STAGE_QUESTIONNAIRE=false.
  static const _questionnaireStage = bool.fromEnvironment('FS_STAGE_QUESTIONNAIRE', defaultValue: true);

  static String? _apiStage(String? s) {
    if (s == null) return null;
    if (_questionnaireStage && (s == stageClientData || s == stageNeeds)) return 'questionnaire';
    return s;
  }

  /// Открыт раздел каталога. Отдельного события в контракте 4sell нет —
  /// передаём этап «catalog».
  Future<void> onCatalogSectionOpened({required String sectionId, required String sectionName}) async {
    if (!isRecording.value) return;
    await setStage(stageCatalog, reason: 'section_opened');
  }

  /// Товар добавлен в корзину. Отдельного события в контракте 4sell нет;
  /// если запись ещё без корзины — привязываем эту.
  Future<void> onProductAdded({
    required String cartId,
    required String productId,
    required String productName,
    required int quantity,
  }) async {
    if (!isRecording.value) return;
    if (_cartId == null) await onActiveCartChanged(cartId);
  }

  // ===================================================================
  // Поля анкеты
  // ===================================================================

  /// Менеджер изменил поле анкеты (вручную). Версия +1, source=manual.
  void onFormFieldChanged(String key, Object? value) {
    if (!isRecording.value || _cid == null) return;
    if (!fsValueValid(key, value)) return;
    final st = _fields[key];
    if (st == null) return;
    if (fsCanon(st.value) == fsCanon(value)) return;
    st
      ..value = value
      ..version = st.version + 1
      ..source = 'manual'
      ..author = _employeeId;
    _event('field_updated', {
      'field': key,
      'field_version': st.version,
      'source': 'manual',
      'author': _employeeId,
      'value': value,
    });
    _logField(key, st, value == null ? 'cleared' : 'manual_edit');
    fieldsRev.value++;
  }

  void _logField(String key, FsFieldState st, String action, {String? proposalId}) {
    DiagLog.instance.log('field_changed', _cid, {
      'basket_id': _basketId,
      'context_revision': _revision,
      'field': key,
      'field_version': st.version,
      'source': st.source,
      'action': action,
      'proposal_id': proposalId,
      'event_seq': const {'manual_edit', 'cleared', 'confirmed', 'accepted', 'rejected'}.contains(action)
          ? _eventSeq
          : null,
    });
  }

  /// Менеджер отклонил предложение 4sell — только в журнал.
  void logRejected(String key, String proposalId) {
    final st = _fields[key];
    if (st == null) return;
    _logField(key, st, 'rejected', proposalId: proposalId);
  }

  /// Автозаполнение 4sell (auto_candidate). Событие не отправляем — значение
  /// предложил сам 4sell; версия = base_field_version + 1.
  bool applyAutoValue(String key, Object? value, int baseVersion, {String? proposalId}) {
    final st = _fields[key];
    if (st == null || st.version != baseVersion || st.isManual) return false;
    st
      ..value = value
      ..version = baseVersion + 1
      ..source = 'auto'
      ..author = null;
    _logField(key, st, 'autofill', proposalId: proposalId);
    fieldsRev.value++;
    unawaited(_saveActive());
    return true;
  }

  /// Менеджер принял предложение 4sell: версия +1, source=confirmed.
  void confirmValue(String key, Object? value, {String? proposalId}) {
    if (!isRecording.value || _cid == null) return;
    if (!fsValueValid(key, value)) return;
    final st = _fields[key];
    if (st == null) return;
    st
      ..value = value
      ..version = st.version + 1
      ..source = 'confirmed'
      ..author = _employeeId;
    _event('field_updated', {
      'field': key,
      'field_version': st.version,
      'source': 'confirmed',
      'author': _employeeId,
      'value': value,
    });
    _logField(key, st, 'confirmed', proposalId: proposalId);
    fieldsRev.value++;
  }

  /// API 1.1: решение менеджера по предложению 4sell — событие
  /// proposal_decided без собственного значения. В обоих случаях версия
  /// поля +1; при отказе прежнее значение остаётся. false — версия поля уже
  /// не совпадает с base_field_version (предложение устарело).
  bool decideProposal(String key, String proposalId, int baseVersion, {required bool accepted, Object? value}) {
    if (!isRecording.value || _cid == null) return false;
    final st = _fields[key];
    if (st == null || st.version != baseVersion) return false;
    if (accepted) {
      if (!fsValueValid(key, value)) return false;
      st
        ..value = value
        ..source = 'confirmed';
    }
    st
      ..version = baseVersion + 1
      ..author = _employeeId;
    _event('proposal_decided', {
      'author': _employeeId,
      'field': key,
      'proposal_id': proposalId,
      'base_field_version': baseVersion,
      'field_version': st.version,
      'decision': accepted ? 'accepted' : 'rejected',
    });
    _logField(key, st, accepted ? 'accepted' : 'rejected', proposalId: proposalId);
    fieldsRev.value++;
    return true;
  }

  /// API 1.1: менеджер закрыл подсказку анкеты (hint_dismissed).
  /// [action]: closed | not_needed.
  bool dismissHint(String resultId, String hintCode, String action) {
    if (!isRecording.value || _cid == null) return false;
    _event('hint_dismissed', {
      'author': _employeeId,
      'result_id': resultId,
      'hint_code': hintCode,
      'action': action,
    });
    DiagLog.instance.log('hint_dismissed', _cid, {
      'basket_id': _basketId,
      'context_revision': _revision,
      'code': hintCode,
      'result_id': resultId,
      'action': action,
      'event_seq': _eventSeq,
    });
    return true;
  }

  // ===================================================================
  // Лид, клиент, заказ — в контракте 4sell v1 отдельных событий нет
  // ===================================================================

  /// Лид создан. Связь с 4sell — через ORIGIN_ID лида = ID консультации.
  Future<void> onLeadCreated({
    required String leadId,
    String? contactId,
    String kind = 'lead',
    String? sessionId,
  }) async {
    debugPrint('4sell: лид $leadId ($kind) создан в консультации ${sessionId ?? _cid}');
  }

  /// В анкете выбран существующий клиент. Корзина придёт через
  /// onActiveCartChanged — там и basket_changed.
  Future<void> onClientSelected(Customer customer) async {}

  /// Заказ из корзины [cartId] создан. Если запись относится к этой
  /// корзине (или ещё ни к какой) — остановка. Возвращает ID консультации.
  Future<String?> onOrderCreated({required String cartId, required String orderId}) async {
    if (!isRecording.value) return null;
    if (_cartId != null && _cartId != cartId) return null;
    if (_cartId == null) await onActiveCartChanged(cartId);
    return stop(reason: 'order');
  }

  /// Нет интернета — заказ лёг в офлайн-очередь.
  Future<void> onOrderQueued({required String cartId}) async {
    if (!isRecording.value) return;
    if (_cartId != null && _cartId != cartId) return;
    if (_cartId == null) await onActiveCartChanged(cartId);
    await stop(reason: 'order_queued');
  }

  /// Сделка в Битрикс24 найдена по номеру заказа.
  Future<void> onDealFound({required String sessionId, required String orderId, required String dealId}) async {
    debugPrint('4sell: сделка $dealId по заказу $orderId (консультация $sessionId)');
  }

  // ===================================================================
  // Восстановление после убитого приложения
  // ===================================================================

  Future<void> _saveActive() async {
    final cid = _cid;
    if (cid == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_activeKey, jsonEncode({
      'cid': cid,
      'token': _token,
      'revision': _revision,
      'basketId': _basketId,
      'streams': _streams.map((s) => s.toJson()).toList(),
      'eventSeq': _eventSeq,
      'versions': {
        for (final e in _fieldsByBasket.entries)
          e.key: {for (final f in e.value.entries) f.key: f.value.version},
      },
    }));
  }

  /// Вызывать при старте приложения ПОСЛЕ RecordingUploadQueue.restore():
  /// если прошлую запись оборвало закрытие приложения — закрываем
  /// консультацию (состояние «stopped» + complete).
  Future<void> recoverInterruptedSession() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_activeKey);
    if (raw == null) return;
    await prefs.remove(_activeKey);
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final cid = j['cid'] as String;
      final token = j['token'] as String? ?? '';
      final seq = (j['eventSeq'] as num? ?? 0).toInt() + 1;
      final basketId = j['basketId'] as String? ?? 'unknown';
      await _queue.add(RecordingJob(
        id: '$cid-e$seq',
        kind: 'event',
        consultationId: cid,
        token: token,
        at: DateTime.now(),
        body: {
          'event_id': '$cid-e$seq',
          'event_seq': seq,
          'context_revision': (j['revision'] as num? ?? 1).toInt(),
          'basket_id': basketId,
          'type': 'recording_state_changed',
          'recording_state': 'stopped',
        },
      ));
      final versions = (j['versions'] as Map? ?? {}).map(
        (k, v) => MapEntry(k.toString(), (v as Map).map((a, b) => MapEntry(a.toString(), (b as num).toInt()))),
      );
      await _queue.add(RecordingJob(
        id: 'complete:$cid',
        kind: 'complete',
        consultationId: cid,
        token: token,
        at: DateTime.now(),
        body: {
          'streams': j['streams'] ?? [],
          'last_event_seq': seq,
          if (versions.length <= 1)
            'final_field_versions': versions.isEmpty ? <String, int>{} : versions.values.first
          else
            'final_field_versions_by_basket': versions,
        },
      ));
      debugPrint('4sell: консультация $cid закрыта после перезапуска приложения');
    } catch (e) {
      debugPrint('CallRecordingService.recover: $e');
    }
  }

  void dispose() {
    _ticker?.cancel();
    _inactivityChecker?.cancel();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onGlobalPointerEvent);
    _recorder.dispose();
  }
}
