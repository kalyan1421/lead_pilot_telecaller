enum LeadTemperature { hot, warm, cold }

enum LeadSource { meta, referral, event, inbound, website, organic }

/// CRM pipeline stages for a lead, set manually by the telecaller.
///
/// Mirrors the backend's `Lead.pipeline_stage` / `KANBAN_STAGES` exactly (see
/// `dashboard.py`) so a stage set here round-trips through
/// `PATCH /api/leads/by-contact/{contact_key}/stage` and shows up correctly on
/// the founder web Kanban board, and vice versa.
enum LeadStage {
  newLead,
  assigned,
  contacted,
  interested,
  proposalSent,
  negotiation,
  closedWon,
  closedLost,
  junk,
}

extension LeadStageX on LeadStage {
  /// Wire value — must match the backend's KANBAN_STAGES strings exactly
  /// (e.g. "Proposal Sent", not "proposalSent").
  String get value => switch (this) {
    LeadStage.newLead => 'New',
    LeadStage.assigned => 'Assigned',
    LeadStage.contacted => 'Contacted',
    LeadStage.interested => 'Interested',
    LeadStage.proposalSent => 'Proposal Sent',
    LeadStage.negotiation => 'Negotiation',
    LeadStage.closedWon => 'Closed Won',
    LeadStage.closedLost => 'Closed Lost',
    LeadStage.junk => 'Junk',
  };

  String get label => value;

  /// Terminal, negative-outcome stages — styled the same way `dead` used to be.
  bool get isTerminalNegative =>
      this == LeadStage.closedLost || this == LeadStage.junk;

  static LeadStage fromValue(String? v) => switch (v) {
    'New' => LeadStage.newLead,
    'Assigned' => LeadStage.assigned,
    'Contacted' => LeadStage.contacted,
    'Interested' => LeadStage.interested,
    'Proposal Sent' => LeadStage.proposalSent,
    'Negotiation' => LeadStage.negotiation,
    'Closed Won' => LeadStage.closedWon,
    'Closed Lost' => LeadStage.closedLost,
    'Junk' => LeadStage.junk,
    _ => LeadStage.newLead,
  };
}

/// The lists a "move to stage" picker should offer for [current] within a
/// linear selling pipeline of [working] stages (Closed Won/Lost/Junk are
/// terminal outcomes, not part of that linear progression).
class StagePickerOptions {
  const StagePickerOptions({
    required this.forward,
    required this.backward,
    required this.canCloseWithoutNote,
  });

  /// Reachable with a single tap, no note required.
  final List<LeadStage> forward;

  /// Requires the note step before the move is applied — both an ordinary
  /// backward move within [working], and any reversal of a terminal decision
  /// (Lost/Junk -> Won, or Won -> Lost/Junk).
  final List<LeadStage> backward;

  /// Whether the no-note "Closed Lost / Junk" quick-close buttons should show.
  final bool canCloseWithoutNote;
}

/// Pure classification used by [LeadDetailScreen]'s stage picker — pulled out
/// of the widget so the forward/backward/note-required rules (in particular,
/// the terminal-decision-reversal rule below) can be unit tested directly
/// instead of only through a widget pump.
StagePickerOptions computeStagePickerOptions(
  LeadStage current,
  List<LeadStage> working,
) {
  // Reversing a terminal decision — reopening a Lost/Junk lead straight to
  // Won, or casting a Won deal back to Lost/Junk — is a bigger jump than an
  // ordinary backward move within [working], so it must require a note too,
  // not appear in the no-note forward list. A plain `index` comparison
  // against [working] alone wouldn't catch this, since Closed Won/Lost/Junk
  // aren't part of it.
  final reopensToWon = current.isTerminalNegative;
  final closesFromWon = current == LeadStage.closedWon;

  final forward = <LeadStage>[
    for (final s in working)
      if (s.index > current.index) s,
    if (current != LeadStage.closedWon && !reopensToWon) LeadStage.closedWon,
  ];
  final backward = <LeadStage>[
    for (final s in working)
      if (s.index < current.index) s,
    if (reopensToWon) LeadStage.closedWon,
    if (closesFromWon) ...[LeadStage.closedLost, LeadStage.junk],
  ];
  final canCloseWithoutNote = !current.isTerminalNegative && !closesFromWon;

  return StagePickerOptions(
    forward: forward,
    backward: backward,
    canCloseWithoutNote: canCloseWithoutNote,
  );
}

