import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lead_pilot_telecaller/src/core/api/api_client.dart';
import 'package:lead_pilot_telecaller/src/core/api/api_exception.dart';
import 'package:lead_pilot_telecaller/src/models/lead.dart';
import 'package:lead_pilot_telecaller/src/models/workflow.dart';
import 'package:lead_pilot_telecaller/src/screens/queue_screen.dart';
import 'package:lead_pilot_telecaller/src/services/native_call_log_service.dart';
import 'package:lead_pilot_telecaller/src/services/session_store.dart';
import 'package:lead_pilot_telecaller/src/state/providers.dart';
import 'package:lead_pilot_telecaller/src/state/workflow.dart';
import 'package:lead_pilot_telecaller/src/widgets/call_outcome_sheet.dart';
import 'package:lead_pilot_telecaller/src/widgets/leadpilot_widgets.dart';
import 'package:lead_pilot_telecaller/src/widgets/share_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _item(String key, {String bucket = 'new'}) => {
  'contact_key': key,
  'lead_id': 'row-$key',
  'name': 'Lead $key',
  'phone': '+919000000001',
  'bucket': bucket,
  'reason': 'Why $key',
};

Map<String, dynamic> _queue(List<Map<String, dynamic>> items) => {
  'items': items,
  'total': items.length,
  'called_today': 3,
  'skipped': {'do_not_call': 2, 'no_phone': 0},
  'calling_window': {'applies': true, 'open': false, 'label': '9 AM to 9 PM IST'},
};

class _Api implements ApiClient {
  _Api(this.handle);

  dynamic Function(String method, String path, Object? body) handle;
  final posts = <(String, Object?)>[];

  @override
  Future<dynamic> get(String path, {Map<String, dynamic>? query}) async =>
      handle('GET', path, null);
  @override
  Future<dynamic> post(
    String path, {
    Object? body,
    Map<String, dynamic>? query,
  }) async {
    posts.add((path, body));
    return handle('POST', path, body);
  }

  @override
  Future<dynamic> put(String p, {Object? body, Map<String, dynamic>? query}) =>
      throw UnimplementedError();
  @override
  Future<dynamic> patch(String p, {Object? body, Map<String, dynamic>? query}) =>
      throw UnimplementedError();
  @override
  Future<dynamic> delete(String p, {Object? body, Map<String, dynamic>? query}) =>
      throw UnimplementedError();
}

class _SignedIn extends SessionController {
  @override
  Session build() => const Session(token: 't', userId: 'u1');
}

