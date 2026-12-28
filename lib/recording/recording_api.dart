import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:offlinesvet/recording/diag_log.dart';
import 'package:offlinesvet/recording/recording_config.dart';

/// Прокси не принял запрос. permanent = повтор бессмысленен (кривые данные);
/// иначе — сеть, токен менеджера, прокси не настроен: очередь повторит.
class RecordingApiException implements Exception {
  final String message;
  final bool permanent;
  final int? status;
  RecordingApiException(this.message, {this.permanent = false, this.status});
  @override
  String toString() => 'RecordingApiException($status): $message';
}

/// Ответ 4sell, пересланный прокси: HTTP-код 4sell и тело.
class FsResponse {
  FsResponse(this.status, this.body);
  final int status;
  final Map<String, dynamic> body;

  bool get ok => status >= 200 && status < 300;

  /// Код ошибки 4sell (unauthenticated, not_found, chunk_conflict…).
  String? get code => body['code']?.toString();

  @override
  String toString() => 'HTTP $status${code != null ? ' $code' : ''}'
      '${body['errors'] != null ? ' ${jsonEncode(body['errors'])}' : ''}';
}

/// Клиент API 4sell «Свет» v1 через прокси prons.kz.
///
/// Операции 1:1 повторяют openapi.json 4sell:
///   open     — POST /consultations
///   chunk    — POST /consultations/{id}/chunks (multipart: metadata + audio)
///   event    — POST /consultations/{id}/events
///   results  — GET  /consultations/{id}/results?after=
///   ack      — POST /consultations/{id}/results/ack
///   complete — POST /consultations/{id}/complete
class RecordingApi {
  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    sendTimeout: const Duration(seconds: 60),
    receiveTimeout: const Duration(seconds: 50),
    responseType: ResponseType.plain,
    validateStatus: (_) => true,
  ));

  Future<FsResponse> open({required String token, required Map<String, dynamic> body, Map<String, dynamic>? diag}) =>
      _call(token: token, op: 'open', consultationId: body['consultation_id'] as String, body: body, diag: diag);

  Future<FsResponse> chunk({
    required String token,
    required String consultationId,
    required String metadata,
    required String filePath,
    required String chunkId,
    Map<String, dynamic>? diag,
  }) =>
      _call(
        token: token,
        op: 'chunk',
        consultationId: consultationId,
        diag: {'chunk_id': chunkId, ...?diag},
        extra: {
          'metadata': metadata,
          'audio': MultipartFile.fromFileSync(
            filePath,
            filename: '$chunkId.wav',
            contentType: DioMediaType('audio', 'wav'),
          ),
        },
      );

  Future<FsResponse> event({
    required String token,
    required String consultationId,
    required Map<String, dynamic> body,
    Map<String, dynamic>? diag,
  }) =>
      _call(token: token, op: 'event', consultationId: consultationId, body: body,
          diag: {'event_id': body['event_id'], ...?diag});

  Future<FsResponse> results(
          {required String token, required String consultationId, required int after, Map<String, dynamic>? diag}) =>
      _call(token: token, op: 'results', consultationId: consultationId, extra: {'after': after.toString()},
          diag: {'after': after, ...?diag});

  Future<FsResponse> ack(
          {required String token, required String consultationId, required int cursor, Map<String, dynamic>? diag}) =>
      _call(token: token, op: 'ack', consultationId: consultationId, body: {'cursor': cursor},
          diag: {'cursor': cursor, ...?diag});

  Future<FsResponse> complete({
    required String token,
    required String consultationId,
    required Map<String, dynamic> body,
    Map<String, dynamic>? diag,
  }) =>
      _call(token: token, op: 'complete', consultationId: consultationId, body: body, diag: diag);

  Future<FsResponse> _call({
    required String token,
    required String op,
    required String consultationId,
    Map<String, dynamic>? body,
    Map<String, dynamic>? extra,
    Map<String, dynamic>? diag,
  }) async {
    // --- диагностический журнал: попытка запроса
    final dl = DiagLog.instance;
    final reqId = dl.on ? dl.newRequestId() : '';
    final ctx = <String, dynamic>{
      if (diag != null) 'basket_id': diag['basket_id'],
      if (diag != null) 'context_revision': diag['context_revision'],
    };
    if (dl.on) {
      dl.log('request_sent', consultationId, {
        ...ctx,
        'request_id': reqId,
        'operation': _opName[op] ?? op,
        'attempt': diag?['attempt'] ?? 1,
        if (diag?['chunk_id'] != null) 'chunk_id': diag!['chunk_id'],
        if (diag?['event_id'] != null) 'event_id': diag!['event_id'],
        if (diag?['after'] != null) 'after': diag!['after'],
        if (diag?['cursor'] != null) 'cursor': diag!['cursor'],
      });
    }

    final form = FormData.fromMap({
      'token': token,
      'op': op,
      'consultation_id': consultationId,
      if (body != null) 'body': jsonEncode(body),
      ...?extra,
    });
    final Response<String> r;
    try {
      r = await _dio.post<String>(RecordingConfig.endpoint, data: form);
    } on DioException catch (e) {
      dl.log('request_failed', consultationId, {
        ...ctx,
        'request_id': reqId,
        'operation': _opName[op] ?? op,
        'error': 'network_${e.type.name}',
        'network_unavailable': e.type == DioExceptionType.connectionError ||
            e.type == DioExceptionType.connectionTimeout,
        'will_retry': true,
      });
      throw RecordingApiException('Сеть: ${e.type.name} ${e.message ?? ''}');
    }
    final code = r.statusCode ?? 0;
    Map<String, dynamic> j = {};
    try {
      final d = jsonDecode(r.data ?? '');
      if (d is Map<String, dynamic>) j = d;
    } catch (_) {}

    if (code == 200 && j['ok'] == true) {
      final b = j['body'];
      final resp = FsResponse((j['status'] as num?)?.toInt() ?? 0, b is Map<String, dynamic> ? b : {});
      if (dl.on) _logResponse(consultationId, op, reqId, ctx, resp);
      return resp;
    }
    final msg = j['error']?.toString() ?? 'Прокси: HTTP $code';
    // 400/405/413/422 от прокси — запрос приложения некорректен, повтор не поможет.
    // 401 (токен менеджера), 5xx, 502 (4sell недоступен), 503 (не настроено) — повторяем.
    final permanent = const {400, 405, 413, 422}.contains(code);
    dl.log('request_failed', consultationId, {
      ...ctx,
      'request_id': reqId,
      'operation': _opName[op] ?? op,
      'error': 'proxy_$code',
      'network_unavailable': false,
      'will_retry': !permanent,
    });
    throw RecordingApiException(msg, permanent: permanent, status: code);
  }

  static const _opName = {
    'open': 'open',
    'chunk': 'chunks',
    'event': 'events',
    'results': 'results',
    'ack': 'ack',
    'complete': 'complete',
  };

  /// Ответ 4sell в журнал: только служебные поля, без значений анкеты.
  void _logResponse(String cid, String op, String reqId, Map<String, dynamic> ctx, FsResponse r) {
    final b = r.body;
    if (op == 'results') {
      final res = b['results'];
      DiagLog.instance.log('results_received', cid, {
        ...ctx,
        'request_id': reqId,
        'http_status': r.status,
        'status': b['status'],
        'next_cursor': b['next_cursor'],
        if (r.code != null) 'error_code': r.code,
        'results': res is List ? res.whereType<Map>().map(safeResult).toList() : null,
        if (b['review_state'] is Map) 'review_state': safeReviewState(b['review_state'] as Map),
      });
      return;
    }
    DiagLog.instance.log('response_received', cid, {
      ...ctx,
      'request_id': reqId,
      'operation': _opName[op] ?? op,
      'http_status': r.status,
      'receipt_id': b['receipt_id'],
      'accepted': b['accepted'],
      'status': b['status'],
      'acknowledged_cursor': b['acknowledged_cursor'],
      if (r.code != null) 'error_code': r.code,
      // Какие поля 4sell счёл ошибочными — только имена, без текстов и значений.
      if (b['errors'] is Map) 'error_fields': (b['errors'] as Map).keys.map((k) => k.toString()).toList(),
      if (b['next_missing_event_seq'] != null) 'next_missing_event_seq': b['next_missing_event_seq'],
      if (b['field_versions_match'] != null) 'field_versions_match': b['field_versions_match'],
    });
  }

  /// Безопасная выгрузка результата: без предлагаемых значений полей.
  static Map<String, dynamic> safeResult(Map r) => {
        'result_id': r['result_id'],
        'result_version': r['result_version'],
        'basket_id': r['basket_id'],
        'context_revision': r['context_revision'],
        'is_final': r['is_final'],
        if (r['stage'] != null) 'stage': r['stage'],
        if (r['script_stage'] != null) 'script_stage': r['script_stage'],
        'hints': (r['hints'] is List)
            ? (r['hints'] as List)
                .whereType<Map>()
                .map((h) => {'code': h['code'], 'tag': h['tag'], 'text': h['text'], 'importance': h['importance']})
                .toList()
            : null,
        'field_changes': (r['field_changes'] is List)
            ? (r['field_changes'] as List)
                .whereType<Map>()
                .map((c) => {
                      'field': c['field'],
                      'proposal_id': c['proposal_id'],
                      'base_field_version': c['base_field_version'],
                      'disposition': c['disposition'],
                      'evidence_chunk_ids': c['evidence_chunk_ids'],
                      if (c['review_of_proposal_id'] != null) 'review_of_proposal_id': c['review_of_proposal_id'],
                    })
                .toList()
            : null,
        if (r['stale_proposals'] is List)
          'stale_proposals': (r['stale_proposals'] as List)
              .whereType<Map>()
              .map((c) => {'field': c['field'], 'proposal_id': c['proposal_id']})
              .toList(),
        if (r['proposal_decision'] is Map)
          'proposal_decision': {
            for (final k in const ['field', 'proposal_id', 'decision', 'base_field_version', 'field_version', 'source'])
              k: (r['proposal_decision'] as Map)[k],
          },
      };

  /// review_state без значений: по каждому полю — версия, защита, актуальное
  /// предложение.
  static Map<String, dynamic> safeReviewState(Map rs) => {
        'basket_id': rs['basket_id'],
        'context_revision': rs['context_revision'],
        'fields': {
          if (rs['fields'] is Map)
            for (final e in (rs['fields'] as Map).entries)
              if (e.value is Map &&
                  ((e.value as Map)['proposal_id'] != null || (e.value as Map)['protected'] == true))
                e.key.toString(): {
                  for (final k in const ['field_version', 'protected', 'source', 'disposition', 'proposal_id'])
                    k: (e.value as Map)[k],
                },
        },
      };
}
