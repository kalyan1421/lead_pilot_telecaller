import 'dart:async' show Timer, unawaited;
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api/api_client.dart';
import '../core/api/api_config.dart';
import '../core/api/api_exception.dart';
import '../core/api/http_api_client.dart';
import '../data/attendance_repository.dart';
import '../data/call_log_repository.dart';
import '../data/follow_up_repository.dart';
import '../data/lead_repository.dart';
import '../data/mock_leads.dart';
import '../data/org_profile_repository.dart';
import '../models/attendance_record.dart';
import '../models/lead.dart';
import '../services/auto_capture_settings.dart';
import '../services/lead_call_matcher.dart';
import '../services/local_call_store.dart';
import '../services/local_follow_up_store.dart';
import '../services/local_lead_override_store.dart';
import '../services/native_call_log_service.dart';
import '../services/notification_service.dart';
import '../services/session_store.dart';
import '../services/user_profile_store.dart';
import 'call_capture.dart';
import 'workflow.dart';

// ─── Backend wiring ───────────────────────────────────────────────────────────

/// The HTTP transport. Swap the implementation here (or override in tests)
/// without touching call sites. Reads the session's JWT fresh on every
/// request so login/logout take effect immediately. Every request's outcome
/// also feeds [serverReachableProvider] so the app-wide "can't reach server"
/// banner (see `app.dart`) reflects real connectivity, not just the leads
/// screen's own fallback-to-mock-data path.
final apiClientProvider = Provider<ApiClient>((ref) {
  final guard = _LogoutGuard();
  return HttpApiClient(
    getToken: () => ref.read(sessionProvider).token,
    onConnectivityOk: () =>
        ref.read(serverReachableProvider.notifier).markReachable(),
    onConnectivityIssue: () =>
        ref.read(serverReachableProvider.notifier).markUnreachable(),
    onUnauthorized: () => _forceLogout(ref, guard),
    renewSession: (stale) => ref.read(sessionProvider.notifier).renew(stale),
  );
});

/// Guards [_forceLogout] against a burst of concurrent 401s. One per
/// [apiClientProvider] instance so it resets cleanly between tests/logins
/// instead of leaking across ProviderContainers like a top-level static would.
class _LogoutGuard {
  bool loggingOut = false;
}

/// A previously-valid session's token was rejected by the backend (expired,
/// signing-secret rotated, etc.) — force a clean logout so the router's
/// session-driven redirect (`app_router.dart`) bounces to `/login` instead of
/// leaving screens stuck on a raw "expired" error or a silent mock-data
/// fallback. Guarded so a burst of concurrent 401s (several screens' fetches
/// racing after the token dies) only logs out once instead of clearing an
/// already-empty session and re-invalidating every provider per request.
///
/// `sessionProvider.isLoggedIn` alone isn't a safe guard — it only flips
/// after `logout()`'s several awaited storage ops finish, so near-simultaneous
/// 401s (e.g. leads + follow-ups + attendance + calls all refetching on the
/// same stale token) would each read `isLoggedIn == true` and independently
/// re-run this whole function. `guard.loggingOut` flips synchronously instead,
/// before any await, so the rest of that burst bails out immediately.
void _forceLogout(Ref ref, _LogoutGuard guard) {
  if (guard.loggingOut || !ref.read(sessionProvider).isLoggedIn) return;
  guard.loggingOut = true;
  unawaited(
    ref
        .read(sessionProvider.notifier)
        .logout()
        .whenComplete(() => guard.loggingOut = false),
  );
  // Mirrors the invalidation list in login_screen.dart / profile_screen.dart.
  ref.invalidate(userProfileProvider);
  ref.invalidate(orgProfileProvider);
  ref.invalidate(leadsProvider);
  ref.invalidate(leadsUsingFallbackProvider);
  ref.invalidate(followUpsProvider);
  ref.invalidate(localCallsProvider);
  ref.invalidate(leadStageProvider);
  ref.invalidate(checklistExtrasProvider);
  ref.invalidate(callNotesProvider);
  ref.invalidate(selectedLeadIdProvider);
  ref.invalidate(telecallerScoreProvider);
  ref.invalidate(attendanceProvider);
}

/// Whether the backend was reachable as of the most recent request — true
/// (optimistic) until proven otherwise. Drives the global "no server
/// connection" banner shown over every screen (see `app.dart`).
final serverReachableProvider =
    NotifierProvider<ServerReachabilityController, bool>(
      ServerReachabilityController.new,
    );

class ServerReachabilityController extends Notifier<bool> {
  Timer? _retryTimer;

  @override
  bool build() {
    ref.onDispose(() {
      _retryTimer?.cancel();
    });
    return true;
  }

  /// Called by [HttpApiClient] whenever a request gets any response below
  /// 500 — proof the server is up, whatever the request's own outcome.
  void markReachable() {
    final wasUnreachable = !state;
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!state) state = true;
    // The banner clearing used to be the only signal — screens that had
    // already fallen back to cached/mock data (inbox) or silently swallowed
    // a failed fetch (follow-ups) just sat there stale until the user
    // manually pulled to refresh. Re-fetch as soon as the server is proven
    // reachable again so "banner gone" actually means "data is live".
    if (wasUnreachable) _refreshAfterReconnect();
  }

  void _refreshAfterReconnect() {
    unawaited(ref.read(leadsProvider.notifier).refresh());
    unawaited(ref.read(followUpsProvider.notifier).refresh());
    unawaited(ref.read(callOutcomeProvider).flush());
    unawaited(ref.read(callCaptureProvider.notifier).drainOutbox());
  }

  /// Called by [HttpApiClient] on a network-layer failure (timeout, socket
  /// error, DNS/transport error) or a 5xx response. Schedules a background
  /// `/health` retry loop so the banner clears itself without the user
  /// having to do anything, once the server/network recovers.
  void markUnreachable() {
    if (state) state = false;
    _scheduleRetry();
  }

  /// Forces an immediate reachability check — wired to the banner's Retry
  /// button so tapping it doesn't just wait for the next background tick.
  Future<void> retryNow() => _attemptRetry();

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 6), _attemptRetry);
  }

  Future<void> _attemptRetry() async {
    if (await _pingHealth()) {
      markReachable();
    } else if (!state) {
      _scheduleRetry();
    }
  }

  static Future<bool> _pingHealth() async {
    try {
      final response = await http
          .get(Uri.parse('${ApiConfig.baseUrl}/health'))
          .timeout(const Duration(seconds: 6));
      return response.statusCode < 500;
    } catch (_) {
      return false;
    }
  }
}

