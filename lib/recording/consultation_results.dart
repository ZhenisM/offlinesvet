import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:offlinesvet/common/call_recording_service.dart';
import 'package:offlinesvet/recording/diag_log.dart';
import 'package:offlinesvet/recording/foursell_field_specs.dart';
import 'package:offlinesvet/recording/foursell_fields.dart';
import 'package:offlinesvet/recording/recording_api.dart';
import 'package:offlinesvet/recording/recording_config.dart';
import 'package:offlinesvet/recording/recording_upload_queue.dart';

/// Подсказка менеджеру от 4sell («не спросили про…»).
class FsHint {
  FsHint({
    required this.code,
    required this.tag,
    required this.text,
    required this.importance,
    this.resultId,
  });
  final String code;
  final String tag;
  final String text;
  final int importance;
  /// Результат 4sell, в котором пришла подсказка (для hint_dismissed).
  final String? resultId;

  FsHint withResult(String? id) =>
      FsHint(code: code, tag: tag, text: text, importance: importance, resultId: id);

  /// Подсказку анкеты можно закрыть событием hint_dismissed (коды 2.x).
  bool get dismissible => resultId != null && RegExp(r'^2\.[1-9][0-9]?$').hasMatch(code);

  static FsHint? fromJson(Object? j) {
    if (j is! Map) return null;
    final text = j['text']?.toString() ?? '';
    if (text.isEmpty) return null;
    return FsHint(
      code: j['code']?.toString() ?? '',
      tag: j['tag']?.toString() ?? '',
      text: text,
      importance: (j['importance'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Предложение 4sell по полю анкеты, ждущее решения менеджера.
class FsProposal {
  FsProposal({
    required this.field,
    required this.proposalId,
    required this.value,
    required this.oldValue,
    required this.baseVersion,
    required this.disposition,
    required this.hidden,
    this.protectedField = false,
    this.reviewOf,
    this.reviewedValue,
  });
  final String field;
  /// review_of_proposal_id: эта карточка пересматривает прежнюю.
  final String? reviewOf;
  /// Значение пересматриваемой карточки (С2: «Торшеры» ещё не приняты,
  /// а 4sell уже предлагает их убрать — показываем, что именно убираем).
  final Object? reviewedValue;
  final String proposalId;
  final Object? value;
  final Object? oldValue;
  final int baseVersion;
  /// auto_candidate | needs_confirmation
  final String disposition;
  /// Поле сейчас скрыто в анкете (помещение не выбрано и т.п.) — принятие
  /// само откроет нужную ветку.
  final bool hidden;
  /// Поле защищено от автоматической замены (менеджер уже вводил его
  /// вручную) — review_state.fields[field].protected.
  final bool protectedField;

  String get title => fsFieldByKey[field]?.title ?? field;

  /// 4sell предлагает отменить выбор (proposed_value: null или пустой список).
  bool get clears => value == null || (value is List && (value as List).isEmpty);

  /// Варианты, которые предложение убирает из текущего выбора (для
  /// множественных полей: было «Стены, Пол» → стало «Пол»).
  List<String> get removed {
    final old = isEmptyValue(oldValue) && reviewedValue != null ? reviewedValue : oldValue;
    if (old is! List) return const [];
    final now = value is List ? (value as List).map((e) => e.toString()).toSet() : <String>{};
    return [for (final o in old) if (!now.contains(o.toString())) o.toString()];
  }

  /// Предложение только убирает варианты, ничего не добавляя.
  static bool isEmptyValue(Object? v) => v == null || (v is List && v.isEmpty) || (v is String && v.isEmpty);

  bool get onlyRemoves {
    final old = oldValue;
    if (clears) return true;
    if (old is! List || value is! List) return false;
    final oldSet = old.map((e) => e.toString()).toSet();
    return (value as List).every((e) => oldSet.contains(e.toString())) && removed.isNotEmpty;
  }
}

/// Итоговый результат консультации, сохранённый на устройстве до ACK.
/// Виден в «Диагностике 4sell» и после повторного открытия приложения.
class FsFinal {
  FsFinal({
    required this.cid,
    required this.status,
    required this.resultId,
    required this.resultVersion,
    required this.savedAt,
    required this.hints,
    required this.fields,
  });
  final String cid;
  final String? status;
  final String resultId;
  final int? resultVersion;
  final DateTime savedAt;
  /// Коды подсказок в финале (по API — пустой список).
  final List<String> hints;
  /// review_state.fields без значений: поле → версия, источник, disposition.
  final Map<String, Map<String, dynamic>> fields;
  bool restoredLogged = false;

  Map<String, dynamic> toJson() => {
        'cid': cid,
        'status': status,
        'result_id': resultId,
        'result_version': resultVersion,
        'saved_at': savedAt.toUtc().toIso8601String(),
        'hints': hints,
        'fields': fields,
        'restored_logged': restoredLogged,
      };

  static FsFinal? fromJson(Object? j) {
    if (j is! Map) return null;
    final at = DateTime.tryParse(j['saved_at']?.toString() ?? '');
    if (at == null || j['cid'] == null) return null;
    return FsFinal(
      cid: j['cid'].toString(),
      status: j['status']?.toString(),
      resultId: j['result_id']?.toString() ?? '',
      resultVersion: (j['result_version'] as num?)?.toInt(),
      savedAt: at,
      hints: ((j['hints'] as List?) ?? const []).map((e) => e.toString()).toList(),
      fields: {
        for (final e in ((j['fields'] as Map?) ?? const {}).entries)
          if (e.value is Map) e.key.toString(): (e.value as Map).cast<String, dynamic>(),
      },
    )..restoredLogged = j['restored_logged'] == true;
  }
}

/// Поле, заполненное автоматически, — для прозрачности в панели.
class FsAutoFill {
  FsAutoFill(this.field, this.value, this.at);
  final String field;
  final Object? value;
  final DateTime at;
  String get title => fsFieldByKey[field]?.title ?? field;
}

/// Открытая анкета, в которую можно писать значения.
abstract class FsFormTarget {
  bool isVisible(String key);
  bool applyValue(String key, Object? value, {bool reveal = false});
}

class _Watch {
  _Watch(this.cid, this.token);
  final String cid;
  String token;
  int cursor = 0;
  final Set<String> applied = {};
  DateTime? until; // после остановки записи — опрашиваем до этого времени
  bool finished = false;
}

/// Опрос результатов 4sell по консультациям: подсказки, этап скрипта,
/// предложения по полям анкеты. Применение — по правилам:
/// - auto_candidate применяется сам, если поле не правили вручную,
///   версия совпадает с base_field_version и поле сейчас видно в анкете;
/// - всё остальное (needs_confirmation, скрытое поле) — в список
///   «Предложения» с кнопками Принять / Отклонить;
/// - ручные изменения менеджера никогда не перезаписываются;
/// - один result_id не применяется дважды (хранится на устройстве).
class ConsultationResults {
  ConsultationResults._();
  static final ConsultationResults instance = ConsultationResults._();

  RecordingApi _api = RecordingApi();

  @visibleForTesting
  set apiForTest(RecordingApi api) => _api = api;

  @visibleForTesting
  bool isWatching(String cid) => _watches.containsKey(cid);

  final ValueNotifier<List<FsHint>> hints = ValueNotifier(const []);
  final ValueNotifier<String?> scriptStage = ValueNotifier(null);
  final ValueNotifier<List<FsProposal>> proposals = ValueNotifier(const []);
  final ValueNotifier<List<FsAutoFill>> autoFilled = ValueNotifier(const []);
  /// active | closing | incomplete | done — статус консультации у 4sell.
  final ValueNotifier<String?> status = ValueNotifier(null);
  /// Время последнего успешного ответа 4sell на опрос.
  final ValueNotifier<DateTime?> lastPollOk = ValueNotifier(null);

  /// Итоги последних консультаций, сохранённые до ACK (новые сверху).
  final ValueNotifier<List<FsFinal>> finals = ValueNotifier(const []);

  final Map<String, _Watch> _watches = {};
  final Map<String, int> _acked = {};

  // --- для журнала: откуда последнее изменение подсказок и что видно на экране
  String? _hintCid;
  String? _hintResultId;
  Object? _hintResultVersion;
  String _hintReason = 'server_update';
  List<FsHint> _visible = const [];

  /// Последний подтверждённый (ack) курсор консультации.
  int? ackedCursor(String cid) => _acked[cid];

  Map<String, dynamic> _ctx() => {
        'basket_id': _svc.currentBasketId,
        'context_revision': _svc.isRecording.value ? _svc.contextRevision : null,
      };

  void _setHints(List<FsHint> list, String reason, {String? resultId, Object? resultVersion}) {
    _hintReason = reason;
    _hintResultId = resultId;
    _hintResultVersion = resultVersion;
    hints.value = list;
  }

  /// Вызывается кнопкой подсказок ПОСЛЕ отрисовки кадра: какие теги
  /// реально на экране. Пишет hint_displayed / hint_removed.
  void noteVisibleHints(String? cid, List<FsHint> now) {
    final c = cid ?? _hintCid;
    if (c != null) _hintCid = c;
    final before = {for (final h in _visible) h.code: h};
    final after = {for (final h in now) h.code: h};
    if (before.keys.toSet().containsAll(after.keys) && after.keys.toSet().containsAll(before.keys)) return;
    _visible = List.of(now);
    if (!DiagLog.instance.on || c == null) return;
    final codes = after.keys.toList();
    for (final h in before.values) {
      if (after.containsKey(h.code)) continue;
      DiagLog.instance.log('hint_removed', c, {
        ..._ctx(),
        'code': h.code,
        'tag': h.tag,
        'reason': _hintReason,
        'result_id': _hintResultId,
        'result_version': _hintResultVersion,
        'visible_hints': codes,
      });
    }
    for (final h in after.values) {
      if (before.containsKey(h.code)) continue;
      DiagLog.instance.log('hint_displayed', c, {
        ..._ctx(),
        'code': h.code,
        'tag': h.tag,
        'importance': h.importance,
        'result_id': _hintResultId,
        'result_version': _hintResultVersion,
        'visible_hints': codes,
      });
    }
  }

  void _skip(String cid, Map<String, dynamic> res, String reason, [Map<String, dynamic>? extra]) {
    DiagLog.instance.log('result_skipped', cid, {
      ..._ctx(),
      'result_id': res['result_id'],
      'result_version': res['result_version'],
      'result_basket_id': res['basket_id'],
      'result_context_revision': res['context_revision'],
      'reason': reason,
      ...?extra,
    });
  }
  final Set<String> _rejected = {};
  /// Предложения, решённые менеджером или устаревшие, — больше не показываем.
  final Set<String> _closed = {};
  String? _activeCid;
  FsFormTarget? _form;
  Timer? _timer;
  bool _polling = false;
  bool _pollAgain = false;

  CallRecordingService get _svc => CallRecordingService.instance;

  // ------------------------------------------------------------------
  // Жизненный цикл
  // ------------------------------------------------------------------

  /// Началась новая консультация — очищаем то, что видел менеджер.
  void begin(String cid) {
    _parked.clear();
    _shownValues.clear();
    _activeCid = cid;
    _review = const {};
    _closed.clear();
    _rejected.clear();
    _hintCid = cid;
    _hintReason = 'server_update';
    _clearUi();
  }

  /// 4sell принял открытие консультации — начинаем опрос.
  Future<void> watch(String cid, String token) async {
    final w = _watches[cid] ?? _Watch(cid, token);
    w.token = token;
    _watches[cid] = w;
    await _load(w);
    _ensureTimer();
  }

  /// Запись остановлена — дособираем результаты ещё немного.
  void stopWatching(String cid) {
    final w = _watches[cid];
    if (w != null) w.until = DateTime.now().add(RecordingConfig.resultsAfterStop);
    if (_activeCid == cid) {
      _activeCid = null;
      _hintReason = 'consultation_closed';
      _clearUi();
    }
  }

  /// Ответ на complete. done — 4sell всё обработал, но итоговый результат
  /// (is_final) ещё надо забрать, сохранить и подтвердить ACK. Опрос
  /// остановится сам, когда 4sell ответит done и новых результатов не будет.
  void onCompleted(String cid, Map<String, dynamic> body) {
    final st = body['status']?.toString();
    debugPrint('4sell: complete $cid → $st ${body['errors'] ?? ''}');
    final w = _watches[cid];
    if (w != null) {
      w.until ??= DateTime.now().add(RecordingConfig.resultsAfterStop);
    }
    pollNow();
  }

  /// Сменилась корзина / клиент: прежние предложения и подсказки неактуальны.
  void onContextChanged() {
    _review = const {};
    proposals.value = const [];
    _setHints(const [], 'context_changed');
    scriptStage.value = null;
    _restoreParked();
  }

  /// Предложения, пришедшие по другой корзине этой консультации (Р3: ответ
  /// по А пришёл, пока открыта Б). На экран Б они не попадают; при возврате
  /// в А показываются с исходными ID, актуальность сверяется по review_state.
  final Map<String, Map<String, ({Map<String, dynamic> change, Map<String, dynamic> res})>> _parked = {};

  void _park(String cid, Map<String, dynamic> res) {
    final basket = res['basket_id']?.toString() ?? '';
    final changes = res['field_changes'];
    if (basket.isEmpty || changes is! List) return;
    final byField = _parked.putIfAbsent(basket, () => {});
    for (final c in changes.whereType<Map<String, dynamic>>()) {
      final f = c['field']?.toString();
      if (f != null) byField[f] = (change: c, res: res);
    }
  }

  /// proposal_id → предложенное значение показанных карточек (для пересмотра).
  final Map<String, Object?> _shownValues = {};

  void _restoreParked() {
    final cid = _activeCid;
    final basket = _svc.currentBasketId;
    if (cid == null || basket == null) return;
    final parked = _parked.remove(basket);
    if (parked == null) return;
    for (final e in parked.values) {
      DiagLog.instance.log('proposal_restored', cid, {
        ..._ctx(),
        'result_id': e.res['result_id'],
        'result_version': e.res['result_version'],
        'result_context_revision': e.res['context_revision'],
        'field': e.change['field'],
        'proposal_id': e.change['proposal_id'],
      });
      _processChange(e.change, cid, e.res);
    }
  }

  void attachForm(FsFormTarget form) => _form = form;

  void detachForm(FsFormTarget form) {
    if (identical(_form, form)) _form = null;
  }

  bool get formOpen => _form != null;

  void _clearUi() {
    hints.value = const [];
    scriptStage.value = null;
    proposals.value = const [];
    autoFilled.value = const [];
    status.value = null;
  }

  void _finish(String cid) {
    final w = _watches.remove(cid);
    if (w != null) w.finished = true;
    unawaited(_dropSaved(cid));
    if (_watches.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _ensureTimer() {
    _timer ??= Timer.periodic(RecordingConfig.resultsPollInterval, (_) => _tick());
    unawaited(_tick());
  }

  // ------------------------------------------------------------------
  // Опрос
  // ------------------------------------------------------------------

  /// Опросить сейчас, не дожидаясь таймера: после ответа 202 на событие
  /// (так требует API 1.1) и после завершения консультации.
  void pollNow() {
    if (_watches.isEmpty) return;
    if (_polling) {
      _pollAgain = true;
      return;
    }
    unawaited(_tick());
  }

  Future<void> _tick() async {
    if (_polling) return;
    _polling = true;
    _pollAgain = false;
    try {
      for (final w in _watches.values.toList()) {
        if (w.until != null && DateTime.now().isAfter(w.until!)) {
          _finish(w.cid);
          continue;
        }
        await _pollOne(w);
      }
    } finally {
      _polling = false;
      if (_pollAgain) {
        _pollAgain = false;
        unawaited(_tick());
      }
    }
  }

  Future<void> _pollOne(_Watch w) async {
    FsResponse r;
    try {
      r = await _api.results(
          token: w.token, consultationId: w.cid, after: w.cursor, diag: w.cid == _activeCid ? _ctx() : null);
    } on RecordingApiException catch (e) {
      debugPrint('4sell results ${w.cid}: $e');
      return;
    } catch (e) {
      debugPrint('4sell results ${w.cid}: $e');
      return;
    }
    if (r.status == 409 && r.code == 'invalid_cursor') {
      // Курсор разошёлся с сервером — начинаем с нуля; применённые
      // result_id всё равно не применятся повторно.
      w.cursor = 0;
      await _save(w);
      return;
    }
    if (!r.ok) {
      debugPrint('4sell results ${w.cid}: $r');
      return;
    }
    lastPollOk.value = DateTime.now();
    // Опрос прошёл — сеть вернулась: очередь отправки не ждёт свою паузу.
    RecordingUploadQueue.instance.networkBack();
    final page = r.body;
    final st = page['status']?.toString();
    if (w.cid == _activeCid) status.value = st;

    final results = page['results'];
    if (results is List && results.isNotEmpty) {
      for (final res in results) {
        if (res is Map<String, dynamic>) _processResult(w, res);
      }
      // Итоговый результат сохраняем на устройстве ДО подтверждения (ACK) —
      // даже если экран уже закрыт и на экран он не попал.
      for (final res in results) {
        if (res is Map<String, dynamic> && res['is_final'] == true) {
          await _saveFinal(w, res, st, page['review_state'], page['next_cursor']);
        }
      }
    }
    if (w.cid == _activeCid && _svc.isRecording.value) _applyReviewState(w.cid, page['review_state']);
    final next = (page['next_cursor'] as num?)?.toInt();
    if (next != null && next != w.cursor) {
      // Сначала сохраняем у себя, потом подтверждаем — как в README 4sell.
      w.cursor = next;
      await _save(w);
    }
    // ACK — и для нового курсора, и повторно, если прошлый ACK не прошёл.
    if (w.cursor > 0 && _acked[w.cid] != w.cursor) {
      try {
        final a = await _api.ack(
            token: w.token, consultationId: w.cid, cursor: w.cursor, diag: w.cid == _activeCid ? _ctx() : null);
        if (!a.ok) debugPrint('4sell ack ${w.cid}: $a');
        if (a.ok) _acked[w.cid] = (a.body['acknowledged_cursor'] as num?)?.toInt() ?? w.cursor;
      } catch (e) {
        debugPrint('4sell ack ${w.cid}: $e');
      }
    }
    // Останавливаемся, только когда 4sell закончил, на этой странице не было
    // новых результатов и последний курсор подтверждён. Иначе итоговый
    // результат, пришедший сразу после done, остался бы незабранным.
    final hadResults = results is List && results.isNotEmpty;
    if ((st == 'done' || st == 'incomplete') && w.until != null) {
      final acked = w.cursor == 0 || _acked[w.cid] == w.cursor;
      if (!hadResults && acked) {
        if (st == 'incomplete') debugPrint('4sell: консультация ${w.cid} incomplete ${page['errors'] ?? ''}');
        // Журнал: итоговые результаты получены, сохранены и подтверждены.
        DiagLog.instance.log('results_completed', w.cid, {
          'status': st,
          'acknowledged_cursor': _acked[w.cid],
          'cursor': w.cursor,
        });
        _finish(w.cid);
      } else if (hadResults) {
        pollNow();
      }
    }
  }

  void _processResult(_Watch w, Map<String, dynamic> res) {
    final id = res['result_id']?.toString() ?? '';
    // Ключ — result_id + result_version: у результата бывают новые версии.
    final key = '$id#${res['result_version']}';
    if (id.isEmpty) return;
    if (w.applied.contains(key)) {
      _skip(w.cid, res, 'duplicate');
      return;
    }
    w.applied.add(key);

    // К UI относятся только результаты текущей консультации, корзины и ревизии.
    if (w.cid != _activeCid || !_svc.isRecording.value) {
      _skip(w.cid, res, 'consultation_not_active');
      return;
    }
    if (res['basket_id']?.toString() != _svc.currentBasketId) {
      // Подсказки чужой корзины не показываем, предложения — сохраняем за
      // ней до возврата.
      _skip(w.cid, res, 'other_basket');
      _park(w.cid, res);
      return;
    }
    final rev = (res['context_revision'] as num?)?.toInt();
    if (rev != null && rev != _svc.contextRevision) {
      // Та же корзина, прежняя ревизия (вернулись в А после Б): подсказки
      // устарели, а предложения проверяются по версии поля и review_state.
      _skip(w.cid, res, 'stale_revision');
      final changes = res['field_changes'];
      if (changes is List) {
        for (final c in changes.whereType<Map<String, dynamic>>()) {
          _processChange(c, w.cid, res);
        }
      }
      return;
    }

    final rawHints = res['hints'];
    if (rawHints is List) {
      // hints: [] в новой версии — очистить список. Важность: 1 — самая важная.
      final list = rawHints
          .map(FsHint.fromJson)
          .whereType<FsHint>()
          .map((h) => h.withResult(id))
          .toList()
        ..sort((a, b) => a.importance.compareTo(b.importance));
      _hintCid = w.cid;
      _setHints(list, 'server_update', resultId: id, resultVersion: res['result_version']);
    }
    final ss = res['script_stage'];
    if (ss is Map && ss['name'] != null) scriptStage.value = ss['name'].toString();

    // API 1.1: устаревшие предложения не применяем и убираем с экрана.
    final stale = res['stale_proposals'];
    if (stale is List) {
      for (final sp in stale.whereType<Map>()) {
        final pid = sp['proposal_id']?.toString() ?? '';
        if (pid.isEmpty) continue;
        _closed.add(pid);
        _dropProposal(pid, w.cid, res, 'stale_proposal', sp['field']?.toString());
      }
    }

    final changes = res['field_changes'];
    if (changes is List) {
      for (final c in changes) {
        if (c is Map<String, dynamic>) _processChange(c, w.cid, res);
      }
    }
  }

  /// Убрать карточку предложения (если она на экране) и записать причину.
  void _dropProposal(String proposalId, String cid, Map<String, dynamic>? res, String reason, [String? field]) {
    final had = proposals.value.any((p) => p.proposalId == proposalId);
    if (had) proposals.value = proposals.value.where((p) => p.proposalId != proposalId).toList();
    if (res != null || had) {
      DiagLog.instance.log('result_skipped', cid, {
        ..._ctx(),
        if (res != null) 'result_id': res['result_id'],
        if (res != null) 'result_version': res['result_version'],
        'reason': reason,
        'field': field,
        'proposal_id': proposalId,
      });
    }
  }

  // ------------------------------------------------------------------
  // review_state (API 1.1): актуальное предложение и защита каждого поля
  // ------------------------------------------------------------------

  /// Последний review_state текущей корзины: поле → состояние.
  Map<String, Map<String, dynamic>> _review = const {};

  void _applyReviewState(String cid, Object? raw) {
    if (raw is! Map) return;
    if (raw['basket_id']?.toString() != _svc.currentBasketId) return;
    final rev = (raw['context_revision'] as num?)?.toInt();
    if (rev != null && rev != _svc.contextRevision) return;
    final fields = raw['fields'];
    if (fields is! Map) return;
    _review = {
      for (final e in fields.entries)
        if (e.value is Map) e.key.toString(): (e.value as Map).cast<String, dynamic>(),
    };
    // На экране остаётся только предложение, которое 4sell считает актуальным.
    for (final p in List.of(proposals.value)) {
      final st = _review[p.field];
      if (st == null) continue;
      final current = st['proposal_id']?.toString();
      if (current != p.proposalId) {
        _closed.add(p.proposalId);
        _dropProposal(p.proposalId, cid, null, 'not_current_in_review_state', p.field);
      }
    }
  }

  void _processChange(Map<String, dynamic> c, String cid, Map<String, dynamic> res) {
    final key = c['field']?.toString() ?? '';
    final proposalId = c['proposal_id']?.toString() ?? '';
    // Каждое отброшенное предложение — в журнал с причиной, чтобы по нему
    // было видно, почему менеджер ничего не увидел.
    void drop(String reason, [Map<String, dynamic>? extra]) => _skip(cid, res, reason, {
          'field': key,
          'proposal_id': proposalId,
          'disposition': c['disposition'],
          ...?extra,
        });
    if (!fsFieldByKey.containsKey(key)) return drop('unknown_field');
    if (_rejected.contains(proposalId) || _closed.contains(proposalId)) return drop('already_decided');
    final value = c['proposed_value'];
    // Значение не из справочника вариантов (например «20» вместо «20 кв.м.»).
    if (!fsValueValid(key, value)) return drop('invalid_value');
    final base = (c['base_field_version'] as num?)?.toInt() ?? 0;
    final st = _svc.fieldStates[key];
    if (st == null) return drop('no_field_state');
    // Поле уже поменялось после того, как 4sell его видел, — устарело.
    if (st.version != base) {
      return drop('stale_field_version', {'base_field_version': base, 'field_version': st.version});
    }
    final reviewOf = c['review_of_proposal_id']?.toString();
    // API 1.1: пересмотр непринятой карточки (С2: «Торшеры» → «Убрать выбор»)
    // показываем, даже если поле уже совпадает с предложением, — решение по
    // нему ждёт 4sell.
    final isReview = _svc.proposalWorkflow && reviewOf != null && reviewOf.isNotEmpty;
    if (!isReview && fsCanon(st.value) == fsCanon(value)) return drop('same_value');

    final disposition = c['disposition']?.toString() ?? 'needs_confirmation';
    final form = _form;
    final visible = form?.isVisible(key) ?? false;
    final review = _review[key];
    final protectedField = review?['protected'] == true || st.isManual;

    // Прежний режим (v1): auto_candidate подставляется сам. В режиме
    // подтверждений (API 1.1) поле до решения менеджера не меняется.
    if (!_svc.proposalWorkflow &&
        disposition == 'auto_candidate' &&
        !st.isManual &&
        form != null &&
        visible) {
      // Анкета и состояние меняются синхронно — мост анкеты не успеет
      // принять это за ручную правку.
      if (form.applyValue(key, value) && _svc.applyAutoValue(key, value, base, proposalId: proposalId)) {
        autoFilled.value = [FsAutoFill(key, value, DateTime.now()), ...autoFilled.value.take(19)];
        proposals.value = proposals.value.where((p) => p.field != key).toList();
        return;
      }
    }

    final p = FsProposal(
      field: key,
      proposalId: proposalId,
      value: value,
      oldValue: st.value,
      baseVersion: base,
      disposition: disposition,
      hidden: !visible,
      protectedField: protectedField,
      reviewOf: isReview ? reviewOf : null,
      reviewedValue: isReview ? _shownValues[reviewOf] : null,
    );
    _shownValues[proposalId] = value;
    proposals.value = [p, ...proposals.value.where((x) => x.field != key)];
    DiagLog.instance.log('proposal_shown', cid, {
      ..._ctx(),
      'result_id': res['result_id'],
      'result_version': res['result_version'],
      'field': key,
      'proposal_id': proposalId,
      'base_field_version': base,
      'disposition': disposition,
      'protected': protectedField,
      if (c['review_of_proposal_id'] != null) 'review_of_proposal_id': c['review_of_proposal_id'],
      'only_removes': p.onlyRemoves,
    });
  }

  // ------------------------------------------------------------------
  // Решения менеджера
  // ------------------------------------------------------------------

  void _removeCard(FsProposal p) {
    _closed.add(p.proposalId);
    proposals.value = proposals.value.where((x) => x.proposalId != p.proposalId).toList();
  }

  /// Принять предложение. null — принято; иначе текст ошибки для менеджера.
  String? accept(FsProposal p) {
    final st = _svc.fieldStates[p.field];
    if (_svc.proposalWorkflow) {
      // API 1.1: решение — отдельным событием proposal_decided, без значения.
      if (st == null || st.version != p.baseVersion) {
        _removeCard(p);
        return 'Предложение устарело: поле уже изменено';
      }
      final form = _form;
      if (form != null && !form.applyValue(p.field, p.value, reveal: true)) {
        return 'Не удалось подставить значение в анкету';
      }
      if (!_svc.decideProposal(p.field, p.proposalId, p.baseVersion, accepted: true, value: p.value)) {
        _removeCard(p);
        return 'Предложение устарело: поле уже изменено';
      }
      _removeCard(p);
      return null;
    }
    final form = _form;
    if (form != null && !form.applyValue(p.field, p.value, reveal: true)) {
      return 'Не удалось подставить значение в анкету';
    }
    _svc.confirmValue(p.field, p.value, proposalId: p.proposalId);
    _removeCard(p);
    return null;
  }

  void reject(FsProposal p) {
    _rejected.add(p.proposalId);
    if (_svc.proposalWorkflow) {
      // API 1.1: отказ тоже событие; прежнее значение остаётся, версия +1.
      _svc.decideProposal(p.field, p.proposalId, p.baseVersion, accepted: false);
    } else {
      _svc.logRejected(p.field, p.proposalId);
    }
    _removeCard(p);
  }

  /// Менеджер закрыл подсказку анкеты. [notNeeded] — «вопрос не нужен»,
  /// иначе просто «скрыть». В режиме API 1.1 уходит hint_dismissed, тег
  /// снимается сразу; 4sell пришлёт новую версию результатов.
  bool dismissHint(FsHint h, {bool notNeeded = false}) {
    if (!_svc.proposalWorkflow || !h.dismissible) return false;
    if (!_svc.dismissHint(h.resultId!, h.code, notNeeded ? 'not_needed' : 'closed')) return false;
    _setHints(hints.value.where((x) => x.code != h.code).toList(), 'manual',
        resultId: _hintResultId, resultVersion: _hintResultVersion);
    return true;
  }

  // ------------------------------------------------------------------
  // Итоги консультаций (is_final) — хранятся на устройстве
  // ------------------------------------------------------------------

  static const _finalsKey = 'fs_finals';
  static const _finalsKeep = 20;

  Future<void> _saveFinal(_Watch w, Map<String, dynamic> res, String? st, Object? review, Object? cursor) async {
    final fields = <String, Map<String, dynamic>>{};
    final rf = review is Map ? review['fields'] : null;
    if (rf is Map) {
      for (final e in rf.entries) {
        final v = e.value;
        if (v is! Map) continue;
        fields[e.key.toString()] = {
          'field_version': v['field_version'],
          'source': v['source'],
          'disposition': v['disposition'],
        };
      }
    }
    final f = FsFinal(
      cid: w.cid,
      status: st,
      resultId: res['result_id']?.toString() ?? '',
      resultVersion: (res['result_version'] as num?)?.toInt(),
      savedAt: DateTime.now(),
      hints: [
        for (final h in (res['hints'] as List?) ?? const [])
          if (h is Map && h['code'] != null) h['code'].toString(),
      ],
      fields: fields,
    );
    finals.value = [f, ...finals.value.where((x) => x.cid != w.cid)].take(_finalsKeep).toList();
    await _persistFinals();
    DiagLog.instance.log('final_saved', w.cid, {
      'status': st,
      'result_id': f.resultId,
      'result_version': f.resultVersion,
      'hints': f.hints,
      'fields': fields.length,
      'cursor_to_ack': cursor,
    });
  }

  Future<void> _persistFinals() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_finalsKey, jsonEncode(finals.value.map((f) => f.toJson()).toList()));
  }

  /// При старте приложения: поднять сохранённые итоги. Первое восстановление
  /// каждого итога пишется в журнал его консультации (final_restored).
  Future<void> loadFinals() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_finalsKey);
    if (raw == null) return;
    try {
      final list = (jsonDecode(raw) as List).map(FsFinal.fromJson).whereType<FsFinal>().toList();
      var changed = false;
      for (final f in list) {
        if (f.restoredLogged) continue;
        f.restoredLogged = true;
        changed = true;
        DiagLog.instance.log('final_restored', f.cid, {
          'status': f.status,
          'result_id': f.resultId,
          'result_version': f.resultVersion,
          'saved_at': f.savedAt.toUtc().toIso8601String(),
          'hints': f.hints,
          'fields': f.fields.length,
        });
      }
      finals.value = list;
      if (changed) await _persistFinals();
    } catch (e) {
      debugPrint('4sell finals: $e');
    }
  }

  // ------------------------------------------------------------------
  // Хранение курсора и применённых result_id
  // ------------------------------------------------------------------

  static String _key(String cid) => 'fs_results_$cid';

  Future<void> _load(_Watch w) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(w.cid));
    if (raw == null) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      w.cursor = (j['cursor'] as num?)?.toInt() ?? 0;
      w.applied.addAll(((j['applied'] as List?) ?? const []).map((e) => e.toString()));
    } catch (_) {}
  }

  Future<void> _save(_Watch w) async {
    final prefs = await SharedPreferences.getInstance();
    final applied = w.applied.toList();
    await prefs.setString(_key(w.cid), jsonEncode({
      'cursor': w.cursor,
      'applied': applied.length > 500 ? applied.sublist(applied.length - 500) : applied,
    }));
  }

  Future<void> _dropSaved(String cid) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(cid));
  }
}
