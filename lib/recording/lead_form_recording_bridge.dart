import 'dart:async';
import 'package:offlinesvet/common/call_recording_service.dart';
import 'package:offlinesvet/customer/lead_form/lead_form_model.dart';
import 'package:offlinesvet/recording/consultation_results.dart';
import 'package:offlinesvet/recording/foursell_fields.dart';

/// Связывает анкету лида с консультацией 4sell:
/// - ручные правки полей → field_updated (source=manual, версия +1);
/// - этап «Данные клиента» → «Выявление потребности» (только вперёд);
/// - автозаполнение и принятые предложения 4sell → обратно в анкету.
///
/// Анкета меняет данные разными путями (чипы, шторки выбора, текстовые
/// поля без notifyListeners), поэтому мост раз в полсекунды сравнивает
/// снимок анкеты (в ключах 4sell) с состоянием полей консультации. Текст и
/// числа уходят, когда менеджер перестал печатать ([_settle]).
class LeadFormRecordingBridge implements FsFormTarget {
  LeadFormRecordingBridge({required this.data, required this.extra});

  final LeadFormData data;

  /// Имя и телефон (поля вне LeadFormData) + запись в них.
  final FsExtra Function() extra;

  static const _tick = Duration(milliseconds: 500);
  // Текст уходит после паузы в 3 с — чтобы «dim → dmitr → dmitri» при
  // медленном наборе не превращалось в три правки.
  static const _settle = Duration(seconds: 3);

  final _service = CallRecordingService.instance;
  Timer? _timer;
  final Map<String, ({String value, DateTime since})> _pending = {};
  bool _reachedNeeds = false;

  void start() {
    _timer?.cancel();
    _service.setStage(CallRecordingService.stageClientData, reason: 'lead_form_opened');
    ConsultationResults.instance.attachForm(this);
    _timer = Timer.periodic(_tick, (_) => _check(force: false));
  }

  /// Перед закрытием анкеты — отправить всё, что ещё «отстаивается».
  void dispose() {
    _timer?.cancel();
    _timer = null;
    _check(force: true);
    ConsultationResults.instance.detachForm(this);
  }

  void _check({required bool force}) {
    if (!_service.isRecording.value) {
      _pending.clear();
      return;
    }
    final now = DateTime.now();
    final snap = fsSnapshot(data, extra());
    final states = _service.fieldStates;
    for (final e in snap.entries) {
      final k = e.key;
      final v = e.value;
      // Значение, которого нет в вариантах 4sell, не отправляем.
      if (v is FsUnrepresentable) {
        _pending.remove(k);
        continue;
      }
      final canon = fsCanon(v);
      if (canon == fsCanon(states[k]?.value)) {
        _pending.remove(k);
        continue;
      }
      if (fsIsTyped(k) && !force) {
        final p = _pending[k];
        if (p == null || p.value != canon) {
          _pending[k] = (value: canon, since: now);
          continue;
        }
        if (now.difference(p.since) < _settle) continue;
      }
      _pending.remove(k);
      _emit(k, v);
    }
  }

  void _emit(String key, Object? value) {
    // Этап в анкете только идёт вперёд: если после потребностей менеджер
    // дописал возраст — это всё ещё «Выявление потребности».
    if (!fsClientDataKeys.contains(key)) _reachedNeeds = true;
    final stage = _reachedNeeds ? CallRecordingService.stageNeeds : CallRecordingService.stageClientData;
    // setStage для этих этапов выполняется синхронно — stage_changed встаёт
    // в очередь раньше field_updated.
    _service.setStage(stage, reason: 'field_changed');
    _service.onFormFieldChanged(key, value);
  }

  // --- FsFormTarget: запись значений 4sell в анкету

  @override
  bool isVisible(String key) => fsIsVisible(data, key);

  @override
  bool applyValue(String key, Object? value, {bool reveal = false}) {
    _pending.remove(key);
    return fsApply(data, extra(), key, value, reveal: reveal);
  }
}