/// Maps the FastAPI "AI layer" responses into the app's domain models.
final leadRepositoryProvider = Provider<LeadRepository>(
  (ref) => LeadRepository(
    ref.watch(apiClientProvider),
    getToken: () => ref.read(sessionProvider).token,
    renewSession: (stale) => ref.read(sessionProvider.notifier).renew(stale),
  ),
);

/// Talks to the attendance (clock in/out) endpoints.
final attendanceRepositoryProvider = Provider<AttendanceRepository>(
  (ref) => AttendanceRepository(ref.watch(apiClientProvider)),
);

/// Talks to the follow-up endpoints.
final followUpRepositoryProvider = Provider<FollowUpRepository>(
  (ref) => FollowUpRepository(ref.watch(apiClientProvider)),
);

/// Talks to the device-call-log sync endpoints.
final callLogRepositoryProvider = Provider<CallLogRepository>(
  (ref) => CallLogRepository(ref.watch(apiClientProvider)),
);

/// Talks to the org-profile endpoint.
final orgProfileRepositoryProvider = Provider<OrgProfileRepository>(
  (ref) => OrgProfileRepository(ref.watch(apiClientProvider)),
);

/// The telecaller's org (name/logo/address/etc.), set up by the founder on
/// the web app — feeds the Profile screen's org card. Resolves to null (not
/// an error state) when mock data is on or the fetch fails, so the screen can
/// quietly fall back to the org name already carried on [sessionProvider].
final orgProfileProvider = FutureProvider<OrgProfile?>((ref) async {
  if (ApiConfig.useMockData) return null;
  try {
    return await ref.read(orgProfileRepositoryProvider).fetch();
  } catch (_) {
    return null;
  }
});

// ─── Leads (inbox) ────────────────────────────────────────────────────────────

/// Holds the inbox lead list. With [ApiConfig.useMockData] off, it hydrates
/// from `GET /api/inbox` and falls back to mock data if the backend is
/// unreachable — so the UI keeps the synchronous `List<Lead>` contract and no
/// screen needs to change.
final leadsProvider = NotifierProvider<LeadsController, List<Lead>>(
  LeadsController.new,
);

/// True when the last inbox fetch failed. [leadsProvider] then holds the
/// last real leads it had (possibly none) — never mock data — and screens
/// show [LpFallbackBanner] with a retry. Use [leadsFallbackMessage] for the
/// banner text so an empty inbox isn't described as "cached data".
final leadsUsingFallbackProvider =
    NotifierProvider<LeadsUsingFallbackController, bool>(
      LeadsUsingFallbackController.new,
    );

String leadsFallbackMessage(List<Lead> leads) =>
    leads.isEmpty ? "Couldn't load your leads" : 'Showing cached data';

class LeadsUsingFallbackController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

/// True while [LeadsController] is running its initial/refresh fetch —
/// screens watch this to show a shimmer skeleton instead of an empty list.
final leadsLoadingProvider = NotifierProvider<LeadsLoadingController, bool>(
  LeadsLoadingController.new,
);

class LeadsLoadingController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

class LeadsController extends Notifier<List<Lead>> {
  /// Locally-saved manual edits, applied on top of whatever the backend/mock
  /// returns so edits persist across restarts and show everywhere.
  Map<String, LeadOverride> _overrides = const {};

  @override
  List<Lead> build() {
    if (ApiConfig.useMockData) {
      _loadOverrides();
      return mockLeads;
    }
    // Kick off the async load; start empty so no stale mock data flashes.
    // Deferred to a microtask: `_load` mutates `leadsLoadingProvider`
    // synchronously as its first step, and Riverpod forbids a provider from
    // modifying another provider while it's still inside its own `build()`.
    Future.microtask(_load);
    return const [];
  }

  Future<void> _loadOverrides() async {
    _overrides = await ref.read(localLeadOverrideStoreProvider).loadAll();
    if (_overrides.isNotEmpty) {
      state = [for (final l in state) _withOverride(l)];
    }
  }

  Lead _withOverride(Lead lead) => _overrides[lead.id]?.applyTo(lead) ?? lead;

  Future<void> _load() async {
    // Signing out rebuilds this provider and replaces [ref]; a load begun for
    // the last account must stop there, not fill in the next one's inbox.
    final ref = this.ref;
    // A force-logout invalidates this provider (see `_forceLogout`), which
    // re-runs `build()` and re-schedules `_load()` here — but the router is
    // about to redirect to `/login` regardless, so fetching (and, on
    // failure, falling back to mock data) would just flash fake leads on
    // whatever screen is still mounted for that one frame.
    if (!ref.mounted || !ref.read(sessionProvider).isLoggedIn) return;
    ref.read(leadsLoadingProvider.notifier).set(true);
    final overrides = await ref.read(localLeadOverrideStoreProvider).loadAll();
    if (!ref.mounted) return;
    _overrides = overrides;
    try {
      final fetched = await ref.read(leadRepositoryProvider).fetchInbox();
      if (!ref.mounted) return;
      state = [for (final l in fetched) _withOverride(l)];
      ref.read(leadsUsingFallbackProvider.notifier).set(false);
    } catch (_) {
      if (!ref.mounted) return;
      // Never show mock leads in a real build: a telecaller could call a
      // sample number or log work against a lead that doesn't exist. Keep
      // whatever real leads are already on screen (a failed refresh must not
      // clobber a working inbox) and raise the flag so the screens show a
      // retry banner. When the server is genuinely unreachable and nothing
      // has loaded, HomeScreen shows its full "can't reach the server" state
      // instead (see serverReachableProvider), so the banner stays off.
      final reachable = ref.read(serverReachableProvider);
      ref
          .read(leadsUsingFallbackProvider.notifier)
          .set(reachable || state.isNotEmpty);
    } finally {
      if (ref.mounted) ref.read(leadsLoadingProvider.notifier).set(false);
    }
  }

  /// Re-fetch the inbox (e.g. pull-to-refresh, or after an upload completes).
  Future<void> refresh() => _load();

