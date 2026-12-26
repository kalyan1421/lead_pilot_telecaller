import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../core/api/api_client.dart';
import '../core/api/api_config.dart';
import '../core/api/api_endpoints.dart';
import '../core/api/api_exception.dart';
import '../core/api/http_api_client.dart' show SessionRenewal;
import '../models/lead.dart';

/// Talks to the FastAPI "AI layer" backend (`voicesummary-main`) and maps its
/// snake_case JSON into the app's domain models.
///
/// The backend keys everything by `contact_key` — today a name-slug derived
/// from the call_id (the dataset has no phone field). In this app a [Lead.id]
/// IS that contact_key, so detail / memory lookups round-trip cleanly.
class LeadRepository {
  const LeadRepository(
    this._client, {
    String? Function()? getToken,
    Future<SessionRenewal> Function(String staleToken)? renewSession,
  }) : _getToken = getToken,
       _renewSession = renewSession;

  final ApiClient _client;

  /// Returns the current session's JWT, or null when logged out. Needed here
  /// (in addition to [_client]) because [uploadRecording] builds its own
  /// `http.MultipartRequest` instead of going through [ApiClient] — without
  /// this, the upload carries no Authorization header, so the backend can't
  /// stamp org_id/telecaller_id on the created call and it never shows up in
  /// this telecaller's `/api/inbox` (which is org-scoped).
  final String? Function()? _getToken;

  /// Same renewal the JSON client uses, for the upload that bypasses it.
  final Future<SessionRenewal> Function(String staleToken)? _renewSession;

  // ── Inbox ──────────────────────────────────────────────────────────────

  /// `GET /api/inbox` → one thin [Lead] card per contact (list-level fields).
  /// Rich fields (memory, history, script, objections) arrive via [leadDetail].
  Future<List<Lead>> fetchInbox({String? bucket}) async {
    final body = await _client.get(
      ApiEndpoints.inbox,
      query: bucket == null ? null : {'bucket': bucket},
    );
    final cards = (body is Map ? body['leads'] : null);
    if (cards is! List) return const [];
    return cards
        .whereType<Map<String, dynamic>>()
        .map(_leadFromCard)
        .toList(growable: false);
  }

  /// `GET /api/inbox` header block (totals + bucket counts) for the home header.
  Future<InboxHeader> fetchInboxHeader() async {
    final body = await _client.get(ApiEndpoints.inbox);
    final header = (body is Map ? body['header'] : null);
    return InboxHeader.fromJson(
      header is Map<String, dynamic> ? header : const {},
    );
  }

  // ── Lead detail (card + memory bubble + call history) ───────────────────

  /// `GET /api/leads/{contact_key}` → a fully-enriched [Lead].
  Future<Lead> leadDetail(String contactKey) async {
    final body = await _client.get(ApiEndpoints.leadDetail(contactKey));
    if (body is! Map<String, dynamic>) {
      throw ApiException('Unexpected lead-detail payload for $contactKey');
    }
    return _leadFromDetail(body);
  }

  /// Same as [leadDetail] but also returns the authoritative server
  /// `pipeline_stage`, so the caller can read back a stage moved on the web
  /// dashboard / another device. Separate method so the plain [leadDetail]
  /// callers stay untouched.
  Future<({Lead lead, String? stage})> leadDetailWithStage(
    String contactKey,
  ) async {
    final body = await _client.get(ApiEndpoints.leadDetail(contactKey));
    if (body is! Map<String, dynamic>) {
      throw ApiException('Unexpected lead-detail payload for $contactKey');
    }
    final stage = body['pipeline_stage'];
    return (lead: _leadFromDetail(body), stage: stage is String ? stage : null);
  }

  // ── Outbound lead creation + dedup ──────────────────────────────────────

  /// `GET /api/leads/dedupe?phone=` → true if this number is already a lead.
  Future<DedupeResult> dedupe(String phone) async {
    final body = await _client.get(
      ApiEndpoints.dedupeLead,
      query: {'phone': phone},
    );
    final map = body is Map<String, dynamic> ? body : const <String, dynamic>{};
    return DedupeResult(
      duplicate: map['duplicate'] == true,
      contactKey: map['contact_key'] as String?,
      name: map['name'] as String?,
      assignedToName: map['assigned_to_name'] as String?,
    );
  }

