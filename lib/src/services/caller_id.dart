import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/workflow.dart';
import 'auto_capture_settings.dart';
import 'call_actions.dart';
import 'session_store.dart';

/// Show who is ringing when one of the telecaller's own leads calls.
///
/// Off until switched on in Profile, like auto-detect: it reads the number of
/// every incoming call, on the phone only, to look for a match.
final callerIdProvider = NotifierProvider<CallerIdController, bool>(
  CallerIdController.new,
);

/// The phone's call listener runs while either feature needs it.
final callListenerNeededProvider = Provider<bool>(
  (ref) => ref.watch(autoCaptureEnabledProvider) || ref.watch(callerIdProvider),
);

class CallerIdController extends Notifier<bool> {
  static const _key = 'caller_id_v1';

  @override
  bool build() {
    // Rebuilt per account: signing out wipes the setting and the saved leads.
    final user = ref.watch(sessionProvider.select((s) => s.userId));
    if (user != null) unawaited(_load());
    return false;
  }

  Future<void> _load() async {
    final ref = this.ref;
    final on = (await SharedPreferences.getInstance()).getBool(_key) ?? false;
    if (!ref.mounted || !on) return;
    state = true;
    await sync();
  }

  Future<void> setEnabled(bool value) async {
    state = value;
    await (await SharedPreferences.getInstance()).setBool(_key, value);
    if (value) {
      await sync();
    } else {
      await saveCallerDirectory(null);
    }
  }

  /// Refresh the copy of the lead list the phone looks callers up in. With no
  /// signal the last copy stays: an old line beats an unknown number.
  Future<void> sync() async {
    final ref = this.ref;
    if (!state) return;
    try {
      final entries = await ref
          .read(workflowRepositoryProvider)
          .callerDirectory();
      // Signed out or switched off meanwhile: those leads must not be saved.
      if (!ref.mounted || !state) return;
      await saveCallerDirectory(directoryJson(entries));
    } catch (_) {}
  }
}

/// Keyed by the last ten digits, which is how the phone looks a number up. Two
/// leads can share a number; the server lists the most recent first.
@visibleForTesting
String directoryJson(List<Map<String, dynamic>> entries) {
  final byNumber = <String, Map<String, dynamic>>{};
  for (final e in entries) {
    final digits = e['digits'];
    if (digits is String && digits.length == 10) {
      byNumber.putIfAbsent(digits, () => {...e}..remove('digits'));
    }
  }
  return jsonEncode(byNumber);
}
