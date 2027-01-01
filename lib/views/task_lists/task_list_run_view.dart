import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../core/utils/image_compressor.dart';
import '../../models/task_list.dart';
import '../../services/task_list_service.dart';
import 'player_task_lists_view.dart' show pickTaskListStart;
import '../../widgets/base64_image.dart';

/// "3h 20m", "2d 4h", "12m": what's left of a window, roughly.
String taskTimeLeft(Duration d) {
  if (d.isNegative) d = Duration.zero;
  if (d.inDays >= 1) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours >= 1) return '${d.inHours}h ${d.inMinutes % 60}m';
  return '${d.inMinutes.clamp(1, 59)}m';
}

/// A short "Mon 9:00" for a time within the next week or so.
String taskWhen(BuildContext context, DateTime t) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  final time = TimeOfDay.fromDateTime(t).format(context);
  return '${days[t.weekday - 1]} ${t.day}/${t.month} $time';
}

/// Where a run stands, in one line.
String taskRunStatus(BuildContext context, TaskListRun run, DateTime now) {
  if (run.ended) {
    final waiting = run.awaitingReview;
    return waiting > 0 ? 'Ended · $waiting waiting for review' : 'Ended · ${run.net >= 0 ? '+' : ''}${run.net} points';
  }
  if (run.isUpcoming(now)) return 'Starts ${taskWhen(context, run.startsAt)}';
  return '${taskTimeLeft(run.endsAt.difference(now))} left · ${run.doneCount}/${run.list.tasks.length} done';
}

/// One run of a task list, from the player's side.
class TaskListRunView extends StatelessWidget {
  const TaskListRunView({super.key, required this.service, required this.runId});

  final TaskListService service;
  final String runId;

  static Future<void> open(BuildContext context, TaskListService service, TaskListRun run) => Navigator.of(context)
      .push(MaterialPageRoute(builder: (_) => TaskListRunView(service: service, runId: run.id)));

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final run = service.runById(runId);
        if (run == null) {
          return Scaffold(appBar: AppBar(), body: const Center(child: Text('This list is gone.')));
        }
        final theme = Theme.of(context);
        final now = service.now;
        final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
        final open = run.isOpen(now);
        return Scaffold(
          appBar: AppBar(
            title: Text(run.list.title),
            actions: [if (run.isSelf || TaskListService.canClear(run)) _menu(context, run)],
          ),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    Card(
                      key: const Key('task-run-header'),
                      color: theme.colorScheme.primary.withValues(alpha: 0.08),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Text(taskRunStatus(context, run, now),
                              key: const Key('task-run-status'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                          const SizedBox(height: 4),
                          Text(
                            [
                              run.isSelf ? 'Your own list' : 'From ${run.assignedByName ?? 'your director'}',
                              '${taskWhen(context, run.startsAt)} – ${taskWhen(context, run.endsAt)}',
                              if (run.period > 1) 'Run ${run.period}',
                              if (run.repeatsNext) 'Starts again when this one ends',
                            ].join(' · '),
                            style: TextStyle(color: muted, fontSize: 12),
                          ),
                          if (run.list.description.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(run.list.description),
                          ],
                          const SizedBox(height: 10),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              minHeight: 8,
                              value: run.list.tasks.isEmpty ? 0 : run.doneCount / run.list.tasks.length,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text('+${run.pointsEarned} earned${run.pointsLost > 0 ? ' · −${run.pointsLost} lost' : ''}'
                              ' · up to ${run.list.maxPoints}'),
                        ]),
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (!run.ended && !open)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text('You can start on these when the list opens.', style: TextStyle(color: muted)),
                      ),
                    for (final task in run.list.tasks) _taskTile(context, run, task, open),
                    if (run.ended && run.isSelf) ...[
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        key: const Key('task-run-again'),
                        icon: const Icon(Icons.replay_rounded),
                        label: const Text('Run it again from now'),
                        onPressed: () {
                          final next = service.runAgain(run.id);
                          if (next != null) {
                            Navigator.of(context).pushReplacement(
                              MaterialPageRoute(builder: (_) => TaskListRunView(service: service, runId: next.id)),
                            );
                          }
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _menu(BuildContext context, TaskListRun run) => PopupMenuButton<String>(
        key: const Key('task-run-menu'),
        onSelected: (v) async {
          if (v == 'stop') service.stopRepeating(run.id);
          if (v == 'again') {
            final at = await pickTaskListStart(context, action: 'Run it');
            if (at == null || !context.mounted) return;
            final next = service.runAgain(run.id, startsAt: at);
            if (next != null) {
              Navigator.of(context).pushReplacement(
                MaterialPageRoute(builder: (_) => TaskListRunView(service: service, runId: next.id)),
              );
            }
          }
          if (v == 'clear') {
            final ok = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('Clear this from past lists?'),
                content: const Text('The points it gave or took stay as they are.'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep it')),
                  FilledButton(key: const Key('task-run-clear-confirm'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Clear')),
                ],
              ),
            );
            if (ok == true && service.clearFromHistory(run.id) && context.mounted) Navigator.of(context).pop();
          }
          if (v == 'end' && context.mounted) {
            final ok = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('End this list now?'),
                content: const Text('Anything not done counts as missed, and costs its penalty.'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep going')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('End it')),
                ],
              ),
            );
            if (ok == true) service.endNow(run.id);
          }
        },
        itemBuilder: (_) => [
          if (run.repeatsNext) const PopupMenuItem(value: 'stop', child: Text('Stop repeating')),
          if (!run.ended && run.isSelf) const PopupMenuItem(value: 'end', child: Text('End now')),
          if (run.ended && run.isSelf)
            const PopupMenuItem(
              key: Key('task-run-menu-again'),
              value: 'again',
              child: ListTile(leading: Icon(Icons.replay_rounded), title: Text('Run it again')),
            ),
          if (TaskListService.canClear(run))
            const PopupMenuItem(
              key: Key('task-run-menu-clear'),
              value: 'clear',
              child: ListTile(leading: Icon(Icons.delete_sweep_outlined), title: Text('Clear from past lists')),
            ),
        ],
      );

  Widget _taskTile(BuildContext context, TaskListRun run, TaskItem task, bool open) {
    final theme = Theme.of(context);
    final e = run.entryFor(task.id);
    final (icon, color, label) = switch (e.state) {
      TaskState.open => (Icons.radio_button_unchecked_rounded, theme.colorScheme.onSurface.withValues(alpha: 0.5), null),
      TaskState.submitted => (Icons.hourglass_top_rounded, Colors.orangeAccent, 'Waiting for review'),
      TaskState.done => (Icons.check_circle_rounded, Colors.green, '+${e.pointsDelta}'),
      TaskState.rejected => (Icons.undo_rounded, Colors.orangeAccent, 'Sent back${e.note == null ? '' : ': ${e.note}'}'),
      TaskState.failed => (Icons.cancel_rounded, Colors.redAccent, '${e.pointsDelta}'),
      TaskState.cancelled => (Icons.block_rounded, theme.colorScheme.onSurface.withValues(alpha: 0.5), 'Called off'),
    };
    final canDo = open && (e.state == TaskState.open || e.state == TaskState.rejected);
    return Card(
      key: Key('task-${task.id}'),
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(task.title),
        subtitle: Text([
          if (task.description.isNotEmpty) task.description,
          [
            '+${task.points} / −${task.penalty}',
            if (task.proof != TaskProof.honor) task.proof.label,
            if (label != null) label,
            if (e.state == TaskState.done && e.note != null) e.note!,
          ].join(' · '),
        ].join('\n')),
        isThreeLine: task.description.isNotEmpty,
        trailing: canDo
            ? FilledButton(
                key: Key('task-do-${task.id}'),
                onPressed: () => _complete(context, run, task),
                child: Text(e.state == TaskState.rejected ? 'Again' : 'Done'),
              )
            : null,
      ),
    );
  }

