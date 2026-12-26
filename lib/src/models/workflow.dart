import 'lead.dart';

DateTime? _date(Object? raw) =>
    raw is String ? DateTime.tryParse(raw)?.toLocal() : null;

/// Why a lead is in the queue, in the order the server serves them.
enum QueueBucket {
  due('Call back due'),
  hot('Hot lead'),
  fresh('New lead'),
  reEnquiry('Enquired again'),
  revisit('Check in');

  const QueueBucket(this.label);
  final String label;

  static QueueBucket fromValue(String? v) => switch (v) {
    'due' => due,
    'hot' => hot,
    'new' => fresh,
    're_enquiry' => reEnquiry,
    _ => revisit,
  };
}

class QueueItem {
  const QueueItem({
    required this.contactKey,
    required this.name,
    required this.phone,
    required this.bucket,
    required this.reason,
    this.detail,
    this.headline,
    this.nextStep,
    this.suggestedMessage,
  });

  /// What the app calls [Lead.id].
  final String contactKey;
  final String name;
  final String phone;
  final QueueBucket bucket;

  /// The server's sentence for why this person is next.
  final String reason;
  final String? detail;
  final String? headline;
  final String? nextStep;
  final SuggestedMessage? suggestedMessage;

  factory QueueItem.fromJson(Map<String, dynamic> j) => QueueItem(
    contactKey: j['contact_key'] as String? ?? '',
    name: (j['name'] as String?)?.trim().isNotEmpty == true
        ? j['name'] as String
        : j['phone'] as String? ?? 'Lead',
    phone: j['phone'] as String? ?? '',
    bucket: QueueBucket.fromValue(j['bucket'] as String?),
    reason: j['reason'] as String? ?? '',
    detail: j['detail'] as String?,
    headline: j['headline'] as String?,
    nextStep: j['next_step'] as String?,
    suggestedMessage: SuggestedMessage.fromJson(j['suggested_message']),
  );
}

class QueueSnapshot {
  const QueueSnapshot({
    this.items = const [],
    this.total = 0,
    this.calledToday = 0,
    this.skipped = const {},
    this.windowOpen = true,
    this.windowLabel,
    this.savedAt,
  });

  final List<QueueItem> items;
  final int total;
  final int calledToday;

  /// Leads left out and why, so a short queue explains itself.
  final Map<String, int> skipped;
  final bool windowOpen;
  final String? windowLabel;

  /// Set when this is the last saved copy, shown because the server could not
  /// be reached.
  final DateTime? savedAt;

  factory QueueSnapshot.fromJson(Map<String, dynamic> j, {DateTime? savedAt}) {
    final window = j['calling_window'];
    return QueueSnapshot(
      items: [
        for (final i in (j['items'] as List? ?? const []))
          if (i is Map<String, dynamic>) QueueItem.fromJson(i),
      ],
      total: (j['total'] as num?)?.toInt() ?? 0,
      calledToday: (j['called_today'] as num?)?.toInt() ?? 0,
      skipped: {
        for (final e in (j['skipped'] as Map? ?? const {}).entries)
          if (e.value is num) '${e.key}': (e.value as num).toInt(),
      },
      windowOpen: window is! Map || window['open'] != false,
      windowLabel: window is Map ? window['label'] as String? : null,
      savedAt: savedAt,
    );
  }

  QueueSnapshot without(String contactKey) {
    final left = items.where((i) => i.contactKey != contactKey).toList();
    return QueueSnapshot(
      items: left,
      total: total - (items.length - left.length),
      calledToday: calledToday,
      skipped: skipped,
      windowOpen: windowOpen,
      windowLabel: windowLabel,
      savedAt: savedAt,
    );
  }
}

/// The one tap after a call. Wire values and what follows match the backend's
/// `app/services/dispositions.py`.
enum CallOutcome {
  connected('connected', 'We spoke', 'No reminder is set'),
  noAnswer(
    'no_answer',
    'No answer',
    'Comes back in 2 hours, or tomorrow after two in a row',
  ),
  busy('busy', 'Busy', 'Comes back in 2 hours'),
  switchedOff('switched_off', 'Switched off', 'Comes back tomorrow'),
  callBack('call_back', 'Call back later', 'You choose the time'),
  wrongNumber('wrong_number', 'Wrong number', 'Leaves your queue');

  const CallOutcome(this.value, this.label, this.hint);
  final String value;
  final String label;
  final String hint;

  static CallOutcome? fromValue(String? v) {
    for (final o in values) {
      if (o.value == v) return o;
    }
    return null;
  }
}

/// An outcome waiting to reach the server.
class PendingOutcome {
  const PendingOutcome({
    required this.leadId,
    required this.phone,
    required this.outcome,
    required this.callAt,
    required this.searchFrom,
    required this.recordedAt,
    this.followUpAt,
    this.note,
  });