  /// Replace a thin inbox card with the fully-enriched lead detail
  /// (memory bubble, call history, objections, script). Called when a lead is
  /// opened. Silently no-ops on failure, leaving the thin card in place.
  Future<void> enrich(String contactKey) async {
    if (ApiConfig.useMockData || contactKey.isEmpty) return;
    try {
      final result = await ref
          .read(leadRepositoryProvider)
          .leadDetailWithStage(contactKey);
      final enriched = _withOverride(result.lead);
      state = [
        for (final lead in state)
          if (lead.id == contactKey) enriched else lead,
        // Reached from the queue or a notification before the inbox refreshed.
        if (!state.any((lead) => lead.id == contactKey)) enriched,
      ];
      // Persist this lead's confirmed backend call history into the local call
      // log so those calls survive a restart and show in My Calls without the
      // lead having to stay open. Scoped to calls THIS telecaller placed, so
      // merely opening a lead that carries another user's / imported call never
      // adds a phantom "call" the user never made. Upsert/merge is downstream.
      final myId = ref.read(sessionProvider).userId;
      unawaited(
        ref
            .read(localCallsProvider.notifier)
            .ingest(callEntriesFromLead(result.lead, currentUserId: myId)),
      );
      // Read back the authoritative kanban stage (server wins) so a move made on
      // the web dashboard is reflected here too. Fail-soft / fire-and-forget.
      final stage = result.stage;
      if (stage != null && stage.isNotEmpty) {
        unawaited(
          ref
              .read(leadStageProvider.notifier)
              .syncFromServer(contactKey, stage),
        );
      }
    } catch (_) {
      /* keep the thin card */
    }
  }

  /// Recompute a contact's memory bubble from all their calls, then re-enrich
  /// so the refreshed bubble shows immediately. Throws on failure so the caller
  /// can surface a toast (unlike [enrich], which is fire-and-forget).
  Future<void> rebuildMemory(String contactKey) async {
    if (ApiConfig.useMockData || contactKey.isEmpty) return;
    await ref.read(leadRepositoryProvider).rebuildMemory(contactKey);
    await enrich(contactKey);
  }

  /// Mark/unmark a contact as a CUSTOMER, then reflect it in the list so the
  /// badge updates without a full refetch.
  ///
  /// The server owns the timestamp (`client_since`), so its answer is what
  /// lands in state — not an optimistic guess. Throws on failure so the caller
  /// can surface a toast rather than silently showing a badge that never
  /// persisted.
  Future<void> setClient(String contactKey, bool isClient) async {
    if (ApiConfig.useMockData || contactKey.isEmpty) return;
    final result = await ref
        .read(leadRepositoryProvider)
        .setClient(contactKey, isClient);
    state = [
      for (final lead in state)
        if (lead.id == contactKey)
          lead.copyWithClient(
            isClient: result.isClient,
            clientSince: result.clientSince,
          )
        else
          lead,
    ];
  }

  /// Persist a manual edit to a lead and reflect it immediately everywhere.
  Future<void> updateLead(String leadId, LeadOverride override) async {
    await ref.read(localLeadOverrideStoreProvider).put(leadId, override);
    _overrides = {..._overrides, leadId: override};
    state = [
      for (final lead in state)
        if (lead.id == leadId) override.applyTo(lead) else lead,
    ];
  }
}

// Follow-ups: locally persisted via SharedPreferences.
// Backend endpoint doesn't exist yet; wire it here when it does.
final followUpsProvider =
    NotifierProvider<FollowUpController, List<FollowUpTask>>(
      FollowUpController.new,
    );

/// True while [FollowUpController] is running its initial/refresh load —
/// screens watch this to show a shimmer skeleton instead of an empty list.
final followUpsLoadingProvider =
    NotifierProvider<FollowUpsLoadingController, bool>(
      FollowUpsLoadingController.new,
    );

class FollowUpsLoadingController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

/// Merges the local follow-up list with the backend's authoritative list so
/// status changes made on another device (same account) propagate:
///  - local-only tasks (no backendId yet — created offline) are kept as-is;
///  - tasks known on both sides adopt the backend's status/schedule, keeping
///    this device's richer display fields. "Done" is sticky (once either side
///    says done it stays done) so a local done still syncing isn't reverted;
///  - tasks that have a backendId but are gone from the backend were deleted
///    on another device → dropped;
///  - backend-only tasks (created elsewhere) are added, with the lead's real
///    name/phone resolved from the inbox where possible.
///
/// Pure (no I/O) so it can be unit-tested directly. [remote] must have been
/// fetched with completed follow-ups included, or done/deleted tasks would be
/// indistinguishable from ones that never existed.
List<FollowUpTask> reconcileFollowUps(
  List<FollowUpTask> local,
  List<FollowUpTask> remote,
  Map<String, Lead> leadsById,
) {
  final remoteById = {
    for (final r in remote)
      if (r.backendId != null) r.backendId!: r,
  };
  final result = <FollowUpTask>[];
  final kept = <String>{};

  for (final t in local) {
    final bid = t.backendId;
    if (bid == null) {
      result.add(t); // never synced — leave it alone
      continue;
    }
    final r = remoteById[bid];
    if (r == null) continue; // deleted on another device
    kept.add(bid);
    final done =
        t.status == FollowUpStatus.done || r.status == FollowUpStatus.done;
    final scheduledAt = r.scheduledAt ?? t.scheduledAt;
    // A task made elsewhere may have been saved before the inbox had loaded,
    // so its name could not be looked up then.
    final lead = t.id.startsWith('srv_') ? leadsById[t.leadId] : null;
    result.add(
      t.copyWith(
        leadName: lead?.name,
        phone: lead?.phone,
        leadId: lead?.id,
        status: done ? FollowUpStatus.done : r.status,
        scheduledAt: scheduledAt,
        dueToday: done ? false : _followUpIsToday(scheduledAt),
      ),
    );
  }

  for (final r in remote) {
    final bid = r.backendId;
    if (bid == null || kept.contains(bid)) continue;
    final lead = r.leadId == null ? null : leadsById[r.leadId];
    final done = r.status == FollowUpStatus.done;
    result.add(
      r.copyWith(
        leadName: lead?.name ?? 'Lead',
        phone: lead?.phone ?? r.phone,
        leadId: lead?.id ?? r.leadId,
        dueToday: done ? false : _followUpIsToday(r.scheduledAt),
      ),
    );
  }

  return result;
}

bool _followUpIsToday(DateTime? dt) {
  if (dt == null) return false;
  final now = DateTime.now();
  return dt.year == now.year && dt.month == now.month && dt.day == now.day;
}

