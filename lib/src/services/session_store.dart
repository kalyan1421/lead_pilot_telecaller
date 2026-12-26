import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../core/api/api_config.dart';
import '../core/api/api_endpoints.dart';
import '../core/api/http_api_client.dart' show SessionRenewal;

import 'call_actions.dart' show saveCallerDirectory, stopCallDetection;
import 'local_database.dart';

import 'notification_service.dart';
import 'push_notification_service.dart';
import 'unsent_work.dart';

/// The logged-in telecaller's identity + JWT. Models server identity (who is
/// this, what org, what role) — deliberately separate from
/// `user_profile_store.dart`, which only models local display preferences.
class Session {
  const Session({
    this.token,
    this.userId,
    this.name,
    this.email,
    this.role,
    this.orgName,
    this.mustResetPassword = false,
    this.restoring = false,
  });

  final String? token;
  final String? userId;
  final String? name;
  final String? email;
  final String? role;
  final String? orgName;
  final bool mustResetPassword;

  /// True only while secure storage is being checked on a cold app start.
  /// Prevents the router from briefly rendering Login for an existing session.
  final bool restoring;

  bool get isLoggedIn => token != null;

  static const empty = Session();
  static const restoringSession = Session(restoring: true);
}

/// Persists the session in the platform keychain/keystore (not
/// SharedPreferences — a JWT is a real secret) and exposes it reactively so
/// the router and [HttpApiClient] can read the current token.
class SessionController extends Notifier<Session> {
  static const _storage = FlutterSecureStorage();
  static const _tokenKey = 'leadpilot_token';
  static const _userKey = 'leadpilot_user';
  static const _refreshKey = 'leadpilot_refresh_token';

  /// Overridden in tests.
  static http.Client Function() httpClient = http.Client.new;

  Future<SessionRenewal>? _renewing;

  /// Expired tokens this login has already replaced. A token that is neither
  /// current nor in here belongs to an earlier login on this phone.
  final _replacedTokens = <String>{};

  /// True from the moment signing out starts until it is done.
  bool _signedOut = false;

  @override
  Session build() {
    // Fire-and-forget: expose an explicit restoring state so the app can show
    // branding instead of flashing the logged-out route.
    unawaited(_restore());
    return Session.restoringSession;
  }

  Future<void> _restore() async {
    try {
      final token = await _storage.read(key: _tokenKey);
      final userJson = await _storage.read(key: _userKey);
      if (!ref.mounted) return;
      if (token == null || userJson == null) {
        state = Session.empty;
        return;
      }
      final user = jsonDecode(userJson) as Map<String, dynamic>;
      state = _sessionFrom(token, user);
      // Also covers a cold app start with an already-logged-in session (not
      // just a fresh login below) — the backend's stored FCM token could be
      // stale from a reinstall, or never set if this device registered before
      // push notifications existed.
      unawaited(PushNotificationService.instance.registerTokenIfNeeded(token));
    } catch (_) {
      // A corrupt/invalidated Android keystore value must not leave the splash
      // spinning forever. Fall back to a clean login state.
      if (ref.mounted) state = Session.empty;
    }
  }

  /// Called after a successful `POST /api/auth/login` with the raw response.
  Future<void> setSession({
    required String token,
    required Map<String, dynamic> user,
    String? refreshToken,
  }) async {
    _signedOut = false;
    _replacedTokens.clear();
    await UnsentWork.restore(user['id'] as String?);
    await _store(token: token, user: user, refreshToken: refreshToken);
  }

  Future<void> _store({
    required String token,
    required Map<String, dynamic> user,
    String? refreshToken,
  }) => _storing = _write(token, user, refreshToken);

  /// The last write of a login. Signing out waits for it, or the end of the
  /// write would put back what signing out had just deleted.
  Future<void>? _storing;

  Future<void> _write(
    String token,
    Map<String, dynamic> user,
    String? refreshToken,
  ) async {
    if (refreshToken != null) {
      await _storage.write(key: _refreshKey, value: refreshToken);
    }
    await _storage.write(key: _tokenKey, value: token);
    await _storage.write(key: _userKey, value: jsonEncode(user));
    state = _sessionFrom(token, user);
    unawaited(PushNotificationService.instance.registerTokenIfNeeded(token));
  }

  /// Trade the refresh token for a new session after [staleToken] expired.
  ///
  /// One renewal at a time, shared by every request that failed together: the
  /// server treats a refresh token presented twice as stolen and signs the
  /// whole login out.
  ///
  /// A late failure from a login that has since ended is `unavailable`: it
  /// must not be retried as the next account, nor sign that account out.
  Future<SessionRenewal> renew(String staleToken) {
    if (state.token != staleToken) {
      return Future.value(
        state.isLoggedIn && _replacedTokens.contains(staleToken)
            ? SessionRenewal.renewed
            : SessionRenewal.unavailable,
      );
    }
    return _renewing ??= _renew(
      staleToken,
    ).whenComplete(() => _renewing = null);
  }

