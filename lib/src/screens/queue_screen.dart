import 'package:flutter/material.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart'
    hide AppRadius, AppSpacing;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../models/workflow.dart';
import '../state/providers.dart';
import '../state/workflow.dart';
import '../theme/app_colors.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import '../widgets/leadpilot_widgets.dart';
import 'home_screen.dart';

/// Who to call next and why. The telecaller places every call themselves, from
/// the phone's own dialler.
class QueueScreen extends ConsumerWidget {
  const QueueScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(queueProvider);
    final needsCheckIn = inboxNeedsCheckIn(ref.watch(attendanceProvider));
    final data = queue.value;
    return Scaffold(
      backgroundColor: AppColors.springWood,
      body: SafeArea(
        child: Column(
          children: [
            LpTabHeader(
              title: 'Call Queue',
              subtitle: data == null
                  ? 'Who to call next'
                  : '${data.total} to call · ${data.calledToday} called today',
              actions: [
                LpIconButton(
                  icon: Icons.event_available_outlined,
                  onTap: () => context.push('/visits'),
                ),
              ],
            ),
            if (!needsCheckIn && data?.savedAt != null)
              LpFallbackBanner(
                message:
                    'No connection. Saved at '
                    '${DateFormat('h:mm a, d MMM').format(data!.savedAt!)}',
                onRetry: () => ref.read(queueProvider.notifier).refresh(),
              ),
            Expanded(
              child: needsCheckIn
                  ? const CheckInGate()
                  : RefreshIndicator(
                      onRefresh: () =>
                          ref.read(queueProvider.notifier).refresh(),
                      child: queue.when(
                        skipLoadingOnReload: true,
                        skipLoadingOnRefresh: true,
                        loading: () =>
                            const Center(child: CircularProgressIndicator()),
                        error: (e, _) => ListView(
                          children: [
                            const SizedBox(height: 80),
                            LpErrorState(
                              message: workflowError(
                                e,
                                "Couldn't load your queue",
                              ),
                              onRetry: () =>
                                  ref.read(queueProvider.notifier).refresh(),
                            ),
                          ],
                        ),
                        data: (q) => _QueueList(queue: q),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QueueList extends StatelessWidget {
  const _QueueList({required this.queue});

  final QueueSnapshot queue;

  static const _skipLabels = {
    'do_not_call': 'asked not to be called',
    'scheduled_later': 'have a later callback',
    'called_recently': 'called recently',
    'wrong_number': 'wrong number',
    'no_phone': 'no phone number',
  };

  @override
  Widget build(BuildContext context) {
    final skipped = [
      for (final e in queue.skipped.entries)
        if (e.value > 0 && _skipLabels[e.key] != null)
          '${e.value} ${_skipLabels[e.key]}',
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.md,
        100,
      ),
      children: [
        if (!queue.windowOpen) ...[
          LpCard(
            color: AppColors.warningSurface,
            borderColor: AppColors.warningBorder,
            child: Text(
              'Outside calling hours'
              '${queue.windowLabel == null ? '' : ' (${queue.windowLabel})'}.',
              style: AppText.body13.copyWith(color: AppColors.warningText),
            ),
          ),
          const AppGap.sm(),
        ],
        if (queue.items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 56),
            child: Column(
              children: [
                const Icon(
                  Icons.done_all_outlined,
                  size: 36,
                  color: AppColors.salem,
                ),
                const AppGap.xs(),
                Text('Nobody left to call', style: AppText.display16),
                Text(
                  'New leads and callbacks appear here when they are due.',
                  textAlign: TextAlign.center,
                  style: AppText.body13,
                ),
              ],
            ),
          )
        else ...[
          _NextCard(item: queue.items.first),
          if (queue.items.length > 1) ...[
            const AppGap.md(),
            Text('AFTER THAT', style: AppText.label11),
            const AppGap.xs(),
            for (final item in queue.items.skip(1)) _QueueRow(item: item),
          ],
          if (queue.total > queue.items.length)
            Text(
              'and ${queue.total - queue.items.length} more',
              textAlign: TextAlign.center,
              style: AppText.body13,
            ),
        ],
        if (skipped.isNotEmpty) ...[
          const AppGap.md(),
          Text(
            'Not in the queue: ${skipped.join(', ')}.',
            style: AppText.body13.copyWith(color: AppColors.boulder),
          ),
        ],
      ],
    );
  }
}

LpMiniPill _bucketPill(QueueBucket bucket) {
  final (fg, bg, border) = switch (bucket) {
    QueueBucket.due => (
      AppColors.warningText,
      AppColors.warningSurface,
      AppColors.warningBorder,
    ),
    QueueBucket.hot => (
      AppColors.alizarin,
      AppColors.redSurface,
      AppColors.redBorder,
    ),
    QueueBucket.revisit => (
      AppColors.merlin,
      AppColors.pampas,
      AppColors.westar,
    ),
    _ => (
      AppColors.blueRibbon,
      AppColors.ribbonSurface,
      AppColors.ribbonBorder,
    ),
  };
  return LpMiniPill(
    label: bucket.label,
    foreground: fg,
    background: bg,
    border: border,
  );
}

void _open(BuildContext context, QueueItem item) =>
    context.push('/leads/${item.contactKey}/pre-call');

/// Opens the lead, where the message can be checked and shared.
class _MessageReady extends StatelessWidget {
  const _MessageReady({required this.item});

  final QueueItem item;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: () => context.push('/leads/${item.contactKey}'),
    style: TextButton.styleFrom(
      foregroundColor: AppColors.greenHaze,
      padding: EdgeInsets.zero,
    ),
    icon: const Icon(Icons.mark_chat_unread_outlined, size: 16),
    label: Text(
      'WhatsApp message ready: ${item.suggestedMessage!.name}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );
}

class _NextCard extends StatelessWidget {
  const _NextCard({required this.item});

  final QueueItem item;

  @override
  Widget build(BuildContext context) {
    final about = item.headline ?? item.detail;
    return LpCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text('CALL NEXT', style: AppText.label11)),
              _bucketPill(item.bucket),
            ],
          ),
          const AppGap.xs(),
          Text(item.name, style: AppText.display20),
          Text(item.reason, style: AppText.body14),
          if (about != null && about.isNotEmpty) ...[
            const AppGap.xs(),
            Text(about, style: AppText.body13),
          ],
          if (item.nextStep?.isNotEmpty == true) ...[
            const AppGap.xs(),
            Text(
              'Next step: ${item.nextStep}',
              style: AppText.body13.copyWith(
                color: AppColors.zeus,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          if (item.suggestedMessage != null) _MessageReady(item: item),
          const AppGap.md(),
          PrimaryButton(
            label: 'Open brief and call',
            icon: Icons.phone_outlined,
            onTap: () => _open(context, item),
          ),
        ],
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({required this.item});

  final QueueItem item;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: InkWell(
        onTap: () => _open(context, item),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        child: LpCard(
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.body14.copyWith(
                        color: AppColors.zeus,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      item.reason,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.body13,
                    ),
                    if (item.suggestedMessage != null)
                      _MessageReady(item: item),
                  ],
                ),
              ),
              const AppGap.xs(axis: Axis.horizontal),
              _bucketPill(item.bucket),
            ],
          ),
        ),
      ),
    );
  }
}