class FollowUpController extends Notifier<List<FollowUpTask>> {
  /// Bumped on every [_load] call so an in-flight one can tell it's been
  /// superseded by a newer call — [schedule] fires `_load()` twice
  /// (immediately, then again once the backend id comes back), and if the
  /// first, slower call's remote round-trip finishes after the second, its
  /// `state = reconciled` would otherwise overwrite the correct
  /// backend-id-bearing state with a stale reconcile computed from a local
  /// snapshot taken before that id was ever assigned.
  int _loadGeneration = 0;

  @override
  List<FollowUpTask> build() {
    // Deferred to a microtask: `_load` mutates `followUpsLoadingProvider`
    // synchronously as its first step, and Riverpod forbids a provider from
    // modifying another provider while it's still inside its own `build()`.
    Future.microtask(_load);
    // Follow-ups made on the server only name their lead by id; the names come
    // with the inbox, which may well arrive second.
    ref.listen(leadsProvider.select((leads) => leads.isNotEmpty), (_, loaded) {
      if (loaded) unawaited(_load());
    });
    return const [];
  }

  Future<void> _load() async {
    final ref = this.ref; // replaced when a logout rebuilds this provider
    if (!ref.mounted) return;
    final generation = ++_loadGeneration;
    ref.read(followUpsLoadingProvider.notifier).set(true);
    try {
      final local = await ref.read(localFollowUpStoreProvider).loadAll();
      if (generation != _loadGeneration || !ref.mounted) {
        return; // superseded — drop this result
      }
      state = local;
      // Arm reminders from the local copy too, not only after the reconcile
      // below: that reconcile is skipped entirely when the device is offline,
      // which is exactly when a telecaller most needs the reminder they
      // scheduled to still fire. Idempotent — it only schedules what the OS
      // does not already have pending.
      unawaited(_syncReminders(local));
      // Reconcile against the backend so status changes made on another device
      // (same telecaller account) propagate: a follow-up marked done or deleted
      // elsewhere is reflected here, not just newly-created ones. Fail-soft —
      // any error leaves the local list untouched.
      try {
        final remote = await ref
            .read(followUpRepositoryProvider)
            .list(includeCompleted: true);
        if (generation != _loadGeneration || !ref.mounted) return;
        // The server names a lead by row id, this device by contact_key.
        final leadsById = {
          for (final l in ref.read(leadsProvider)) ...{
            l.id: l,
            if (l.rowId != null) l.rowId!: l,
          },
        };
        final reconciled = reconcileFollowUps(local, remote, leadsById);
        if (generation != _loadGeneration) return;
        state = reconciled;
        // Persist the merged view so it survives a restart without re-fetching.
        await ref.read(localFollowUpStoreProvider).replaceAll(reconciled);
        // A follow-up created in the founder's web portal or on another device
        // arrives here with no device alarms behind it — only the sheet that
        // creates one locally schedules them. Arm whatever is missing (also
        // recovering alarms an OEM battery manager or a reinstall dropped).
        unawaited(_syncReminders(reconciled));
        unawaited(_sendUnsynced(reconciled));
      } catch (_) {
        // Offline / backend down — local remains the source of truth.
      }
    } finally {
      // Only the most recent call gets to toggle loading off — a superseded
      // call finishing late shouldn't flip it back after the winner already did.
      if (generation == _loadGeneration && ref.mounted) {
        ref.read(followUpsLoadingProvider.notifier).set(false);
      }
    }
  }

  /// Arms device reminders for every still-pending, still-future follow-up
  /// that doesn't already have them. Fail-soft: reminders are a convenience,
  /// and the list itself must render regardless.
  Future<void> _syncReminders(List<FollowUpTask> tasks) async {
    final ref = this.ref;
    try {
      // A callback promised with no signal has no task yet, but must still ring.
      final waiting = await ref.read(outcomeStoreProvider).all();
      if (!ref.mounted) return;
      final leads = {for (final l in ref.read(leadsProvider)) l.id: l.name};
      await NotificationService.instance.syncFollowUpReminders([
        for (final o in waiting)
          if (o.followUpAt != null)
            FollowUpReminderRequest(
              taskId: o.id,
              leadName: leads[o.leadId] ?? 'Lead',
              taskText: 'Call back',
              scheduledAt: o.followUpAt!,
            ),
        for (final t in tasks)
          if (t.status != FollowUpStatus.done && t.scheduledAt != null)
            FollowUpReminderRequest(
              taskId: t.id,
              leadName: t.leadName,
              taskText: t.taskText,
              scheduledAt: t.scheduledAt!,
            ),
      ]);
    } catch (_) {
      // Reminders are best-effort — never let this break the follow-up list.
    }
  }

  /// Arm the reminder for an outcome that has just been saved.
  Future<void> syncReminders() async =>
      _syncReminders(await ref.read(localFollowUpStoreProvider).loadAll());

  /// Pull-to-refresh: re-run the local+remote merge so follow-ups created or
  /// synced from another device (same telecaller account) show up here without
  /// an app restart.
  Future<void> refresh() => _load();

  /// Local write is the source of truth for this screen (matches this app's
  /// existing fail-soft pattern); the backend sync is best-effort so a
  /// flaky/offline connection never blocks scheduling a follow-up.
  Future<void> schedule(FollowUpTask task) async {
    _sending.add(task.id);
    await ref.read(localFollowUpStoreProvider).add(task);
    unawaited(_load());
    try {
      final backendId = await ref
          .read(followUpRepositoryProvider)
          .create(
            leadId: task.leadId,
            note: task.taskText,
            dueAt: task.scheduledAt ?? DateTime.now(),
          );
      if (backendId.isNotEmpty) {
        await ref
            .read(localFollowUpStoreProvider)
            .update(task.copyWith(backendId: backendId));
        unawaited(_load());
      }
    } catch (_) {
      // Fail soft — [_sendUnsynced] retries it on the next successful load.
    } finally {
      _sending.remove(task.id);
    }
  }

  /// Tasks being created on the server right now, so a load that runs in the
  /// meantime does not create them a second time.
  final _sending = <String>{};