  /// `POST /api/leads` (Save Lead). Returns the created/existing contact_key.
  Future<String> createLead(OutboundLeadDraft draft) async {
    final body = await _client.post(
      ApiEndpoints.createLead,
      body: draft.toJson(),
    );
    final map = body is Map<String, dynamic> ? body : const <String, dynamic>{};
    return (map['contact_key'] ?? '').toString();
  }

  // ── Pipeline stage ──────────────────────────────────────────────────────

  /// `PATCH /api/leads/by-contact/{contact_key}/stage` — moves a lead's kanban
  /// stage, so a stage change made in this app becomes visible on the
  /// founder's web Kanban board. `dealValue`/`listPrice`/`discountPct` are
  /// only meaningful (and only sent) when [stage] is Closed Won.
  Future<void> updateLeadStage(
    String contactKey,
    LeadStage stage, {
    int? dealValue,
    int? listPrice,
    double? discountPct,
    String? note,
  }) async {
    await _client.patch(
      ApiEndpoints.leadStage(contactKey),
      body: {
        'stage': stage.value,
        if (dealValue != null) 'deal_value': dealValue,
        if (listPrice != null) 'list_price': listPrice,
        if (discountPct != null) 'discount_pct': discountPct,
        if (note != null) 'note': note,
      },
    );
  }

  // ── Customer status ─────────────────────────────────────────────────────

  /// `PATCH /api/leads/by-contact/{contact_key}/client` — marks or unmarks a
  /// lead as a CUSTOMER.
  ///
  /// Deliberately not part of [updateLeadStage]: customer status is not a
  /// pipeline position (a reopened deal leaves the person a client), and the
  /// backend keys it off its own `client_since` column so revenue reporting —
  /// which counts Closed Won stages — is untouched by it.
  Future<({bool isClient, DateTime? clientSince})> setClient(
    String contactKey,
    bool isClient,
  ) async {
    final body = await _client.patch(
      ApiEndpoints.leadClient(contactKey),
      body: {'is_client': isClient},
    );
    final map = body is Map<String, dynamic> ? body : const <String, dynamic>{};
    return (
      isClient: map['is_client'] == true,
      clientSince: _parseTs(map['client_since']),
    );
  }

  // ── Telecaller score ────────────────────────────────────────────────────

  /// `GET /api/telecaller/score?window_days=` for the Profile / Score tab.
  Future<TelecallerScore> telecallerScore({int windowDays = 7}) async {
    final body = await _client.get(
      ApiEndpoints.telecallerScore,
      query: {'window_days': windowDays},
    );
    return TelecallerScore.fromJson(
      body is Map<String, dynamic> ? body : const {},
    );
  }

  // ── Per-call analysis + processing stepper ──────────────────────────────

  /// `GET /api/calls/{id}/lead-analysis` (post-call Summary + Score tabs).
  Future<Map<String, dynamic>> leadAnalysis(String callId) async {
    final body = await _client.get(ApiEndpoints.leadAnalysis(callId));
    return body is Map<String, dynamic> ? body : const {};
  }

  /// `PATCH /api/calls/{id}/lead-analysis` — telecaller correction to key
  /// points. Does not re-run AI analysis or touch any other analysis field.
  Future<void> updateKeyPoints(String callId, List<String> keyPoints) async {
    await _client.patch(
      ApiEndpoints.leadAnalysis(callId),
      body: {'key_points': keyPoints},
    );
  }

  /// `GET /api/calls/{id}/transcript` → diarized turns (speaker + text).
  Future<TranscriptResult> transcript(String callId) async {
    final body = await _client.get(ApiEndpoints.transcript(callId));
    final t = (body is Map ? body['transcript'] : null);
    final turns = (t is Map ? t['turns'] : null);
    return TranscriptResult(
      language: (t is Map ? t['language'] : null)?.toString(),
      turns: [
        if (turns is List)
          for (final raw in turns.whereType<Map>()) _turnFromJson(raw),
      ],
    );
  }

