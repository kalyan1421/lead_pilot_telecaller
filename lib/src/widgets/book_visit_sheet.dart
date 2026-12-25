import 'package:flutter/material.dart';
import 'package:flutter_app_utilities/flutter_app_utilities.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../models/lead.dart';
import '../state/workflow.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import 'leadpilot_widgets.dart';
import 'schedule_call_sheet.dart';
import 'sheet_frame.dart';

class BookVisitSheet extends ConsumerStatefulWidget {
  const BookVisitSheet({super.key, required this.lead});

  final Lead lead;

  static Future<bool?> show(BuildContext context, Lead lead) =>
      SheetFrame.show<bool>(context, BookVisitSheet(lead: lead));

  @override
  ConsumerState<BookVisitSheet> createState() => _BookVisitSheetState();
}

class _BookVisitSheetState extends ConsumerState<BookVisitSheet> {
  final _notes = TextEditingController();
  late DateTime _date = DateTime.now().add(const Duration(days: 1));
  TimeOfDay _time = const TimeOfDay(hour: 11, minute: 0);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final at = DateTime(
      _date.year,
      _date.month,
      _date.day,
      _time.hour,
      _time.minute,
    );
    final rowId = widget.lead.rowId;
    if (!at.isAfter(DateTime.now())) {
      setState(() => _error = 'Choose a time that is still to come.');
      return;
    }
    if (rowId == null) {
      setState(() => _error = 'Connect to the internet to book a visit.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref
          .read(workflowRepositoryProvider)
          .bookVisit(rowId, at, notes: _notes.text.trim());
      ref.invalidate(visitsProvider);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = workflowError(e, "Couldn't book the visit");
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SheetFrame(
      title: 'Book a visit',
      subtitle: widget.lead.name,
      children: [
        Row(
          children: [
            Expanded(
              child: ScheduleCallPickerTile(
                icon: Icons.calendar_today_outlined,
                label: 'Date',
                value: DateFormat('EEE, d MMM').format(_date),
                onTap: () async {
                  final now = DateTime.now();
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: _date,
                    firstDate: now,
                    lastDate: now.add(const Duration(days: 365)),
                  );
                  if (picked != null && mounted) setState(() => _date = picked);
                },
              ),
            ),
            const AppGap.sm(axis: Axis.horizontal),
            Expanded(
              child: ScheduleCallPickerTile(
                icon: Icons.access_time_outlined,
                label: 'Time',
                value: _time.format(context),
                onTap: () async {
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: _time,
                  );
                  if (picked != null && mounted) setState(() => _time = picked);
                },
              ),
            ),
          ],
        ),
        const AppGap.sm(),
        TextField(
          controller: _notes,
          maxLines: 2,
          style: AppText.body14.copyWith(color: AppColors.zeus),
          decoration: const InputDecoration(
            hintText: 'What is the visit for? (optional)',
            border: OutlineInputBorder(),
          ),
        ),
        if (_error != null) ...[
          const AppGap.xs(),
          Text(
            _error!,
            style: AppText.body13.copyWith(color: AppColors.alizarin),
          ),
        ],
        const AppGap.md(),
        PrimaryButton(label: 'Book visit', loading: _saving, onTap: _save),
      ],
    );
  }
}
