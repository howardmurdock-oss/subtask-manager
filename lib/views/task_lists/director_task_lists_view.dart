import 'package:flutter/material.dart';

import '../../models/partner_contact.dart';
import '../../models/task_list.dart';
import '../../services/sync_service.dart';
import '../../services/task_list_service.dart';
import '../../widgets/base64_image.dart';
import 'player_task_lists_view.dart' show pickTaskListStart;
import 'task_list_editor.dart';
import 'task_list_packs.dart';
import 'task_list_run_view.dart' show taskRunStatus, taskWhen;

/// The director's task lists: proof to check, how partners' lists stand, and
/// the lists written here to send.
class DirectorTaskListsView extends StatelessWidget {
  const DirectorTaskListsView({
    super.key,
    required this.service,
    required this.sync,
    required this.recipients,
  });

  final TaskListService service;
  final SyncService sync;

  /// Who lists may go to (the Patreon rule, as for quests), "Myself" included
  /// where allowed.
  final List<PartnerContact> Function() recipients;

  String _nameOf(String code) {
    for (final c in recipients()) {
      if (c.pairingCode.toUpperCase() == code.toUpperCase()) return c.displayName;
    }
    return code;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([service, sync]),
      builder: (context, _) {
        final theme = Theme.of(context);
        final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
        final pending = service.pendingReviews;
        final now = service.now;
        final remote = service.remote.entries.where((e) => e.value.isNotEmpty).toList();
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            if (pending.isNotEmpty) ...[
              _heading(theme, 'PROOF TO CHECK (${pending.length})'),
              for (final (code, run, task) in pending) _proofCard(context, code, run, task),
              const SizedBox(height: 16),
            ],
            _heading(theme, "PARTNERS' LISTS"),
            if (remote.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text('Nothing sent yet. Send one of your lists below.', style: TextStyle(color: muted)),
              ),
            for (final entry in remote) ...[
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 2),
                child: Text(_nameOf(entry.key), style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
              for (final run in entry.value.take(10))
                Card(
                  key: Key('remote-run-${run.id}'),
                  child: ListTile(
                    title: Text(run.list.title),
                    subtitle: Text([
                      taskRunStatus(context, run, now),
                      if (run.repeatsNext) 'Repeats',
                      if (run.period > 1) 'Run ${run.period}',
                    ].join(' · ')),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => _RemoteRunView(service: service, sync: sync, code: entry.key, runId: run.id, name: _nameOf(entry.key)),
                    )),
                  ),
                ),
            ],
            const SizedBox(height: 16),
            _heading(theme, 'YOUR LISTS'),
            TaskListPackButtons(service: service, author: sync.nickname),
            for (final t in service.templates)
              Card(
                key: Key('task-template-${t.id}'),
                child: ListTile(
                  title: Text(t.title),
                  subtitle: Text('${t.tasks.length} tasks · ${taskListLengthLabel(t.lengthMinutes)}'
                      '${t.autoRepeat ? ' · repeats' : ''} · +${t.maxPoints} / −${t.maxPenalty}'),
                  onTap: () async {
                    final edited = await TaskListEditor.open(context, initial: t);
                    if (edited != null) await service.saveTemplate(edited);
                  },
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    TaskListTemplateMenu(
                      service: service,
                      list: t,
                      author: sync.nickname,
                      onSendInChat: () => sendTaskListsInChat(context, sync, recipients(), [t]),
                    ),
                    FilledButton(
                      key: Key('task-template-send-${t.id}'),
                      onPressed: () => _send(context, t),
                      child: const Text('Send'),
                    ),
                  ]),
                ),
              ),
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
        );
      },
    );
  }

  Widget _heading(ThemeData theme, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(text,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.1, color: theme.colorScheme.primary)),
      );

  Future<void> _send(BuildContext context, TaskListTemplate t) async {
    final people = recipients();
    if (people.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('No one to send to. Sending task lists needs your own Patreon code, '
            'or a partner whose Patreon support covers it.'),
      ));
      return;
    }
    final to = await showModalBottomSheet<PartnerContact>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          const ListTile(title: Text('Send to', style: TextStyle(fontWeight: FontWeight.bold))),
          for (final c in people)
            Builder(builder: (_) {
              final can = c.isSelf || sync.partnerHas(c, SyncService.taskListsFeature);
              return ListTile(
                key: Key('task-send-to-${c.isSelf ? 'self' : c.pairingCode}'),
                leading: Icon(c.isSelf ? Icons.person_rounded : Icons.favorite_rounded),
                title: Text(c.isSelf ? 'Myself' : c.displayName),
                subtitle: can ? null : const Text('Their app needs updating to take task lists'),
                enabled: can,
                onTap: () => Navigator.pop(ctx, c),
              );
            }),
        ]),
      ),
    );
    if (to == null || !context.mounted) return;
    final at = await pickTaskListStart(context);
    if (at == null || !context.mounted) return;
    final ok = await sync.sendTaskList(to, t, startsAt: at);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(ok
            ? '"${t.title}" sent to ${to.isSelf ? 'yourself' : to.displayName}.'
            : "Couldn't send it. Check your connection and try again."),
      ));
    }
  }

  Widget _proofCard(BuildContext context, String code, TaskListRun run, TaskItem task) {
    final e = run.entryFor(task.id);
    final image = e.proofImageBase64;
    return Card(
      key: Key('proof-${run.id}-${task.id}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('${_nameOf(code)} · ${run.list.title}', style: const TextStyle(fontSize: 12)),
          Text(task.title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          if (e.submittedAt != null)
            Text('Sent ${taskWhen(context, e.submittedAt!)}', style: const TextStyle(fontSize: 12)),
          if (image != null && image.isNotEmpty) ...[
            const SizedBox(height: 8),
            ClipRRect(borderRadius: BorderRadius.circular(8), child: Base64Image(image, height: 220, fit: BoxFit.cover)),
          ] else if (task.proof == TaskProof.photo)
            const Padding(padding: EdgeInsets.only(top: 6), child: Text('The photo is still on its way.')),
          if (e.proofText != null) ...[
            const SizedBox(height: 8),
            Text(e.proofText!),
          ],
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            OutlinedButton(
              key: Key('proof-reject-${task.id}'),
              onPressed: () async {
                final note = await _askNote(context, run);
                if (note != null) await sync.reviewTaskProof(code, run, task, approved: false, note: note);
              },
              child: const Text('Send back'),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: Key('proof-approve-${task.id}'),
              onPressed: () => sync.reviewTaskProof(code, run, task, approved: true),
              child: Text('Approve (+${task.points})'),
            ),
          ]),
        ]),
      ),
    );
  }

  Future<String?> _askNote(BuildContext context, TaskListRun run) {
    final note = TextEditingController();
    final closed = run.ended || !service.now.isBefore(run.endsAt);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send it back'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(closed
              ? 'The list has ended, so this counts as missed and costs its penalty.'
              : 'They can send it again while the list is open.'),
          TextField(
            key: const Key('proof-reject-note'),
            controller: note,
            decoration: const InputDecoration(labelText: 'Why (optional)'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            key: const Key('proof-reject-confirm'),
            onPressed: () => Navigator.pop(ctx, note.text.trim()),
            child: const Text('Send back'),
          ),
        ],
      ),
    );
  }
}