  /// `GET /api/calls/{id}/transcript/translate?target=en` ("View English" toggle).
  Future<List<TranscriptTurn>> translatedTranscript(String callId) async {
    final body = await _client.get(ApiEndpoints.translate(callId));
    final turns = (body is Map ? body['turns'] : null);
    return [
      if (turns is List)
        for (final raw in turns.whereType<Map>()) _translatedTurnFromJson(raw),
    ];
  }

  /// `POST /api/translate` — batch-translate arbitrary UI strings (Summary
  /// key points/next steps, Score breakdown notes/evidence quotes) to
  /// [target]. Index-aligned with [texts]; the backend fails open (returns
  /// originals) on any translation error, so this never throws for that case.
  Future<List<String>> translateTexts(
    List<String> texts, {
    String target = 'en',
  }) async {
    if (texts.isEmpty) return const [];
    final body = await _client.post(
      ApiEndpoints.translateTexts,
      body: {'texts': texts, 'target': target},
    );
    final translated = body is Map ? body['texts'] : null;
    return translated is List
        ? translated.map((e) => e.toString()).toList()
        : texts;
  }

  static TranscriptTurn _turnFromJson(Map raw) => TranscriptTurn(
    speaker: (raw['role'] ?? raw['speaker'] ?? '').toString(),
    text: (raw['content'] ?? raw['text'] ?? '').toString(),
    timestamp: raw['timestamp']?.toString(),
  );

  /// Same as [_turnFromJson] but prefers the translated text — the
  /// `/transcript/translate` response keeps `content` as the original-
  /// language text and puts the English translation in `content_translated`.
  static TranscriptTurn _translatedTurnFromJson(Map raw) => TranscriptTurn(
    speaker: (raw['role'] ?? raw['speaker'] ?? '').toString(),
    text: (raw['content_translated'] ?? raw['content'] ?? raw['text'] ?? '')
        .toString(),
    timestamp: raw['timestamp']?.toString(),
  );

  /// `GET /api/calls/{id}/score` — the consolidated Score-tab payload (hero
  /// score, 4 rings, 5-dimension breakdown, sentiment timeline).
  Future<Map<String, dynamic>> callScore(String callId) async {
    final body = await _client.get(ApiEndpoints.callScore(callId));
    return body is Map<String, dynamic> ? body : const {};
  }

  /// `POST /api/memory/{contact_key}/rebuild` — recompute this contact's
  /// memory bubble from all of their calls. Returns the fresh bubble map.
  Future<Map<String, dynamic>> rebuildMemory(String contactKey) async {
    final body = await _client.post(ApiEndpoints.rebuildMemory(contactKey));
    return body is Map<String, dynamic> ? body : const {};
  }

  /// `POST /api/leads/{contact_key}/pre-call-brief/rebuild` — force a fresh
  /// AI Script/Checklist for this contact instead of waiting for the next
  /// call to invalidate the cached one.
  Future<Map<String, dynamic>> rebuildPreCallBrief(String contactKey) async {
    final body = await _client.post(
      ApiEndpoints.rebuildPreCallBrief(contactKey),
    );
    return body is Map<String, dynamic> ? body : const {};
  }

  /// `GET /api/calls/{id}/processing-status` (Upload→Transcribe→Analyse→Done).
  Future<ProcessingStatus> processingStatus(String callId) async {
    final body = await _client.get(ApiEndpoints.processingStatus(callId));
    return ProcessingStatus.fromJson(
      body is Map<String, dynamic> ? body : const {},
    );
  }