  /// Create on the server what was scheduled while offline.
  Future<void> _sendUnsynced(List<FollowUpTask> tasks) async {
    final ref = this.ref;
    // Anything older was never going to be acted on, and would reach the
    // founder as a pile of missed callbacks.
    final oldest = DateTime.now().subtract(const Duration(days: 1));
    final store = ref.read(localFollowUpStoreProvider);
    final repo = ref.read(followUpRepositoryProvider);
    var sent = false;
    for (final candidate in tasks) {
      if (!_isUnsent(candidate, oldest) || !_sending.add(candidate.id)) {
        continue;
      }
      try {
        // [tasks] may be older than a send that has just finished.
        final task = (await store.loadAll())
            .where((t) => t.id == candidate.id && _isUnsent(t, oldest))
            .firstOrNull;
        if (task == null || !ref.mounted) continue;
        final backendId = await repo.create(
          leadId: task.leadId,
          note: task.taskText,
          dueAt: task.scheduledAt!,
        );
        if (backendId.isEmpty) continue;
        await store.update(task.copyWith(backendId: backendId));
        sent = true;
      } catch (_) {
        // Still offline, or the lead is gone. Kept on this phone.
      } finally {
        _sending.remove(candidate.id);
      }
    }
    if (sent) unawaited(_load());
  }

  static bool _isUnsent(FollowUpTask t, DateTime oldest) =>
      t.backendId == null &&
      t.leadId != null &&
      t.status != FollowUpStatus.done &&
      t.scheduledAt?.isAfter(oldest) == true;

  Future<void> markDone(String id) async {
    final backendId = _backendIdFor(id);
    await ref.read(localFollowUpStoreProvider).markDone(id);
    // The device alarms scheduled at creation time (see schedule_call_sheet.dart)
    // have no idea the task is done — without this they fire on schedule anyway,
    // showing reminders for a follow-up the telecaller already completed.
    await NotificationService.instance.cancelFollowUp(id);
    // Reflect immediately. A concurrent reconcile is safe here — "done" is
    // sticky, so even if the backend hasn't recorded it yet the local done
    // isn't reverted.
    unawaited(_load());
    if (backendId != null) {
      try {
        await ref
            .read(followUpRepositoryProvider)
            .setCompleted(backendId, true);
      } catch (_) {
        // Fail soft — local state already reflects "done".
      }
    }
  }

  Future<void> delete(String id) async {
    final backendId = _backendIdFor(id);
    await ref.read(localFollowUpStoreProvider).delete(id);
    // Same reasoning as markDone: the standing device alarms don't know the
    // task was deleted and would otherwise still fire at the original times.
    await NotificationService.instance.cancelFollowUp(id);
    // Reflect the removal immediately in memory.
    state = [
      for (final t in state)
        if (t.id != id) t,
    ];
    if (backendId == null) return; // local-only task, nothing to sync
    try {
      await ref.read(followUpRepositoryProvider).delete(backendId);
      // Only reconcile AFTER the backend delete lands — otherwise the reconcile
      // would see the task still present remotely and re-add it.
      unawaited(_load());
    } catch (_) {
      // Fail soft — it's gone locally; a later successful reconcile (once the
      // backend delete goes through, or if another device already removed it)
      // will finish the job.
    }
  }

  String? _backendIdFor(String id) {
    for (final task in state) {
      if (task.id == id) return task.backendId;
    }
    return null;
  }
}

/// Global call log. Reads ONLY the persisted [localCallsProvider], which holds
/// calls this device has real evidence for (a recording was found for a call
/// that ended), backend history that's been ingested for leads the telecaller
/// actually opened, and — once [CallLogSyncController] has synced — every
/// inbound/outbound/missed call from the device's real call log. Backend lead
/// history is no longer merged live off every enriched lead — that made calls
/// appear merely because a lead was opened, and vanish again on restart (both
/// reported bugs). Sorted newest-first.
/// The loaded window of the call log, newest first.
///
/// No longer every call ever made: [localCallsProvider] pages, and SQLite
/// already returns rows in `called_at DESC` order, so there is nothing left
/// for this to sort. Screens needing a number ACROSS the whole log read
/// [callLogStatsProvider] instead of filtering this — it cannot answer
/// questions about calls it has not loaded.
final callLogProvider = Provider<List<CallLogEntry>>(
  (ref) => ref.watch(localCallsProvider).entries,
);

/// Totals and averages over the ENTIRE call log, computed in SQL.
///
/// The Inbox, Calls and Profile tiles used to derive these by filtering an
/// in-memory list of everything. Once that list became a window, that would
/// have silently under-reported — a telecaller's month-to-date count quietly
/// becoming "month-to-date, among the last 60 calls".
final callLogStatsProvider = FutureProvider<CallLogStats>((ref) async {
  // Keyed on the revision rather than the page: watching the page would
  // re-run these full-table aggregates every time a scroll flipped the
  // loading flag, which is a lot of scanning to arrive at the same numbers.
  ref.watch(callLogRevisionProvider);
  return ref.read(localCallStoreProvider).stats();
});

/// Every locally-recorded call for one lead, straight from the indexed column
/// rather than by scanning a list that no longer holds all of them.
final leadCallsProvider = FutureProvider.autoDispose
    .family<List<CallLogEntry>, String>((ref, leadId) async {
      ref.watch(localCallsProvider);
      return ref.read(localCallStoreProvider).forLead(leadId);
    });

/// The same totals, narrowed to whatever the Calls screen is filtered to.
///
/// Its tiles have always described the rows on screen rather than the whole
/// log — filtering to Inbound changed them — so the filter goes to SQL with
/// the query instead of that behaviour quietly disappearing when the list
/// stopped being fully in memory.
final filteredCallLogStatsProvider = FutureProvider.autoDispose
    .family<CallLogStats, CallLogFilter>((ref, filter) async {
      ref.watch(callLogRevisionProvider);
      return ref.read(localCallStoreProvider).stats(filter: filter);
    });

/// State for [CallLogSyncController] — whether the device call-log permission
/// has been checked/granted yet, and whether a sync is currently running.
/// [checked] gates the Calls screen's permission-prompt card: false until the
/// first check completes, so the prompt doesn't flash before we actually know.
class CallLogSyncState {
  const CallLogSyncState({
    this.checked = false,
    this.permissionGranted = false,
    this.syncing = false,
  });

  final bool checked;
  final bool permissionGranted;
  final bool syncing;

  CallLogSyncState copyWith({
    bool? checked,
    bool? permissionGranted,
    bool? syncing,
  }) => CallLogSyncState(
    checked: checked ?? this.checked,
    permissionGranted: permissionGranted ?? this.permissionGranted,
    syncing: syncing ?? this.syncing,
  );
}

final callLogSyncProvider =
    NotifierProvider<CallLogSyncController, CallLogSyncState>(
      CallLogSyncController.new,
    );

