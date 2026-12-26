import 'package:flutter/material.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../models/lead.dart';
import '../models/workflow.dart';
import '../state/workflow.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import 'leadpilot_widgets.dart';
import 'sheet_frame.dart';

/// What the telecaller did with the sheet.
class OutcomeResult {
  const OutcomeResult({this.outcome, this.next, this.skipped = false});

  /// Null when only do-not-call was recorded, or the sheet was skipped.
  final CallOutcome? outcome;

  /// The person to call next, when they chose to carry on.
  final QueueItem? next;
  final bool skipped;
}

/// "How did the call go?" One tap for most answers. Saved on the phone first,
/// so it works with no signal.
class CallOutcomeSheet extends ConsumerStatefulWidget {
  const CallOutcomeSheet({
    super.key,
    required this.lead,
    required this.callAt,
    required this.searchFrom,
  });

  final Lead lead;
  final DateTime callAt;
  final DateTime searchFrom;

  static Future<OutcomeResult?> show(
    BuildContext context, {
    required Lead lead,
    required DateTime callAt,
    required DateTime searchFrom,
  }) => SheetFrame.show<OutcomeResult>(
    context,
    CallOutcomeSheet(lead: lead, callAt: callAt, searchFrom: searchFrom),
  );

  @override
  ConsumerState<CallOutcomeSheet> createState() => _CallOutcomeSheetState();
}

class _CallOutcomeSheetState extends ConsumerState<CallOutcomeSheet> {
  final _note = TextEditingController();
  bool _choosingTime = false;
  bool _busy = false;
  String? _error;

  /// Set once saved; the sheet then offers the next person.
  String? _saved;
  CallOutcome? _outcome;

  static const _icons = {
    CallOutcome.connected: Icons.call_outlined,
    CallOutcome.noAnswer: Icons.phone_missed_outlined,
    CallOutcome.busy: Icons.phone_in_talk_outlined,
    CallOutcome.switchedOff: Icons.phonelink_erase_outlined,
    CallOutcome.callBack: Icons.event_outlined,
    CallOutcome.wrongNumber: Icons.person_off_outlined,
  };

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _save(CallOutcome outcome, {DateTime? followUpAt}) async {
    if (_busy) return;
    setState(() => _busy = true);
    await ref
        .read(callOutcomeProvider)
        .record(
          PendingOutcome(
            leadId: widget.lead.id,
            phone: widget.lead.phone,
            outcome: outcome,
            callAt: widget.callAt,
            searchFrom: widget.searchFrom,
            recordedAt: DateTime.now(),
            followUpAt: followUpAt,
            note: _note.text.trim(),
          ),
        );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = outcome;
      _saved = followUpAt == null
          ? '${outcome.label}. ${outcome.hint}.'
          : 'Call back on ${DateFormat('EEE d MMM, h:mm a').format(followUpAt)}.';
    });
  }

  Future<void> _pickTime() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
    );
    if (time == null || !mounted) return;
    final at = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (!at.isAfter(DateTime.now())) {
      setState(() => _error = 'Choose a time that is still to come.');
      return;
    }
    await _save(CallOutcome.callBack, followUpAt: at);
  }

  Future<void> _doNotCall() async {
    if (_busy) return;
    if (!await confirmDoNotCall(context, widget.lead.name) || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await markDoNotCall(ref, widget.lead.id);
      if (!mounted) return;
      setState(() => _saved = '${widget.lead.name} will not be called again.');
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _error = workflowError(e, "Couldn't save the do-not-call request"),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_saved != null) return _buildSaved();
    return SheetFrame(
      title: _choosingTime ? 'When should you call back?' : 'How did the call go?',
      subtitle: widget.lead.name,
      children: [
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              style: AppText.body13.copyWith(color: AppColors.alizarin),
            ),
          ),
        TextField(
          controller: _note,
          maxLength: 300,
          textCapitalization: TextCapitalization.sentences,
          style: AppText.body14.copyWith(color: AppColors.zeus),
          decoration: const InputDecoration(
            hintText: 'Add a note first (optional)',
            counterText: '',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        const AppGap.sm(),
        ...(_choosingTime ? _timeRows() : _outcomeRows()),
      ],
    );
  }

  List<Widget> _outcomeRows() => [
    for (final o in CallOutcome.values)
      SheetRow(
        icon: _icons[o]!,
        title: o.label,
        subtitle: o.hint,
        onTap: _busy
            ? null
            : o == CallOutcome.callBack
            ? () => setState(() => _choosingTime = true)
            : () => _save(o),
      ),
    SheetRow(
      icon: Icons.do_not_disturb_on_outlined,
      color: AppColors.alizarin,
      title: 'Asked not to be called',
      subtitle: 'Blocks calls and messages for everyone on the team',
      onTap: _busy ? null : _doNotCall,
    ),
    TextButton(
      onPressed: () =>
          Navigator.pop(context, const OutcomeResult(skipped: true)),
      child: const Text('Skip'),
    ),
  ];

  List<Widget> _timeRows() {
    final now = DateTime.now();
    final evening = DateTime(now.year, now.month, now.day, 18);
    final options = [
      ('In 1 hour', now.add(const Duration(hours: 1))),
      if (evening.isAfter(now.add(const Duration(hours: 1))))
        ('This evening', evening),
      ('Tomorrow morning', DateTime(now.year, now.month, now.day + 1, 10)),
    ];
    return [
      for (final (label, at) in options)
        SheetRow(
          icon: Icons.schedule_outlined,
          title: label,
          subtitle: DateFormat('EEE d MMM, h:mm a').format(at),
          onTap: _busy
              ? null
              : () => _save(CallOutcome.callBack, followUpAt: at),
        ),
      SheetRow(
        icon: Icons.event_outlined,
        title: 'Pick a date and time',
        onTap: _busy ? null : _pickTime,
      ),
      TextButton(
        onPressed: () => setState(() => _choosingTime = false),
        child: const Text('Back'),
      ),
    ];
  }

  Widget _buildSaved() {
    final queue = ref.watch(queueProvider).value;
    final next = queue == null || queue.items.isEmpty ? null : queue.items.first;
    return SheetFrame(
      title: 'Saved',
      subtitle: _saved,
      children: [
        if (next != null) ...[
          LpCard(
            color: AppColors.ribbonSurface,
            borderColor: AppColors.ribbonBorder,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('NEXT IN YOUR QUEUE', style: AppText.label11),
                const AppGap.xs(),
                Text(next.name, style: AppText.display16),
                Text(next.reason, style: AppText.body13),
              ],
            ),
          ),
          const AppGap.sm(),
          PrimaryButton(
            label: 'Open ${next.name}',
            icon: Icons.arrow_forward,
            onTap: () => Navigator.pop(
              context,
              OutcomeResult(outcome: _outcome, next: next),
            ),
          ),
          const AppGap.xs(),
        ],
        SecondaryButton(
          label: 'Stay on this call',
          onTap: () => Navigator.pop(context, OutcomeResult(outcome: _outcome)),
        ),
      ],
    );
  }
}

Future<bool> confirmDoNotCall(BuildContext context, String name) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Stop calling this person?'),
        content: Text(
          'Nobody on your team will be able to call or message $name from '
          'the app. Only your founder can undo this.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Stop calling'),
          ),
        ],
      ),
    ) ??
    false;
