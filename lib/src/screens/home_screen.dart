import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart'
    hide AppSpacing, AppRadius;

import '../models/lead.dart';
import '../screens/add_outbound_lead_screen.dart';
import '../services/call_actions.dart';
import '../services/local_call_store.dart';
import '../state/providers.dart';
import '../theme/app_colors.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import '../widgets/leadpilot_widgets.dart';
import '../widgets/recording_required_dialog.dart';
import '../widgets/schedule_call_sheet.dart';
import '../widgets/shimmer.dart';

/// Whether the lead list should stay behind a check-in prompt.
///
/// Deliberately only true once today's record has actually come back and says
/// there is no check-in. A null record means the fetch is still in flight or
/// failed outright (offline, backend down), and locking a telecaller out of
/// their own leads because attendance could not be read would be far worse
/// than a missed check-in. Checking out again later does not re-lock the
/// list — the gate asks "have you started today", not "are you on shift right
/// now".
bool inboxNeedsCheckIn(AttendanceState attendance) {
  final record = attendance.record;
  return record != null && !record.isCheckedIn;
}

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  String _filter = 'All';
  final _searchController = TextEditingController();
  String _query = '';

  // 'Clients' is a customer-status filter, not an intent bucket like the
  // others — a client can sit at any score or stage, so it can't be folded
  // into the intent chips.
  static const _filters = [
    'All',
    'Clients',
    'High Intent',
    'New',
    'Follow-up',
    'Cold',
  ];

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<Lead> _applyFilter(List<Lead> all) => switch (_filter) {
    'Clients' => all.where((l) => l.isClient).toList(),
    'High Intent' =>
      all.where((l) => l.intent.toLowerCase().contains('high')).toList(),
    'New' => all.where((l) => l.score <= 0).toList(),
    'Follow-up' =>
      all.where((l) => l.checklist.any((i) => !i.completed)).toList(),
    'Cold' =>
      all
          .where((l) => l.score < 40 || l.intent.toLowerCase().contains('cold'))
          .toList(),
    _ => all,
  };

  List<Lead> _applySearch(List<Lead> all) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    return all
        .where(
          (l) =>
              l.name.toLowerCase().contains(q) ||
              l.phone.toLowerCase().contains(q) ||
              l.intent.toLowerCase().contains(q),
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final leads = ref.watch(leadsProvider);
    final filtered = _applySearch(_applyFilter(leads));
    final usingFallback = ref.watch(leadsUsingFallbackProvider);
    final loading = ref.watch(leadsLoadingProvider) && leads.isEmpty;
    // Genuinely unreachable AND nothing to show at all (no real leads, no
    // mock fallback either — see LeadsController._load) — a full-screen
    // state beats a bare empty list with no explanation.
    final noServer = !ref.watch(serverReachableProvider) && leads.isEmpty;
    final needsCheckIn = inboxNeedsCheckIn(ref.watch(attendanceProvider));

    return Scaffold(
      backgroundColor: AppColors.springWood,
      body: SafeArea(
        child: noServer
            ? NoServerConnectionScreen(
                title: "Can't reach the server",
                message:
                    'Check your internet connection, or the server may be '
                    'temporarily down.',
                retryLabel: 'Try Again',
                onRetry: () =>
                    ref.read(serverReachableProvider.notifier).retryNow(),
                wrapWithScaffold: false,
              )
            : Column(
                children: [
                  _buildHeader(context),
                  if (usingFallback)
                    LpFallbackBanner(
                      message: leadsFallbackMessage(leads),
                      onRetry: () => ref.read(leadsProvider.notifier).refresh(),
                    ),
                  Expanded(
                    child: needsCheckIn
                        ? const _CheckInGate()
                        : _buildScrollBody(context, filtered, loading),
                  ),
                ],
              ),
      ),
    );
  }

  // ── Header ────────────────────────────────────────────────────────────────

  Widget _buildHeader(BuildContext context) {
    return LpTabHeader(
      title: 'Your Leads',
      subtitle: 'Good morning',
      actions: [
        // Bell → notification centre, with an unread dot.
        TapScale(
          onTap: () => context.push('/notifications'),
          child: SizedBox(
            width: 40,
            height: 40,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: AppColors.pampas,
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.westar),
                  ),
                  child: const Center(
                    child: Icon(
                      Icons.notifications_outlined,
                      size: 18,
                      color: AppColors.merlin,
                    ),
                  ),
                ),
                if (ref
                    .watch(followUpsProvider)
                    .any((t) => t.status != FollowUpStatus.done))
                  Positioned(
                    right: 9,
                    top: 9,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: AppColors.alizarin,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.white, width: 1),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        // Add lead.
        TapScale(
          onTap: () => AddOutboundLeadScreen.show(context),
          child: Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: AppColors.blueRibbon,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              boxShadow: AppShadows.blueAction,
            ),
            child: const Center(
              child: Icon(Icons.add, color: AppColors.white, size: 24),
            ),
          ),
        ),
      ],
    );
  }

  // ── Scrollable body ────────────────────────────────────────────────────────

  Widget _buildScrollBody(
    BuildContext context,
    List<Lead> leads,
    bool loading,
  ) {
    return CustomScrollView(
      slivers: [
        // Stats row — computed from real data.
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.md,
              AppSpacing.md,
              0,
            ),
            child: Builder(
              builder: (_) {
                // Counted in SQL over the whole log, not by filtering the
                // loaded page — which would report "today's calls, among the
                // most recent 60" on a busy day.
                //
                // Positive Calls uses real per-call sentiment from the backend
                // (call_sentiment_label: the prospect's average turn sentiment,
                // not a score proxy). It is null for a call with no sentiment
                // signal yet — not analyzed, or a native device-log entry with
                // no backend analysis at all — so those are correctly excluded
                // rather than miscounted either way.
                final stats =
                    ref.watch(callLogStatsProvider).value ??
                    const CallLogStats();
                final callsToday = stats.today;
                final positiveToday = stats.positiveToday;
                final followUpsDue = ref
                    .watch(followUpsProvider)
                    .where((t) => t.dueToday && t.status != FollowUpStatus.done)
                    .length;
                final highIntent = ref
                    .watch(leadsProvider)
                    .where((l) => l.intent.toLowerCase().contains('high'))
                    .length;
                return Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: _StatTile(
                            icon: Icons.call_outlined,
                            label: 'Calls Today',
                            value: '$callsToday',
                            info:
                                'Every call logged since midnight today — '
                                'placed from the app, detected on your phone, '
                                'or uploaded by you. Resets at midnight.',
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: _StatTile(
                            icon: Icons.check_circle_outline,
                            label: 'Positive Calls',
                            value: '$positiveToday',
                            valueColor: AppColors.salem,
                            info:
                                'Today\'s calls where the AI read the '
                                'prospect as positive overall. Calls not yet '
                                'analysed are not counted either way, so this '
                                'can lag Calls Today by a few minutes.',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    Row(
                      children: [
                        Expanded(
                          child: _StatTile(
                            icon: Icons.event_outlined,
                            label: 'Follow-ups Due',
                            value: '$followUpsDue',
                            valueColor: AppColors.tahitiGold,
                            info:
                                'Follow-ups scheduled for today that you '
                                'have not marked done yet. Ones due on a '
                                'later date are not counted here.',
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: _StatTile(
                            icon: Icons.bolt,
                            label: 'High Intent Leads',
                            value: '$highIntent',
                            valueColor: AppColors.blueRibbon,
                            info:
                                'Leads the AI marked high intent from what '
                                'they said on your calls. This is your whole '
                                'assigned inbox, not just today.',
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        // Search bar
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.md,
              AppSpacing.md,
              0,
            ),
            child: _buildSearchBar(),
          ),
        ),
        // Filter chips
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: _buildFilterChips(),
          ),
        ),
        // Lead list, loading skeleton, or empty state
        if (loading)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.sm,
              AppSpacing.md,
              100,
            ),
            sliver: SliverList.separated(
              itemCount: 5,
              separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
              itemBuilder: (_, _) => const _LeadTileSkeleton(),
            ),
          )
        else if (leads.isEmpty)
          SliverFillRemaining(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.inbox_outlined, size: 40, color: AppColors.tide),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    _filter == 'All' ? 'No leads yet' : 'No $_filter leads',
                    style: AppText.body14.copyWith(
                      color: AppColors.schooner,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xxs),
                  Text(
                    _filter == 'All'
                        ? 'Tap + to add your first lead'
                        : 'Try a different filter',
                    style: AppText.caption11,
                  ),
                ],
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.sm,
              AppSpacing.md,
              100,
            ),
            sliver: SliverList.separated(
              itemCount: leads.length,
              separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
              itemBuilder: (_, i) => _LeadTile(lead: leads[i]),
            ),
          ),
      ],
    );
  }

  // ── Search bar ─────────────────────────────────────────────────────────────

  Widget _buildSearchBar() {
    final filterActive = _filter != 'All';
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 44,
            padding: const EdgeInsets.only(
              left: AppSpacing.sm,
              right: AppSpacing.xs,
            ),
            decoration: BoxDecoration(
              color: AppColors.white,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              border: Border.all(color: AppColors.westar),
            ),
            child: Row(
              children: [
                const Icon(Icons.search, size: 16, color: AppColors.schooner),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    onChanged: (v) => setState(() => _query = v),
                    textInputAction: TextInputAction.search,
                    style: AppText.body14.copyWith(color: AppColors.zeus),
                    decoration: InputDecoration(
                      isCollapsed: true,
                      border: InputBorder.none,
                      hintText: 'Search leads...',
                      hintStyle: AppText.body14.copyWith(
                        color: AppColors.boulder,
                      ),
                    ),
                  ),
                ),
                if (_query.isNotEmpty)
                  GestureDetector(
                    onTap: () {
                      _searchController.clear();
                      setState(() => _query = '');
                    },
                    child: const Icon(
                      Icons.close,
                      size: 16,
                      color: AppColors.schooner,
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        // Filter button — opens the filter sheet; dot shows when a filter is on.
        TapScale(
          onTap: _openFilterSheet,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Stack(
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: filterActive
                        ? AppColors.blueRibbon
                        : AppColors.white,
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                    border: Border.all(
                      color: filterActive
                          ? AppColors.blueRibbon
                          : AppColors.westar,
                    ),
                  ),
                  child: Center(
                    child: Icon(
                      Icons.tune,
                      size: 18,
                      color: filterActive ? AppColors.white : AppColors.merlin,
                    ),
                  ),
                ),
                if (filterActive)
                  Positioned(
                    right: 8,
                    top: 8,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: AppColors.white,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: AppColors.blueRibbon,
                          width: 1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openFilterSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.lg,
            AppSpacing.lg,
            AppSpacing.xl,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: AppSpacing.lg),
                  decoration: BoxDecoration(
                    color: AppColors.westar,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Text(
                'Filter leads',
                style: AppText.display20.copyWith(fontSize: 18),
              ),
              const SizedBox(height: AppSpacing.md),
              for (final f in _filters)
                TapScale(
                  onTap: () {
                    setState(() => _filter = f);
                    Navigator.of(sheetContext).pop();
                  },
                  child: Container(
                    margin: const EdgeInsets.only(bottom: AppSpacing.xs),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.sm,
                    ),
                    decoration: BoxDecoration(
                      color: f == _filter
                          ? AppColors.ribbonSurface
                          : AppColors.pampas,
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      border: Border.all(
                        color: f == _filter
                            ? AppColors.blueRibbon
                            : AppColors.westar,
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            f,
                            style: AppText.body14.copyWith(
                              fontWeight: FontWeight.w600,
                              color: f == _filter
                                  ? AppColors.blueRibbon
                                  : AppColors.zeus,
                            ),
                          ),
                        ),
                        if (f == _filter)
                          const Icon(
                            Icons.check,
                            size: 18,
                            color: AppColors.blueRibbon,
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Filter chips ───────────────────────────────────────────────────────────

  Widget _buildFilterChips() {
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(AppSpacing.md, 2, AppSpacing.md, 2),
        itemCount: _filters.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.xs),
        itemBuilder: (_, i) {
          final f = _filters[i];
          final active = f == _filter;
          return TapScale(
            onTap: () => setState(() => _filter = f),
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              decoration: BoxDecoration(
                color: active ? AppColors.blueRibbon : AppColors.white,
                borderRadius: BorderRadius.circular(AppRadius.pill),
                border: active ? null : Border.all(color: AppColors.westar),
                boxShadow: active
                    ? [
                        BoxShadow(
                          color: AppColors.blueRibbon.withValues(alpha: 0.25),
                          offset: const Offset(0, 2),
                          blurRadius: 3,
                        ),
                      ]
                    : null,
              ),
              child: Center(
                child: Text(
                  f,
                  style: AppText.body13.copyWith(
                    color: active ? AppColors.white : AppColors.merlin,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.065,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ─── Stat tile ────────────────────────────────────────────────────────────────

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.icon,
    required this.label,
    required this.value,
    this.valueColor = AppColors.zeus,
    required this.info,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color valueColor;

  /// Plain-English description of exactly what this number counts.
  final String info;

  @override
  Widget build(BuildContext context) =>
      LpInfoTooltip(message: info, child: _tile());

  Widget _tile() {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.westar),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Label row
          Row(
            children: [
              Icon(icon, size: 11, color: AppColors.schooner),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Text(
                  label.toUpperCase(),
                  style: AppText.label11,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              LpInfoTooltip.hintIcon,
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            value,
            style: AppText.mono(
              size: 28,
              weight: FontWeight.w700,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }
}

/// Stands in for the lead list until the telecaller checks in for the day.
///
/// Attendance was previously self-service on the Profile tab, which meant a
/// telecaller could work a whole day of calls without a shift ever being
/// recorded — leaving the founder's attendance and per-hour numbers reading
/// as if nobody worked. Putting the check-in in front of the leads makes
/// starting the day the first thing that happens, without hiding the rest of
/// the app: Calls, Follow-ups and Profile are all still reachable.
class _CheckInGate extends ConsumerWidget {
  const _CheckInGate();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy = ref.watch(attendanceProvider).actionInProgress;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 68,
              height: 68,
              decoration: const BoxDecoration(
                color: AppColors.ribbonSurface,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.login,
                size: 30,
                color: AppColors.blueRibbon,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              'Check in to start your day',
              style: AppText.display16,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Your leads open once you are on shift. Checking in is what '
              'puts your calls and hours on your record.',
              style: AppText.body13.copyWith(color: AppColors.schooner),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.lg),
            SizedBox(
              width: double.infinity,
              child: PrimaryButton(
                label: busy ? 'Checking in…' : 'Check In',
                icon: busy ? null : Icons.login,
                onTap: busy
                    ? null
                    : () => ref.read(attendanceProvider.notifier).checkIn(),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              'Calls, Follow-ups and Profile stay open below.',
              style: AppText.caption11.copyWith(color: AppColors.tide),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Lead tile skeleton ─────────────────────────────────────────────────────

class _LeadTileSkeleton extends StatelessWidget {
  const _LeadTileSkeleton();

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.westar),
      ),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const ShimmerBox(width: 52, height: 52, borderRadius: 26),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                ShimmerBox(width: 140, height: 15),
                SizedBox(height: 8),
                ShimmerBox(width: 100, height: 12),
                SizedBox(height: 10),
                ShimmerBox(width: 90, height: 18, borderRadius: 9),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          const ShimmerBox(width: 40, height: 40, borderRadius: 20),
        ],
      ),
    );
  }
}

// ─── Lead tile ────────────────────────────────────────────────────────────────

class _LeadTile extends ConsumerWidget {
  const _LeadTile({required this.lead});

  final Lead lead;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return TapScale(
      onTap: () {
        ref.read(selectedLeadIdProvider.notifier).set(lead.id);
        context.push('/leads/${lead.id}');
      },
      child: Container(
        clipBehavior: Clip.hardEdge,
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: BorderRadius.circular(AppRadius.lg),
          border: Border.all(color: AppColors.westar),
          boxShadow: AppShadows.card,
        ),
        child: Stack(
          children: [
            // Subtle blue glow — top-right decoration
            Positioned(
              right: -20,
              top: -40,
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: Container(
                  width: 140,
                  height: 140,
                  decoration: BoxDecoration(
                    color: AppColors.blueRibbon.withAlpha(0x12),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
            // Card content
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  ScoreRing(score: lead.score, size: 52),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Name (+ a customer marker, since a client can appear
                        // anywhere in this list regardless of score or stage)
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                lead.name,
                                style: AppText.display16,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (lead.isClient) ...[
                              const SizedBox(width: AppSpacing.xxs),
                              const Icon(
                                Icons.verified,
                                size: 14,
                                color: AppColors.salem,
                                semanticLabel: 'Client',
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        // Phone
                        Row(
                          children: [
                            const Icon(
                              Icons.phone_outlined,
                              size: 11,
                              color: AppColors.schooner,
                            ),
                            const SizedBox(width: AppSpacing.xxs),
                            Text(
                              lead.phone,
                              style: AppText.mono(
                                size: 12.5,
                                color: AppColors.schooner,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        // Intent + Source pills
                        Wrap(
                          spacing: 5,
                          runSpacing: 4,
                          children: [
                            if (lead.intent.isNotEmpty)
                              LpMiniPill(
                                label: lead.intent,
                                icon: Icons.bolt,
                                foreground: AppColors.greenHaze,
                                background: AppColors.foam,
                                border: AppColors.iceCold,
                              ),
                            LpMiniPill(
                              label: lead.source.displayName,
                              foreground: AppColors.governorBay,
                              background: AppColors.zircon,
                              border: AppColors.periwinkle,
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        // Timestamp · topic
                        Row(
                          children: [
                            const Icon(
                              Icons.access_time_outlined,
                              size: 11,
                              color: AppColors.tide,
                            ),
                            const SizedBox(width: AppSpacing.xxs),
                            Expanded(
                              child: Text(
                                _timeStamp(),
                                style: AppText.caption11.copyWith(
                                  color: AppColors.tide,
                                  fontSize: 11.5,
                                  height: 14 / 11.5,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Call button — taps go directly to caller selector
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _startQuickCall(context, ref),
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: AppColors.blueRibbon,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: AppColors.blueRibbon.withValues(
                                  alpha: 0.25,
                                ),
                                offset: const Offset(0, 2),
                                blurRadius: 4,
                              ),
                            ],
                          ),
                          child: const Center(
                            child: Icon(
                              Icons.call,
                              size: 16,
                              color: AppColors.white,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      // Follow-up button — schedules a next-call reminder for
                      // this lead without opening the lead detail screen.
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => ScheduleCallSheet.show(context, lead),
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: AppColors.pampas,
                            shape: BoxShape.circle,
                            border: Border.all(color: AppColors.westar),
                          ),
                          child: const Center(
                            child: Icon(
                              Icons.event_outlined,
                              size: 16,
                              color: AppColors.merlin,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _startQuickCall(BuildContext context, WidgetRef ref) async {
    // A call this phone cannot record produces no transcript, score or lead
    // memory — so it is stopped here, with the fix offered in the dialog.
    if (!await ensureCallCanBeRecorded(context)) return;
    if (!context.mounted) return;

    final lastCall = lead.history.isNotEmpty ? lead.history.first : null;
    final result = await startCallWithNotesBubble(
      leadId: lead.id,
      leadName: lead.name,
      phoneNumber: lead.phone,
      leadScore: lead.score,
      temperature: lead.temperature.value,
      intent: lead.intent,
      scriptOpeningLine: lead.script.openingLine,
      memoryFacts: lead.memory.take(4).map((m) => m.text).toList(),
      lastCallTs: lastCall?.calledAt?.toIso8601String() ?? '',
      lastCallScore: lastCall?.score ?? 0,
      lastCallSummary: lastCall?.title ?? '',
    );
    if (!context.mounted) return;

    if (!result.overlayPermissionGranted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Allow display over other apps, then tap quick call again.',
          ),
        ),
      );
      return;
    }

    if (!result.launched) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No calling app available on this device.'),
        ),
      );
      return;
    }

    // Land on the post-call screen (same as the pre-call "Start Call" flow) so
    // the recording is captured and the call is logged from real evidence —
    // rather than logging a phantom call the instant the dialer opens.
    context.push('/leads/${lead.id}/post-call', extra: true);
  }

  String _timeStamp() {
    final diff = DateTime.now().difference(lead.lastContact);
    final String timeStr;
    if (diff.inMinutes < 60) {
      timeStr = '${diff.inMinutes}m ago';
    } else if (diff.inHours < 24) {
      final h = diff.inHours;
      timeStr = '$h hour${h == 1 ? '' : 's'} ago';
    } else if (diff.inDays == 1) {
      timeStr = '1 day ago';
    } else {
      timeStr = '${diff.inDays} days ago';
    }
    final topic = lead.propertyInterest;
    return (topic != null && topic.isNotEmpty) ? '$timeStr · $topic' : timeStr;
  }
}