/// Reads the device's native call log (every call, any app) and merges it
/// into [localCallsProvider], then best-effort syncs the new entries to the
/// backend. READ_CALL_LOG is only ever requested when the user explicitly
/// opts in from the Calls screen (see [requestPermissionAndSync]) — never at
/// app start — so the prompt appears in context, not as a surprise at login.
class CallLogSyncController extends Notifier<CallLogSyncState> {
  static const _lastSyncKey = 'native_call_log_last_sync_v1';
  // First-ever sync looks back 90 days — matches the "Call Recordings: 90
  // days" retention window already shown on the Profile screen, so the two
  // numbers the telecaller sees agree with each other.
  static const _firstSyncLookback = Duration(days: 90);

  @override
  CallLogSyncState build() {
    Future.microtask(recheck);
    // Nothing is sent until it is known who the leads are.
    ref.listen(leadsProvider.select((leads) => leads.isNotEmpty), (_, loaded) {
      if (loaded) unawaited(sync());
    });
    return const CallLogSyncState();
  }

  /// Also run when the app comes back: access may have been granted on the
  /// Permissions screen or in the phone's settings.
  Future<void> recheck() async {
    final granted = await ref
        .read(nativeCallLogServiceProvider)
        .hasPermission();
    if (!ref.mounted) return;
    state = state.copyWith(checked: true, permissionGranted: granted);
    if (granted) unawaited(sync());
  }

  /// Explicit user opt-in from the Calls screen's permission-prompt card.
  Future<bool> requestPermissionAndSync() async {
    final granted = await ref
        .read(nativeCallLogServiceProvider)
        .requestPermission();
    state = state.copyWith(checked: true, permissionGranted: granted);
    if (granted) await sync();
    return granted;
  }

  /// Every call is listed on this phone, but only calls with a lead are sent to
  /// the server: the rest are the telecaller's own.
  Future<void> sync() async {
    if (state.syncing || !state.permissionGranted) return;
    state = state.copyWith(syncing: true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastMillis = prefs.getInt(_lastSyncKey);
      final since = lastMillis != null
          ? DateTime.fromMillisecondsSinceEpoch(lastMillis)
          : DateTime.now().subtract(_firstSyncLookback);
      final entries = await ref
          .read(nativeCallLogServiceProvider)
          .fetchSince(since);
      final readAt = DateTime.now().millisecondsSinceEpoch;
      if (entries.isNotEmpty) {
        await ref.read(localCallsProvider.notifier).ingest(entries);
        final leads = ref.read(leadsProvider);
        // Which calls are with leads is unknown until the list has loaded.
        if (leads.isEmpty) return;
        try {
          await ref
              .read(callLogRepositoryProvider)
              .sync(callsWithLeads(entries, leads));
        } catch (_) {
          return; // Already listed here; sent again on the next sync.
        }
      }
      if (!ref.mounted) return;
      await prefs.setInt(_lastSyncKey, readAt);
    } finally {
      state = state.copyWith(syncing: false);
    }

    // The call log is now current, so this is the moment to look for calls the
    // telecaller made or took outside the app. Off unless they opted in, and
    // deliberately after the `syncing` flag is cleared: the sweep does its own
    // uploads and must not hold the Calls screen's spinner open.
    if (ref.read(autoCaptureEnabledProvider)) {
      unawaited(ref.read(callCaptureProvider.notifier).sweepBackfill());
    }
  }
}

/// The calls in [entries] that were to or from one of [leads].
List<CallLogEntry> callsWithLeads(
  List<CallLogEntry> entries,
  List<Lead> leads,
) => [
  for (final e in entries)
    if (LeadCallMatcher.matchInLeads(leads, e.phone) != null) e,
];

/// Builds persist-able call-log entries from an enriched lead's backend call
/// history (only calls with a real timestamp).
///
/// [currentUserId] scopes which backend calls get written into "My Calls":
/// only calls this telecaller actually placed (`placedBy == currentUserId`).
/// This is what stops merely OPENING a lead from adding a phantom call —
/// another user's, an imported, or an unattributed call is skipped. Calls
/// recorded on THIS device still enter the log via the recording-found path,
/// independent of this. Pass null to keep every timestamped call (legacy
/// behaviour, e.g. when the signed-in user isn't known).
List<CallLogEntry> callEntriesFromLead(Lead lead, {String? currentUserId}) => [
  for (final c in lead.history)
    if (c.calledAt != null &&
        (currentUserId == null || c.placedBy == currentUserId))
      CallLogEntry(
        id: c.callId ?? '${lead.id}_${c.calledAt!.millisecondsSinceEpoch}',
        leadName: lead.name,
        phone: lead.phone,
        intent: lead.intent,
        source: lead.source,
        duration: c.duration,
        score: c.score,
        // Backend timestamps come back UTC — store as local so the calls
        // screen's day-grouping and time formatting (which read the
        // DateTime's own fields) show the real local call time.
        calledAt: c.calledAt!.toLocal(),
        leadId: lead.id,
        callId: c.callId,
        sentiment: c.sentiment,
        captureSource: c.captureSource,
      ),
];

// ─── Checklist extras ─────────────────────────────────────────────────────────

/// Real-estate standard pre-call checklist items — shown when the backend
/// returns no checklist for a lead (currently always the case).
const defaultChecklistItems = [
  ChecklistItem(id: '__budget', text: 'Confirm budget range', completed: false),
  ChecklistItem(
    id: '__type',
    text: 'Property type (1BHK / 2BHK / 3BHK)',
    completed: false,
  ),
  ChecklistItem(
    id: '__location',
    text: 'Preferred location / project',
    completed: false,
  ),
  ChecklistItem(id: '__timeline', text: 'Move-in timeline', completed: false),
  ChecklistItem(
    id: '__loan',
    text: 'Loan / financing pre-approval',
    completed: false,
  ),
];

/// Per-lead extra checklist items added by the telecaller via "Add item…".
final checklistExtrasProvider =
    NotifierProvider<
      ChecklistExtrasController,
      Map<String, List<ChecklistItem>>
    >(ChecklistExtrasController.new);

class ChecklistExtrasController
    extends Notifier<Map<String, List<ChecklistItem>>> {
  @override
  Map<String, List<ChecklistItem>> build() => {};

  void addItem(String leadId, String text) {
    final current = {...state};
    final items = List<ChecklistItem>.from(current[leadId] ?? []);
    items.add(
      ChecklistItem(
        id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
        text: text,
        completed: false,
      ),
    );
    current[leadId] = items;
    state = current;
  }
}

