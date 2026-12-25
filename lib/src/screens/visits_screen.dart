import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart'
    hide AppRadius, AppSpacing;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../models/workflow.dart';
import '../routing/back_navigation.dart';
import '../state/providers.dart';
import '../state/workflow.dart';
import '../theme/app_colors.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import '../widgets/leadpilot_widgets.dart';

/// Booked visits for this telecaller's leads, soonest first.
class VisitsScreen extends ConsumerWidget {
  const VisitsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visits = ref.watch(visitsProvider);
    return BackOrFallback(
      fallback: '/home',
      child: LpScreen(
        title: 'Visits',
        onBack: () => goBackOr(context, '/home'),
        child: RefreshIndicator(
          onRefresh: () => ref.refresh(visitsProvider.future),
          child: visits.when(
            skipLoadingOnReload: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => ListView(
              children: [
                const SizedBox(height: 80),
                LpErrorState(
                  message: workflowError(e, "Couldn't load visits"),
                  onRetry: () => ref.invalidate(visitsProvider),
                ),
              ],
            ),
            data: (list) => list.isEmpty
                ? ListView(
                    padding: const EdgeInsets.all(AppSpacing.xxl),
                    children: [
                      Text(
                        'No visits booked. Book one from a lead.',
                        textAlign: TextAlign.center,
                        style: AppText.body14,
                      ),
                    ],
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    itemCount: list.length,
                    separatorBuilder: (_, _) => const AppGap.sm(),
                    itemBuilder: (_, i) => _VisitCard(visit: list[i]),
                  ),
          ),
        ),
      ),
    );
  }
}

class _VisitCard extends ConsumerStatefulWidget {
  const _VisitCard({required this.visit});

  final Visit visit;

  @override
  ConsumerState<_VisitCard> createState() => _VisitCardState();
}

class _VisitCardState extends ConsumerState<_VisitCard> {
  bool _busy = false;

  Future<void> _set(VisitStatus status) async {
    int? amount;
    if (status == VisitStatus.attended) {
      final answer = await _askAmount();
      if (answer == null) return;
      amount = answer.amount;
    } else if (status != VisitStatus.confirmed) {
      final sure = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            status == VisitStatus.noShow
                ? "Mark as didn't come?"
                : 'Cancel this visit?',
          ),
          content: const Text('This cannot be changed afterwards.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Go back'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                status == VisitStatus.noShow ? "Didn't come" : 'Cancel visit',
              ),
            ),
          ],
        ),
      );
      if (sure != true) return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(workflowRepositoryProvider)
          .setVisitStatus(widget.visit.id, status, amount: amount);
      ref.invalidate(visitsProvider);
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(workflowError(e, "Couldn't update the visit"))),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Null when dismissed. The amount itself is optional.
  Future<({int? amount})?> _askAmount() => showDialog<({int? amount})>(
    context: context,
    builder: (_) => const _AmountDialog(),
  );

  @override
  Widget build(BuildContext context) {
    final v = widget.visit;
    final lead = ref
        .watch(leadsProvider)
        .where((l) => l.rowId == v.leadRowId)
        .firstOrNull;
    final (fg, bg, border) = switch (v.status) {
      VisitStatus.attended ||
      VisitStatus.confirmed => (AppColors.salem, AppColors.foam, AppColors.iceCold),
      VisitStatus.noShow ||
      VisitStatus.cancelled => (AppColors.alizarin, AppColors.redSurface, AppColors.redBorder),
      VisitStatus.scheduled => (
        AppColors.blueRibbon,
        AppColors.ribbonSurface,
        AppColors.ribbonBorder,
      ),
    };
    return LpCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: lead == null ? null : () => context.push('/leads/${lead.id}'),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    v.leadName,
                    style: AppText.display16,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                LpPill(
                  label: v.status.label,
                  foreground: fg,
                  background: bg,
                  border: border,
                ),
              ],
            ),
          ),
          Text(
            DateFormat('EEE d MMM, h:mm a').format(v.scheduledAt),
            style: AppText.body13,
          ),
          if (v.notes != null) Text(v.notes!, style: AppText.body13),
          if (v.status.isOpen)
            Wrap(
              children: [
                if (v.status == VisitStatus.scheduled)
                  _action('Confirmed', VisitStatus.confirmed),
                if (!v.scheduledAt.isAfter(DateTime.now())) ...[
                  _action('Came', VisitStatus.attended),
                  _action("Didn't come", VisitStatus.noShow),
                ],
                _action('Cancel', VisitStatus.cancelled),
              ],
            ),
        ],
      ),
    );
  }

  Widget _action(String label, VisitStatus status) =>
      TextButton(onPressed: _busy ? null : () => _set(status), child: Text(label));
}

class _AmountDialog extends StatefulWidget {
  const _AmountDialog();

  @override
  State<_AmountDialog> createState() => _AmountDialogState();
}

class _AmountDialogState extends State<_AmountDialog> {
  final _amount = TextEditingController();

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('They came'),
    content: TextField(
      controller: _amount,
      keyboardType: TextInputType.number,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(9),
      ],
      decoration: const InputDecoration(
        labelText: 'Amount paid (optional)',
        prefixText: '₹ ',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Go back'),
      ),
      TextButton(
        onPressed: () =>
            Navigator.pop(context, (amount: int.tryParse(_amount.text))),
        child: const Text('Save'),
      ),
    ],
  );
}
