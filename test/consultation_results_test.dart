// Итоговый результат после complete=done: забрать, сохранить, подтвердить
// ACK и только потом остановить опрос.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlinesvet/recording/consultation_results.dart';
import 'package:offlinesvet/recording/recording_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeApi extends RecordingApi {
  final acks = <int>[];
  /// Сколько итогов было сохранено на устройстве к моменту каждого ACK.
  final finalsAtAck = <int>[];
  final polls = <int>[];

  @override
  Future<FsResponse> results(
      {required String token, required String consultationId, required int after, Map<String, dynamic>? diag}) async {
    polls.add(after);
    if (after < 3) {
      return FsResponse(200, {
        'status': 'done',
        'next_cursor': 3,
        'results': [
          {
            'result_id': 'r-final',
            'result_version': 3,
            'basket_id': 'pending-1',
            'context_revision': 1,
            'is_final': true,
            'hints': [],
            'field_changes': [],
          }
        ],
      });
    }
    return FsResponse(200, {'status': 'done', 'next_cursor': 3, 'results': []});
  }

  @override
  Future<FsResponse> ack(
      {required String token, required String consultationId, required int cursor, Map<String, dynamic>? diag}) async {
    acks.add(cursor);
    finalsAtAck.add(ConsultationResults.instance.finals.value.length);
    return FsResponse(200, {'acknowledged_cursor': cursor});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Плагин записи в тестах не нужен — сервис записи создаётся без микрофона.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'), (_) async => null);

  test('после done итоговый результат забирается и подтверждается', () async {
    SharedPreferences.setMockInitialValues({});
    final api = _FakeApi();
    final r = ConsultationResults.instance..apiForTest = api;
    await r.watch('c-final', 'tok');
    r.stopWatching('c-final');
    // 4sell ответил на complete статусом done — раньше опрос сразу
    // прекращался и итоговый результат терялся.
    r.onCompleted('c-final', {'status': 'done'});
    for (var i = 0; i < 20 && r.isWatching('c-final'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(api.acks, contains(3));
    expect(api.polls, contains(3)); // проверили, что новых результатов нет
    expect(r.isWatching('c-final'), isFalse);
    // Итог сохранён на устройстве ДО подтверждения ACK.
    expect(api.finalsAtAck.first, 1);
    expect(r.finals.value.first.resultId, 'r-final');
    // После «повторного открытия» итог поднимается из памяти устройства.
    r.finals.value = const [];
    await r.loadFinals();
    expect(r.finals.value.single.cid, 'c-final');
    expect(r.finals.value.single.resultVersion, 3);
  });

  test('карточка отмены выбора', () {
    FsProposal p(Object? value, Object? old) => FsProposal(
        field: 'goods', proposalId: 'p', value: value, oldValue: old,
        baseVersion: 1, disposition: 'needs_confirmation', hidden: false);
    expect(p(null, ['Торшеры']).onlyRemoves, isTrue);
    expect(p(null, ['Торшеры']).removed, ['Торшеры']);
    expect(p(['Бра'], ['Торшеры', 'Бра']).removed, ['Торшеры']);
    expect(p(['Бра'], ['Торшеры', 'Бра']).onlyRemoves, isTrue);
    expect(p(['Торшеры'], null).onlyRemoves, isFalse);
    expect(p(['Люстры'], ['Торшеры']).onlyRemoves, isFalse);
  });

  test('С2: отмена непринятой карточки показывает, что убираем', () {
    final p = FsProposal(
        field: 'goods', proposalId: 'p2', value: null, oldValue: const [],
        baseVersion: 1, disposition: 'needs_confirmation', hidden: false,
        reviewOf: 'p1', reviewedValue: const ['Торшеры']);
    expect(p.onlyRemoves, isTrue);
    expect(p.clears, isTrue);
    expect(p.removed, ['Торшеры']);
  });
}