  /// Poll [processingStatus] until done or failed (or timeout). Used by the
  /// "Analysing call…" screen after an upload.
  ///
  /// [interval] trades request volume for how quickly the UI notices the
  /// pipeline finished — 1.5s keeps that lag small without polling too hard.
  Future<ProcessingStatus> awaitProcessing(
    String callId, {
    Duration interval = const Duration(milliseconds: 1500),
    Duration timeout = const Duration(minutes: 5),
    void Function(ProcessingStatus)? onTick,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final status = await processingStatus(callId);
      onTick?.call(status);
      if (status.failed ||
          status.currentStage == 'done' ||
          status.percent >= 100) {
        return status;
      }
      if (DateTime.now().isAfter(deadline)) {
        // Tagged with a real TimeoutException (not just a null statusCode) so
        // `ApiException.isTimeout` — and therefore an honest "still
        // processing" message instead of a "network error" one — actually
        // fires for this. The backend's analysis pipeline isn't cancelled
        // when this client gives up waiting; it keeps running in its own
        // background thread and will finish on its own (see
        // `_process_uploaded_recording` in the backend).
        throw ApiException(
          'Processing timed out for call $callId',
          cause: TimeoutException('awaitProcessing deadline exceeded'),
        );
      }
      await Future<void>.delayed(interval);
    }
  }

  // ── Outbound recording upload (multipart) ───────────────────────────────

  /// `POST /api/calls/upload` (multipart). The [ApiClient] interface is JSON
  /// only, so the multipart request is built here directly. Returns the
  /// `call_id` the caller then polls with [awaitProcessing].
  Future<String> uploadRecording(
    File audio, {
    String? name,
    String? phone,
    String? source,
    DateTime? callDate,
    String? contactKey,
    // How this recording reached the app — the backend accepts "app_call",
    // "auto_detected_realtime", "auto_detected_backfill", "manual_upload"
    // (see _CAPTURE_SOURCES in calls.py) and stores anything else as null.
    // Neither manual-upload screen sent this before, so those calls were
    // indistinguishable from a legacy client in analytics.
    String? captureSource = 'manual_upload',
  }) async {
    Future<String> send() => _upload(
      audio,
      name: name,
      phone: phone,
      source: source,
      callDate: callDate,
      contactKey: contactKey,
      captureSource: captureSource,
    );
    final token = _getToken?.call();
    try {
      return await send();
    } on ApiException catch (e) {
      final renew = _renewSession;
      if (e.statusCode != 401 || token == null || renew == null) rethrow;
      if (await renew(token) != SessionRenewal.renewed) rethrow;
      return send();
    }
  }

