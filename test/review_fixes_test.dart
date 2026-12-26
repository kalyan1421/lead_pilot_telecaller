import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lead_pilot_telecaller/src/core/api/api_exception.dart';
import 'package:lead_pilot_telecaller/src/core/api/http_api_client.dart';
import 'package:lead_pilot_telecaller/src/models/call_recording.dart';
import 'package:lead_pilot_telecaller/src/models/lead.dart';
import 'package:lead_pilot_telecaller/src/screens/follow_ups_screen.dart';
import 'package:lead_pilot_telecaller/src/screens/home_screen.dart';
import 'package:lead_pilot_telecaller/src/services/call_recording_service.dart';
import 'package:lead_pilot_telecaller/src/services/notification_service.dart';
import 'package:lead_pilot_telecaller/src/services/session_store.dart';
import 'package:lead_pilot_telecaller/src/services/transcription_service.dart';
import 'package:lead_pilot_telecaller/src/services/unsent_work.dart';
import 'package:lead_pilot_telecaller/src/state/call_capture.dart';
import 'package:lead_pilot_telecaller/src/state/providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Bugs found reviewing the app before release.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('a recording goes to the call it belongs to', () {
    final dialled = DateTime(2026, 12, 26, 12);
    Map<String, dynamic> row(String name, Duration at) => {
      'contentUri': name,
      'displayName': '$name.m4a',
      'dateModifiedMs': dialled.add(at).millisecondsSinceEpoch,
      'sizeBytes': 100000,
    };
    String? pick(List<Map<String, dynamic>> rows, {DateTime? before}) =>
        CallRecordingService.selectBestMatch(
              rows,
              phoneHint: '9876543210',
              within: null,
              after: dialled,
              before: before,
              now: dialled.add(const Duration(hours: 1)),
            )?['contentUri']
            as String?;

    test('never the one from the call before', () {
      final previous = row('previous', const Duration(minutes: -1));
      expect(pick([previous]), isNull);
      expect(pick([previous, row('this', const Duration(minutes: 4))]), 'this');
    });

    test('nor, for an older call, one from later on', () {
      expect(
        pick([
          row('later', const Duration(minutes: 40)),
        ], before: dialled.add(const Duration(minutes: 5))),
        isNull,
      );
    });

    test('and one lead keeps it', () async {
      await RecordingClaims.add('content://1', 'a');
      await RecordingClaims.add('content://2', 'b');
      expect(await RecordingClaims.all(), {
        'content://1': 'a',
        'content://2': 'b',
      });
    });
  });

  test('the greeting follows the clock', () {
    String at(int hour) => greetingAt(DateTime(2026, 12, 26, hour));
    expect(
      [at(0), at(11), at(12), at(16), at(17), at(21)],
      [
        'Good morning',
        'Good morning',
        'Good afternoon',
        'Good afternoon',
        'Good evening',
        'Good evening',
      ],
    );
  });

  test('follow-ups sit under the day they are due', () {
    final now = DateTime(2026, 12, 26, 21);
    FollowUpTask task(String id, DateTime at, FollowUpStatus status) =>
        FollowUpTask(
          id: id,
          taskText: id,
          leadName: 'A',
          status: status,
          scheduledAt: at,
          dueToday: at.day == 26 && status == FollowUpStatus.pending,
        );
    final sections = followUpSections([
      task('monday', DateTime(2026, 12, 28, 9), FollowUpStatus.pending),
      task('done', DateTime(2026, 12, 26, 9), FollowUpStatus.done),
      task('late', DateTime(2026, 12, 25, 9), FollowUpStatus.overdue),
      task('tomorrow', DateTime(2026, 12, 27, 0, 5), FollowUpStatus.pending),
      task('tonight', DateTime(2026, 12, 26, 22, 57), FollowUpStatus.pending),
    ]);
    expect(
      {
        for (final (label, group) in sections)
          label: [for (final t in group) t.id],
      },
      {
        'OVERDUE': ['late'],
        'TODAY': ['tonight'],
        'UPCOMING': ['tomorrow', 'monday'],
        'DONE': ['done'],
      },
    );
    expect(
      [
        dueLabelAt(DateTime(2026, 12, 26, 22, 57), now),
        dueLabelAt(DateTime(2026, 12, 27, 0, 5), now),
        dueLabelAt(DateTime(2026, 12, 28, 12), now),
      ],
      ['Today, 10:57 PM', 'Tomorrow, 12:05 AM', '28 Dec, 12:00 PM'],
    );
  });

  test('personal calls are not among those sent to the server', () {
    Lead lead(String id, String phone) => Lead.fromJson({
      'id': id,
      'contact_key': id,
      'name': id,
      'phone': phone,
    });
    CallLogEntry call(String phone) => CallLogEntry(
      id: phone,
      leadName: '',
      phone: phone,
      intent: '',
      source: LeadSource.organic,
      duration: Duration.zero,
      score: 0,
      calledAt: DateTime(2026, 12, 26),
    );
    final sent = callsWithLeads(
      [call('+91 98765 43210'), call('9000000000'), call('199')],
      [lead('a', '9876543210')],
    );
    expect([for (final c in sent) c.phone], ['+91 98765 43210']);
  });

  test('reminders of a moved or withdrawn follow-up are cancelled', () {
    final at = DateTime(2026, 12, 27, 15);
    FollowUpReminderRequest task(String id, DateTime when) =>
        FollowUpReminderRequest(
          taskId: id,
          leadName: 'A',
          taskText: 'Call',
          scheduledAt: when,
        );
    int id(String t) => NotificationService.notifIdFor(t);
    final set = at.toUtc().toIso8601String();
    expect(
      NotificationService.staleReminders(
        [
          task('same', at),
          task('moved', at.add(const Duration(hours: 1))),
          task('from-old-app', at),
        ],
        {
          id('same'): set,
          id('moved'): set,
          id('gone'): set,
          id('from-old-app'): null,
        },
      ),
      {id('moved'), id('gone'), id('from-old-app')},
    );
  });

  test('no signal does not use up an upload attempt, a bad file does', () {
    bool temporary({int? code, Object? cause}) => isTemporaryUploadFailure(
      ApiException('x', statusCode: code, cause: cause),
    );
    expect(temporary(cause: const SocketException('off')), isTrue);
    expect(temporary(cause: TimeoutException('slow')), isTrue);
    expect(
      [
        for (final c in [401, 429, 503]) temporary(code: c),
      ],
      [true, true, true],
    );
    expect(
      [
        for (final c in [400, 413]) temporary(code: c),
      ],
      [false, false],
    );
    expect(temporary(), isFalse); // the server could not process it
  });

  test('an upload with an expired login renews it and is sent again', () async {
    final dir = Directory.systemTemp.createTempSync('upload');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.m4a')..writeAsBytesSync([1, 2, 3]);
    var token = 'old';
    final uploads = <String?>[];
    await http.runWithClient(
      () => TranscriptionService(
        getToken: () => token,
        renewSession: (stale) async {
          expect(stale, 'old');
          token = 'new';
          return SessionRenewal.renewed;
        },
      ).transcribe(recording: CallRecording.fromFile(file), leadId: 'a'),
      () => MockClient((r) async {
        final auth = r.headers['Authorization'];
        if (r.url.path.endsWith('/upload')) uploads.add(auth);
        if (auth != 'Bearer new') return http.Response('{}', 401);
        return http.Response(
          jsonEncode({
            'call_id': 'c1',
            'current_stage': 'done',
            'percent': 100,
          }),
          200,
        );
      }),
    );
    expect(uploads, ['Bearer old', 'Bearer new']);
  });

  group('signing out', () {
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Map<String, String> store;
    Completer<void>? slowWrite;

    setUp(() {
      store = {};
      slowWrite = null;
      SessionController.httpClient = () =>
          MockClient((_) async => http.Response('', 204));
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final key = args['key'] as String?;
        if (call.method == 'read') return store[key];
        if (call.method == 'delete') store.remove(key);
        if (call.method == 'write') {
          await slowWrite?.future;
          store[key!] = args['value'] as String;
        }
        return null;
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      SessionController.httpClient = http.Client.new;
    });

    Future<SessionController> start() async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.read(sessionProvider);
      await pumpEventQueue();
      return c.read(sessionProvider.notifier);
    }

    Future<void> signIn(SessionController s, String id) =>
        s.setSession(token: 't-$id', user: {'id': id}, refreshToken: 'r-$id');

    test('keeps unsent work for the same person only', () async {
      final s = await start();
      await signIn(s, 'tara');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(UnsentWork.outcomesKey, '[{"lead_id":"a"}]');
      await prefs.setString('leads', 'private');

      await s.logout();
      expect(prefs.getString('leads'), isNull);
      await signIn(s, 'usha');
      expect(prefs.getString(UnsentWork.outcomesKey), isNull);
      await s.logout();
      await signIn(s, 'tara');

      expect(prefs.getString(UnsentWork.outcomesKey), '[{"lead_id":"a"}]');
      expect(prefs.getKeys(), {UnsentWork.outcomesKey});
    });

    test('is not undone by a login still being saved', () async {
      final s = await start();
      slowWrite = Completer();
      final signingIn = signIn(s, 'tara');
      await pumpEventQueue();
      final leaving = s.logout();
      await pumpEventQueue();
      slowWrite!.complete();
      await Future.wait([signingIn, leaving]);
      await pumpEventQueue();
      expect(store, isEmpty);
    });
  });
}
