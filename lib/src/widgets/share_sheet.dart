import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/lead.dart';
import '../models/workflow.dart';
import '../state/workflow.dart';
import '../state/providers.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import 'leadpilot_widgets.dart';
import 'sheet_frame.dart';

/// Pick a message or a file, then finish in WhatsApp. The telecaller presses
/// send there, so nothing here may say a message was sent.
class ShareSheet extends ConsumerStatefulWidget {
  const ShareSheet({super.key, required this.lead, this.suggested});

  final Lead lead;

  /// Opens straight on this message instead of the list.
  final SuggestedMessage? suggested;

  static Future<void> show(
    BuildContext context,
    Lead lead, {
    SuggestedMessage? suggested,
  }) => SheetFrame.show<void>(
    context,
    ShareSheet(lead: lead, suggested: suggested),
  );

  @override
  ConsumerState<ShareSheet> createState() => _ShareSheetState();
}

class _ShareSheetState extends ConsumerState<ShareSheet> {
  final _message = TextEditingController();
  MessageTemplate? _template;
  String _original = '';

  /// Id of the row being worked on.
  String? _busy;
  String? _error;

  @override
  void initState() {
    super.initState();
    final s = widget.suggested;
    if (s != null) {
      // Straight to the check-the-message step; if it can't be prepared, the
      // full list with the reason is what they see.
      _choose(MessageTemplate(id: s.templateId, name: s.name, body: ''));
    }
  }

  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  Future<void> _run(String id, String failure, Future<void> Function() work) async {
    if (_busy != null) return;
    setState(() {
      _busy = id;
      _error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) setState(() => _error = workflowError(e, failure));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _open(String? url) async {
    if (url == null) {
      setState(() => _error = 'This number does not work with WhatsApp.');
      return;
    }
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (!mounted) return;
    if (!opened) {
      setState(() => _error = "Couldn't open WhatsApp on this phone.");
      return;
    }
    // Shows the share on the lead's activity when they come back, and drops
    // the message from the queue's "ready" list.
    unawaited(ref.read(queueProvider.notifier).refresh());
    ref.read(leadsProvider.notifier).enrich(widget.lead.id);
    Navigator.of(context).pop();
  }

  void _choose(MessageTemplate t) => _run(
    t.id,
    "Couldn't prepare that message",
    () async {
      final text = await ref
          .read(workflowRepositoryProvider)
          .previewTemplate(t.id, widget.lead.id);
      if (!mounted) return;
      setState(() {
        _template = t;
        _original = text;
        _message.text = text;
      });
    },
  );

  void _shareTemplate() => _run(
    'share',
    "Couldn't prepare that message",
    () async {
      final text = _message.text.trim();
      await _open(
        await ref
            .read(workflowRepositoryProvider)
            .shareTemplate(
              _template!.id,
              widget.lead.id,
              message: text == _original.trim() ? null : text,
            ),
      );
    },
  );

  void _shareFile(SharedFile f) => _run(
    f.id,
    "Couldn't prepare that file",
    () async => _open(
      await ref
          .read(workflowRepositoryProvider)
          .shareFile(f.id, widget.lead.rowId!),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final error = _error == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              style: AppText.body13.copyWith(color: AppColors.alizarin),
            ),
          );
    if (_template != null) {
      return SheetFrame(
        title: _template!.name,
        subtitle: 'Check the message. You press send in WhatsApp.',
        children: [
          ?error,
          TextField(
            controller: _message,
            minLines: 4,
            maxLines: 10,
            onChanged: (_) => setState(() {}),
            style: AppText.body14.copyWith(color: AppColors.zeus),
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),
          const AppGap.md(),
          PrimaryButton(
            label: 'Open WhatsApp',
            icon: Icons.open_in_new,
            loading: _busy != null,
            onTap: _message.text.trim().isEmpty ? null : _shareTemplate,
          ),
          TextButton(
            onPressed: () => setState(() => _template = null),
            child: const Text('Back'),
          ),
        ],
      );
    }
    return SheetFrame(
      title: 'Share on WhatsApp',
      subtitle: widget.lead.name,
      children: [
        ?error,
        Text('MESSAGES', style: AppText.label11),
        const AppGap.xs(),
        ..._section(
          ref.watch(templatesProvider),
          empty: 'No messages yet. Your founder adds them on the web.',
          retry: () => ref.invalidate(templatesProvider),
          row: (t) => SheetRow(
            icon: Icons.chat_outlined,
            color: AppColors.greenHaze,
            title: t.name,
            subtitle: t.body,
            busy: _busy == t.id,
            onTap: () => _choose(t),
          ),
        ),
        const AppGap.sm(),
        Text('FILES', style: AppText.label11),
        const AppGap.xs(),
        if (widget.lead.rowId == null)
          Text('Connect to the internet to share files.', style: AppText.body13)
        else
          ..._section(
            ref.watch(filesProvider),
            empty: 'No files yet. Your founder adds them on the web.',
            retry: () => ref.invalidate(filesProvider),
            row: (f) => SheetRow(
              icon: Icons.description_outlined,
              title: f.label,
              subtitle: "You'll be told when they open it",
              busy: _busy == f.id,
              onTap: () => _shareFile(f),
            ),
          ),
      ],
    );
  }

  List<Widget> _section<T>(
    AsyncValue<List<T>> value, {
    required String empty,
    required VoidCallback retry,
    required Widget Function(T) row,
  }) => value.when(
    skipLoadingOnReload: true,
    data: (items) => items.isEmpty
        ? [Text(empty, style: AppText.body13)]
        : [for (final i in items) row(i)],
    error: (_, _) => [
      TextButton(onPressed: retry, child: const Text("Couldn't load. Retry")),
    ],
    loading: () => const [
      Center(
        child: Padding(
          padding: EdgeInsets.all(12),
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    ],
  );
}
