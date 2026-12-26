import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../routing/app_router.dart';
import '../widgets/schedule_call_sheet.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart'
    hide AppRadius, AppSpacing;

import '../models/lead.dart';
import '../routing/back_navigation.dart';
import '../services/call_actions.dart';
import '../services/transcription_service.dart';
import '../state/call_capture.dart';
import '../state/providers.dart';
import '../theme/app_colors.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import '../models/workflow.dart';
import '../state/workflow.dart';
import '../widgets/call_outcome_sheet.dart';
import '../widgets/leadpilot_widgets.dart';
import '../widgets/sheet_frame.dart';
import 'call_detail_screen.dart';

class PostCallScreen extends ConsumerStatefulWidget {
  const PostCallScreen({
    super.key,
    required this.leadId,
    this.isNewCall = false,
    this.captureOnOpen = false,
  });

  final String leadId;

  /// True when navigating here immediately after starting a call from
  /// [PreCallScreen]. Causes the capture state to reset so a fresh recording
  /// is scanned for, rather than re-using the previous call's file.
  final bool isNewCall;

  /// True when native overlay navigation opened this screen after the call.
  /// Normal in-app navigation reaches this screen while the dialler is still
  /// active and must wait for the resumed lifecycle event before scanning.
  final bool captureOnOpen;

  @override
  ConsumerState<PostCallScreen> createState() => _PostCallScreenState();
}