extension LeadTemperatureX on LeadTemperature {
  /// Wire value used in API payloads, e.g. "hot".
  String get value => name;

  static LeadTemperature fromValue(String? value) => LeadTemperature.values
      .firstWhere((e) => e.name == value, orElse: () => LeadTemperature.cold);
}

extension LeadSourceX on LeadSource {
  String get displayName => switch (this) {
    LeadSource.meta => 'Meta',
    LeadSource.referral => 'Referral',
    LeadSource.event => 'Event',
    LeadSource.inbound => 'Inbound',
    LeadSource.website => 'Website',
    LeadSource.organic => 'Organic',
  };

  /// Wire value used in API payloads, e.g. "meta".
  String get value => name;

  static LeadSource fromValue(String? value) => LeadSource.values.firstWhere(
    (e) => e.name == value,
    orElse: () => LeadSource.organic,
  );
}

class Lead {
  const Lead({
    required this.id,
    required this.name,
    required this.phone,
    required this.score,
    required this.temperature,
    required this.source,
    required this.intent,
    required this.lastContact,
    required this.totalCalls,
    required this.averageScore,
    required this.memory,
    required this.script,
    required this.objections,
    required this.checklist,
    required this.history,
    this.propertyInterest,
    this.nextStep = '',
    this.pendingCommitments = const [],
    this.addedByName,
    this.addedByRole,
    this.isClient = false,
    this.clientSince,
    this.latestCall,
    this.rowId,
    this.dnd = false,
    this.activity = const [],
    this.enquiries = const [],
    this.suggestedMessages = const [],
  });

  final String id;
  final String name;
  final String phone;
  final int score;
  final LeadTemperature temperature;
  final LeadSource source;
  final String intent;
  final DateTime lastContact;
  final int totalCalls;
  final int averageScore;
  final List<MemoryInsight> memory;
  final AiScript script;
  final List<Objection> objections;
  final List<ChecklistItem> checklist;
  final List<CallRecord> history;

  /// Short topic shown in the lead tile timestamp, e.g. "Luxury Villas Search".
  final String? propertyInterest;

  /// The AI's one-line recommended next move for this lead, from the memory
  /// bubble's `next_call_strategy`. Empty when there's no history yet.
  final String nextStep;

  /// Promises the telecaller made that aren't fulfilled yet (memory bubble's
  /// `pending_commitments`) — shown as actionable "Next Steps" items.
  final List<String> pendingCommitments;

  /// Who put this lead in the system, and in what capacity at the time.
  ///
  /// Usually the telecaller themselves, in which case the UI stays quiet. It
  /// earns its space when a founder added the lead and assigned it out: the
  /// person picking up the phone can see where an unfamiliar lead came from
  /// instead of finding it unexplained in their list. Null for leads created
  /// before provenance was tracked — the UI renders nothing rather than
  /// inventing an origin.
  final String? addedByName;
  final String? addedByRole;

  /// Whether this contact is a CUSTOMER, from the backend's
  /// `Lead.client_since`. Deliberately independent of [LeadStage]: a deal that
  /// was reopened after being won leaves the person a client, so this is shown
  /// as its own badge rather than being inferred from the pipeline strip.
  /// Defaults to false so every existing `Lead(...)` call site — mock data,
  /// [Lead.empty], the inbox card mapper — keeps compiling unchanged.
  final bool isClient;
  final DateTime? clientSince;

  /// The most recent analysed call, returned inline with lead detail so the
  /// Lead Detail screen can show the recording and that call's AI analysis
  /// without another request. Null until a call has been analysed.
  final LatestCall? latestCall;

  /// The backend's `Lead.id`. [id] is the contact_key; visits, shares and push
  /// payloads name the row instead. Null until the server has sent it.
  final String? rowId;

  /// This person asked not to be contacted. They stay visible, but the app
  /// must not offer to call or message them.
  final bool dnd;

  /// What happened between calls, newest first: shares, opens and notes.
  final List<LeadActivity> activity;

  /// Every time this person enquired, newest first.
  final List<LeadEnquiry> enquiries;

  /// Messages the founder's automations prepared and nobody has shared yet.
  final List<SuggestedMessage> suggestedMessages;

