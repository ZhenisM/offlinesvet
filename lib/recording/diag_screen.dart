import 'dart:io';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:offlinesvet/common/call_recording_service.dart';
import 'package:offlinesvet/recording/consultation_results.dart';
import 'package:offlinesvet/recording/diag_log.dart';

/// Меню → «Диагностика 4sell»: включить журнал совместного теста и
/// выгрузить файл консультации (`abis_<id>.jsonl`).
class FsDiagScreen extends StatefulWidget {
  const FsDiagScreen({super.key});

  @override
  State<FsDiagScreen> createState() => _FsDiagScreenState();
}

class _FsDiagScreenState extends State<FsDiagScreen> {
  final _log = DiagLog.instance;
  List<File> _files = const [];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    await _log.load();
    final f = await _log.files();
    if (mounted) setState(() => _files = f);
  }

  String _cid(File f) {
    final name = f.uri.pathSegments.last;
    return name.replaceFirst('abis_', '').replaceFirst('.jsonl', '');
  }

  String _time(DateTime d) {
    String two(int v) => v.toString().padLeft(2, '0');
    final l = d.toLocal();
    return '${two(l.day)}.${two(l.month)} ${two(l.hour)}:${two(l.minute)}';
  }

  String _when(File f) {
    final d = f.lastModifiedSync();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.day)}.${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  }

  Future<void> _share(File f) async {
    await Share.shareXFiles([XFile(f.path, mimeType: 'application/x-ndjson')],
        text: 'Журнал 4sell, консультация ${_cid(f)}, сборка ${DiagLog.appVersion}');
  }

  Future<void> _deleteAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Удалить все журналы?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok == true) {
      await _log.deleteAll();
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = CallRecordingService.instance.currentCommunicationId;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Диагностика 4sell'),
        actions: [
          if (_files.isNotEmpty)
            IconButton(icon: const Icon(Icons.delete_outline), onPressed: _deleteAll, tooltip: 'Удалить все'),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          ValueListenableBuilder<bool>(
            valueListenable: _log.enabled,
            builder: (context, on, _) => SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Журнал для совместного теста'),
              subtitle: const Text('Включите до начала записи. После теста выключите.'),
              value: on,
              onChanged: (v) async {
                await _log.setEnabled(v);
                setState(() {});
              },
            ),
          ),
          Text(
            'Пишется: отправка кусков и событий, ответы 4sell, полученные '
            'подсказки, их показ и снятие на экране, изменения полей анкеты '
            '(без значений). Не пишется: ключ, токены, звук, тексты, '
            'данные клиента. Время — UTC; включите автосинхронизацию времени.',
            style: TextStyle(fontSize: 13, color: Colors.grey.shade700),
          ),
          if (current != null) ...[
            const SizedBox(height: 12),
            Text('Идёт консультация: $current', style: const TextStyle(fontSize: 13)),
          ],
          ValueListenableBuilder<List<FsFinal>>(
            valueListenable: ConsultationResults.instance.finals,
            builder: (context, finals, _) => finals.isEmpty
                ? const SizedBox.shrink()
                : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const SizedBox(height: 20),
                    const Text('Итоги консультаций (сохранены на устройстве)',
                        style: TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    for (final f in finals.take(5))
                      Text(
                        '${f.cid.substring(0, f.cid.length < 8 ? f.cid.length : 8)}… · ${f.status ?? '—'} · '
                        'результат v${f.resultVersion ?? '?'} · подсказок ${f.hints.length} · '
                        'полей ${f.fields.length} · ${_time(f.savedAt)}',
                        style: const TextStyle(fontSize: 12.5),
                      ),
                  ]),
          ),
          const SizedBox(height: 20),
          const Text('Журналы консультаций', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          if (_files.isEmpty)
            Text('Пока пусто', style: TextStyle(color: Colors.grey.shade600)),
          for (final f in _files)
            Card(
              child: ListTile(
                title: Text(_cid(f), style: const TextStyle(fontSize: 13)),
                subtitle: Text('${_when(f)} · ${(f.lengthSync() / 1024).toStringAsFixed(1)} КБ'),
                trailing: IconButton(icon: const Icon(Icons.ios_share), onPressed: () => _share(f)),
                onTap: () => _share(f),
              ),
            ),
        ]),
      ),
    );
  }
}