class _PostCallScreenState extends ConsumerState<PostCallScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late final AnimationController _renderController;
  Timer? _renderTimer;
  int _selectedTab = 0;
  bool _rendering = true;
  bool _openingSavedCallDetail = false;
  late bool _newCallStateReady;

  /// Fixed for this screen, so correcting an outcome updates the same call.
  final _openedAt = DateTime.now();
  CallOutcome? _outcome;
  bool _outcomeSettled = false;
  bool _askingOutcome = false;

  static const _tabs = ['Summary', 'Score', 'Transcript'];

  @override
  void initState() {
    super.initState();
    // Block auto-navigation during the first build. Riverpod state cannot be
    // reset from initState, so the actual reset happens post-frame below.
    _newCallStateReady = !widget.isNewCall;
    WidgetsBinding.instance.addObserver(this);
    _renderController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat();
    _renderTimer = Timer(const Duration(milliseconds: 1800), () {
      if (!mounted) return;
      setState(() => _rendering = false);
      _renderController.stop();
    });
    // Do not stop the overlay here. This screen is pushed immediately after
    // launching the dialler, while the call is still starting; stopping the
    // service now removes the notes bubble before it can ever be shown.
    _syncCallNotes();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final notifier = ref.read(callCaptureProvider.notifier);
      if (widget.isNewCall) {
        // Now that the first frame is complete, safely clear the previous
        // call before allowing the latest-call redirect to run.
        notifier.resetForNewCall(widget.leadId);
        if (!mounted) return;
        setState(() => _newCallStateReady = true);
        if (widget.captureOnOpen) {
          unawaited(_captureWithRetries());
          unawaited(_askOutcome());
        }
      } else {
        // Viewing history — restore the last saved transcript if available.
        await notifier.restoreSaved(widget.leadId);
      }
    });
  }

  @override
  void dispose() {
    _renderTimer?.cancel();
    _renderController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // The user has actually returned from the dialler now. Read the notes
      // first, then stop any overlay service that did not already stop itself
      // through the phone-state listener.
      _syncCallNotes(stopOverlay: true);
      // Returning from the call screen — the recording should exist by now.
      // Some OEM dialers flush the file a second or two after the call ends, so
      // a single scan on resume can miss it (the reported "have to upload
      // manually"). Retry a few times before giving up.
      unawaited(_captureWithRetries());
      if (!_outcomeSettled) unawaited(_askOutcome());
      // Retry any uploads that failed earlier (offline/network drop) — durable
      // outbox drain, so a queued recording isn't lost.
      unawaited(ref.read(callCaptureProvider.notifier).drainOutbox());
    }
  }

  Future<void> _askOutcome() async {
    if (!widget.isNewCall || _askingOutcome || !mounted) return;
    // The dialer's return and the call bubble's link can each open this screen
    // for one call. Only the one on top asks.
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final lead = ref
        .read(leadsProvider)
        .firstWhere((l) => l.id == widget.leadId, orElse: Lead.empty);
    if (lead.id.isEmpty) {
      // A cold start from the call overlay, before the inbox has loaded.
      await ref.read(leadsProvider.notifier).enrich(widget.leadId);
      if (!mounted || _askingOutcome) return;
      if (ref.read(leadsProvider).every((l) => l.id != widget.leadId)) return;
      return _askOutcome();
    }
    _askingOutcome = true;
    final dialledAt = ref.read(dialledAtProvider)[lead.id];
    final result = await CallOutcomeSheet.show(
      context,
      lead: lead,
      callAt: dialledAt ?? _openedAt,
      // Opened by the overlay after a restart, the start time is not known:
      // look back far enough to cover a long call.
      searchFrom:
          dialledAt?.subtract(const Duration(minutes: 1)) ??
          _openedAt.subtract(const Duration(hours: 2)),
    );
    if (!mounted) return;
    setState(() {
      _askingOutcome = false;
      if (result != null) _outcomeSettled = true;
      if (result?.outcome != null) _outcome = result!.outcome;
    });
    final next = result?.next;
    if (next != null) {
      _openingSavedCallDetail = true;
      context.pushReplacement('/leads/${next.contactKey}/pre-call');
    }
  }

  /// Scans for the just-ended call's recording, retrying with a short backoff
  /// so a dialer that writes its file slightly late is still picked up
  /// automatically instead of forcing a manual upload. Stops as soon as a
  /// recording is found (or transcription is already under way).
  Future<void> _captureWithRetries() async {
    const delays = [
      Duration.zero,
      Duration(seconds: 2),
      Duration(seconds: 3),
      Duration(seconds: 5),
    ];
    final notifier = ref.read(callCaptureProvider.notifier);
    for (final delay in delays) {
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      // Carries on after this screen closes: a telecaller who moves straight
      // to the next lead must not lose this call's recording.
      final current = notifier.stateFor(widget.leadId);
      if (current.hasRecording ||
          current.isBusy ||
          current.status == CaptureStatus.transcribed) {
        return; // already found / processing — nothing more to do
      }
      await notifier.captureLatest(widget.leadId);
    }
  }

  Future<void> _syncCallNotes({bool stopOverlay = false}) async {
    final notes = await getNativeCallNotes(widget.leadId);

    if (stopOverlay) {
      await stopCallNotesBubble();
    }

    if (!mounted) return;
    ref.read(callNotesProvider.notifier).setNotes(widget.leadId, notes);
  }

  /// The post-call screen is only a capture/progress surface. Once the
  /// recording is processed, continue into the persisted Call Details route
  /// so the user gets the complete transcript UI, including "View English".
  void _openSavedCallDetailWhenReady(CallCaptureState? capture, Lead lead) {
    if (!widget.isNewCall ||
        !_newCallStateReady ||
        _askingOutcome ||
        _openingSavedCallDetail) {
      return;
    }
    final callId = capture?.transcription?.callId;
    if (capture?.status != CaptureStatus.transcribed ||
        callId == null ||
        callId.isEmpty) {
      return;
    }

    _openingSavedCallDetail = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.pushReplacement(
        callDetailPath(widget.leadId, callId),
        extra: CallDetailArgs(
          leadName: lead.name,
          calledAt: capture?.recording?.recordedAt,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final leads = ref.watch(leadsProvider);
    final lead = leads.firstWhere(
      (l) => l.id == widget.leadId,
      orElse: Lead.empty,
    );
    final callNotes = ref.watch(callNotesProvider)[widget.leadId] ?? '';
    final capture = ref.watch(callCaptureProvider)[widget.leadId];
    final analysis = capture?.transcription?.analysis;
    final isAnalysing = capture?.status == CaptureStatus.transcribing;

    _openSavedCallDetailWhenReady(capture, lead);

    return BackOrFallback(
      // The overlay service brings the app back after a real call via a
      // `leadpilot://` deep link (see CallNotesOverlayService), and any
      // OS-delivered deep link resets go_router's stack to just this route —
      // Home/Lead Detail are gone from the Flutter navigator even though the
      // app never actually closed. Route it to Lead Detail instead, same as
      // the on-screen back arrow below.
      fallback: '/leads/${lead.id}',
      child: Scaffold(
        backgroundColor: AppColors.springWood,
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.xs,
              AppSpacing.md,
              AppSpacing.sm,
            ),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today_outlined, size: 16),
                    label: const Text('Schedule Follow-up'),
                    onPressed: () =>
                        ScheduleCallSheet.show(context, lead, daysAhead: 2),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.blueRibbon,
                      side: BorderSide(color: AppColors.blueRibbon),
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.sm,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.phone_outlined, size: 16),
                    label: const Text('Call Again'),
                    onPressed: () => context.go('/leads/${lead.id}/pre-call'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.blueRibbon,
                      foregroundColor: AppColors.white,
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.sm,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                      elevation: 0,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        body: SafeArea(
          child: Column(
            children: [
              _CallDetailHeader(lead: lead, analysis: analysis),
              if (widget.isNewCall)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: SheetRow(
                    icon: Icons.fact_check_outlined,
                    title: _outcome == null
                        ? 'How did the call go?'
                        : 'Outcome: ${_outcome!.label}',
                    subtitle: _outcome == null
                        ? 'Record the outcome and move to the next lead'
                        : 'Tap to change it',
                    onTap: _askOutcome,
                  ),
                ),
              _TabStrip(
                tabs: _tabs,
                selectedIndex: _selectedTab,
                onSelected: (index) => setState(() => _selectedTab = index),
              ),
              Expanded(
                child: IndexedStack(
                  index: _selectedTab,
                  children: [
                    _SummaryTab(
                      lead: lead,
                      notes: callNotes,
                      rendering: _rendering,
                      isAnalysing: isAnalysing,
                      analysis: analysis,
                      animation: _renderController,
                    ),
                    _ScoreTab(lead: lead, analysis: analysis),
                    _TranscriptTab(leadId: lead.id),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CallDetailHeader extends StatelessWidget {
  const _CallDetailHeader({required this.lead, this.analysis});

  final Lead lead;
  final CallAnalysis? analysis;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppColors.white,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.lg,
      ),
      child: Column(
        children: [
          Row(
            children: [
              LpIconButton(
                icon: Icons.arrow_back,
                onTap: () => goBackOr(context, '/leads/${lead.id}'),
                size: 38,
              ),
              const Spacer(),
              Text(
                'CALL DETAIL',
                style: AppText.label11.copyWith(
                  color: AppColors.schooner,
                  letterSpacing: 1.1,
                ),
              ),
              const Spacer(),
              const SizedBox(width: 38),
            ],
          ),
          Text(
            lead.name,
            style: AppText.display20.copyWith(fontSize: 19),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.lg),
          _HeroScore(score: analysis?.scores.overall),
        ],
      ),
    );
  }
}

class _HeroScore extends StatelessWidget {
  const _HeroScore({required this.score});

  /// Overall score 0–100, or null when there's no analysis yet.
  final int? score;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 128,
      height: 128,
      child: CustomPaint(
        painter: _HeroScorePainter((score ?? 0) / 100),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                score?.toString() ?? '--',
                style: AppText.mono(
                  size: 38,
                  weight: FontWeight.w800,
                  color: AppColors.salem,
                ),
              ),
              Text(
                '/ 100',
                style: AppText.caption11.copyWith(
                  color: AppColors.tide,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeroScorePainter extends CustomPainter {
  _HeroScorePainter(this.progress);

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final stroke = size.width * 0.07;
    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = AppColors.pampas;
    final active = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = AppColors.salem;

    canvas.drawCircle(size.center(Offset.zero), size.width / 2 - stroke, base);
    const gap = math.pi / 5;
    final sweep = ((math.pi * 2) - (gap * 4)) / 4 * progress.clamp(0.12, 1.0);
    for (var i = 0; i < 4; i++) {
      final start = -math.pi / 2 + i * ((math.pi * 2) / 4) + gap / 2;
      canvas.drawArc(rect.deflate(stroke), start, sweep, false, active);
    }
  }

  @override
  bool shouldRepaint(covariant _HeroScorePainter oldDelegate) =>
      oldDelegate.progress != progress;
}

class _TabStrip extends StatelessWidget {
  const _TabStrip({
    required this.tabs,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppColors.white,
      height: 48,
      child: Row(
        children: [
          for (var i = 0; i < tabs.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onSelected(i),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Center(
                        child: Text(
                          tabs[i],
                          style: AppText.body13.copyWith(
                            color: i == selectedIndex
                                ? AppColors.blueRibbon
                                : AppColors.schooner,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      height: 2,
                      width: i == selectedIndex ? 96 : 0,
                      color: AppColors.blueRibbon,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SummaryTab extends StatelessWidget {
  const _SummaryTab({
    required this.lead,
    required this.notes,
    required this.rendering,
    required this.isAnalysing,
    required this.animation,
    this.analysis,
  });

  final Lead lead;
  final String notes;
  final bool rendering;
  final bool isAnalysing;
  final Animation<double> animation;
  final CallAnalysis? analysis;

  @override
  Widget build(BuildContext context) {
    // Show the analysing skeleton during the initial render, or while the
    // backend is still transcribing/scoring and no analysis has arrived yet.
    final showSkeleton = analysis == null && (rendering || isAnalysing);
    if (showSkeleton) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.md,
          AppSpacing.md,
          AppSpacing.xxl,
        ),
        children: [
          _CallRecordingCard(leadId: lead.id),
          const AppGap.md(),
          _RenderingAnalysisPanel(animation: animation),
          const AppGap.md(),
          const _SkeletonSummary(),
        ],
      );
    }

    final a = analysis;
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.xxl,
      ),
      children: [
        _CallRecordingCard(leadId: lead.id),
        const AppGap.md(),
        if (a != null && a.summary.trim().isNotEmpty) ...[
          _AnalysisSummaryCard(summary: a.summary.trim()),
          const AppGap.md(),
        ],
        _CallNotesCard(notes: notes),
        if (a != null && a.keyPoints.isNotEmpty) ...[
          const AppGap.md(),
          _KeyPointsCard(keyPoints: a.keyPoints, notes: notes),
        ],
        // Next steps are always actionable — analysis suggestions when present,
        // otherwise sensible defaults. The action buttons always work.
        const AppGap.md(),
        _NextStepsSection(lead: lead, steps: a?.nextSteps ?? const []),
      ],
    );
  }
}

/// Honest empty state shown before a real analysis exists.
class _AwaitingAnalysisCard extends StatelessWidget {
  const _AwaitingAnalysisCard({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return LpCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        children: [
          const Icon(Icons.insights_outlined, size: 20, color: AppColors.tide),
          const AppGap.sm(axis: Axis.horizontal),
          Expanded(
            child: Text(
              message,
              style: AppText.body13.copyWith(
                color: AppColors.schooner,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AnalysisSummaryCard extends StatelessWidget {
  const _AnalysisSummaryCard({required this.summary});

  final String summary;

  @override
  Widget build(BuildContext context) {
    return LpCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.auto_awesome,
                size: 16,
                color: AppColors.electricViolet,
              ),
              const AppGap.xs(axis: Axis.horizontal),
              Text('Call Summary', style: AppText.display16),
            ],
          ),
          const AppGap.sm(),
          Text(summary, style: AppText.body14.copyWith(height: 1.4)),
        ],
      ),
    );
  }
}

class _RenderingAnalysisPanel extends StatelessWidget {
  const _RenderingAnalysisPanel({required this.animation});

  final Animation<double> animation;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final pulse =
            0.58 + (0.42 * Curves.easeInOut.transform(animation.value));

        return LpCard(
          color: AppColors.ribbonSurface,
          borderColor: AppColors.periwinkle,
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Row(
            children: [
              _PulseDot(opacity: pulse),
              const AppGap.sm(axis: Axis.horizontal),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Analysing call...',
                      style: AppText.body14.copyWith(
                        color: AppColors.blueRibbon,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      'Key points and scores appear within 60 seconds',
                      style: AppText.caption11.copyWith(
                        color: AppColors.schooner,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SkeletonSummary extends StatelessWidget {
  const _SkeletonSummary();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Key Points', style: AppText.display16),
        const AppGap.sm(),
        const _SkeletonLine(widthFactor: 0.94),
        const AppGap.xs(),
        const _SkeletonLine(widthFactor: 0.80),
        const AppGap.xs(),
        const _SkeletonLine(widthFactor: 0.88),
        const AppGap.xs(),
        const _SkeletonLine(widthFactor: 0.66),
        const AppGap.xl(),
        Text('Next Steps', style: AppText.display16),
        const AppGap.sm(),
        const _SkeletonBlock(),
        const AppGap.xs(),
        const _SkeletonBlock(),
        const AppGap.xs(),
        const _SkeletonBlock(),
      ],
    );
  }
}

class _SkeletonLine extends StatelessWidget {
  const _SkeletonLine({required this.widthFactor});

  final double widthFactor;

  @override
  Widget build(BuildContext context) {
    return FractionallySizedBox(
      widthFactor: widthFactor,
      child: Container(
        height: 14,
        decoration: BoxDecoration(
          color: AppColors.westar.withValues(alpha: 0.48),
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
      ),
    );
  }
}

class _SkeletonBlock extends StatelessWidget {
  const _SkeletonBlock();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 48,
      decoration: BoxDecoration(
        color: AppColors.westar.withValues(alpha: 0.36),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
    );
  }
}

class _CallNotesCard extends StatelessWidget {
  const _CallNotesCard({required this.notes});

  final String notes;

  @override
  Widget build(BuildContext context) {
    final trimmedNotes = notes.trim();

    return LpCard(
      color: AppColors.ribbonSurface,
      borderColor: AppColors.periwinkle,
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.sticky_note_2_outlined,
                size: 16,
                color: AppColors.blueRibbon,
              ),
              const AppGap.xs(axis: Axis.horizontal),
              Text(
                'CALL NOTES',
                style: AppText.label11.copyWith(color: AppColors.blueRibbon),
              ),
            ],
          ),
          const AppGap.xs(),
          Text(
            trimmedNotes.isEmpty ? 'No notes captured yet.' : trimmedNotes,
            style: AppText.body13.copyWith(
              color: trimmedNotes.isEmpty
                  ? AppColors.schooner
                  : AppColors.merlin,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _KeyPointsCard extends StatelessWidget {
  const _KeyPointsCard({required this.keyPoints, required this.notes});

  final List<String> keyPoints;
  final String notes;

  @override
  Widget build(BuildContext context) {
    final capturedNotes = notes.trim();
    final points = [...keyPoints, if (capturedNotes.isNotEmpty) capturedNotes];

    return LpCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.auto_awesome,
                size: 16,
                color: AppColors.electricViolet,
              ),
              const AppGap.xs(axis: Axis.horizontal),
              Text('Key Points', style: AppText.display16),
            ],
          ),
          const AppGap.sm(),
          for (final point in points)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: AppSpacing.xs),
                    child: Icon(
                      Icons.circle,
                      size: 6,
                      color: AppColors.blueRibbon,
                    ),
                  ),
                  const AppGap.sm(axis: Axis.horizontal),
                  Expanded(child: Text(point, style: AppText.body14)),
                  const Icon(
                    Icons.edit_outlined,
                    size: 14,
                    color: AppColors.tide,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _NextStepsSection extends StatelessWidget {
  const _NextStepsSection({required this.lead, required this.steps});

  final Lead lead;
  final List<AnalysisNextStep> steps;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Next Steps', style: AppText.display16),
        const AppGap.sm(),
        // AI-suggested steps (when the call has been analysed).
        for (var i = 0; i < steps.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: LpCard(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.sm,
                AppSpacing.sm,
                AppSpacing.sm,
                AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.ribbonSurface,
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                    ),
                    child: Text(
                      '${i + 1}',
                      style: AppText.body13.copyWith(
                        color: AppColors.blueRibbon,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const AppGap.sm(axis: Axis.horizontal),
                  Expanded(
                    child: Text(
                      steps[i].title,
                      style: AppText.body13.copyWith(
                        color: AppColors.zeus,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        // Always-available quick actions.
        _NextStepAction(
          icon: Icons.calendar_today_outlined,
          label: 'Schedule a follow-up',
          color: AppColors.blueRibbon,
          onTap: () => ScheduleCallSheet.show(context, lead, daysAhead: 2),
        ),
        const AppGap.xs(),
        _NextStepAction(
          icon: Icons.phone_outlined,
          label: 'Call ${lead.name} again',
          color: AppColors.greenHaze,
          onTap: () => context.go('/leads/${lead.id}/pre-call'),
        ),
        const AppGap.xs(),
        _NextStepAction(
          icon: Icons.sms_outlined,
          label: 'Send a message',
          color: AppColors.electricViolet,
          onTap: () => launchSms(lead.phone),
        ),
      ],
    );
  }
}

class _NextStepAction extends StatelessWidget {
  const _NextStepAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return TapScale(
      onTap: onTap,
      child: LpCard(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Icon(icon, size: 16, color: color),
            ),
            const AppGap.sm(axis: Axis.horizontal),
            Expanded(
              child: Text(
                label,
                style: AppText.body14.copyWith(
                  color: AppColors.zeus,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Icon(Icons.chevron_right, size: 18, color: AppColors.tide),
          ],
        ),
      ),
    );
  }
}

class _ScoreTab extends StatelessWidget {
  const _ScoreTab({required this.lead, this.analysis});

  final Lead lead;
  final CallAnalysis? analysis;

  @override
  Widget build(BuildContext context) {
    final a = analysis;
    if (a == null) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.md,
          AppSpacing.md,
          AppSpacing.xxl,
        ),
        children: const [
          _AwaitingAnalysisCard(
            message:
                'Call scores appear after you capture and transcribe the '
                'call from the Summary tab.',
          ),
        ],
      );
    }

    final s = a.scores;
    final metrics = <(String, int)>[
      ('Overall', s.overall),
      ('Telecaller', s.telecaller),
      ('Lead Quality', s.leadQuality),
      ('Sentiment', s.sentiment),
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.xxl,
      ),
      children: [
        GridView.count(
          crossAxisCount: 2,
          crossAxisSpacing: 10,
          mainAxisSpacing: 10,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          childAspectRatio: 1.08,
          children: [
            for (final m in metrics)
              _MetricScoreCard(
                label: m.$1,
                score: m.$2,
                delta: '',
                good: m.$2 >= 70,
              ),
          ],
        ),
        const AppGap.lg(),
        Row(
          children: [
            Expanded(child: Text('Score Breakdown', style: AppText.display16)),
            _ScoreTag(label: 'Overall - ${s.overall}/100'),
          ],
        ),
        const AppGap.sm(),
        for (final b in a.breakdown)
          _BreakdownRow(
            label: b.label,
            score: '${b.score}/20',
            progress: b.progress,
            note: b.note,
            good: b.good,
          ),
        const AppGap.md(),
        _ScoreSentimentCard(
          note: a.sentimentNote,
          segments: a.sentimentTimeline,
        ),
      ],
    );
  }
}

class _MetricScoreCard extends StatelessWidget {
  const _MetricScoreCard({
    required this.label,
    required this.score,
    required this.delta,
    this.good = true,
  });

  final String label;
  final int score;
  final String delta;
  final bool good;

  @override
  Widget build(BuildContext context) {
    final color = good ? AppColors.greenHaze : AppColors.tahitiGold;
    return LpCard(
      padding: const EdgeInsets.all(AppSpacing.sm),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _MiniScoreRing(score: score, color: color),
          const AppGap.sm(),
          Text(
            label,
            style: AppText.body13.copyWith(
              color: AppColors.merlin,
              fontWeight: FontWeight.w700,
            ),
          ),
          const AppGap.xxs(),
          Text(
            delta,
            style: AppText.body13.copyWith(
              color: good ? AppColors.greenHaze : AppColors.alizarin,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniScoreRing extends StatelessWidget {
  const _MiniScoreRing({required this.score, required this.color});

  final int score;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 72,
      height: 72,
      child: CustomPaint(
        painter: _MiniScorePainter(score / 100, color),
        child: Center(
          child: Text(
            '$score',
            style: AppText.mono(
              size: 24,
              weight: FontWeight.w800,
              color: color,
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniScorePainter extends CustomPainter {
  _MiniScorePainter(this.progress, this.color);

  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final stroke = size.width * 0.09;
    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = AppColors.pampas;
    final active = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawArc(
      rect.deflate(stroke),
      -math.pi / 2,
      math.pi * 2,
      false,
      base,
    );
    canvas.drawArc(
      rect.deflate(stroke),
      -math.pi / 2,
      math.pi * 2 * progress,
      false,
      active,
    );
  }

  @override
  bool shouldRepaint(covariant _MiniScorePainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

class _ScoreTag extends StatelessWidget {
  const _ScoreTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xxs,
      ),
      decoration: BoxDecoration(
        color: AppColors.pampas,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: AppColors.westar),
      ),
      child: Text(
        label,
        style: AppText.caption11.copyWith(color: AppColors.merlin),
      ),
    );
  }
}

class _BreakdownRow extends StatelessWidget {
  const _BreakdownRow({
    required this.label,
    required this.score,
    required this.progress,
    required this.note,
    this.good = true,
  });

  final String label;
  final String score;
  final double progress;
  final String note;
  final bool good;

  @override
  Widget build(BuildContext context) {
    final color = good ? AppColors.greenHaze : AppColors.tahitiGold;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: AppText.body14.copyWith(
                    color: AppColors.zeus,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Text(
                score,
                style: AppText.body13.copyWith(
                  color: color,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const AppGap.xs(),
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.pill),
            child: LinearProgressIndicator(
              minHeight: 6,
              value: progress,
              color: color,
              backgroundColor: AppColors.westar,
            ),
          ),
          const AppGap.xs(),
          Text(
            note,
            style: AppText.caption11.copyWith(
              color: AppColors.schooner,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _ScoreSentimentCard extends StatelessWidget {
  const _ScoreSentimentCard({this.note, this.segments = const []});

  final String? note;
  final List<SentimentSegment> segments;

  /// Maps the backend's sentiment bucket to the timeline bar colour.
  static Color _segmentColor(String label) {
    switch (label) {
      case 'frustrated':
        return AppColors.alizarin;
      case 'cautious':
        return AppColors.tahitiGold;
      case 'interested':
        return AppColors.greenHaze;
      case 'neutral':
      default:
        return AppColors.westar;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasSegments = segments.isNotEmpty;
    return LpCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.auto_awesome,
                size: 14,
                color: AppColors.electricViolet,
              ),
              const AppGap.xs(axis: Axis.horizontal),
              Text(
                'SENTIMENT TIMELINE',
                style: AppText.label11.copyWith(
                  color: AppColors.electricViolet,
                ),
              ),
            ],
          ),
          const AppGap.sm(),
          if (hasSegments)
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.xs),
              child: Row(
                // Real, equal-width slices coloured by each slice's sentiment
                // (was a fixed set of hardcoded bars).
                children: [
                  for (final s in segments)
                    Expanded(
                      child: ColoredBox(
                        color: _segmentColor(s.label),
                        child: const SizedBox(height: AppSpacing.lg),
                      ),
                    ),
                ],
              ),
            )
          else
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.xs),
              child: const ColoredBox(
                color: AppColors.westar,
                child: SizedBox(height: AppSpacing.lg, width: double.infinity),
              ),
            ),
          const AppGap.xs(),
          Text(
            (note != null && note!.trim().isNotEmpty)
                ? note!.trim()
                : 'No sentiment signal detected for this call.',
            style: AppText.caption11.copyWith(color: AppColors.schooner),
          ),
        ],
      ),
    );
  }
}

String _formatTimestamp(double? seconds) {
  if (seconds == null) return '';
  final total = seconds.round();
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

/// Renders the real diarized transcript once a recording has been transcribed,
/// with an original ⇄ English toggle. Empty state until then.
class _TranscriptTab extends ConsumerStatefulWidget {
  const _TranscriptTab({required this.leadId});

  final String leadId;

  @override
  ConsumerState<_TranscriptTab> createState() => _TranscriptTabState();
}

class _TranscriptTabState extends ConsumerState<_TranscriptTab> {
  bool _showEnglish = false;

  @override
  Widget build(BuildContext context) {
    final capture = ref.watch(callCaptureProvider)[widget.leadId];
    final transcription = capture?.transcription;
    final leads = ref.watch(leadsProvider);
    final lead = leads.firstWhere(
      (l) => l.id == widget.leadId,
      orElse: Lead.empty,
    );

    if (transcription == null || transcription.entries.isEmpty) {
      return const _TranscriptEmptyState();
    }

    // TranscriptionService normalises backend AGENT to speakerId "0" and USER
    // to "1". Do not infer roles from who happens to speak first: many dialer
    // recordings begin with the lead saying hello.
    final hasEnglish = transcription.entries.any(
      (e) => (e.textEn ?? '').trim().isNotEmpty,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.xxl,
      ),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if ((transcription.language ?? '').isNotEmpty)
              _MetaChip(label: transcription.language!),
            if (capture?.recording != null)
              _MetaChip(label: capture!.recording!.readableSize),
            _MetaChip(label: '${transcription.entries.length} turns'),
          ],
        ),
        const AppGap.sm(),
        if (hasEnglish) ...[
          _TranscriptLanguageToggle(
            showEnglish: _showEnglish,
            onToggle: () => setState(() => _showEnglish = !_showEnglish),
          ),
          const AppGap.sm(),
        ],
        const AppGap.xs(),
        for (final entry in transcription.entries)
          _MessageBubble(
            speaker: entry.speakerId == '0' ? 'You' : lead.name,
            time: _formatTimestamp(entry.start),
            text: _showEnglish && (entry.textEn ?? '').trim().isNotEmpty
                ? entry.textEn!.trim()
                : entry.text,
            outgoing: entry.speakerId == '0',
          ),
      ],
    );
  }
}

class _TranscriptLanguageToggle extends StatelessWidget {
  const _TranscriptLanguageToggle({
    required this.showEnglish,
    required this.onToggle,
  });

  final bool showEnglish;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return LpCard(
      color: AppColors.ribbonSurface,
      borderColor: AppColors.periwinkle,
      padding: const EdgeInsets.all(AppSpacing.sm),
      child: Row(
        children: [
          const Icon(Icons.language, size: 18, color: AppColors.blueRibbon),
          const AppGap.sm(axis: Axis.horizontal),
          Expanded(
            child: Text(
              showEnglish
                  ? 'Showing English translation.'
                  : 'Showing original language.',
              style: AppText.body13.copyWith(color: AppColors.merlin),
            ),
          ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onToggle,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.xs,
              ),
              decoration: BoxDecoration(
                color: AppColors.white,
                borderRadius: BorderRadius.circular(AppRadius.xs),
                border: Border.all(color: AppColors.periwinkle),
              ),
              child: Text(
                showEnglish ? 'View original' : 'View English',
                style: AppText.body13.copyWith(
                  color: AppColors.blueRibbon,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TranscriptEmptyState extends StatelessWidget {
  const _TranscriptEmptyState();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.graphic_eq, size: 40, color: AppColors.schooner),
            const AppGap.sm(),
            Text('No transcript yet', style: AppText.display16),
            const AppGap.xs(),
            Text(
              'Capture the call recording and tap Transcribe on the Summary '
              'tab. The conversation will appear here, speaker by speaker.',
              style: AppText.body13.copyWith(
                color: AppColors.schooner,
                height: 1.4,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: AppColors.pampas,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: AppColors.westar),
      ),
      child: Text(
        label,
        style: AppText.caption11.copyWith(
          color: AppColors.merlin,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.speaker,
    required this.time,
    required this.text,
    this.outgoing = false,
  });

  final String speaker;
  final String time;
  final String text;
  final bool outgoing;

  @override
  Widget build(BuildContext context) {
    final alignment = outgoing ? Alignment.centerRight : Alignment.centerLeft;
    final width = MediaQuery.sizeOf(context).width * 0.74;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Align(
        alignment: alignment,
        child: Column(
          crossAxisAlignment: outgoing
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            Text(
              outgoing ? '$time  $speaker' : '$speaker  $time',
              style: AppText.caption11.copyWith(
                color: AppColors.schooner,
                fontWeight: FontWeight.w700,
              ),
            ),
            const AppGap.xxs(),
            Container(
              width: width,
              padding: const EdgeInsets.all(AppSpacing.sm),
              decoration: BoxDecoration(
                color: outgoing ? AppColors.ribbonSurface : AppColors.white,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(
                  color: outgoing ? AppColors.periwinkle : AppColors.westar,
                ),
              ),
              child: Text(text, style: AppText.body13.copyWith(height: 1.35)),
            ),
          ],
        ),
      ),
    );
  }
}

class _PulseDot extends StatelessWidget {
  const _PulseDot({required this.opacity});

  final double opacity;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        color: AppColors.blueRibbon.withValues(
          alpha: opacity.clamp(0.20, 0.38),
        ),
        shape: BoxShape.circle,
      ),
      child: Center(
        child: Container(
          width: 8,
          height: 8,
          decoration: const BoxDecoration(
            color: AppColors.blueRibbon,
            shape: BoxShape.circle,
          ),
        ),
      ),
    );
  }
}

/// Reflects the capture → transcribe flow for the call's recording file.
///
/// Reads [callCaptureProvider] (kept in sync by [_PostCallScreenState], which
/// triggers a scan on open and on resume) and offers the actions appropriate to
/// the current [CaptureStatus].
class _CallRecordingCard extends ConsumerWidget {
  const _CallRecordingCard({required this.leadId});

  final String leadId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(callCaptureProvider.notifier);
    final capture =
        ref.watch(callCaptureProvider)[leadId] ?? const CallCaptureState();

    final (icon, iconColor, title, subtitle) = _present(capture);

    return LpCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: capture.isBusy
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: iconColor,
                        ),
                      )
                    : Icon(icon, size: 19, color: iconColor),
              ),
              const AppGap.sm(axis: Axis.horizontal),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: AppText.body14.copyWith(
                        color: AppColors.zeus,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const AppGap.xxs(),
                    Text(
                      subtitle,
                      style: AppText.caption11.copyWith(
                        color: AppColors.schooner,
                        height: 1.3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (capture.status == CaptureStatus.transcribing) ...[
            const AppGap.sm(),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: (capture.processingPercent ?? 0) > 0
                    ? (capture.processingPercent! / 100).clamp(0.0, 1.0)
                    : null,
                minHeight: 4,
                backgroundColor: AppColors.blueRibbon.withValues(alpha: 0.12),
                valueColor: AlwaysStoppedAnimation<Color>(AppColors.blueRibbon),
              ),
            ),
          ],
          ..._actions(context, ref, notifier, capture),
        ],
      ),
    );
  }

  /// (icon, color, title, subtitle) for the current status.
  (IconData, Color, String, String) _present(CallCaptureState capture) {
    switch (capture.status) {
      case CaptureStatus.idle:
      case CaptureStatus.checkingPermission:
      case CaptureStatus.scanning:
        return (
          Icons.graphic_eq,
          AppColors.blueRibbon,
          'Finding call recording…',
          'Reading the recording your dialer saved for this call.',
        );
      case CaptureStatus.found:
        final r = capture.recording!;
        return (
          Icons.audiotrack,
          AppColors.greenHaze,
          'Recording captured',
          '${r.fileName} · ${r.readableSize}',
        );
      case CaptureStatus.transcribing:
        return (
          Icons.cloud_upload_outlined,
          AppColors.blueRibbon,
          capture.processingLabel ?? 'Uploading recording…',
          'This takes 2–4 min on first run (Whisper AI on CPU).',
        );
      case CaptureStatus.transcribed:
        return (
          Icons.check_circle_outline,
          AppColors.greenHaze,
          'Transcript ready',
          'Open the Transcript tab to read it.',
        );
      case CaptureStatus.notFound:
        return (
          Icons.search_off,
          AppColors.tahitiGold,
          'No recording found',
          capture.message ?? 'Is auto-record enabled in your dialer?',
        );
      case CaptureStatus.permissionDenied:
        return (
          Icons.lock_outline,
          AppColors.tahitiGold,
          'Storage access needed',
          capture.message ?? 'Grant access to read the recording file.',
        );
      case CaptureStatus.permissionBlocked:
        return (
          Icons.lock_outline,
          AppColors.tahitiGold,
          'Storage access blocked',
          capture.message ?? 'Turn it on in Settings to read recordings.',
        );
      case CaptureStatus.unsupported:
        return (
          Icons.info_outline,
          AppColors.schooner,
          'Android only',
          capture.message ?? 'Call recording capture is not available here.',
        );
      case CaptureStatus.error:
        return (
          Icons.error_outline,
          AppColors.alizarin,
          'Something went wrong',
          capture.message ?? 'Please try again.',
        );
    }
  }

  List<Widget> _actions(
    BuildContext context,
    WidgetRef ref,
    CallCaptureController notifier,
    CallCaptureState capture,
  ) {
    Widget bar(List<Widget> buttons) => Padding(
      padding: const EdgeInsets.only(top: AppSpacing.sm),
      child: Row(children: buttons),
    );

    switch (capture.status) {
      case CaptureStatus.found:
        return [
          bar([
            _RecordingActionButton(
              label: 'Transcribe',
              filled: true,
              onTap: () => notifier.transcribe(leadId),
            ),
          ]),
        ];
      case CaptureStatus.notFound:
        return [
          bar([
            _RecordingActionButton(
              label: 'Retry',
              onTap: () => notifier.captureLatest(leadId, manual: true),
            ),
          ]),
        ];
      case CaptureStatus.permissionDenied:
        return [
          bar([
            _RecordingActionButton(
              label: 'Grant access',
              filled: true,
              onTap: () => notifier.captureLatest(leadId, manual: true),
            ),
          ]),
        ];
      case CaptureStatus.permissionBlocked:
        return [
          bar([
            _RecordingActionButton(
              label: 'Open settings',
              filled: true,
              onTap: () => notifier.openPermissionSettings(),
            ),
          ]),
        ];
      case CaptureStatus.error:
        // If we already have a file, the failure was during transcription.
        return [
          bar([
            _RecordingActionButton(
              label: capture.hasRecording ? 'Retry transcription' : 'Retry',
              onTap: () => capture.hasRecording
                  ? notifier.transcribe(leadId)
                  : notifier.captureLatest(leadId, manual: true),
            ),
          ]),
        ];
      case CaptureStatus.idle:
      case CaptureStatus.checkingPermission:
      case CaptureStatus.scanning:
      case CaptureStatus.transcribing:
      case CaptureStatus.transcribed:
      case CaptureStatus.unsupported:
        return const [];
    }
  }
}

class _RecordingActionButton extends StatelessWidget {
  const _RecordingActionButton({
    required this.label,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: filled ? AppColors.blueRibbon : AppColors.ribbonSurface,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        child: Text(
          label,
          style: AppText.body13.copyWith(
            color: filled ? AppColors.white : AppColors.blueRibbon,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}