  Future<String> _upload(
    File audio, {
    String? name,
    String? phone,
    String? source,
    DateTime? callDate,
    String? contactKey,
    String? captureSource,
  }) async {
    final uri = ApiConfig.uri(ApiEndpoints.uploadRecording);
    final request = http.MultipartRequest('POST', uri)
      ..files.add(
        await http.MultipartFile.fromPath(
          'file',
          audio.path,
          contentType: _audioContentType(audio.path),
        ),
      );
    if (name != null) request.fields['name'] = name;
    if (phone != null) request.fields['phone'] = phone;
    if (source != null) request.fields['source'] = source;
    // Send UTC (with offset) so the backend's tz-aware column stores the right
    // instant — a local DateTime's toIso8601String() carries no offset.
    if (callDate != null)
      request.fields['call_date'] = callDate.toUtc().toIso8601String();
    if (contactKey != null) request.fields['contact_key_override'] = contactKey;
    if (captureSource != null) request.fields['capture_source'] = captureSource;
    final token = _getToken?.call();
    if (token != null) request.headers['Authorization'] = 'Bearer $token';

    try {
      // ApiConfig.timeout (20s) is tuned for lightweight JSON calls, not a
      // multipart body that can be close to 100MB — a recording upload on a
      // slow mobile uplink could easily still be transmitting past 20s, well
      // before it would have actually finished. Scale with file size instead
      // of a flat cap shared with every other endpoint.
      final uploadTimeout = await _uploadTimeoutFor(audio);
      final streamed = await request.send().timeout(uploadTimeout);
      final response = await http.Response.fromStream(streamed);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ApiException(
          'Upload failed: ${response.body}',
          statusCode: response.statusCode,
        );
      }
      final dynamic map;
      try {
        map = jsonDecode(response.body);
      } on FormatException catch (e) {
        // A 2xx with an unparsable body (proxy/CDN error page, truncated
        // response) — the request "succeeded" but there's nothing usable in
        // it. Without this, a bare FormatException bypassed ApiException
        // entirely and showed up as a raw Dart exception string.
        throw ApiException(
          'Upload succeeded but the response was malformed',
          cause: e,
        );
      }
      return (map is Map && map['call_id'] != null)
          ? map['call_id'].toString()
          : '';
    } on ApiException {
      rethrow;
    } on TimeoutException catch (e) {
      // Same shape as HttpApiClient._send's classification — without this,
      // `ApiException.isTimeout` never fired for the upload's own transport
      // timeout (only `awaitProcessing`'s polling deadline was wrapped this
      // way), so a slow uplink on a large recording showed "Network error —
      // check your connection" instead of an honest "still uploading" message.
      throw ApiException('Upload timed out', cause: e);
    } on SocketException catch (e) {
      throw ApiException('Network error during upload', cause: e);
    } on http.ClientException catch (e) {
      // A mid-transfer drop (connection reset) — previously propagated as a
      // raw, unclassified exception instead of an ApiException.
      throw ApiException(
        'Connection lost during upload: ${e.message}',
        cause: e,
      );
    }
  }

  /// A generous, size-scaled upload timeout: a 30s floor (covers connection
  /// setup + a small file) plus 10s per MB — comfortable even at a slow
  /// ~100KB/s mobile uplink — capped at 10 minutes so a colossal/corrupt file
  /// still fails eventually rather than hanging forever. Falls back to the
  /// floor if the file's size can't be read for some reason.
  static Future<Duration> _uploadTimeoutFor(File audio) async {
    try {
      final sizeMb = (await audio.length()) / (1024 * 1024);
      final seconds = (30 + sizeMb * 10).clamp(30, 600).round();
      return Duration(seconds: seconds);
    } catch (_) {
      return const Duration(seconds: 30);
    }
  }

  /// Explicit content-type by extension so the backend/storage layer doesn't
  /// have to guess from bytes — extensions like `.opus` (WhatsApp voice
  /// notes) otherwise fall back to `application/octet-stream`, which some
  /// transcription pipelines reject.
  static MediaType? _audioContentType(String path) {
    final ext = path.split('.').last.toLowerCase();
    switch (ext) {
      case 'mp3':
      case 'mpeg':
        return MediaType('audio', 'mpeg');
      case 'wav':
        return MediaType('audio', 'wav');
      case 'm4a':
        return MediaType('audio', 'mp4');
      case 'mp4':
        return MediaType('video', 'mp4');
      case 'ogg':
        return MediaType('audio', 'ogg');
      case 'opus':
        return MediaType('audio', 'opus');
      case 'aac':
        return MediaType('audio', 'aac');
      default:
        return null; // let http fall back to its own sniffing
    }
  }

  // ── JSON → model adapters ───────────────────────────────────────────────

  /// Inbox card → thin [Lead]. Card shape:
  /// `{contact_key, name, lead_score, intent_bucket, verdict, tags, total_calls}`
  Lead _leadFromCard(Map<String, dynamic> j) {
    final score = _toInt(j['lead_score']);
    return Lead(
      id: (j['contact_key'] ?? '').toString(),
      name: (j['name'] ?? '').toString(),
      phone: (j['phone'] ?? '').toString(),
      score: score,
      temperature: _temperature(j['verdict']),
      source: _source(j['source'], j['tags']),
      intent: _intentLabel(j['intent_bucket']),
      // Real "last contacted" time: the most recent call, else when the lead
      // was created. Never default to now() — that made every never-called
      // lead show an identical, perpetually-fresh "just now" that never aged.
      lastContact:
          _parseTs(j['last_call_at']) ??
          _parseTs(j['created_at']) ??
          DateTime.now(),
      totalCalls: _toInt(j['total_calls']),
      averageScore: score,
      memory: const [],
      script: const AiScript(
        generatedAgo: '',
        openingLine: '',
        keyPoints: [],
        steps: [],
      ),
      objections: const [],
      checklist: const [],
      history: const [],
      propertyInterest: null,
      isClient: j['is_client'] == true,
      clientSince: _parseTs(j['client_since']),
      rowId: j['lead_id'] as String?,
      dnd: j['dnd'] == true,
    );
  }

  /// `GET /api/leads/{contact_key}` → fully-enriched [Lead].
  /// Response = inbox card fields + `phone, reason, status, memory{…}, calls[],
  /// pre_call_brief{…}`.
  Lead _leadFromDetail(Map<String, dynamic> j) {
    final memory = j['memory'] is Map<String, dynamic>
        ? j['memory'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final facts = memory['facts'];
    final openObjections = memory['open_objections'];
    final calls = j['calls'];
    final score = _toInt(j['lead_score']);
    final brief = j['pre_call_brief'] is Map<String, dynamic>
        ? j['pre_call_brief'] as Map<String, dynamic>
        : null;

    final factInsights = <MemoryInsight>[
      if (facts is List)
        for (final f in facts.whereType<Map<String, dynamic>>())
          MemoryInsight(
            text: (f['text'] ?? '').toString(),
            callLabel: f['call_index'] != null
                ? 'Call #${f['call_index']}'
                : '',
            colorKey: (f['category'] ?? '').toString(),
          ),
    ];

    // Prefer the AI-generated objection playbook (question + suggested
    // response, grounded in the org's USPs/pricing/competitors); fall back to
    // the memory bubble's bare open-objection strings if no brief is cached yet.
    final briefObjections = brief?['objections'];
    final objections = briefObjections is List && briefObjections.isNotEmpty
        ? <Objection>[
            for (final o in briefObjections.whereType<Map<String, dynamic>>())
              if ((o['question'] ?? '').toString().isNotEmpty)
                Objection(
                  question: o['question'].toString(),
                  response: (o['response'] ?? '').toString(),
                ),
          ]
        : <Objection>[
            if (openObjections is List)
              for (final o in openObjections)
                if (o != null) Objection(question: o.toString(), response: ''),
          ];

    final contactKey = (j['contact_key'] ?? '').toString();

    final history = <CallRecord>[
      if (calls is List)
        for (final c in calls.whereType<Map<String, dynamic>>())
          CallRecord(
            title: _callTitle(c),
            duration: Duration.zero, // backend doesn't store call duration yet
            score: _toInt(c['score'] ?? c['bant_score']),
            calledAt: _parseTs(c['timestamp']),
            leadId: contactKey,
            callId: (c['call_id'] ?? '').toString().isEmpty
                ? null
                : c['call_id'].toString(),
            placedBy: (c['telecaller_id'] ?? '').toString().isEmpty
                ? null
                : c['telecaller_id'].toString(),
            sentiment: c['sentiment'] as String?,
            captureSource: c['capture_source'] as String?,
          ),
    ];

    final strategy = (memory['next_call_strategy'] ?? '').toString();
    final headline = (memory['headline'] ?? '').toString();

    final briefKeyPoints = brief?['key_points'];
    final briefSteps = brief?['steps'];
    final briefChecklist = brief?['checklist'];

    return Lead(
      id: contactKey,
      name: (j['name'] ?? '').toString(),
      phone: (j['phone'] ?? '').toString(),
      score: score,
      temperature: _temperature(j['verdict'] ?? memory['running_verdict']),
      source: _source(j['source'], j['tags']),
      intent: _intentLabel(j['intent_bucket']),
      lastContact: _parseTs(memory['updated_at']) ?? DateTime.now(),
      totalCalls: _toInt(j['total_calls']),
      averageScore: score,
      memory: factInsights,
      script: AiScript(
        generatedAgo: _agoLabel(_parseTs(j['pre_call_brief_generated_at'])),
        openingLine: (brief?['opening_line'] as String?)?.isNotEmpty == true
            ? brief!['opening_line'] as String
            : strategy,
        keyPoints: briefKeyPoints is List && briefKeyPoints.isNotEmpty
            ? briefKeyPoints.map((e) => e.toString()).toList()
            : [for (final f in factInsights.take(4)) f.text],
        steps: <ScriptStep>[
          if (briefSteps is List)
            for (final s in briefSteps.whereType<Map<String, dynamic>>())
              ScriptStep(
                title: (s['title'] ?? '').toString(),
                subtitle: (s['subtitle'] ?? '').toString(),
              ),
        ],
      ),
      isClient: j['is_client'] == true,
      clientSince: _parseTs(j['client_since']),
      rowId: j['lead_id'] as String?,
      dnd: j['dnd'] == true,
      activity: [
        for (final a in _maps(j['activity'])) LeadActivity.fromJson(a),
      ],
      enquiries: [
        for (final e in _maps(j['enquiries'])) LeadEnquiry.fromJson(e),
      ],
      suggestedMessages: [
        for (final m in _maps(j['suggested_messages']))
          ?SuggestedMessage.fromJson(m),
      ],
      latestCall: j['latest_call'] is Map<String, dynamic>
          ? LatestCall.fromJson(j['latest_call'] as Map<String, dynamic>)
          : null,
      objections: objections,
      checklist: <ChecklistItem>[
        if (briefChecklist is List)
          for (var i = 0; i < briefChecklist.length; i++)
            ChecklistItem(
              id: 'ai_$i',
              text: briefChecklist[i].toString(),
              completed: false,
            ),
      ],
      history: history,
      propertyInterest: headline.isEmpty ? null : headline,
      nextStep: strategy,
      addedByName: (j['created_by_name'] as String?)?.isNotEmpty == true
          ? j['created_by_name'] as String
          : null,
      addedByRole: (j['created_by_role'] as String?)?.isNotEmpty == true
          ? j['created_by_role'] as String
          : null,
      pendingCommitments: memory['pending_commitments'] is List
          ? (memory['pending_commitments'] as List)
                .map((e) => e.toString())
                .where((e) => e.trim().isNotEmpty)
                .toList()
          : const [],
    );
  }

  /// Relative-time label for the pre-call brief's generation timestamp, e.g.
  /// "12m ago". Empty string (renders nothing) when the brief hasn't been
  /// generated yet or the timestamp is missing.
  static String _agoLabel(DateTime? ts) {
    if (ts == null) return '';
    final diff = DateTime.now().difference(ts);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays == 1) return '1 day ago';
    return '${diff.inDays} days ago';
  }

  static Iterable<Map<String, dynamic>> _maps(Object? raw) =>
      raw is List ? raw.whereType<Map<String, dynamic>>() : const [];

  static String _callTitle(Map<String, dynamic> c) {
    final verdict = c['lead_verdict'];
    final ts = _parseTs(c['timestamp']);
    if (ts != null) {
      final d = ts.toLocal();
      final date =
          '${d.day.toString().padLeft(2, '0')}/'
          '${d.month.toString().padLeft(2, '0')}';
      return verdict != null ? '$date · $verdict' : 'Call $date';
    }
    return verdict?.toString() ?? 'Call';
  }

  static LeadTemperature _temperature(Object? verdict) {
    switch ((verdict ?? '').toString().toLowerCase()) {
      case 'hot':
        return LeadTemperature.hot;
      case 'warm':
        return LeadTemperature.warm;
      default:
        return LeadTemperature.cold; // cold / junk / null
    }
  }

  static String _intentLabel(Object? bucket) {
    switch ((bucket ?? '').toString()) {
      case 'high_intent':
        return 'High Intent';
      case 'follow_up':
        return 'Follow-up';
      case 'cold':
        return 'Cold';
      case 'new':
        return 'New Lead';
      default:
        return '';
    }
  }

  static LeadSource _source(Object? source, Object? tags) {
    if (source != null && source.toString().isNotEmpty) {
      return LeadSourceX.fromValue(source.toString().toLowerCase());
    }
    // Fall back to a source-like tag if present (e.g. "GOOGLE", "META").
    if (tags is List) {
      for (final t in tags) {
        final v = t.toString().toLowerCase();
        final match = LeadSource.values.where((s) => s.name == v);
        if (match.isNotEmpty) return match.first;
      }
    }
    return LeadSource.organic;
  }

  static int _toInt(Object? v) => v is num ? v.round() : 0;

  static DateTime? _parseTs(Object? v) =>
      v is String ? DateTime.tryParse(v) : null;
}

