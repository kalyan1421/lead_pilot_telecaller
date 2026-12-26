import '../core/api/api_client.dart';
import '../core/api/api_endpoints.dart';
import '../models/workflow.dart';

/// The calling workflow's endpoints: queue, outcomes, sharing, visits and
/// do-not-call. Every method throws `ApiException` on failure.
class WorkflowRepository {
  const WorkflowRepository(this._client);

  final ApiClient _client;

  static Map<String, dynamic> _map(Object? body) =>
      body is Map<String, dynamic> ? body : const {};

  static Iterable<Map<String, dynamic>> _rows(Object? body, String key) =>
      (_map(body)[key] as List? ?? const []).whereType<Map<String, dynamic>>();

  /// Raw, so the caller can also save it for offline use.
  Future<Map<String, dynamic>> queue() async =>
      _map(await _client.get(ApiEndpoints.queue));

  /// The caller's own leads, for recognising an incoming number.
  Future<List<Map<String, dynamic>>> callerDirectory() async =>
      _rows(await _client.get(ApiEndpoints.callerDirectory), 'entries').toList();

  Future<void> sendOutcome(Map<String, dynamic> entry) => _client.post(
    ApiEndpoints.callLogSync,
    body: {
      'entries': [entry],
    },
  );

  Future<List<MessageTemplate>> templates() async => [
    for (final t in _rows(
      await _client.get(ApiEndpoints.whatsappTemplates),
      'templates',
    ))
      MessageTemplate.fromJson(t),
  ];

  Future<String> previewTemplate(String templateId, String leadId) async {
    final body = await _client.get(
      ApiEndpoints.templatePreview(templateId),
      query: {'lead_id': leadId},
    );
    return _map(body)['message'] as String? ?? '';
  }

  /// Logs the share and returns the WhatsApp link to open.
  Future<String?> shareTemplate(
    String templateId,
    String leadId, {
    String? message,
  }) async {
    final body = await _client.post(
      ApiEndpoints.templateShare(templateId),
      body: {'lead_id': leadId, 'message_override': ?message},
    );
    return _map(body)['whatsapp_url'] as String?;
  }

  Future<List<SharedFile>> files() async => [
    for (final f in _rows(await _client.get(ApiEndpoints.files), 'files'))
      SharedFile.fromJson(f),
  ];

  /// Creates this lead's own tracked link and returns the WhatsApp link.
  Future<String?> shareFile(String fileId, String leadRowId) async {
    final body = await _client.post(
      ApiEndpoints.fileShares(leadRowId),
      body: {'file_id': fileId},
    );
    return _map(body)['whatsapp_url'] as String?;
  }

  Future<void> bookVisit(String leadRowId, DateTime at, {String? notes}) =>
      _client.post(
        ApiEndpoints.bookAppointment(leadRowId),
        body: {'scheduled_at': at.toUtc().toIso8601String(), 'notes': notes},
      );

  Future<List<Visit>> visits({required DateTime from}) async => [
    for (final v in _rows(
      await _client.get(
        ApiEndpoints.appointments,
        query: {'start': from.toUtc().toIso8601String()},
      ),
      'appointments',
    ))
      ?Visit.fromJson(v),
  ];

  /// [amount] is accepted by the server only for a visit that happened.
  Future<void> setVisitStatus(String visitId, VisitStatus status, {int? amount}) =>
      _client.post(
        ApiEndpoints.visitStatus(visitId),
        body: {'status': status.value, 'amount': ?amount},
      );

  Future<void> markDoNotCall(String leadId) =>
      _client.post(ApiEndpoints.doNotCall(leadId));
}