  final String leadId;
  final String phone;
  final CallOutcome outcome;

  /// When the call was started, as far as the app knows. Also identifies the
  /// call, so changing the outcome updates it instead of adding another.
  final DateTime callAt;

  /// The phone's own log is searched for the call between these two times.
  final DateTime searchFrom;
  final DateTime recordedAt;
  final DateTime? followUpAt;
  final String? note;

  String get id => 'app-$leadId-${callAt.millisecondsSinceEpoch}';

  factory PendingOutcome.fromJson(Map<String, dynamic> j) => PendingOutcome(
    leadId: j['lead_id'] as String,
    phone: j['phone'] as String,
    outcome: CallOutcome.fromValue(j['outcome'] as String?)!,
    callAt: DateTime.parse(j['call_at'] as String),
    searchFrom: DateTime.parse(j['search_from'] as String),
    recordedAt: DateTime.parse(j['recorded_at'] as String),
    followUpAt: _date(j['follow_up_at']),
    note: j['note'] as String?,
  );

  Map<String, dynamic> toJson() => {
    'lead_id': leadId,
    'phone': phone,
    'outcome': outcome.value,
    'call_at': callAt.toIso8601String(),
    'search_from': searchFrom.toIso8601String(),
    'recorded_at': recordedAt.toIso8601String(),
    'follow_up_at': followUpAt?.toIso8601String(),
    'note': note,
  };

  /// The entry sent to `/api/call-log/sync`. [device] is the matching call in
  /// the phone's log; without one (no permission, or not logged) the call is
  /// recorded under the app's own id.
  Map<String, dynamic> toSyncEntry(CallLogEntry? device) => {
    'device_call_id': device?.deviceCallId ?? id,
    'phone': device?.phone ?? phone,
    'direction': 'outbound',
    'duration_seconds': device?.duration.inSeconds ?? 0,
    'called_at': (device?.calledAt ?? callAt).toUtc().toIso8601String(),
    'lead_id': leadId,
    'disposition': outcome.value,
    if (followUpAt != null)
      'follow_up_at': followUpAt!.toUtc().toIso8601String(),
    if (note != null && note!.isNotEmpty) 'disposition_note': note,
  };

  /// The latest outgoing call to this number in the search window.
  CallLogEntry? matchIn(List<CallLogEntry> log) {
    final target = _lastTen(phone);
    CallLogEntry? best;
    for (final e in log) {
      if (e.isInbound || e.deviceCallId == null) continue;
      if (_lastTen(e.phone) != target) continue;
      if (e.calledAt.isBefore(searchFrom) || e.calledAt.isAfter(recordedAt)) {
        continue;
      }
      if (best == null || e.calledAt.isAfter(best.calledAt)) best = e;
    }
    return best;
  }

  static String _lastTen(String raw) {
    final d = raw.replaceAll(RegExp(r'[^0-9]'), '');
    return d.length > 10 ? d.substring(d.length - 10) : d;
  }
}

class MessageTemplate {
  const MessageTemplate({
    required this.id,
    required this.name,
    required this.body,
  });

  final String id;
  final String name;
  final String body;

  factory MessageTemplate.fromJson(Map<String, dynamic> j) => MessageTemplate(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    body: j['body'] as String? ?? '',
  );
}

class SharedFile {
  const SharedFile({required this.id, required this.label, required this.kind});

  final String id;
  final String label;
  final String kind;

  factory SharedFile.fromJson(Map<String, dynamic> j) => SharedFile(
    id: j['id'] as String,
    label: j['label'] as String? ?? 'File',
    kind: j['kind'] as String? ?? '',
  );
}

enum VisitStatus {
  scheduled('scheduled', 'Booked'),
  confirmed('confirmed', 'Confirmed'),
  attended('attended', 'Came'),
  noShow('no_show', "Didn't come"),
  cancelled('cancelled', 'Cancelled');

  const VisitStatus(this.value, this.label);
  final String value;
  final String label;

  static VisitStatus fromValue(String? v) =>
      values.firstWhere((s) => s.value == v, orElse: () => scheduled);

  bool get isOpen => this == scheduled || this == confirmed;
}

class Visit {
  const Visit({
    required this.id,
    required this.leadRowId,
    required this.leadName,
    required this.status,
    required this.scheduledAt,
    this.notes,
  });

  final String id;
  final String leadRowId;
  final String leadName;
  final VisitStatus status;
  final DateTime scheduledAt;
  final String? notes;

  static Visit? fromJson(Map<String, dynamic> j) {
    final at = _date(j['scheduled_at']);
    if (at == null) return null;
    return Visit(
      id: j['id'] as String,
      leadRowId: j['lead_id'] as String? ?? '',
      leadName: j['lead_name'] as String? ?? 'Lead',
      status: VisitStatus.fromValue(j['status'] as String?),
      scheduledAt: at,
      notes: j['notes'] as String?,
    );
  }
}