  Future<void> _complete(BuildContext context, TaskListRun run, TaskItem task) async {
    String? text;
    String? image;
    if (task.proof != TaskProof.honor) {
      final proof = await showDialog<(String?, String?)>(
        context: context,
        builder: (_) => _ProofDialog(task: task, toDirector: !run.isSelf),
      );
      if (proof == null) return;
      (text, image) = proof;
    }
    final problem = service.complete(run.id, task.id, text: text, imageBase64: image);
    if (problem != null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(switch (problem) {
          'closed' => 'This list has ended.',
          'not-started' => "This list hasn't started yet.",
          'needs-text' => 'Write a note first.',
          'needs-photo' => 'Add a photo first.',
          _ => "Couldn't mark it done.",
        }),
      ));
    }
  }
}

/// A note, a photo, or both, for a task that needs one.
class _ProofDialog extends StatefulWidget {
  const _ProofDialog({required this.task, required this.toDirector});
  final TaskItem task;
  final bool toDirector;

  @override
  State<_ProofDialog> createState() => _ProofDialogState();
}

class _ProofDialogState extends State<_ProofDialog> {
  final _text = TextEditingController();
  String? _image;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  bool get _ready => switch (widget.task.proof) {
        TaskProof.text => _text.text.trim().isNotEmpty,
        TaskProof.photo => _image != null,
        TaskProof.honor => true,
      };

  Future<void> _pick(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(source: source, maxWidth: 800, maxHeight: 800, imageQuality: 60);
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      setState(() => _image = ImageCompressor.compressAndEncode(bytes) ?? base64Encode(bytes));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not get the photo: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final photo = widget.task.proof == TaskProof.photo;
    return AlertDialog(
      title: Text(widget.task.title),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (photo) ...[
            if (_image != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Base64Image(_image!, height: 180, fit: BoxFit.cover),
              ),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('task-proof-camera'),
                  icon: const Icon(Icons.photo_camera_rounded),
                  label: const Text('Camera'),
                  onPressed: () => _pick(ImageSource.camera),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('task-proof-gallery'),
                  icon: const Icon(Icons.photo_library_rounded),
                  label: const Text('Gallery'),
                  onPressed: () => _pick(ImageSource.gallery),
                ),
              ),
            ]),
            const SizedBox(height: 8),
          ],
          TextField(
            key: const Key('task-proof-text'),
            controller: _text,
            maxLines: 3,
            maxLength: 500,
            decoration: InputDecoration(labelText: photo ? 'Note (optional)' : 'Note', counterText: ''),
            onChanged: (_) => setState(() {}),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const Key('task-proof-send'),
          onPressed: _ready ? () => Navigator.pop(context, (_text.text, _image)) : null,
          child: Text(widget.toDirector ? 'Send for review' : 'Done'),
        ),
      ],
    );
  }
}
