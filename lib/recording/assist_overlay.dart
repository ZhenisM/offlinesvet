import 'package:flutter/material.dart';
import 'package:offlinesvet/common/call_recording_service.dart';
import 'package:offlinesvet/recording/consultation_results.dart';
import 'package:offlinesvet/recording/foursell_fields.dart';
import 'package:offlinesvet/recording/recording_upload_queue.dart';

/// Навигатор приложения — чтобы открыть шторку подсказок из кнопки,
/// которая живёт над всеми экранами (MaterialApp.builder).
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

const _green = Color(0xFF4CAF50);
const _amber = Color(0xFFFFA000);
const _red = Color(0xFFE53935);

Color _linkColor(FsLink l) => switch (l) {
  FsLink.ok => _green,
  FsLink.retrying => _amber,
  FsLink.down => _red,
};

String _linkText(FsLink l, int pending) => switch (l) {
  FsLink.ok =>
    pending > 2
        ? 'Связь с 4sell есть, отправляется: $pending'
        : 'Связь с 4sell есть',
  FsLink.retrying =>
    'Связь с 4sell прерывается, повторяем ($pending в очереди)',
  FsLink.down =>
    'Нет связи с 4sell — запись сохраняется на планшете ($pending в очереди)',
};

/// Обёртка для MaterialApp.builder: кнопка подсказок 4sell поверх всех
/// экранов, пока идёт запись.
class FsAssistHost extends StatelessWidget {
  const FsAssistHost({super.key, required this.child});
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return Stack(children: [?child, const _AssistBubble()]);
  }
}

class _AssistBubble extends StatelessWidget {
  const _AssistBubble();

  @override
  Widget build(BuildContext context) {
    final r = ConsultationResults.instance;
    return ValueListenableBuilder<bool>(
      valueListenable: CallRecordingService.instance.isRecording,
      builder: (context, recording, _) {
        if (!recording) {
          _afterFrame(const []);
          return const SizedBox.shrink();
        }
        final maxW = MediaQuery.of(context).size.width * 0.62;
        return Positioned(
          left: 12,
          // Над нижним меню; при открытой клавиатуре — над клавиатурой,
          // иначе теги прячутся под ней, пока менеджер печатает в анкете.
          bottom: MediaQuery.of(context).viewInsets.bottom > 0
              ? MediaQuery.of(context).viewInsets.bottom + 12
              : 96 + MediaQuery.of(context).padding.bottom,
          child: AnimatedBuilder(
            animation: Listenable.merge([
              r.hints,
              r.proposals,
              RecordingUploadQueue.instance.link,
            ]),
            builder: (context, _) {
              // Теги — короткие метки «Высота?», «Метры?»: видны во время
              // диалога на любом экране. «—» по таблице не показывается.
              final tags = r.hints.value
                  .where((h) => h.tag.isNotEmpty && h.tag != '—')
                  .toList();
              final proposals = r.proposals.value.length;
              final link = RecordingUploadQueue.instance.link.value;
              _afterFrame(tags);
              return ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxW),
                child: Material(
                  color: Colors.white,
                  elevation: 4,
                  borderRadius: BorderRadius.circular(22),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(22),
                    onTap: () => showFsAssistSheet(),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: _linkColor(link),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Icon(
                            Icons.lightbulb_outline,
                            size: 20,
                            color: tags.isNotEmpty || proposals > 0
                                ? _amber
                                : Colors.black54,
                          ),
                          if (tags.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Flexible(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  for (final h in tags)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: h.importance <= 1
                                            ? const Color(0xFFFFF3E0)
                                            : const Color(0xFFF3F2F7),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        h.tag,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: h.importance <= 1
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: Colors.black87,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                          if (proposals > 0) ...[
                            const SizedBox(width: 8),
                            const Icon(
                              Icons.edit_note,
                              size: 20,
                              color: _green,
                            ),
                            Text(
                              '$proposals',
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                color: Colors.black87,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  /// Журнал: какие теги на экране — только после фактической отрисовки.
  static void _afterFrame(List<FsHint> tags) {
    final snapshot = List<FsHint>.of(tags);
    final cid = CallRecordingService.instance.currentCommunicationId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ConsultationResults.instance.noteVisibleHints(cid, snapshot);
    });
  }
}

/// Шторка «Подсказки 4sell».
/// Открытая шторка подсказок (повторное нажатие её закрывает, а не
/// открывает вторую поверх).
bool _sheetOpen = false;
BuildContext? _sheetCtx;

Future<void> showFsAssistSheet() async {
  if (_sheetOpen) {
    final open = _sheetCtx;
    if (open != null && open.mounted) Navigator.of(open).pop();
    return;
  }
  final ctx = appNavigatorKey.currentContext;
  if (ctx == null) return;
  _sheetOpen = true;
  try {
    await _showSheet(ctx);
  } finally {
    _sheetOpen = false;
    _sheetCtx = null;
  }
}

Future<void> _showSheet(BuildContext ctx) {
  return showModalBottomSheet<void>(
    context: ctx,
    isScrollControlled: true,
    backgroundColor: const Color(0xFFF3F2F7),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) {
      _sheetCtx = sheetCtx;
      return DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.92,
        builder: (context, scroll) => ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: const [FsAssistPanel(full: true)],
        ),
      );
    },
  );
}

/// Содержимое подсказок: предложения по полям, подсказки, автозаполнение.
/// [full] = false — компактно внутри анкеты (без журнала и без пустых блоков).
class FsAssistPanel extends StatelessWidget {
  const FsAssistPanel({super.key, this.full = false});
  final bool full;

  @override
  Widget build(BuildContext context) {
    final r = ConsultationResults.instance;
    return AnimatedBuilder(
      animation: Listenable.merge([
        r.hints,
        r.proposals,
        r.autoFilled,
        r.scriptStage,
        RecordingUploadQueue.instance.link,
        RecordingUploadQueue.instance.pendingCount,
      ]),
      builder: (context, _) {
        final proposals = r.proposals.value;
        final hints = r.hints.value;
        final auto = r.autoFilled.value;
        if (!full && proposals.isEmpty && hints.isEmpty)
          return const SizedBox.shrink();
        final link = RecordingUploadQueue.instance.link.value;
        final pending = RecordingUploadQueue.instance.pendingCount.value;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (full) ...[
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const Text(
                'Подсказки 4sell',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: _linkColor(link),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _linkText(link, pending),
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade700,
                      ),
                    ),
                  ),
                ],
              ),
              if (r.scriptStage.value != null) ...[
                const SizedBox(height: 4),
                Text(
                  'Этап скрипта: ${r.scriptStage.value}',
                  style: TextStyle(fontSize: 13, color: Colors.grey.shade700),
                ),
              ],
              const SizedBox(height: 16),
            ],
            if (proposals.isNotEmpty) ...[
              _SectionTitle('Предложения по анкете (${proposals.length})'),
              for (final p in proposals) _ProposalCard(p),
              const SizedBox(height: 12),
            ],
            if (hints.isNotEmpty) ...[
              const _SectionTitle('Что ещё уточнить'),
              for (final h in (full ? hints : hints.take(3))) _HintTile(h),
              if (!full && hints.length > 3)
                TextButton(
                  onPressed: showFsAssistSheet,
                  child: Text('Все подсказки (${hints.length})'),
                ),
              const SizedBox(height: 12),
            ],
            if (full && auto.isNotEmpty) ...[
              const _SectionTitle('Заполнено автоматически'),
              for (final a in auto)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '${a.title}: ${fsDisplay(a.value)}',
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade800),
                  ),
                ),
            ],
            if (full && proposals.isEmpty && hints.isEmpty && auto.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  'Пока подсказок нет — 4sell слушает разговор.',
                  style: TextStyle(color: Colors.grey.shade600),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: Colors.black54,
      ),
    ),
  );
}

