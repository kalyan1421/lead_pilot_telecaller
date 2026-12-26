import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Call outcomes and recordings the server has not accepted yet, kept through a
/// sign-out for the person who made them and given back when they sign in.
/// Nobody else on this phone can see them.
abstract final class UnsentWork {
  static const _prefix = 'unsent_work_v1:';
  static const outcomesKey = 'pending_call_outcomes_v1';
  static const uploadsKey = 'upload_outbox_v1';

  /// Wipes every saved setting and list, as signing out must, except this.
  static Future<void> clearPrefsExceptUnsent(String? userId) async {
    final prefs = await SharedPreferences.getInstance();
    final kept = {
      for (final key in prefs.getKeys())
        if (key.startsWith(_prefix)) key: prefs.getString(key)!,
    };
    final work = {
      for (final key in [outcomesKey, uploadsKey])
        if (_entries(prefs.getString(key)).isNotEmpty)
          key: prefs.getString(key),
    };
    if (userId != null && work.isNotEmpty) {
      kept['$_prefix$userId'] = jsonEncode(work);
    }
    await prefs.clear();
    for (final MapEntry(:key, :value) in kept.entries) {
      await prefs.setString(key, value);
    }
  }

  static Future<void> restore(String? userId) async {
    if (userId == null) return;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_prefix$userId');
    if (raw == null) return;
    try {
      final work = jsonDecode(raw) as Map<String, dynamic>;
      for (final key in [outcomesKey, uploadsKey]) {
        final merged = [
          ..._entries(work[key] as String?),
          ..._entries(prefs.getString(key)),
        ];
        if (merged.isNotEmpty) await prefs.setString(key, jsonEncode(merged));
      }
    } catch (_) {
      // Unreadable: nothing to give back.
    }
    await prefs.remove('$_prefix$userId');
  }

  static List<dynamic> _entries(String? raw) {
    if (raw == null) return const [];
    try {
      return jsonDecode(raw) as List;
    } catch (_) {
      return const [];
    }
  }
}