  Future<SessionRenewal> _renew(String staleToken) async {
    final client = httpClient();
    try {
      final refresh = await _storage.read(key: _refreshKey);
      if (refresh == null) return SessionRenewal.rejected;
      final response = await client
          .post(
            ApiConfig.uri(ApiEndpoints.refreshSession),
            headers: ApiConfig.defaultHeaders,
            body: jsonEncode({'refresh_token': refresh}),
          )
          .timeout(ApiConfig.timeout);
      // Signed out, or someone else signed in, while this was in flight.
      if (_signedOut || state.token != staleToken) {
        return SessionRenewal.unavailable;
      }
      if (response.statusCode == 401) return SessionRenewal.rejected;
      if (response.statusCode != 200) return SessionRenewal.unavailable;
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      _replacedTokens.add(staleToken);
      await _store(
        token: body['access_token'] as String,
        user: body['user'] as Map<String, dynamic>,
        refreshToken: body['refresh_token'] as String?,
      );
      return SessionRenewal.renewed;
    } catch (_) {
      return SessionRenewal.unavailable;
    } finally {
      client.close();
    }
  }

  /// Clears the JWT/user secret from secure storage *and* every locally
  /// persisted account-scoped cache (profile, leads, follow-ups, calls,
  /// pipeline stages, …) — none of those SharedPreferences keys are
  /// namespaced by user id, so a stale value would otherwise leak into the
  /// next account that logs in on this device. Call sites must also
  /// `ref.invalidate` the corresponding Riverpod providers so their
  /// in-memory state (already read from the now-cleared prefs) drops too.
  ///
  /// Work the server has not accepted yet is kept aside for the same person:
  /// a login can end without them choosing it.
  Future<void> logout() async {
    _signedOut = true;
    try {
      await _storing;
    } catch (_) {}
    _replacedTokens.clear();
    final userId = state.userId;
    unawaited(
      _endOnServer(state.token, await _storage.read(key: _refreshKey)),
    );
    await _storage.delete(key: _tokenKey);
    await _storage.delete(key: _userKey);
    await _storage.delete(key: _refreshKey);
    await UnsentWork.clearPrefsExceptUnsent(userId);
    PushNotificationService.instance.forgetToken();
    try {
      await NotificationService.instance.cancelAll();
    } catch (_) {}
    // The call log and the call transcripts moved out of SharedPreferences
    // into SQLite, which `prefs.clear()` does not reach. Without this they
    // would outlive the session that produced them and be visible to the next
    // telecaller to sign in on the same phone — including what was actually
    // said on those calls. Fail-soft: a storage error must not strand someone
    // in a half-logged-out state.
    try {
      await AppDatabase.instance.clearAll();
    } catch (_) {}
    // The names and numbers saved for caller ID, and the listener that uses
    // them, would otherwise carry on for whoever signs in next.
    await saveCallerDirectory(null);
    await stopCallDetection();
    state = Session.empty;
    _signedOut = false;
  }

  /// Best effort: signing out must work with no signal, and the tokens are
  /// gone from this phone either way.
  Future<void> _endOnServer(String? token, String? refresh) async {
    if (token == null || refresh == null) return;
    final client = httpClient();
    try {
      await client
          .post(
            ApiConfig.uri(ApiEndpoints.endSession),
            headers: {
              ...ApiConfig.defaultHeaders,
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'refresh_token': refresh}),
          )
          .timeout(ApiConfig.timeout);
    } catch (_) {
      // The tokens expire on their own.
    } finally {
      client.close();
    }
  }

  /// Called after a successful `POST /api/auth/change-password` so the
  /// session's `mustResetPassword` clears without a full logout/re-login.
  Future<void> clearMustResetPassword() async {
    // Read the token fresh from storage rather than trusting `state.token!` —
    // a concurrent force-logout (401 elsewhere) can clear storage between
    // this call starting and finishing, and force-unwrapping a cleared token
    // would throw instead of just no-op'ing like the rest of this method.
    final token = await _storage.read(key: _tokenKey);
    final userJson = await _storage.read(key: _userKey);
    if (token == null || userJson == null) return;
    final user = jsonDecode(userJson) as Map<String, dynamic>;
    user['must_reset_password'] = false;
    await _storage.write(key: _userKey, value: jsonEncode(user));
    state = _sessionFrom(token, user);
  }

  /// Rewrite the stored user record from the server's own copy.
  ///
  /// The session's name/email/role are a SNAPSHOT taken at login (they ride in
  /// the login response), so a founder editing a telecaller from the dashboard
  /// left this device showing the old values until the next logout. This lets
  /// the Profile screen pull the authoritative record instead.
  ///
  /// Silently no-ops when there's no session — same defensive read-from-
  /// storage as [clearMustResetPassword], since a concurrent force-logout can
  /// clear it mid-call.
  Future<void> refreshIdentity(Map<String, dynamic> user) async {
    final token = await _storage.read(key: _tokenKey);
    if (token == null) return;
    final stored = await _storage.read(key: _userKey);
    // Merge rather than replace: /api/auth/me doesn't carry
    // `must_reset_password`, and dropping it would silently release a user
    // from the forced password change.
    final merged = <String, dynamic>{
      if (stored != null) ...jsonDecode(stored) as Map<String, dynamic>,
      ...user,
    };
    await _storage.write(key: _userKey, value: jsonEncode(merged));
    state = _sessionFrom(token, merged);
  }

  static Session _sessionFrom(String token, Map<String, dynamic> user) =>
      Session(
        token: token,
        userId: user['id'] as String?,
        name: user['name'] as String?,
        email: user['email'] as String?,
        role: user['role'] as String?,
        orgName: user['org_name'] as String?,
        mustResetPassword: user['must_reset_password'] as bool? ?? false,
      );
}

final sessionProvider = NotifierProvider<SessionController, Session>(
  SessionController.new,
);
