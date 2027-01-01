import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/task_list_service.dart';
import 'task_list_run_view.dart';

/// The player's task lists under way, on the main screen: time left and how
/// many tasks are done, a tap from each list. Hidden when there are none.
class TaskListsDashboardCard extends StatelessWidget {
  const TaskListsDashboardCard({super.key, this.service});

  final TaskListService? service;

  @override
  Widget build(BuildContext context) {
    TaskListService? svc = service;
    if (svc == null) {
      try {
        svc = Provider.of<TaskListService>(context);
      } catch (_) {
        return const SizedBox.shrink();
      }
    }
    final tasks = svc;
    return ListenableBuilder(
      listenable: tasks,
      builder: (context, _) {
        final current = tasks.current;
        if (current.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        final now = tasks.now;
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Card(
            key: const Key('dashboard-task-lists'),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Icon(Icons.checklist_rounded, color: theme.colorScheme.primary, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    'TASK LISTS',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1.2, color: theme.colorScheme.primary),
                  ),
                ]),
                for (final run in current)
                  ListTile(
                    key: Key('dashboard-task-run-${run.id}'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(run.list.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(taskRunStatus(context, run, now)),
                    trailing: SizedBox(
                      width: 44,
                      height: 44,
                      child: Stack(alignment: Alignment.center, children: [
                        CircularProgressIndicator(
                          value: run.list.tasks.isEmpty ? 0 : run.doneCount / run.list.tasks.length,
                          strokeWidth: 4,
                          backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.15),
                        ),
                        Text('${run.doneCount}/${run.list.tasks.length}', style: const TextStyle(fontSize: 11)),
                      ]),
                    ),
                    onTap: () => TaskListRunView.open(context, tasks, run),
                  ),
              ]),
            ),
          ),
        );
      },
    );
  }
}