class _HintTile extends StatelessWidget {
  const _HintTile(this.h);
  final FsHint h;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(14),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 1),
          child: Icon(Icons.lightbulb_outline, size: 18, color: _amber),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Тег — короткая метка «Высота?», «Метры?» (видна во время диалога),
              // под ним — расшифровка подсказки.
              if (h.tag.isNotEmpty && h.tag != '—')
                Text(
                  h.tag,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              Text(
                h.text,
                style: TextStyle(fontSize: 13, color: Colors.grey.shade800),
              ),
            ],
          ),
        ),
        // API 1.1: менеджер может закрыть подсказку анкеты (hint_dismissed).
        if (CallRecordingService.instance.proposalWorkflow && h.dismissible)
          PopupMenuButton<bool>(
            tooltip: 'Закрыть подсказку',
            padding: EdgeInsets.zero,
            icon: const Icon(Icons.close, size: 18, color: Colors.black45),
            onSelected: (notNeeded) =>
                ConsultationResults.instance.dismissHint(h, notNeeded: notNeeded),
            itemBuilder: (_) => const [
              PopupMenuItem(value: false, child: Text('Скрыть')),
              PopupMenuItem(value: true, child: Text('Не нужно спрашивать')),
            ],
          ),
      ],
    ),
  );
}

class _ProposalCard extends StatelessWidget {
  const _ProposalCard(this.p);
  final FsProposal p;

  @override
  Widget build(BuildContext context) {
    final r = ConsultationResults.instance;
    final formOpen = r.formOpen;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            p.title,
            style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
          ),
          const SizedBox(height: 2),
          if (p.onlyRemoves) ...[
            // Отмена выбора: показываем, ЧТО будет убрано, а не «—».
            Text(
              p.removed.isNotEmpty
                  ? 'Убрать выбор: ${p.removed.join(', ')}'
                  : (!FsProposal.isEmptyValue(p.oldValue)
                      ? 'Убрать выбор: ${fsDisplay(p.oldValue)}'
                      : (p.reviewedValue != null ? 'Убрать выбор: ${fsDisplay(p.reviewedValue)}' : 'Убрать выбор')),
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Color(0xFFC62828)),
            ),
            Text(
              p.clears ? 'Поле станет пустым' : 'Останется: ${fsDisplay(p.value)}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
            if (p.protectedField)
              Text('Сейчас введено вручную', style: TextStyle(fontSize: 12, color: Colors.grey.shade600)),
          ] else
          Text(
            fsDisplay(p.value),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          if (p.oldValue != null && !p.onlyRemoves)
            Text(
              p.protectedField
                  ? 'Сейчас: ${fsDisplay(p.oldValue)} (введено вручную)'
                  : 'Сейчас: ${fsDisplay(p.oldValue)}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
          if (!formOpen)
            Text(
              'Анкета закрыта — значение уйдёт только в 4sell',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => r.reject(p),
                child: const Text(
                  'Отклонить',
                  style: TextStyle(color: Colors.black54),
                ),
              ),
              TextButton(
                onPressed: () {
                  final error = r.accept(p);
                  if (error != null) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(content: Text(error)),
                    );
                  }
                },
                child: const Text(
                  'Принять',
                  style: TextStyle(color: _green, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