  /// Narrow copy for the customer flag alone.
  ///
  /// A general `copyWith` on [Lead] would need ~20 nullable parameters and
  /// still couldn't express "set clientSince back to null" without a sentinel
  /// — this is the only mutation the app performs on these two fields, so it
  /// gets a purpose-built copy instead.
  Lead copyWithClient({required bool isClient, DateTime? clientSince}) => Lead(
    id: id,
    name: name,
    phone: phone,
    score: score,
    temperature: temperature,
    source: source,
    intent: intent,
    lastContact: lastContact,
    totalCalls: totalCalls,
    averageScore: averageScore,
    memory: memory,
    script: script,
    objections: objections,
    checklist: checklist,
    history: history,
    propertyInterest: propertyInterest,
    nextStep: nextStep,
    pendingCommitments: pendingCommitments,
    addedByName: addedByName,
    addedByRole: addedByRole,
    isClient: isClient,
    clientSince: isClient ? clientSince : null,
    latestCall: latestCall,
    rowId: rowId,
    dnd: dnd,
    activity: activity,
    enquiries: enquiries,
    suggestedMessages: suggestedMessages,
  );

  /// Safe placeholder used while the inbox is loading or empty, so providers
  /// that must return a non-null [Lead] never throw on an empty list.
  factory Lead.empty() => Lead(
    id: '',
    name: '',
    phone: '',
    score: 0,
    temperature: LeadTemperature.cold,
    source: LeadSource.organic,
    intent: '',
    lastContact: DateTime.fromMillisecondsSinceEpoch(0),
    totalCalls: 0,
    averageScore: 0,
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
  );