// ── Lightweight value types for non-Lead responses ────────────────────────

class InboxHeader {
  const InboxHeader({
    required this.totalLeads,
    required this.avgScore,
    required this.buckets,
  });

  final int totalLeads;
  final int avgScore;
  final Map<String, int> buckets; // {high_intent, follow_up, cold, ...}

  factory InboxHeader.fromJson(Map<String, dynamic> j) {
    final raw = j['buckets'];
    return InboxHeader(
      totalLeads: j['total_leads'] is num
          ? (j['total_leads'] as num).round()
          : 0,
      avgScore: j['avg_score'] is num ? (j['avg_score'] as num).round() : 0,
      buckets: {
        if (raw is Map)
          for (final e in raw.entries)
            e.key.toString(): e.value is num ? (e.value as num).round() : 0,
      },
    );
  }
}

class DedupeResult {
  const DedupeResult({
    required this.duplicate,
    this.contactKey,
    this.name,
    this.assignedToName,
  });

  final bool duplicate;
  final String? contactKey;
  final String? name;

  /// The telecaller the existing lead is assigned to, when the backend knows.
  ///
  /// Without it the warning reads "already in your leads" to someone who,
  /// under per-telecaller scoping, cannot open it — a dead end. Naming the
  /// owner turns it into "call Priya".
  final String? assignedToName;
}