/// Telecaller rolling score + trend (Profile / Score tab).
final telecallerScoreProvider = FutureProvider<TelecallerScore>((ref) async {
  if (ApiConfig.useMockData) {
    return const TelecallerScore(
      score: 84,
      trend: 2,
      trendDirection: 'up',
      calls: 23,
      avgLeadScore: 58,
      hotLeads: 4,
      windowDays: 7,
    );
  }
  return ref.read(leadRepositoryProvider).telecallerScore();
});

final callNotesProvider =
    NotifierProvider<CallNotesController, Map<String, String>>(
      CallNotesController.new,
    );

class CallNotesController extends Notifier<Map<String, String>> {
  @override
  Map<String, String> build() => {};

  void setNotes(String leadId, String notes) {
    state = {...state, leadId: notes};
  }
}

final selectedLeadIdProvider =
    NotifierProvider<SelectedLeadIdController, String>(
      SelectedLeadIdController.new,
    );

class SelectedLeadIdController extends Notifier<String> {
  @override
  String build() => ApiConfig.useMockData ? mockLeads.first.id : '';

  void set(String value) {
    state = value;
    // Lazily enrich the opened lead with detail (memory bubble, history, …).
    ref.read(leadsProvider.notifier).enrich(value);
  }
}

final selectedLeadProvider = Provider<Lead>((ref) {
  final leads = ref.watch(leadsProvider);
  final id = ref.watch(selectedLeadIdProvider);
  if (leads.isEmpty) return Lead.empty();
  return leads.firstWhere((lead) => lead.id == id, orElse: Lead.empty);
});

final checklistProvider =
    NotifierProvider<ChecklistController, Map<String, Set<String>>>(
      ChecklistController.new,
    );

class ChecklistController extends Notifier<Map<String, Set<String>>> {
  @override
  Map<String, Set<String>> build() {
    return {
      for (final lead in mockLeads)
        lead.id: lead.checklist
            .where((item) => item.completed)
            .map((item) => item.id)
            .toSet(),
    };
  }

  void toggle(String leadId, String itemId) {
    final current = {...state};
    final selected = {...(current[leadId] ?? <String>{})};
    selected.contains(itemId) ? selected.remove(itemId) : selected.add(itemId);
    current[leadId] = selected;
    state = current;
  }
}

enum CallerChoice { phone, trueCaller, others }

final callerChoiceProvider =
    NotifierProvider<CallerChoiceController, CallerChoice?>(
      CallerChoiceController.new,
    );
final rememberCallerChoiceProvider =
    NotifierProvider<RememberCallerChoiceController, bool>(
      RememberCallerChoiceController.new,
    );

class CallerChoiceController extends Notifier<CallerChoice?> {
  @override
  CallerChoice? build() => null;

  void set(CallerChoice value) => state = value;
}

class RememberCallerChoiceController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

final outboundLeadDraftProvider =
    NotifierProvider<OutboundLeadDraftController, OutboundLeadDraft>(
      OutboundLeadDraftController.new,
    );

class OutboundLeadDraftController extends Notifier<OutboundLeadDraft> {
  Timer? _dedupeDebounce;

  @override
  OutboundLeadDraft build() {
    ref.onDispose(() => _dedupeDebounce?.cancel());
    return const OutboundLeadDraft();
  }

  void updateName(String value) => state = state.copyWith(name: value);

  /// Debounced `GET /api/leads/dedupe` so the "already in your leads"
  /// banner reflects the real backend record, not the unused [dedupe]
  /// wiring this previously had (the repository method existed but nothing
  /// ever called it).
  void updatePhone(String value) {
    state = state.copyWith(phone: value, clearDedupe: true);
    _dedupeDebounce?.cancel();
    final digits = value.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length < 10) return;
    _dedupeDebounce = Timer(
      const Duration(milliseconds: 500),
      () => _checkDedupe(value),
    );
  }

  Future<void> _checkDedupe(String phone) async {
    try {
      final result = await ref.read(leadRepositoryProvider).dedupe(phone);
      // The phone field may have changed again while this was in flight —
      // don't clobber a newer value's state with a stale response.
      if (state.phone != phone) return;
      state = state.copyWith(
        hasDuplicate: result.duplicate,
        dedupeContactKey: result.contactKey,
        dedupeOwnerName: result.assignedToName,
      );
    } catch (_) {
      // Fail soft: this probe is the EARLY warning, not the gate. The gate is
      // the backend's own 409 on save, which fires even when this check never
      // ran (offline while typing, or a teammate saving the same number in
      // the half-second between this response and the tap).
    }
  }

  /// Force the duplicate probe now, skipping the debounce — called after the
  /// backend rejects a save as a duplicate, so the banner and its "view
  /// existing lead" link appear for a check that never got to run.
  Future<void> refreshDedupe() => _checkDedupe(state.phone);

  void updateReason(String value) => state = state.copyWith(reason: value);
  void updateSource(String value) => state = state.copyWith(source: value);
}

// ─── Lead stage pipeline ─────────────────────────────────────────────────────

/// Per-lead CRM pipeline stage, stored locally in SharedPreferences.
/// Key: `lead_stages_v1` → JSON object { leadId: stageName }.
final leadStageProvider =
    NotifierProvider<LeadStageController, Map<String, LeadStage>>(
      LeadStageController.new,
    );

class LeadStageController extends Notifier<Map<String, LeadStage>> {
  static const _key = 'lead_stages_v1';

  @override
  Map<String, LeadStage> build() {
    _load();
    return const {};
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      state = {
        for (final e in map.entries)
          e.key: LeadStageX.fromValue(e.value as String?),
      };
    } catch (_) {}
  }

  Future<void> setStage(
    String leadId,
    LeadStage stage, {
    int? dealValue,
    int? listPrice,
    double? discountPct,
    String? note,
  }) async {
    final previous = state[leadId] ?? LeadStage.newLead;
    // Optimistic local update first (keeps the UI responsive / offline-usable),
    // then push to the backend so the founder's web Kanban sees the move too.
    state = {...state, leadId: stage};
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({for (final e in state.entries) e.key: e.value.value}),
    );
    try {
      await ref
          .read(leadRepositoryProvider)
          .updateLeadStage(
            leadId,
            stage,
            dealValue: dealValue,
            listPrice: listPrice,
            discountPct: discountPct,
            note: note,
          );
    } catch (_) {
      // Roll back rather than fail soft: keeping the optimistic move on a
      // failed request meant the phone and the founder's web Kanban could
      // permanently diverge with no reconciliation path, and a backward
      // move's required note would silently never reach the backend at all.
      // Rethrow so the caller can surface the failure and let the telecaller
      // retry instead of believing the move went through.
      state = {...state, leadId: previous};
      await prefs.setString(
        _key,
        jsonEncode({for (final e in state.entries) e.key: e.value.value}),
      );
      rethrow;
    }
  }

  LeadStage stageFor(String leadId) => state[leadId] ?? LeadStage.newLead;

  /// Read-back: adopt the authoritative server stage (e.g. moved on the web
  /// dashboard) when it differs from what's stored locally. Server wins, mirroring
  /// the follow-ups read-back — the local value was itself pushed to the server on
  /// the last move, so a divergence means someone else changed it.
  Future<void> syncFromServer(String leadId, String serverStageValue) async {
    final stage = LeadStageX.fromValue(serverStageValue);
    if (state[leadId] == stage) return;
    state = {...state, leadId: stage};
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({for (final e in state.entries) e.key: e.value.value}),
    );
  }
}