/// A partner's run, from the director's side: each task, and stopping or
/// calling it off.
class _RemoteRunView extends StatelessWidget {
  const _RemoteRunView({required this.service, required this.sync, required this.code, required this.runId, required this.name});

  final TaskListService service;
  final SyncService sync;
  final String code;
  final String runId;
  final String name;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final run = service.remoteFor(code).where((r) => r.id == runId).firstOrNull;
        if (run == null) return Scaffold(appBar: AppBar(), body: const Center(child: Text('This list is gone.')));
        final now = service.now;
        return Scaffold(
          appBar: AppBar(title: Text('$name: ${run.list.title}')),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                Text(taskRunStatus(context, run, now), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                Text('${taskWhen(context, run.startsAt)} – ${taskWhen(context, run.endsAt)}'
                    '${run.repeatsNext ? ' · starts again when it ends' : ''}'),
                const SizedBox(height: 4),
                Text('+${run.pointsEarned} earned · −${run.pointsLost} lost'),
                const SizedBox(height: 12),
                for (final task in run.list.tasks)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(switch (run.entryFor(task.id).state) {
                      TaskState.done => Icons.check_circle_rounded,
                      TaskState.failed => Icons.cancel_rounded,
                      TaskState.submitted => Icons.hourglass_top_rounded,
                      TaskState.rejected => Icons.undo_rounded,
                      TaskState.cancelled => Icons.block_rounded,
                      TaskState.open => Icons.radio_button_unchecked_rounded,
                    }),
                    title: Text(task.title),
                    subtitle: Text('+${task.points} / −${task.penalty} · ${run.entryFor(task.id).state.name}'),
                  ),
                const SizedBox(height: 12),
                if (run.repeatsNext)
                  OutlinedButton(
                    key: const Key('remote-run-stop'),
                    onPressed: () => sync.controlTaskList(code, run, action: 'stop'),
                    child: const Text('Stop repeating (this run still counts)'),
                  ),
                if (!run.ended) ...[
                  const SizedBox(height: 8),
                  OutlinedButton(
                    key: const Key('remote-run-cancel'),
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.redAccent),
                    onPressed: () async {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('Call this list off?'),
                          content: const Text('It ends now, with nothing more gained or lost, and won\'t repeat.'),
                          actions: [
                            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep it')),
                            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Call it off')),
                          ],
                        ),
                      );
                      if (ok == true) await sync.controlTaskList(code, run, action: 'cancel');
                    },
                    child: const Text('Call it off'),
                  ),
                ],
                if (run.ended && run.awaitingReview == 0)
                  TextButton(
                    key: const Key('remote-run-forget'),
                    onPressed: () {
                      service.forgetRemote(code, run.id);
                      Navigator.of(context).pop();
                    },
                    child: const Text('Remove from this list'),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
