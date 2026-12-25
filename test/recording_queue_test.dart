// Очередь отправки в 4sell: правки анкеты не ждут загрузки звука,
// а complete уходит только после всех кусков.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offlinesvet/recording/recording_api.dart';
import 'package:offlinesvet/recording/recording_upload_queue.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePaths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _FakePaths(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

RecordingJob _job(String id, String kind, {String cid = 'c1', Map<String, dynamic>? body, String? file}) =>
    RecordingJob(
      id: id,
      kind: kind,
      consultationId: cid,
      token: 't',
      at: DateTime.now(),
      body: body,
      metadata: kind == 'chunk' ? '{}' : null,
      filePath: file,
    );

void main() {
  group('readyToSend', () {
    test('кусок ждёт open своей консультации', () {
      final q = [_job('open:c1', 'open'), _job('c1-s1-1', 'chunk')];
      expect(RecordingUploadQueue.readyToSend(q, 1), isFalse);
      expect(RecordingUploadQueue.readyToSend([q[1]], 0), isTrue);
    });

    test('кусок новой корзины ждёт basket_changed', () {
      final q = [
        _job('c1-e3', 'event', body: {'type': 'basket_changed'}),
        _job('c1-s2-1', 'chunk'),
      ];
      expect(RecordingUploadQueue.readyToSend(q, 1), isFalse);
    });

    test('правка поля не ждёт кусков', () {
      final q = [_job('c1-s1-1', 'chunk'), _job('c1-e1', 'event', body: {'type': 'field_updated'})];
      expect(RecordingUploadQueue.readyToSend(q, 1), isTrue);
    });

    test('complete ждёт все куски, но не чужие', () {
      final q = [_job('c1-s1-9', 'chunk'), _job('complete:c1', 'complete')];
      expect(RecordingUploadQueue.readyToSend(q, 1), isFalse);
      final other = [_job('c2-s1-1', 'chunk', cid: 'c2'), _job('complete:c1', 'complete')];
      expect(RecordingUploadQueue.readyToSend(other, 1), isTrue);
    });

    test('отклонённый кусок не держит complete', () {
      final chunk = _job('c1-s1-9', 'chunk')..failed = true;
      expect(RecordingUploadQueue.readyToSend([chunk, _job('complete:c1', 'complete')], 1), isTrue);
    });
  });

  test('событие уходит, пока загружается кусок; complete — после кусков', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('fsq');
    PathProviderPlatform.instance = _FakePaths(dir.path);
    final q = RecordingUploadQueue.instance;
    final order = <String>[];
    final chunkGate = Completer<void>();
    q.sendOverride = (job) async {
      order.add('start ${job.id}');
      if (job.kind == 'chunk') await chunkGate.future; // «медленная» загрузка звука
      order.add('done ${job.id}');
      return FsResponse(job.kind == 'complete' ? 200 : 202, const {});
    };
    final wav = File('${dir.path}/a.wav')..writeAsBytesSync([0, 0]);
    await q.restore();
    await q.add(_job('c1-s1-1', 'chunk', file: wav.path));
    await q.add(_job('c1-e1', 'event', body: {'type': 'field_updated'}));
    await q.add(_job('complete:c1', 'complete', body: {}));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Кусок ещё грузится, правка уже доставлена, complete ждёт кусок.
    expect(order, containsAllInOrder(['start c1-s1-1', 'start c1-e1', 'done c1-e1']));
    expect(order, isNot(contains('start complete:c1')));

    chunkGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(order.indexOf('start complete:c1'), greaterThan(order.indexOf('done c1-s1-1')));
    expect(q.pendingCount.value, 0);
    q.sendOverride = null;
  });
}
