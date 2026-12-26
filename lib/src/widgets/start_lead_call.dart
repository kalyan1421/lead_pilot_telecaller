import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/lead.dart';
import '../services/call_actions.dart';
import '../state/workflow.dart';
import 'recording_required_dialog.dart';

/// Open the phone's dialler for [lead], with the notes bubble. Returns false,
/// having told the telecaller why, when the call must not or cannot start.
Future<bool> startLeadCall(BuildContext context, WidgetRef ref, Lead lead) async {
  void say(String text) => ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(text)));

  if (lead.dnd) {
    say('${lead.name} asked not to be called.');
    return false;
  }
  if (lead.phone.trim().isEmpty) {
    say('This lead has no phone number.');
    return false;
  }
  // A call this phone cannot record produces no transcript, score or lead
  // memory — so it is stopped here, with the fix offered in the dialog.
  if (!await ensureCallCanBeRecorded(context)) return false;
  if (!context.mounted) return false;

  final lastCall = lead.history.isNotEmpty ? lead.history.first : null;
  final startedAt = DateTime.now();
  final result = await startCallWithNotesBubble(
    leadId: lead.id,
    leadName: lead.name,
    phoneNumber: lead.phone,
    leadScore: lead.score,
    temperature: lead.temperature.name,
    intent: lead.intent,
    scriptOpeningLine: lead.script.openingLine,
    // Before the first call there is no memory yet: the script's key points
    // keep the bubble useful.
    memoryFacts: lead.memory.isNotEmpty
        ? lead.memory.take(4).map((m) => m.text).toList()
        : lead.script.keyPoints.take(4).toList(),
    lastCallTs: lastCall?.calledAt?.toIso8601String() ?? '',
    lastCallScore: lastCall?.score ?? 0,
    lastCallSummary: lastCall?.title ?? '',
  );
  if (!context.mounted) return false;
  if (!result.overlayPermissionGranted) {
    say('Allow display over other apps, then start the call again.');
    return false;
  }
  if (!result.launched) {
    say('No calling app available on this device.');
    return false;
  }
  ref.read(dialledAtProvider)[lead.id] = startedAt;
  return true;
}
