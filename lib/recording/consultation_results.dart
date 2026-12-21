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

/// Подсказка менеджеру от 4sell («не спросили про…»).
class FsHint {
  FsHint({required this.code, required this.tag, required this.text, required this.importance});
  final String code;
  final String tag;
  final String text;
  final int importance;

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
  });
  final String field;
  final String proposalId;
  final Object? value;
  final Object? oldValue;
  final int baseVersion;
  /// auto_candidate | needs_confirmation
  final String disposition;
  /// Поле сейчас скрыто в анкете (помещение не выбрано и т.п.) — принятие
  /// само откроет нужную ветку.
  final bool hidden;

  String get title => fsFieldByKey[field]?.title ?? field;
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

  final _api = RecordingApi();

  final ValueNotifier<List<FsHint>> hints = ValueNotifier(const []);
  final ValueNotifier<String?> scriptStage = ValueNotifier(null);
  final ValueNotifier<List<FsProposal>> proposals = ValueNotifier(const []);
  final ValueNotifier<List<FsAutoFill>> autoFilled = ValueNotifier(const []);
  /// active | closing | incomplete | done — статус консультации у 4sell.
  final ValueNotifier<String?> status = ValueNotifier(null);
  /// Время последнего успешного ответа 4sell на опрос.
  final ValueNotifier<DateTime?> lastPollOk = ValueNotifier(null);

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
  String? _activeCid;
  FsFormTarget? _form;
  Timer? _timer;
  bool _polling = false;

  CallRecordingService get _svc => CallRecordingService.instance;

  // ------------------------------------------------------------------
  // Жизненный цикл
  // ------------------------------------------------------------------

  /// Началась новая консультация — очищаем то, что видел менеджер.
  void begin(String cid) {
    _activeCid = cid;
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

  /// Ответ на complete. done — 4sell всё обработал.
  void onCompleted(String cid, Map<String, dynamic> body) {
    final st = body['status']?.toString();
    debugPrint('4sell: complete $cid → $st ${body['errors'] ?? ''}');
    if (st == 'done') _finish(cid);
  }

  /// Сменилась корзина / клиент: прежние предложения и подсказки неактуальны.
  void onContextChanged() {
    proposals.value = const [];
    _setHints(const [], 'context_changed');
    scriptStage.value = null;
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

  Future<void> _tick() async {
    if (_polling) return;
    _polling = true;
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
    final page = r.body;
    final st = page['status']?.toString();
    if (w.cid == _activeCid) status.value = st;

    final results = page['results'];
    if (results is List && results.isNotEmpty) {
      for (final res in results) {
        if (res is Map<String, dynamic>) _processResult(w, res);
      }
    }
    final next = (page['next_cursor'] as num?)?.toInt();
    if (next != null && next != w.cursor) {
      // Сначала сохраняем у себя, потом подтверждаем — как в README 4sell.
      w.cursor = next;
      await _save(w);
      try {
        final a = await _api.ack(
            token: w.token, consultationId: w.cid, cursor: next, diag: w.cid == _activeCid ? _ctx() : null);
        if (!a.ok) debugPrint('4sell ack ${w.cid}: $a');
        if (a.ok) _acked[w.cid] = (a.body['acknowledged_cursor'] as num?)?.toInt() ?? next;
      } catch (e) {
        debugPrint('4sell ack ${w.cid}: $e');
      }
    }
    if ((st == 'done' || st == 'incomplete') && w.until != null) {
      if (st == 'incomplete') debugPrint('4sell: консультация ${w.cid} incomplete ${page['errors'] ?? ''}');
      _finish(w.cid);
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
      _skip(w.cid, res, 'other_basket');
      return;
    }
    final rev = (res['context_revision'] as num?)?.toInt();
    if (rev != null && rev != _svc.contextRevision) {
      _skip(w.cid, res, 'stale_revision');
      return;
    }

    final rawHints = res['hints'];
    if (rawHints is List) {
      // hints: [] в новой версии — очистить список. Важность: 1 — самая важная.
      final list = rawHints.map(FsHint.fromJson).whereType<FsHint>().toList()
        ..sort((a, b) => a.importance.compareTo(b.importance));
      _hintCid = w.cid;
      _setHints(list, 'server_update', resultId: id, resultVersion: res['result_version']);
    }
    final ss = res['script_stage'];
    if (ss is Map && ss['name'] != null) scriptStage.value = ss['name'].toString();

    final changes = res['field_changes'];
    if (changes is List) {
      for (final c in changes) {
        if (c is Map<String, dynamic>) _processChange(c, w.cid, res);
      }
    }
  }

  void _processChange(Map<String, dynamic> c, String cid, Map<String, dynamic> res) {
    final key = c['field']?.toString() ?? '';
    if (!fsFieldByKey.containsKey(key)) return;
    final proposalId = c['proposal_id']?.toString() ?? '';
    if (_rejected.contains(proposalId)) return;
    final value = c['proposed_value'];
    if (!fsValueValid(key, value)) return;
    final base = (c['base_field_version'] as num?)?.toInt() ?? 0;
    final st = _svc.fieldStates[key];
    if (st == null) return;
    // Поле уже поменялось после того, как 4sell его видел, — устарело.
    if (st.version != base) {
      _skip(cid, res, 'stale_field_version',
          {'field': key, 'proposal_id': proposalId, 'base_field_version': base, 'field_version': st.version});
      return;
    }
    if (fsCanon(st.value) == fsCanon(value)) return;

    final disposition = c['disposition']?.toString() ?? 'needs_confirmation';
    final form = _form;
    final visible = form?.isVisible(key) ?? false;

    if (disposition == 'auto_candidate' && !st.isManual && form != null && visible) {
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
    );
    proposals.value = [p, ...proposals.value.where((x) => x.field != key)];
  }

  // ------------------------------------------------------------------
  // Решения менеджера
  // ------------------------------------------------------------------

  /// Принять предложение. false — значение не удалось записать в анкету.
  bool accept(FsProposal p) {
    final form = _form;
    if (form != null && !form.applyValue(p.field, p.value, reveal: true)) return false;
    _svc.confirmValue(p.field, p.value, proposalId: p.proposalId);
    proposals.value = proposals.value.where((x) => x.proposalId != p.proposalId).toList();
    return true;
  }

  void reject(FsProposal p) {
    _rejected.add(p.proposalId);
    _svc.logRejected(p.field, p.proposalId);
    proposals.value = proposals.value.where((x) => x.proposalId != p.proposalId).toList();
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
