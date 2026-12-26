import 'package:flutter/material.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../models/lead.dart';
import '../routing/back_navigation.dart';
import '../state/workflow.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import 'book_visit_sheet.dart';
import 'call_outcome_sheet.dart';
import 'leadpilot_widgets.dart';
import 'share_sheet.dart';
import 'sheet_frame.dart';

/// Shown in place of a lead that is not on this phone. Never another lead.
class LeadNotLoaded extends StatelessWidget {
  const LeadNotLoaded({super.key, required this.loading, required this.onRetry});

  final bool loading;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => BackOrFallback(
    fallback: '/home',
    child: LpScreen(
      title: 'Lead',
      onBack: () => goBackOr(context, '/home'),
      child: loading
          ? const Center(child: CircularProgressIndicator())
          : LpErrorState(
              message:
                  "Couldn't open this lead. It may have been given to "
                  'someone else, or you may be offline.',
              onRetry: onRetry,
            ),
    ),
  );
}

class DoNotCallNotice extends StatelessWidget {
  const DoNotCallNotice({super.key});

  @override
  Widget build(BuildContext context) => LpCard(
    color: AppColors.redSurface,
    borderColor: AppColors.redBorder,
    child: Row(
      children: [
        const Icon(
          Icons.do_not_disturb_on_outlined,
          size: 18,
          color: AppColors.alizarin,
        ),
        const AppGap.sm(axis: Axis.horizontal),
        Expanded(
          child: Text(
            'Do not call or message. This person asked not to be contacted.',
            style: AppText.body13.copyWith(color: AppColors.alizarin),
          ),
        ),
      ],
    ),
  );
}

/// WhatsApp, visit and do-not-call, for a lead who may be contacted.
class LeadActions extends ConsumerWidget {
  const LeadActions({super.key, required this.lead});

  final Lead lead;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    void say(String text) => ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(text)));

    return Row(
      children: [
        _button(
          Icons.chat_outlined,
          'WhatsApp',
          () => ShareSheet.show(context, lead),
        ),
        const AppGap.xs(axis: Axis.horizontal),
        _button(Icons.event_available_outlined, 'Book visit', () async {
          final booked = await BookVisitSheet.show(context, lead);
          if (booked == true && context.mounted) say('Visit booked');
        }),
        const AppGap.xs(axis: Axis.horizontal),
        _button(Icons.do_not_disturb_on_outlined, 'Do not call', () async {
          if (!await confirmDoNotCall(context, lead.name)) return;
          try {
            await markDoNotCall(ref, lead.id);
          } catch (e) {
            if (!context.mounted) return;
            say(workflowError(e, "Couldn't save the do-not-call request"));
          }
        }),
      ],
    );
  }

  Widget _button(IconData icon, String label, VoidCallback onTap) => Expanded(
    child: OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.merlin,
        side: const BorderSide(color: AppColors.westar),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      child: Column(
        children: [
          Icon(icon, size: 18),
          const SizedBox(height: 4),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppText.caption11.copyWith(
              color: AppColors.merlin,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    ),
  );
}

/// A message one of the founder's automations got ready. "Ready", never "sent":
/// the telecaller checks it and presses send in WhatsApp.
class SuggestedMessages extends StatelessWidget {
  const SuggestedMessages({super.key, required this.lead});

  final Lead lead;

  @override
  Widget build(BuildContext context) => SectionPanel(
    title: 'Message ready',
    icon: Icons.mark_chat_unread_outlined,
    child: Column(
      children: [
        for (final m in lead.suggestedMessages)
          SheetRow(
            icon: Icons.chat_outlined,
            color: AppColors.greenHaze,
            title: m.name,
            subtitle: m.why.isEmpty ? 'Check it and share' : m.why,
            onTap: () => ShareSheet.show(context, lead, suggested: m),
          ),
      ],
    ),
  );
}

/// What happened between calls, and how often this person has enquired.
class LeadActivityPanel extends StatelessWidget {
  const LeadActivityPanel({super.key, required this.lead});

  final Lead lead;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final a in lead.activity) (a.label, a.at),
      if (lead.enquiries.length > 1)
        for (final e in lead.enquiries)
          (
            e.source == null ? e.label : '${e.label} from ${e.source}',
            e.receivedAt,
          ),
    ]..sort((a, b) => (b.$2 ?? DateTime(0)).compareTo(a.$2 ?? DateTime(0)));
    return SectionPanel(
      title: 'Between calls',
      icon: Icons.history,
      child: Column(
        children: [
          for (final (text, at) in rows.take(8))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      text,
                      style: AppText.body13.copyWith(color: AppColors.zeus),
                    ),
                  ),
                  if (at != null)
                    Text(
                      DateFormat('d MMM, h:mm a').format(at),
                      style: AppText.caption11,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