  factory Lead.fromJson(Map<String, dynamic> json) => Lead(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    phone: json['phone'] as String? ?? '',
    score: (json['score'] as num?)?.toInt() ?? 0,
    temperature: LeadTemperatureX.fromValue(json['temperature'] as String?),
    source: LeadSourceX.fromValue(json['source'] as String?),
    intent: json['intent'] as String? ?? '',
    lastContact: _parseDate(json['last_contact']),
    totalCalls: (json['total_calls'] as num?)?.toInt() ?? 0,
    averageScore: (json['average_score'] as num?)?.toInt() ?? 0,
    memory: _list(json['memory'], MemoryInsight.fromJson),
    script: json['script'] is Map<String, dynamic>
        ? AiScript.fromJson(json['script'] as Map<String, dynamic>)
        : const AiScript(
            generatedAgo: '',
            openingLine: '',
            keyPoints: [],
            steps: [],
          ),
    objections: _list(json['objections'], Objection.fromJson),
    checklist: _list(json['checklist'], ChecklistItem.fromJson),
    history: _list(json['history'], CallRecord.fromJson),
    propertyInterest: json['property_interest'] as String?,
    isClient: json['is_client'] == true,
    clientSince: _parseNullableDate(json['client_since']),
    latestCall: json['latest_call'] is Map<String, dynamic>
        ? LatestCall.fromJson(json['latest_call'] as Map<String, dynamic>)
        : null,
    nextStep: json['next_step'] as String? ?? '',
    pendingCommitments:
        (json['pending_commitments'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'phone': phone,
    'score': score,
    'temperature': temperature.value,
    'source': source.value,
    'intent': intent,
    'last_contact': lastContact.toIso8601String(),
    'total_calls': totalCalls,
    'average_score': averageScore,
    'memory': memory.map((e) => e.toJson()).toList(),
    'script': script.toJson(),
    'objections': objections.map((e) => e.toJson()).toList(),
    'checklist': checklist.map((e) => e.toJson()).toList(),
    'history': history.map((e) => e.toJson()).toList(),
    'property_interest': propertyInterest,
    'is_client': isClient,
    'client_since': clientSince?.toIso8601String(),
    'latest_call': latestCall?.toJson(),
    'next_step': nextStep,
    'pending_commitments': pendingCommitments,
  };
}

/// One entry on a lead's timeline between calls (the backend's `activity`).
class LeadActivity {
  const LeadActivity({required this.kind, required this.summary, this.at});

  final String kind;
  final String summary;
  final DateTime? at;

  factory LeadActivity.fromJson(Map<String, dynamic> j) => LeadActivity(
    kind: j['kind'] as String? ?? '',
    summary: j['summary'] as String? ?? '',
    at: _parseNullableDate(j['shared_at'])?.toLocal(),
  );

  /// "Shared", never "sent": WhatsApp opens with the text ready and nothing
  /// tells us whether it was sent.
  String get label => switch (kind) {
    'whatsapp_shared' => 'WhatsApp shared: $summary',
    _ => summary,
  };
}

/// A WhatsApp message waiting for the telecaller to check and share.
class SuggestedMessage {
  const SuggestedMessage({
    required this.templateId,
    required this.name,
    this.why = '',
  });

  final String templateId;
  final String name;

  /// What set it off, e.g. "Moved to Interested".
  final String why;

  static SuggestedMessage? fromJson(Object? j) =>
      j is Map && j['template_id'] is String
      ? SuggestedMessage(
          templateId: j['template_id'] as String,
          name: j['template_name'] as String? ?? 'Message',
          why: j['why'] as String? ?? '',
        )
      : null;
}

/// One enquiry from this person (the backend's `enquiries`).
class LeadEnquiry {
  const LeadEnquiry({required this.label, this.source, this.receivedAt});

  final String label;
  final String? source;
  final DateTime? receivedAt;

  factory LeadEnquiry.fromJson(Map<String, dynamic> j) => LeadEnquiry(
    label: j['label'] as String? ?? 'Enquiry',
    source: j['source'] as String?,
    receivedAt: _parseNullableDate(j['received_at'])?.toLocal(),
  );
}

/// The newest analysed call for a lead: the recording plus what the AI heard.
///
/// Mirrors the backend's `latest_call` block, which BOTH lead-detail endpoints
/// emit identically (there's a backend test pinning the two to the same shape),
/// so this one model works regardless of which surface served it.
class LatestCall {
  const LatestCall({
    required this.callId,
    this.timestamp,
    this.hasAudio = false,
    this.durationLabel,
    this.captureSource,
    this.score,
    this.leadVerdict,
    this.sentimentLabel,
    this.headline,
    this.keyPoints = const [],
    this.objectionsRaised = const [],
    this.commitmentsMade = const [],
    this.nextSteps = const [],
  });

  final String callId;
  final DateTime? timestamp;

  /// Whether a recording actually exists. The player is only built when this
  /// is true — otherwise the screen would offer playback that 404s.
  final bool hasAudio;

  /// "MM:SS", derived server-side from the last transcript turn (there is no
  /// duration column), so it's absent for a call with no transcript.
  final String? durationLabel;

  /// "app_call" / "auto_detected_*" / "manual_upload" — lets the UI explain a
  /// call that appeared without the telecaller pressing Call.
  final String? captureSource;

  final int? score;
  final String? leadVerdict;
  final String? sentimentLabel;
  final String? headline;
  final List<String> keyPoints;
  final List<String> objectionsRaised;
  final List<String> commitmentsMade;
  final List<String> nextSteps;

  bool get autoCaptured => captureSource?.startsWith('auto_detected') ?? false;

  static List<String> _strings(dynamic v) => v is List
      ? [
          for (final e in v)
            if (e != null) e.toString(),
        ]
      : const [];

  factory LatestCall.fromJson(Map<String, dynamic> json) {
    final summary = json['call_summary'] is Map<String, dynamic>
        ? json['call_summary'] as Map<String, dynamic>
        : const <String, dynamic>{};
    return LatestCall(
      callId: (json['call_id'] ?? '').toString(),
      timestamp: _parseNullableDate(json['timestamp']),
      hasAudio: json['has_audio'] == true,
      durationLabel: json['duration_label'] as String?,
      captureSource: json['capture_source'] as String?,
      score: (json['score'] as num?)?.round(),
      leadVerdict: json['lead_verdict'] as String?,
      sentimentLabel: json['sentiment_label'] as String?,
      headline: json['headline'] as String?,
      keyPoints: _strings(json['key_points']),
      objectionsRaised: _strings(summary['objections_raised']),
      commitmentsMade: _strings(summary['commitments_made']),
      // next_steps entries are objects ({step, text, action_type,
      // action_label}); the screen only needs their text.
      nextSteps: json['next_steps'] is List
          ? [
              for (final e in (json['next_steps'] as List))
                if (e is Map && (e['text'] ?? e['action_label']) != null)
                  (e['text'] ?? e['action_label']).toString()
                else if (e is String)
                  e,
            ]
          : const [],
    );
  }

  Map<String, dynamic> toJson() => {
    'call_id': callId,
    'timestamp': timestamp?.toIso8601String(),
    'has_audio': hasAudio,
    'duration_label': durationLabel,
    'capture_source': captureSource,
    'score': score,
    'lead_verdict': leadVerdict,
    'sentiment_label': sentimentLabel,
    'headline': headline,
    'key_points': keyPoints,
    'call_summary': {
      'objections_raised': objectionsRaised,
      'commitments_made': commitmentsMade,
    },
    'next_steps': [for (final s in nextSteps) {'text': s}],
  };
}

class MemoryInsight {
  const MemoryInsight({
    required this.text,
    required this.callLabel,
    required this.colorKey,
  });

  final String text;
  final String callLabel;
  final String colorKey;

  factory MemoryInsight.fromJson(Map<String, dynamic> json) => MemoryInsight(
    text: json['text'] as String? ?? '',
    callLabel: json['call_label'] as String? ?? '',
    colorKey: json['color_key'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {
    'text': text,
    'call_label': callLabel,
    'color_key': colorKey,
  };
}

class AiScript {
  const AiScript({
    required this.generatedAgo,
    required this.openingLine,
    required this.keyPoints,
    required this.steps,
  });

  final String generatedAgo;
  final String openingLine;
  final List<String> keyPoints;
  final List<ScriptStep> steps;

  factory AiScript.fromJson(Map<String, dynamic> json) => AiScript(
    generatedAgo: json['generated_ago'] as String? ?? '',
    openingLine: json['opening_line'] as String? ?? '',
    keyPoints: (json['key_points'] as List<dynamic>? ?? [])
        .map((e) => e as String)
        .toList(),
    steps: _list(json['steps'], ScriptStep.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'generated_ago': generatedAgo,
    'opening_line': openingLine,
    'key_points': keyPoints,
    'steps': steps.map((e) => e.toJson()).toList(),
  };
}

class ScriptStep {
  const ScriptStep({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  factory ScriptStep.fromJson(Map<String, dynamic> json) => ScriptStep(
    title: json['title'] as String? ?? '',
    subtitle: json['subtitle'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {'title': title, 'subtitle': subtitle};
}

class Objection {
  const Objection({required this.question, required this.response});

  final String question;
  final String response;

  factory Objection.fromJson(Map<String, dynamic> json) => Objection(
    question: json['question'] as String? ?? '',
    response: json['response'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {'question': question, 'response': response};
}

class ChecklistItem {
  const ChecklistItem({
    required this.id,
    required this.text,
    required this.completed,
  });

  final String id;
  final String text;
  final bool completed;

  factory ChecklistItem.fromJson(Map<String, dynamic> json) => ChecklistItem(
    id: json['id'] as String? ?? '',
    text: json['text'] as String? ?? '',
    completed: json['completed'] as bool? ?? false,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'text': text,
    'completed': completed,
  };
}

class CallRecord {
  const CallRecord({
    required this.title,
    required this.duration,
    required this.score,
    this.calledAt,
    this.leadId,
    this.callId,
    this.placedBy,
    this.sentiment,
    this.captureSource,
    this.hasAudio = false,
  });

  final String title;
  final Duration duration;
  final int score;
  final DateTime? calledAt;

  /// ID of the associated [Lead] — used to build the global call log.
  final String? leadId;

  /// Backend `call_id` for this specific call. Null for a locally-placed call
  /// that hasn't been captured/uploaded yet — those have no stored transcript.
  final String? callId;

  /// Backend `telecaller_id` of whoever placed/uploaded this call. Used to keep
  /// only the signed-in telecaller's own calls in "My Calls" — so opening a
  /// lead that carries another user's (or an imported) call adds nothing.
  final String? placedBy;

  /// Real per-call sentiment — "positive" | "neutral" | "negative", or null
  /// when the call has no sentiment signal yet (not analyzed, or analysis
  /// failed). Backed by the backend's `call_sentiment_label()`, not a score
  /// threshold — see the "Positive Calls" stat on the inbox screen.
  final String? sentiment;

  /// Backend `capture_source` — how this call's recording reached us. See
  /// [CallLogEntry.captureSource].
  final String? captureSource;

  /// Whether a RECORDING exists for this call — distinct from having a
  /// [callId]. A call can carry analysis with no reachable audio, so the
  /// history row offers playback off this rather than off `callId != null`.
  final bool hasAudio;

  factory CallRecord.fromJson(Map<String, dynamic> json) => CallRecord(
    title: json['title'] as String? ?? '',
    duration: Duration(
      seconds: (json['duration_seconds'] as num?)?.toInt() ?? 0,
    ),
    score: (json['score'] as num?)?.toInt() ?? 0,
    calledAt: json['called_at'] != null
        ? DateTime.tryParse(json['called_at'] as String)
        : null,
    leadId: json['lead_id'] as String?,
    callId: json['call_id'] as String?,
    placedBy: json['telecaller_id'] as String?,
    sentiment: json['sentiment'] as String?,
    captureSource: json['capture_source'] as String?,
    hasAudio: json['has_audio'] == true,
  );

  Map<String, dynamic> toJson() => {
    'title': title,
    'duration_seconds': duration.inSeconds,
    'score': score,
    'called_at': calledAt?.toIso8601String(),
    'lead_id': leadId,
    'call_id': callId,
    'telecaller_id': placedBy,
    'sentiment': sentiment,
    'capture_source': captureSource,
    'has_audio': hasAudio,
  };
}

// ─── Follow-up tasks ──────────────────────────────────────────────────────────

enum FollowUpStatus { overdue, pending, done }

extension FollowUpStatusX on FollowUpStatus {
  /// Wire value used in API payloads, e.g. "overdue".
  String get value => name;

  static FollowUpStatus fromValue(String? value) => FollowUpStatus.values
      .firstWhere((e) => e.name == value, orElse: () => FollowUpStatus.pending);
}

class FollowUpTask {
  const FollowUpTask({
    required this.id,
    required this.taskText,
    required this.leadName,
    this.phone,
    this.leadId,
    required this.status,
    this.dueLabel,
    this.dueToday = false,
    this.scheduledAt,
    this.note,
    this.backendId,
  });

  final String id;
  final String taskText;
  final String leadName;
  final String? phone;

  /// ID of the associated [Lead] — used for navigation to lead detail.
  final String? leadId;
  final FollowUpStatus status;
  final String? dueLabel;

  /// True when this task is due on today's date (used for tab filtering).
  final bool dueToday;

  /// When the follow-up is scheduled — null means unscheduled.
  final DateTime? scheduledAt;

  /// Optional telecaller note saved alongside the scheduled call.
  final String? note;

  /// The backend `FollowUp.id`, set once this task has synced to
  /// `/api/follow-ups`. Null means it only exists locally so far (created
  /// offline, or the initial sync call failed) — mark-done/delete then only
  /// update the local copy until a future sync reconciles it.
  final String? backendId;

  FollowUpTask copyWith({
    String? id,
    String? taskText,
    String? leadName,
    String? phone,
    String? leadId,
    FollowUpStatus? status,
    String? dueLabel,
    bool? dueToday,
    DateTime? scheduledAt,
    String? note,
    String? backendId,
  }) => FollowUpTask(
    id: id ?? this.id,
    taskText: taskText ?? this.taskText,
    leadName: leadName ?? this.leadName,
    phone: phone ?? this.phone,
    leadId: leadId ?? this.leadId,
    status: status ?? this.status,
    dueLabel: dueLabel ?? this.dueLabel,
    dueToday: dueToday ?? this.dueToday,
    scheduledAt: scheduledAt ?? this.scheduledAt,
    note: note ?? this.note,
    backendId: backendId ?? this.backendId,
  );

  factory FollowUpTask.fromJson(Map<String, dynamic> json) => FollowUpTask(
    id: json['id'] as String? ?? '',
    taskText: json['task_text'] as String? ?? '',
    leadName: json['lead_name'] as String? ?? '',
    phone: json['phone'] as String?,
    leadId: json['lead_id'] as String?,
    status: FollowUpStatusX.fromValue(json['status'] as String?),
    dueLabel: json['due_label'] as String?,
    dueToday: json['due_today'] as bool? ?? false,
    scheduledAt: json['scheduled_at'] != null
        ? DateTime.tryParse(json['scheduled_at'] as String)
        : null,
    note: json['note'] as String?,
    backendId: json['backend_id'] as String?,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'task_text': taskText,
    'lead_name': leadName,
    'phone': phone,
    'lead_id': leadId,
    'status': status.value,
    'due_label': dueLabel,
    'due_today': dueToday,
    'scheduled_at': scheduledAt?.toIso8601String(),
    'note': note,
    'backend_id': backendId,
  };
}

// ─── Global call log ──────────────────────────────────────────────────────────

class CallLogEntry {
  const CallLogEntry({
    required this.id,
    required this.leadName,
    required this.phone,
    required this.intent,
    required this.source,
    required this.duration,
    required this.score,
    required this.calledAt,
    this.isInbound = false,
    this.leadId,
    this.callId,
    this.deviceCallId,
    this.sentiment,
    this.captureSource,
    this.hasAudio = false,
  });

  final String id;
  final String leadName;
  final String phone;
  final String intent;
  final LeadSource source;
  final Duration duration;
  final int score;
  final DateTime calledAt;
  final bool isInbound;

  /// Lead ID — used to navigate from call log to lead detail.
  final String? leadId;

  /// Backend `call_id` once the recording has been uploaded/transcribed. Null
  /// for a call only observed locally so far. Used as the stable identity when
  /// de-duplicating the persisted call log against backend history.
  final String? callId;

  /// The device's native call-log row id (from the `call_log` plugin), set
  /// only for entries read from the phone's real call history — used as the
  /// dedup/sync identity for those entries (a call placed through the app's
  /// own dialer has no device id until the OS call log catches up with it).
  final String? deviceCallId;

  /// Real per-call sentiment — "positive" | "neutral" | "negative", or null
  /// when there's no sentiment signal yet (not analyzed — including every
  /// device-call-log/native entry, which never has backend analysis at all).
  final String? sentiment;

  /// How this call's recording was captured — "app_call" when the telecaller
  /// placed it from the app, "auto_detected_backfill"/"auto_detected_realtime"
  /// when the app picked up a call made or taken outside it. Null for a call
  /// with no uploaded recording (every native call-log entry, until one is).
  final String? captureSource;

  /// True for a call the app picked up on its own. Drives the "Auto" badge —
  /// a call appearing in the log that the telecaller never started from here
  /// should say so.
  bool get isAutoDetected => captureSource?.startsWith('auto_detected') ?? false;

  /// Whether a RECORDING exists for this call — distinct from merely having a
  /// [callId]. A call can carry analysis with no reachable audio, so the list
  /// shows a play affordance off this rather than off `callId != null`.
  /// Defaults to false: a locally-logged call that hasn't been uploaded yet
  /// has nothing to play, and claiming otherwise would offer a dead button.
  final bool hasAudio;

  CallLogEntry copyWith({
    Duration? duration,
    int? score,
    DateTime? calledAt,
    String? callId,
    String? leadName,
    String? phone,
    String? intent,
    LeadSource? source,
    bool? isInbound,
    String? deviceCallId,
    String? sentiment,
    String? captureSource,
    bool? hasAudio,
  }) => CallLogEntry(
    id: id,
    leadName: leadName ?? this.leadName,
    phone: phone ?? this.phone,
    intent: intent ?? this.intent,
    source: source ?? this.source,
    duration: duration ?? this.duration,
    score: score ?? this.score,
    calledAt: calledAt ?? this.calledAt,
    isInbound: isInbound ?? this.isInbound,
    leadId: leadId,
    callId: callId ?? this.callId,
    deviceCallId: deviceCallId ?? this.deviceCallId,
    sentiment: sentiment ?? this.sentiment,
    captureSource: captureSource ?? this.captureSource,
    hasAudio: hasAudio ?? this.hasAudio,
  );

  factory CallLogEntry.fromJson(Map<String, dynamic> json) => CallLogEntry(
    id: json['id'] as String? ?? '',
    leadName: json['lead_name'] as String? ?? '',
    phone: json['phone'] as String? ?? '',
    intent: json['intent'] as String? ?? '',
    source: LeadSourceX.fromValue(json['source'] as String?),
    duration: Duration(
      seconds: (json['duration_seconds'] as num?)?.toInt() ?? 0,
    ),
    score: (json['score'] as num?)?.toInt() ?? 0,
    calledAt: _parseDate(json['called_at']),
    isInbound: json['is_inbound'] as bool? ?? false,
    leadId: json['lead_id'] as String?,
    callId: json['call_id'] as String?,
    deviceCallId: json['device_call_id'] as String?,
    sentiment: json['sentiment'] as String?,
    captureSource: json['capture_source'] as String?,
    hasAudio: json['has_audio'] == true,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'lead_name': leadName,
    'phone': phone,
    'intent': intent,
    'source': source.value,
    'duration_seconds': duration.inSeconds,
    'score': score,
    'called_at': calledAt.toIso8601String(),
    'is_inbound': isInbound,
    'lead_id': leadId,
    'call_id': callId,
    'device_call_id': deviceCallId,
    'sentiment': sentiment,
    'capture_source': captureSource,
    'has_audio': hasAudio,
  };
}

// ─── Outbound draft ───────────────────────────────────────────────────────────

class OutboundLeadDraft {
  const OutboundLeadDraft({
    this.name = '',
    this.phone = '',
    this.reason = '',
    this.source = '',
    this.hasDuplicate = false,
    this.dedupeContactKey,
    this.dedupeOwnerName,
  });

  final String name;
  final String phone;
  final String reason;
  final String source;
  final bool hasDuplicate;

  /// contact_key of the existing lead this phone number already matches
  /// (from the last `dedupe()` check) — where the "View existing lead" link
  /// on the duplicate-warning banner navigates to.
  final String? dedupeContactKey;

  /// Telecaller who owns that existing lead, when known — shown in the banner
  /// so a duplicate points at a person to talk to, not just a dead end.
  final String? dedupeOwnerName;

  OutboundLeadDraft copyWith({
    String? name,
    String? phone,
    String? reason,
    String? source,
    bool? hasDuplicate,
    String? dedupeContactKey,
    String? dedupeOwnerName,

    /// Resets [hasDuplicate]/[dedupeContactKey] regardless of the params
    /// above — needed since a plain `?? this.x` copyWith can't express
    /// "clear to null" for a nullable field.
    bool clearDedupe = false,
  }) {
    return OutboundLeadDraft(
      name: name ?? this.name,
      phone: phone ?? this.phone,
      reason: reason ?? this.reason,
      source: source ?? this.source,
      hasDuplicate: clearDedupe ? false : (hasDuplicate ?? this.hasDuplicate),
      dedupeContactKey: clearDedupe
          ? null
          : (dedupeContactKey ?? this.dedupeContactKey),
      dedupeOwnerName: clearDedupe
          ? null
          : (dedupeOwnerName ?? this.dedupeOwnerName),
    );
  }

  factory OutboundLeadDraft.fromJson(Map<String, dynamic> json) =>
      OutboundLeadDraft(
        name: json['name'] as String? ?? '',
        phone: json['phone'] as String? ?? '',
        reason: json['reason'] as String? ?? '',
        source: json['source'] as String? ?? '',
        hasDuplicate: json['has_duplicate'] as bool? ?? false,
      );

  /// Shape sent to the backend when creating an outbound lead.
  Map<String, dynamic> toJson() => {
    'name': name,
    'phone': phone,
    'reason': reason,
    'source': source,
  };
}

// ─── JSON helpers ─────────────────────────────────────────────────────────────

/// Maps a JSON list (or null) into a typed list using [fromJson] per element.
List<T> _list<T>(Object? raw, T Function(Map<String, dynamic>) fromJson) {
  if (raw is! List) return const [];
  return raw
      .whereType<Map<String, dynamic>>()
      .map(fromJson)
      .toList(growable: false);
}

/// Parses an ISO-8601 date string, falling back to the epoch when absent.
DateTime _parseDate(Object? raw) {
  if (raw is String) {
    return DateTime.tryParse(raw) ?? DateTime.fromMillisecondsSinceEpoch(0);
  }
  return DateTime.fromMillisecondsSinceEpoch(0);
}

/// Like [_parseDate] but keeps "absent" distinguishable from "the epoch".
/// `client_since` and a call's `timestamp` are genuinely optional, and an
/// epoch fallback would render as 1 Jan 1970 on screen.
DateTime? _parseNullableDate(Object? raw) =>
    raw is String ? DateTime.tryParse(raw) : null;