/// One diarized turn of a call transcript.
class TranscriptTurn {
  const TranscriptTurn({
    required this.speaker,
    required this.text,
    this.timestamp,
  });

  final String speaker; // AGENT | USER (telecaller vs lead)
  final String text;

  /// Elapsed time into the call as `MM:SS`, if the backend provided one.
  final String? timestamp;
}

/// `GET /api/calls/{id}/transcript` response: turns + the detected source
/// language (e.g. `"hi"`, `"te"`) used to drive the "View English" toggle.
class TranscriptResult {
  const TranscriptResult({required this.turns, this.language});

  final List<TranscriptTurn> turns;
  final String? language;
}

class TelecallerScore {
  const TelecallerScore({
    required this.score,
    required this.trend,
    required this.trendDirection,
    required this.calls,
    required this.avgLeadScore,
    required this.hotLeads,
    required this.windowDays,
  });

  final int score;
  final int? trend; // null until a prior window exists
  final String trendDirection; // up / down / flat
  final int calls;
  final int avgLeadScore;
  final int hotLeads;
  final int windowDays;

  factory TelecallerScore.fromJson(Map<String, dynamic> j) {
    int toInt(Object? v) => v is num ? v.round() : 0;
    return TelecallerScore(
      score: toInt(j['telecaller_score']),
      trend: j['trend'] is num ? (j['trend'] as num).round() : null,
      trendDirection: (j['trend_direction'] ?? 'flat').toString(),
      calls: toInt(j['calls']),
      avgLeadScore: toInt(j['avg_lead_score']),
      hotLeads: toInt(j['hot_leads']),
      windowDays: toInt(j['window_days']),
    );
  }
}

