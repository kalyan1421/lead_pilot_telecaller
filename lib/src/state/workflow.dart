import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api/api_config.dart';
import '../core/api/api_exception.dart';
import '../data/workflow_repository.dart';
import '../models/lead.dart';
import '../models/workflow.dart';
import '../services/native_call_log_service.dart';
import '../services/session_store.dart';
import '../services/unsent_work.dart';
import 'providers.dart';

final workflowRepositoryProvider = Provider<WorkflowRepository>(
  (ref) => WorkflowRepository(ref.watch(apiClientProvider)),
);

// ─── Queue ────────────────────────────────────────────────────────────────────

final queueProvider = AsyncNotifierProvider<QueueController, QueueSnapshot>(
  QueueController.new,
);

/// Who to call next, as ranked by the server. The last answer is kept on the
/// phone so a telecaller with no signal can carry on down the list.
class QueueController extends AsyncNotifier<QueueSnapshot> {
  static const _cacheKey = 'queue_snapshot_v1';

  @override
  Future<QueueSnapshot> build() {
    // Rebuilt for each account, so nobody sees the last person's queue.
    final user = ref.watch(sessionProvider.select((s) => s.userId));
    if (user == null || ApiConfig.useMockData) {
      return Future.value(const QueueSnapshot());
    }
    return _fetch();
  }

  Future<QueueSnapshot> _fetch() async {
    final ref = this.ref;
    final prefs = await SharedPreferences.getInstance();
    try {
      final body = await ref.read(workflowRepositoryProvider).queue();
      // Logged out meanwhile: the phone has been wiped, so leave it that way.
      if (!ref.mounted) return const QueueSnapshot();
      await prefs.setString(
        _cacheKey,
        jsonEncode({
          'saved_at': DateTime.now().toIso8601String(),
          'body': body,
        }),
      );
      return await _withoutPending(QueueSnapshot.fromJson(body));
    } catch (_) {
      if (!ref.mounted) return const QueueSnapshot();
      final raw = prefs.getString(_cacheKey);
      if (raw == null) rethrow;
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      return _withoutPending(
        QueueSnapshot.fromJson(
          saved['body'] as Map<String, dynamic>,
          savedAt: DateTime.parse(saved['saved_at'] as String),
        ),
      );
    }
  }

  /// People already called whose outcome has not reached the server yet.
  Future<QueueSnapshot> _withoutPending(QueueSnapshot queue) async {
    if (!ref.mounted) return queue;
    for (final p in await ref.read(outcomeStoreProvider).all()) {
      queue = queue.without(p.leadId);
    }
    return queue;
  }

  Future<void> refresh() async {
    final ref = this.ref;
    final next = await AsyncValue.guard(_fetch);
    if (ref.mounted) state = next;
  }

  /// Drop someone at once, ahead of the server's next answer.
  void remove(String contactKey) {
    final current = state.value;
    if (current != null) state = AsyncData(current.without(contactKey));
  }
}

// ─── Call outcomes ────────────────────────────────────────────────────────────

/// Outcomes not yet accepted by the server, kept across restarts.
class OutcomeStore {
  static const _key = UnsentWork.outcomesKey;

  Future<List<PendingOutcome>> all() async {
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null) return const [];
    try {
      return [
        for (final e in jsonDecode(raw) as List)
          PendingOutcome.fromJson(e as Map<String, dynamic>),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> put(PendingOutcome outcome) async => _write([
    for (final o in await all())
      if (o.id != outcome.id) o,
    outcome,
  ]);

  /// Removes exactly this record: a correction saved while the first answer
  /// was being sent has the same id and must survive.
  Future<void> remove(PendingOutcome sent) async => _write([
    for (final o in await all())
      if (o.id != sent.id || o.recordedAt != sent.recordedAt) o,
  ]);

  Future<void> _write(List<PendingOutcome> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode([for (final o in list) o.toJson()]));
  }
}

final outcomeStoreProvider = Provider<OutcomeStore>((_) => OutcomeStore());

/// When each lead was last dialled from this app.
final dialledAtProvider = Provider<Map<String, DateTime>>((_) => {});

final callOutcomeProvider = Provider<CallOutcomeService>(CallOutcomeService.new);

class CallOutcomeService {
  CallOutcomeService(this._ref);

  final Ref _ref;
  Future<void>? _sending;

  /// Save first, then send: the tap is never lost to a bad connection.
  Future<void> record(PendingOutcome outcome) async {
    await _ref.read(outcomeStoreProvider).put(outcome);
    _ref.read(queueProvider.notifier).remove(outcome.leadId);
    if (outcome.followUpAt != null) {
      unawaited(_ref.read(followUpsProvider.notifier).syncReminders());
    }
    unawaited(flush());
  }

  /// Send everything waiting. Safe to call at any time.
  Future<void> flush() =>
      _sending ??= _flush().whenComplete(() => _sending = null);

  Future<void> _flush() async {
    if (!_ref.read(sessionProvider).isLoggedIn) return;
    final store = _ref.read(outcomeStoreProvider);
    final repo = _ref.read(workflowRepositoryProvider);
    var sent = false;
    // Re-read each time round, to pick up a tap made while sending.
    for (var next = await store.all(); next.isNotEmpty; next = await store.all()) {
      final outcome = next.first;
      var log = const <CallLogEntry>[];
      try {
        log = await _ref
            .read(nativeCallLogServiceProvider)
            .fetchSince(outcome.searchFrom);
      } catch (_) {
        // An unreadable call log must not hold the outcome back.
      }
      try {
        await repo.sendOutcome(outcome.toSyncEntry(outcome.matchIn(log)));
        sent = true;
      } on ApiException catch (e) {
        final code = e.statusCode ?? 0;
        // Only a request the server can never accept is dropped.
        if (code != 400 && code != 422) break;
      }
      await store.remove(outcome);
    }
    if (!sent || !_ref.mounted) return;
    unawaited(_ref.read(queueProvider.notifier).refresh());
    unawaited(_ref.read(followUpsProvider.notifier).refresh());
  }
}

// ─── Visits, templates and files ──────────────────────────────────────────────

/// Visits from the start of yesterday on, so one that has just passed can
/// still be marked.
final visitsProvider = FutureProvider.autoDispose<List<Visit>>((ref) {
  final now = DateTime.now();
  return ref
      .read(workflowRepositoryProvider)
      .visits(from: DateTime(now.year, now.month, now.day - 1));
});

final templatesProvider = FutureProvider.autoDispose<List<MessageTemplate>>(
  (ref) => ref.read(workflowRepositoryProvider).templates(),
);

final filesProvider = FutureProvider.autoDispose<List<SharedFile>>(
  (ref) => ref.read(workflowRepositoryProvider).files(),
);

/// Record that a lead asked not to be contacted, everywhere it shows.
Future<void> markDoNotCall(WidgetRef ref, String leadId) async {
  await ref.read(workflowRepositoryProvider).markDoNotCall(leadId);
  ref.read(queueProvider.notifier).remove(leadId);
  await ref.read(leadsProvider.notifier).enrich(leadId);
}

/// What to tell someone when an action failed.
String workflowError(Object e, String fallback) =>
    e is ApiException && (e.statusCode ?? 500) < 500
    ? e.detail ?? fallback
    : '$fallback. Check your connection and try again.';