class _Log implements NativeCallLogService {
  _Log(this.entries);
  final List<CallLogEntry> entries;
  @override
  Future<List<CallLogEntry>> fetchSince(DateTime since) async => entries;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

final _t0 = DateTime(2026, 12, 20, 11);

PendingOutcome _outcome({
  CallOutcome outcome = CallOutcome.noAnswer,
  String lead = 'a',
  DateTime? recordedAt,
}) => PendingOutcome(
  leadId: lead,
  phone: '+919000000001',
  outcome: outcome,
  callAt: _t0,
  searchFrom: _t0.subtract(const Duration(minutes: 1)),
  recordedAt: recordedAt ?? _t0.add(const Duration(minutes: 5)),
);

CallLogEntry _call(
  String id,
  DateTime at, {
  bool inbound = false,
  String phone = '09000000001',
}) => CallLogEntry(
  id: id,
  leadName: '',
  intent: '',
  source: LeadSource.inbound,
  phone: phone,
  duration: const Duration(seconds: 42),
  score: 0,
  isInbound: inbound,
  calledAt: at,
  deviceCallId: id,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  ProviderContainer container(_Api api, {List<CallLogEntry> log = const []}) {
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiClientProvider.overrideWithValue(api),
        sessionProvider.overrideWith(_SignedIn.new),
        nativeCallLogServiceProvider.overrideWithValue(_Log(log)),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  const offline = ApiException('offline');

  group('queue', () {
    test('keeps the last list for when there is no signal', () async {
      final api = _Api((_, _, _) => _queue([_item('a'), _item('b')]));
      final c = container(api);
      expect((await c.read(queueProvider.future)).savedAt, isNull);

      api.handle = (_, _, _) => throw offline;
      await c.read(queueProvider.notifier).refresh();
      final saved = c.read(queueProvider).requireValue;
      expect(saved.items.map((i) => i.contactKey), ['a', 'b']);
      expect(saved.savedAt, isNotNull);
    });

    test('fails openly when there is nothing saved to show', () async {
      final c = container(_Api((_, _, _) => throw offline));
      await expectLater(c.read(queueProvider.future), throwsA(offline));
    });

    test('leaves out someone called while offline', () async {
      final c = container(
        _Api((_, _, _) => _queue([_item('a'), _item('b')])),
      );
      await c.read(outcomeStoreProvider).put(_outcome());
      final q = await c.read(queueProvider.future);
      expect(q.items.single.contactKey, 'b');
      expect(q.total, 1);
    });
  });

  group('outcomes', () {
    dynamic ok(String m, String p, Object? _) =>
        p.contains('queue') ? _queue([]) : <String, dynamic>{};

    test('stay on the phone until the server takes them', () async {
      final api = _Api((_, _, _) => throw offline);
      final c = container(api);
      await c.read(callOutcomeProvider).record(_outcome());
      await c.read(callOutcomeProvider).flush();
      expect(await c.read(outcomeStoreProvider).all(), hasLength(1));

      api.handle = ok;
      await c.read(callOutcomeProvider).flush();
      expect(await c.read(outcomeStoreProvider).all(), isEmpty);
    });

    test('one the server can never accept does not block the rest', () async {
      final api = _Api((m, p, body) {
        final entry = m == 'POST' && p.contains('sync')
            ? ((body as Map)['entries'] as List).single as Map
            : null;
        if (entry?['lead_id'] == 'a') {
          throw const ApiException('bad', statusCode: 422);
        }
        return ok(m, p, body);
      });
      final c = container(api);
      final store = c.read(outcomeStoreProvider);
      await store.put(_outcome());
      await store.put(_outcome(lead: 'b'));
      await c.read(callOutcomeProvider).flush();
      expect(await store.all(), isEmpty);
    });

    test('a correction replaces the first answer, even mid-send', () async {
      final store = OutcomeStore();
      final first = _outcome();
      await store.put(first);
      await store.put(
        _outcome(
          outcome: CallOutcome.connected,
          recordedAt: _t0.add(const Duration(minutes: 6)),
        ),
      );
      await store.remove(first); // the first answer finished sending
      expect((await store.all()).single.outcome, CallOutcome.connected);
    });

    test('are attached to the call in the phone log', () async {
      final api = _Api(ok);
      final c = container(
        api,
        log: [
          _call('before', _t0.subtract(const Duration(hours: 1))),
          _call('theirs', _t0.add(const Duration(minutes: 2)), inbound: true),
          _call('other', _t0.add(const Duration(minutes: 2)), phone: '9111111111'),
          _call('this', _t0.add(const Duration(seconds: 3))),
          _call('later', _t0.add(const Duration(hours: 1))),
        ],
      );
      await c.read(outcomeStoreProvider).put(_outcome());
      await c.read(callOutcomeProvider).flush();
      final entry =
          ((api.posts.single.$2 as Map)['entries'] as List).single as Map;
      expect(entry['device_call_id'], 'this');
      expect(entry['duration_seconds'], 42);
      expect(entry['disposition'], 'no_answer');
      expect(entry['lead_id'], 'a');
    });

    test('still count when the phone log has no such call', () {
      final entry = _outcome().toSyncEntry(null);
      expect(entry['device_call_id'], 'app-a-${_t0.millisecondsSinceEpoch}');
      expect(entry['direction'], 'outbound');
    });
  });

  test('a foreign number is never turned into an Indian one', () {
    for (final (stored, shown) in [
      ('+919000000001', '9000000001'),
      ('09000000001', '9000000001'),
      ('9000000001', '9000000001'),
      ('+971501234567', '+971501234567'),
      ('+14155550123', '+14155550123'),
    ]) {
      expect(editablePhone(stored), shown);
      expect(isCompletePhone(shown), isTrue);
    }
    expect(composePhone('9000000001'), '+919000000001');
    expect(composePhone('+971501234567'), '+971501234567');
    expect(isCompletePhone('90000'), isFalse);
    expect(isCompletePhone('+9715'), isFalse);
  });

  Widget app(ProviderContainer c, Widget home) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(home: Scaffold(body: home)),
  );

  Lead lead() => Lead.fromJson({
    ...Lead.empty().toJson(),
    'id': 'a',
    'name': 'Lead a',
    'phone': '+919000000001',
  });

  testWidgets('queue shows who is next, why, and what was left out', (t) async {
    final c = container(_Api((_, p, _) {
      if (p.contains('queue')) {
        return _queue([_item('a', bucket: 'due'), _item('b')]);
      }
      throw offline;
    }));
    await t.pumpWidget(app(c, const QueueScreen()));
    await t.pumpAndSettle();
    expect(find.text('CALL NEXT'), findsOneWidget);
    expect(find.text('Lead a'), findsOneWidget);
    expect(find.text('Why a'), findsOneWidget);
    expect(find.text('CALL BACK DUE'), findsOneWidget);
    expect(find.textContaining('Outside calling hours'), findsOneWidget);
    expect(find.textContaining('2 asked not to be called'), findsOneWidget);
    expect(find.textContaining('no phone number'), findsNothing);
  });

  testWidgets('a prepared message opens ready to check, never as sent', (t) async {
    final api = _Api((method, p, _) {
      if (p.contains('preview')) return {'message': 'Hi Nia'};
      if (p.contains('queue')) return _queue(const []);
      throw offline;
    });
    final lead = Lead.empty();
    final c = container(api);
    await t.pumpWidget(
      app(
        c,
        Scaffold(
          body: ShareSheet(
            lead: lead,
            suggested: const SuggestedMessage(templateId: 't1', name: 'Welcome'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Welcome'), findsOneWidget);
    expect(find.text('Hi Nia'), findsOneWidget);
    expect(find.text('Open WhatsApp'), findsOneWidget);
    expect(find.textContaining('sent', findRichText: true), findsNothing);
  });

  testWidgets('the queue says when a message is ready', (t) async {
    final c = container(_Api((_, p, _) {
      if (p.contains('queue')) {
        return _queue([
          {
            ..._item('a'),
            'suggested_message': {'template_id': 't1', 'template_name': 'Welcome'},
          },
          _item('b'),
        ]);
      }
      throw offline;
    }));
    await t.pumpWidget(app(c, const QueueScreen()));
    await t.pumpAndSettle();
    expect(find.text('WhatsApp message ready: Welcome'), findsOneWidget);
  });

  testWidgets('one tap saves the outcome and offers the next lead', (t) async {
    final c = container(
      _Api((_, p, _) => p.contains('queue')
          ? _queue([_item('a'), _item('b')])
          : throw offline),
    );
    OutcomeResult? result;
    await c.read(queueProvider.future);
    await t.pumpWidget(
      app(
        c,
        Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await CallOutcomeSheet.show(
              context,
              lead: lead(),
              callAt: _t0,
              searchFrom: _t0,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('No answer'));
    await t.tap(find.text('No answer'));
    await t.pumpAndSettle();

    expect(
      (await c.read(outcomeStoreProvider).all()).single.outcome,
      CallOutcome.noAnswer,
    );
    await t.tap(find.text('Open Lead b'));
    await t.pumpAndSettle();
    expect(result!.next!.contactKey, 'b');
  });

  testWidgets('do not call is confirmed first, and a failure is shown', (t) async {
    final api = _Api((_, _, _) => throw offline);
    final c = container(api);
    await t.pumpWidget(
      app(c, CallOutcomeSheet(lead: lead(), callAt: _t0, searchFrom: _t0)),
    );
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Asked not to be called'));
    await t.tap(find.text('Asked not to be called'));
    await t.pumpAndSettle();
    expect(api.posts, isEmpty);
    await t.tap(find.text('Stop calling'));
    await t.pumpAndSettle();
    expect(api.posts.single.$1, '/api/dnd/lead/a');
    expect(find.textContaining("Couldn't save"), findsOneWidget);
    expect(find.text('Saved'), findsNothing);
  });

  testWidgets('the phone field accepts + numbers and drops the +91', (t) async {
    final text = TextEditingController();
    addTearDown(text.dispose);
    await t.pumpWidget(
      MaterialApp(home: Scaffold(body: LpPhoneField(controller: text))),
    );
    await t.enterText(find.byType(TextField), '90000 000011');
    await t.pump();
    expect(text.text, '9000000001');
    expect(find.text('+91'), findsOneWidget);
    await t.enterText(find.byType(TextField), '+971 50 123 4567');
    await t.pump();
    expect(text.text, '+971501234567');
    expect(find.text('+91'), findsNothing);
  });
}