class ProcessingStage {
  const ProcessingStage({
    required this.key,
    required this.label,
    required this.status,
  });

  final String key; // upload | transcribe | analyse | done
  final String label;
  final String status; // done | active | pending | failed

  factory ProcessingStage.fromJson(Map<String, dynamic> j) => ProcessingStage(
    key: (j['key'] ?? '').toString(),
    label: (j['label'] ?? '').toString(),
    status: (j['status'] ?? 'pending').toString(),
  );
}

class ProcessingStatus {
  const ProcessingStatus({
    required this.callId,
    required this.currentStage,
    required this.percent,
    required this.failed,
    required this.error,
    required this.stages,
  });

  final String callId;
  final String currentStage;
  final int percent;
  final bool failed;
  final String? error;
  final List<ProcessingStage> stages;

  factory ProcessingStatus.fromJson(Map<String, dynamic> j) {
    final raw = j['stages'];
    return ProcessingStatus(
      callId: (j['call_id'] ?? '').toString(),
      currentStage: (j['current_stage'] ?? '').toString(),
      percent: j['percent'] is num ? (j['percent'] as num).round() : 0,
      failed: j['failed'] == true,
      error: j['error']?.toString(),
      stages: [
        if (raw is List)
          for (final s in raw.whereType<Map<String, dynamic>>())
            ProcessingStage.fromJson(s),
      ],
    );
  }
}
