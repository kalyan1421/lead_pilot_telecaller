import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lead_pilot_telecaller/src/core/api/api_exception.dart';
import 'package:lead_pilot_telecaller/src/core/api/http_api_client.dart';
import 'package:lead_pilot_telecaller/src/services/session_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The server revokes a whole login when one refresh token is used twice, and
/// a needless logout wipes unsent work. Both are guarded here.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, String> store;

  const user = {'id': 'u1', 'name': 'Priya'};

  setUp(() {
    store = {
      'leadpilot_token': 'old',
      'leadpilot_refresh_token': 'r1',
      'leadpilot_user': jsonEncode(user),
    };
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final key = args['key'] as String?;
      return switch (call.method) {
        'write' => (() {
          store[key!] = args['value'] as String;
          return null;
        })(),
        'read' => store[key],
        'delete' => (() {
          store.remove(key);
          return null;
        })(),
        _ => null,
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SessionController.httpClient = http.Client.new;
  });

  Future<ProviderContainer> signedIn(MockClientHandler server) async {
    SessionController.httpClient = () => MockClient(server);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(sessionProvider);
    for (var i = 0; i < 20 && container.read(sessionProvider).restoring; i++) {
      await pumpEventQueue();
    }
    return container;
  }

  /// A backend that accepts only [good], and the client that talks to it.
  (HttpApiClient, List<String>) api(
    ProviderContainer c, {
    String good = 'new',
    int denied = 401,
  }) {
    final log = <String>[];
    return (
      HttpApiClient(
        client: MockClient((r) async {
          final ok = r.headers['Authorization'] == 'Bearer $good';
          log.add('${r.url.path} ${ok ? 'ok' : 'denied'}');
          return http.Response(
            ok ? '{"ok":true}' : '{"detail":"no"}',
            ok ? 200 : denied,
          );
        }),
        getToken: () => c.read(sessionProvider).token,
        onUnauthorized: () => log.add('logout'),
        renewSession: (t) => c.read(sessionProvider.notifier).renew(t),
      ),
      log,
    );
  }

  http.Response renewed() => http.Response(
    jsonEncode({'access_token': 'new', 'refresh_token': 'r2', 'user': user}),
    200,
  );

  test('requests that expire together renew once, then all succeed', () async {
    var renewals = 0;
    final c = await signedIn((r) async {
      renewals++;
      expect(jsonDecode(r.body), {'refresh_token': 'r1'});
      return renewed();
    });
    final (client, log) = api(c);

    await Future.wait([
      client.get('/a'),
      client.get('/b'),
      client.post('/c', body: {'x': 1}),
    ]);

    expect(renewals, 1);
    expect(log.where((l) => l.endsWith(' ok')), hasLength(3));
    expect(log, isNot(contains('logout')));
    expect(store['leadpilot_refresh_token'], 'r2');
  });

  test('a rejected refresh token signs out', () async {
    final c = await signedIn((_) async => http.Response('{}', 401));
    final (client, log) = api(c);
    await expectLater(client.get('/a'), throwsA(isA<ApiException>()));
    expect(log, ['/a denied', 'logout']);
  });

  test('no signal, or a server fault, while renewing does not', () async {
    for (final server in <MockClientHandler>[
      (_) async => throw http.ClientException('offline'),
      (_) async => http.Response('oops', 503),
    ]) {
      final c = await signedIn(server);
      final (client, log) = api(c);
      await expectLater(client.get('/a'), throwsA(isA<ApiException>()));
      expect(log, ['/a denied']);
      expect(store['leadpilot_refresh_token'], 'r1');
    }
  });

  test('a 401 that survives renewal is about the request, not the session', () async {
    // e.g. change-password with the wrong current password.
    final c = await signedIn((_) async => renewed());
    final (client, log) = api(c, good: 'nobody');
    await expectLater(client.post('/a'), throwsA(isA<ApiException>()));
    expect(log, ['/a denied', '/a denied']);
  });

  test('signing out ends the session on the server too', () async {
    http.Request? sent;
    final c = await signedIn((r) async {
      sent = r;
      return http.Response('', 204);
    });
    await c.read(sessionProvider.notifier).logout();
    await pumpEventQueue();
    expect(sent!.url.path, '/api/auth/logout');
    expect(jsonDecode(sent!.body), {'refresh_token': 'r1'});
    expect(store, isEmpty);
  });

  /// Priya signs out and Ravi signs in on the same phone.
  Future<void> switchAccount(ProviderContainer c) async {
    final session = c.read(sessionProvider.notifier);
    await session.logout();
    await session.setSession(
      token: 'ravi',
      user: {'id': 'u2', 'name': 'Ravi'},
      refreshToken: 'ravi-r',
    );
  }

  test('a late 401 is never retried as the next account', () async {
    var renewals = 0;
    final c = await signedIn((r) async {
      if (!r.url.path.endsWith('/logout')) renewals++;
      return http.Response('', 204);
    });
    final answer = Completer<http.Response>();
    final sent = <String?>[];
    var loggedOut = false;
    final client = HttpApiClient(
      client: MockClient((r) {
        sent.add(r.headers['Authorization']);
        return answer.future;
      }),
      getToken: () => c.read(sessionProvider).token,
      onUnauthorized: () => loggedOut = true,
      renewSession: (t) => c.read(sessionProvider.notifier).renew(t),
    );
    final late = expectLater(
      client.post('/a', body: {'x': 1}),
      throwsA(isA<ApiException>()),
    );
    await pumpEventQueue();
    await switchAccount(c);
    answer.complete(http.Response('{}', 401));
    await late;

    expect(sent, ['Bearer old']);
    expect(renewals, 0);
    expect(loggedOut, isFalse);
    expect(c.read(sessionProvider).token, 'ravi');
  });

  test('a renewal that lands after an account switch is dropped', () async {
    for (final reply in [renewed(), http.Response('{}', 401)]) {
      store.addAll({
        'leadpilot_token': 'old',
        'leadpilot_refresh_token': 'r1',
        'leadpilot_user': jsonEncode(user),
      });
      final answer = Completer<http.Response>();
      final c = await signedIn(
        (r) async => r.url.path.endsWith('/logout')
            ? http.Response('', 204)
            : await answer.future,
      );
      final renewal = c.read(sessionProvider.notifier).renew('old');
      await pumpEventQueue();
      await switchAccount(c);
      answer.complete(reply);

      expect(await renewal, SessionRenewal.unavailable);
      expect(c.read(sessionProvider).token, 'ravi');
      expect(store['leadpilot_refresh_token'], 'ravi-r');
    }
  });

  test('a request that failed before the renewal still retries', () async {
    final c = await signedIn((_) async => renewed());
    final session = c.read(sessionProvider.notifier);
    expect(await session.renew('old'), SessionRenewal.renewed);
    expect(await session.renew('old'), SessionRenewal.renewed);
  });
}
