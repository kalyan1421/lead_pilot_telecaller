import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lead_pilot_telecaller/src/data/workflow_repository.dart';
import 'package:lead_pilot_telecaller/src/models/workflow.dart';
import 'package:lead_pilot_telecaller/src/services/caller_id.dart';
import 'package:lead_pilot_telecaller/src/services/session_store.dart';
import 'package:lead_pilot_telecaller/src/state/workflow.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Session extends SessionController {
  @override
  Session build() => const Session(token: 't', userId: 'u1');
  void become(Session s) => state = s;
}

class _Repo implements WorkflowRepository {
  Future<List<Map<String, dynamic>>> Function() answer = () async => [
    {'digits': '9876543210', 'name': 'Nia', 'line': 'Send prices'},
  ];
  @override
  Future<List<Map<String, dynamic>>> callerDirectory() => answer();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('lead_pilot/call_actions');
  late List<String?> saved;
  late _Repo repo;
  late ProviderContainer c;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    saved = [];
    repo = _Repo();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'saveCallerDirectory') {
            saved.add((call.arguments as Map)['json'] as String?);
          }
          return true;
        });
    c = ProviderContainer(
      overrides: [
        sessionProvider.overrideWith(_Session.new),
        workflowRepositoryProvider.overrideWithValue(repo),
      ],
    );
    c.listen(callListenerNeededProvider, (_, _) {});
  });
  tearDown(() {
    c.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  test('off by default, and nothing is saved while it is off', () async {
    expect(c.read(callerIdProvider), isFalse);
    await c.read(callerIdProvider.notifier).sync();
    expect(saved, isEmpty);
    expect(c.read(callListenerNeededProvider), isFalse);
  });

  test(
    'on saves the leads and starts the listener; off deletes them',
    () async {
      final notifier = c.read(callerIdProvider.notifier);
      await notifier.setEnabled(true);
      expect((jsonDecode(saved.single!) as Map)['9876543210'], {
        'name': 'Nia',
        'line': 'Send prices',
      });
      expect(c.read(callListenerNeededProvider), isTrue);
      await notifier.setEnabled(false);
      expect(saved.last, isNull);
      expect(c.read(callListenerNeededProvider), isFalse);
    },
  );

  test('no signal keeps the last copy', () async {
    final notifier = c.read(callerIdProvider.notifier);
    await notifier.setEnabled(true);
    repo.answer = () async => throw Exception('offline');
    await notifier.sync();
    expect(saved, hasLength(1));
  });

  test('leads that arrive after signing out are not saved', () async {
    final notifier = c.read(callerIdProvider.notifier);
    repo.answer = () async {
      (c.read(sessionProvider.notifier) as _Session).become(Session.empty);
      c.read(callerIdProvider);
      return [
        {'digits': '9876543210', 'name': 'Nia'},
      ];
    };
    await notifier.setEnabled(true);
    expect(saved, isEmpty);
    expect(c.read(callerIdProvider), isFalse);
  });

  test(
    'a shared number shows the most recent lead; short ones are left out',
    () {
      final byNumber = jsonDecode(
        directoryJson([
          {'digits': '9876543210', 'name': 'New'},
          {'digits': '9876543210', 'name': 'Old'},
          {'digits': '12345', 'name': 'Short'},
        ]),
      );
      expect(byNumber, {
        '9876543210': {'name': 'New'},
      });
    },
  );

  test('a queue item carries the message that is ready', () {
    final item = QueueItem.fromJson({
      'contact_key': 'a',
      'suggested_message': {
        'template_id': 't1',
        'template_name': 'Welcome',
        'why': 'New lead',
      },
    });
    expect(item.suggestedMessage?.name, 'Welcome');
    expect(
      QueueItem.fromJson({'suggested_message': null}).suggestedMessage,
      isNull,
    );
  });
}