// ─── Attendance (clock in/out) ────────────────────────────────────────────────

/// UI state for the Profile screen's Attendance card: today's record plus
/// in-flight/error flags for the check-in / check-out actions.
class AttendanceState {
  const AttendanceState({
    this.record,
    this.openPastShifts = const [],
    this.loading = false,
    this.actionInProgress = false,
    this.error,
  });

  /// Today's attendance record, or null until the first fetch resolves.
  final AttendanceRecord? record;

  /// Prior-day shifts the telecaller never checked out of (forgotten), so the
  /// Profile screen can prompt them to close each one.
  final List<AttendanceRecord> openPastShifts;

  /// True while the initial `today()` fetch is in flight.
  final bool loading;

  /// True while a check-in/check-out request is in flight.
  final bool actionInProgress;

  /// Last error message to surface via a snackbar, if any.
  final String? error;

  AttendanceState copyWith({
    AttendanceRecord? record,
    List<AttendanceRecord>? openPastShifts,
    bool? loading,
    bool? actionInProgress,
    String? error,
    bool clearError = false,
  }) {
    return AttendanceState(
      record: record ?? this.record,
      openPastShifts: openPastShifts ?? this.openPastShifts,
      loading: loading ?? this.loading,
      actionInProgress: actionInProgress ?? this.actionInProgress,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// Today's attendance record + check-in/check-out actions for the Profile
/// screen's Attendance card.
final attendanceProvider =
    NotifierProvider<AttendanceController, AttendanceState>(
      AttendanceController.new,
    );

class AttendanceController extends Notifier<AttendanceState> {
  @override
  AttendanceState build() {
    // _load() touches `state` on its very first line (before any `await`), and Dart
    // runs an async function synchronously up to its first `await` — so calling it
    // directly here executes that `state` read/write while build() is still on the
    // stack, before Riverpod has finished initializing this provider ("Tried to read
    // the state of an uninitialized provider"). Future.microtask defers it to run
    // right after build() returns, once the provider is actually initialized.
    Future.microtask(_load);
    return const AttendanceState(loading: true);
  }

  Future<void> _load() async {
    // Same reasoning as `LeadsController._load()`: a force-logout invalidate
    // re-triggers this during the redirect-to-login transition, and without
    // this guard it would surface a raw "Not signed in" error for that frame.
    if (!ref.read(sessionProvider).isLoggedIn) {
      state = state.copyWith(loading: false);
      return;
    }
    state = state.copyWith(loading: true, clearError: true);
    try {
      final repo = ref.read(attendanceRepositoryProvider);
      final record = await repo.today();
      // Prior-day shifts the telecaller never closed. Best-effort: an older
      // backend without /mine must not break the card, so swallow its errors.
      List<AttendanceRecord> openPast = const [];
      try {
        final mine = await repo.mine(days: 7);
        openPast = mine
            .where(
              (r) =>
                  r.checkInAt != null &&
                  r.checkOutAt == null &&
                  r.id != record.id,
            )
            .toList();
      } on ApiException {
        openPast = const [];
      }
      state = state.copyWith(
        record: record,
        openPastShifts: openPast,
        loading: false,
      );
    } on ApiException catch (e) {
      state = state.copyWith(loading: false, error: e.message);
    }
  }

  /// Re-fetch today's record (e.g. pull-to-refresh).
  Future<void> refresh() => _load();

  /// Close a shift from a previous day the telecaller forgot to check out of.
  /// A 409 (already closed) is treated as a harmless race and just refreshes.
  Future<void> closePastShift(String recordId) async {
    state = state.copyWith(actionInProgress: true, clearError: true);
    try {
      await ref.read(attendanceRepositoryProvider).closeShift(recordId);
      await _load();
      state = state.copyWith(actionInProgress: false);
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        await _load();
        state = state.copyWith(actionInProgress: false);
        return;
      }
      state = state.copyWith(actionInProgress: false, error: e.message);
    }
  }

  /// `POST /api/attendance/check-in`. A 409 (already checked in) is treated
  /// as harmless — it just means another tap/device beat this one there, so
  /// state is refreshed instead of surfacing a scary error.
  Future<void> checkIn() async {
    state = state.copyWith(actionInProgress: true, clearError: true);
    try {
      final record = await ref.read(attendanceRepositoryProvider).checkIn();
      state = state.copyWith(record: record, actionInProgress: false);
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        await _load();
        // _load()'s copyWith doesn't touch actionInProgress, so it would
        // otherwise stay stuck true (from the line above) forever — leaving
        // the Check In/Out button permanently disabled/spinning.
        state = state.copyWith(actionInProgress: false);
        return;
      }
      state = state.copyWith(actionInProgress: false, error: e.message);
    }
  }

  /// `POST /api/attendance/check-out`. A 409 (already checked out) is
  /// treated the same harmless way as [checkIn]'s race; a 404 (no check-in
  /// yet today) is surfaced since that's a genuine usage error.
  Future<void> checkOut() async {
    state = state.copyWith(actionInProgress: true, clearError: true);
    try {
      final record = await ref.read(attendanceRepositoryProvider).checkOut();
      state = state.copyWith(record: record, actionInProgress: false);
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        await _load();
        // See the matching comment in checkIn() — actionInProgress must be
        // reset explicitly or the button stays stuck busy after a 409 race.
        state = state.copyWith(actionInProgress: false);
        return;
      }
      state = state.copyWith(actionInProgress: false, error: e.message);
    }
  }
}
