import 'package:flutter/material.dart';

import '../../models/task_list.dart';
import '../../services/task_list_service.dart';
import 'task_list_editor.dart';
import 'task_list_run_view.dart';

/// Asks when a list should start: now, or a chosen day and time.
Future<DateTime?> pickTaskListStart(BuildContext context, {String action = 'Start'}) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          key: const Key('task-start-now'),
          leading: const Icon(Icons.play_arrow_rounded),
          title: Text('$action now'),
          onTap: () => Navigator.pop(ctx, 'now'),
        ),
        ListTile(
          key: const Key('task-start-later'),
          leading: const Icon(Icons.schedule_rounded),
          title: Text('$action at a set time…'),
          onTap: () => Navigator.pop(ctx, 'later'),
        ),
      ]),
    ),
  );
  if (choice == 'now') return DateTime.now();
  if (choice != 'later' || !context.mounted) return null;
  final now = DateTime.now();
  final day = await showDatePicker(context: context, firstDate: now, lastDate: now.add(const Duration(days: 60)), initialDate: now);
  if (day == null || !context.mounted) return null;
  final time = await showTimePicker(context: context, initialTime: const TimeOfDay(hour: 9, minute: 0));
  if (time == null) return null;
  final at = DateTime(day.year, day.month, day.day, time.hour, time.minute);
  return at.isBefore(now) ? now : at;
}

/// The player's task lists: those under way, their own to start, and how
/// past ones went.
class PlayerTaskListsView extends StatelessWidget {
  const PlayerTaskListsView({super.key, required this.service, required this.canSetOwn});

  final TaskListService service;

  /// Setting your own lists needs the Patreon code; doing a director's doesn't.
  final bool canSetOwn;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final theme = Theme.of(context);
        final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
        final now = service.now;
        final current = service.current;
        final history = service.history;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            _heading(theme, 'UNDER WAY'),
            if (current.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  canSetOwn
                      ? 'No task lists right now. Start one of your own below, or wait for one from your director.'
                      : 'No task lists right now. Your director can send you one.',
                  style: TextStyle(color: muted),
                ),
              ),
            for (final run in current) _runCard(context, run, now),
            const SizedBox(height: 16),
            _heading(theme, 'YOUR OWN LISTS'),
            if (!canSetOwn)
              Text('Setting your own task lists needs the Patreon code, as Quests do.', style: TextStyle(color: muted))
            else ...[
              for (final t in service.templates) _templateTile(context, t),
              const SizedBox(height: 4),
              OutlinedButton.icon(
                key: const Key('task-list-new'),
                icon: const Icon(Icons.add_rounded),
                label: const Text('New task list'),
                onPressed: () async {
                  final t = await TaskListEditor.open(context);
                  if (t != null) await service.saveTemplate(t);
                },
              ),
            ],
            if (history.isNotEmpty) ...[
              const SizedBox(height: 16),
              _heading(theme, 'PAST'),
              for (final run in history.take(20)) _runCard(context, run, now),
            ],
          ],
        );
      },
    );
  }

  Widget _heading(ThemeData theme, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(text,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.1, color: theme.colorScheme.primary)),
      );

  Widget _runCard(BuildContext context, TaskListRun run, DateTime now) {
    final total = run.list.tasks.length;
    return Card(
      key: Key('task-run-${run.id}'),
      child: ListTile(
        leading: Icon(
          run.ended
              ? (run.net >= 0 ? Icons.emoji_events_rounded : Icons.trending_down_rounded)
              : (run.isUpcoming(now) ? Icons.schedule_rounded : Icons.checklist_rounded),
        ),
        title: Text(run.list.title),
        subtitle: Text([
          taskRunStatus(context, run, now),
          run.isSelf ? 'Your own' : 'From ${run.assignedByName ?? 'your director'}',
          if (run.repeatsNext) 'Repeats',
        ].join(' · ')),
        trailing: run.ended ? null : Text('${run.doneCount}/$total'),
        onTap: () => TaskListRunView.open(context, service, run),
      ),
    );
  }

  Widget _templateTile(BuildContext context, TaskListTemplate t) => Card(
        key: Key('task-template-${t.id}'),
        child: ListTile(
          title: Text(t.title),
          subtitle: Text('${t.tasks.length} tasks · ${taskListLengthLabel(t.lengthMinutes)}'
              '${t.autoRepeat ? ' · repeats' : ''} · up to ${t.maxPoints} points'),
          onTap: () async {
            final edited = await TaskListEditor.open(context, initial: t);
            if (edited != null) await service.saveTemplate(edited);
          },
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              tooltip: 'Delete',
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: () => service.deleteTemplate(t.id),
            ),
            FilledButton(
              key: Key('task-template-start-${t.id}'),
              onPressed: () async {
                final at = await pickTaskListStart(context);
                if (at == null) return;
                final run = service.startSelf(t, startsAt: at);
                if (run != null && context.mounted) TaskListRunView.open(context, service, run);
              },
              child: const Text('Start'),
            ),
          ]),
        ),
      );
}
