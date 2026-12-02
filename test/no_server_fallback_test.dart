import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lead_pilot_telecaller/src/core/api/api_client.dart';
import 'package:lead_pilot_telecaller/src/services/session_store.dart';
import 'package:lead_pilot_telecaller/src/state/providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Regression cover for LeadsController._load() failure handling. It used to
// fall back to mock leads, which look like a real inbox. Now a failed fetch
// never shows mock data: an unreachable server leaves the list empty for
// HomeScreen's "can't reach the server" screen, and a one-off failure while
// reachable leaves the list empty and raises the retry banner.
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'a genuinely unreachable server leaves the list empty instead of mock leads',
    () async {
      final container = ProviderContainer(
        overrides: [
          sessionProvider.overrideWith(_FakeLoggedInSession.new),
          serverReachableProvider.overrideWith(_FakeUnreachable.new),
          apiClientProvider.overrideWith((ref) => _FailingApiClient()),
        ],
      );
      addTearDown(container.dispose);

      container.read(leadsProvider);
      await pumpEventQueue();

      expect(
        container.read(leadsProvider),
        isEmpty,
        reason:
            'nothing honest to show while the server is unreachable — '
            'HomeScreen renders the no-server screen for this, not a fake inbox',
      );
      expect(container.read(leadsUsingFallbackProvider), isFalse);
    },
  );

  test(
    'a one-off fetch failure while the server is reachable shows a retry banner, never mock leads',
    () async {
      final container = ProviderContainer(
        overrides: [
          sessionProvider.overrideWith(_FakeLoggedInSession.new),
          // Default (unoverridden) serverReachableProvider starts `true`.
          apiClientProvider.overrideWith((ref) => _FailingApiClient()),
        ],
      );
      addTearDown(container.dispose);

      container.read(leadsProvider);
      await pumpEventQueue();

      expect(
        container.read(leadsProvider),
        isEmpty,
        reason:
            'mock leads look like a real inbox; a telecaller could call a '
            'sample number. Show nothing and let the banner offer a retry.',
      );
      expect(container.read(leadsUsingFallbackProvider), isTrue);
      expect(
        leadsFallbackMessage(container.read(leadsProvider)),
        "Couldn't load your leads",
      );
    },
  );
}

class _FakeLoggedInSession extends SessionController {
  @override
  Session build() => const Session(token: 'tok-123', userId: 'u1');
}

class _FakeUnreachable extends ServerReachabilityController {
  @override
  bool build() => false;
}

class _FailingApiClient implements ApiClient {
  @override
  Future<dynamic> get(String path, {Map<String, dynamic>? query}) =>
      throw Exception('boom');
  @override
  Future<dynamic> post(
    String path, {
    Object? body,
    Map<String, dynamic>? query,
  }) async => null;
  @override
  Future<dynamic> put(
    String path, {
    Object? body,
    Map<String, dynamic>? query,
  }) async => null;
  @override
  Future<dynamic> patch(
    String path, {
    Object? body,
    Map<String, dynamic>? query,
  }) async => null;
  @override
  Future<dynamic> delete(
    String path, {
    Object? body,
    Map<String, dynamic>? query,
  }) async => null;
}
