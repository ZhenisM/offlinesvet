import 'package:shared_preferences/shared_preferences.dart';

/// Настройки непрерывной записи консультации для 4sell «Свет» v1.
///
/// Приложение ходит НЕ в 4sell напрямую, а в прокси на prons.kz: там лежат
/// адрес стенда 4sell и ключ X-API-Key (ключ в сборку не попадает — так
/// требует README 4sell). Сменить стенд 4sell = поправить файл на сервере,
/// новая сборка не нужна. Сам адрес прокси можно переопределить при сборке:
///   --dart-define=FOURSELL_PROXY=https://.../api.php
class RecordingConfig {
  RecordingConfig._();

  static const String endpoint = String.fromEnvironment(
    'FOURSELL_PROXY',
    defaultValue: 'https://prons.kz/ajax/offlinesvet/foursell/api.php',
  );

  /// Длина куска. 4sell принимает WAV до 1 МиБ: 16 кГц × 16 бит × моно =
  /// 32 000 байт/с, 10 с ≈ 320 КБ, максимум 30 с ≈ 960 КБ.
  static const int defaultChunkSeconds =
      int.fromEnvironment('REC_CHUNK_SECONDS', defaultValue: 10);
  static const int maxChunkSeconds = 30;

  /// WAV PCM 16 кГц, 16 бит, моно — формат из контракта 4sell.
  static const int sampleRate = 16000;
  static const int numChannels = 1;
  static const int bytesPerSample = 2;
  static int get bytesPerSecond => sampleRate * numChannels * bytesPerSample;

  /// Остановка, если в приложении полчаса не было ни одного касания.
  static const Duration inactivityTimeout = Duration(minutes: 30);

  /// Хвост короче этого при остановке не отправляем (щелчок кнопки).
  static const Duration minTail = Duration(milliseconds: 500);

  /// Как часто спрашивать у 4sell подсказки и предложения по полям
  /// (4sell просит 1–2 с для совместного теста).
  static const Duration resultsPollInterval = Duration(seconds: 2);

  /// API 4sell 1.1: режим подтверждений (proposal_workflow=true при
  /// открытии консультации). Предложения 4sell не подставляются сами —
  /// менеджер принимает или отклоняет их, решение уходит событием
  /// proposal_decided. Прежний режим v1:
  /// --dart-define=FS_PROPOSAL_WORKFLOW=false
  static const bool proposalWorkflow = bool.fromEnvironment('FS_PROPOSAL_WORKFLOW', defaultValue: true);

  /// Сколько ещё опрашивать результаты после остановки записи.
  static const Duration resultsAfterStop = Duration(minutes: 10);

  static const _chunkKey = 'rec_chunk_seconds';

  static Future<int> chunkSeconds() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getInt(_chunkKey) ?? defaultChunkSeconds;
    return v.clamp(3, maxChunkSeconds);
  }
}
