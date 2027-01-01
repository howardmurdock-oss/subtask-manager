import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/partner_contact.dart';
import '../../models/task_list.dart';
import '../../services/sync_service.dart';
import '../../services/task_list_service.dart';

/// Packs for task lists, as order and quest packs have: export one or more
/// lists to a .taskpack file or the clipboard, import them back, or send
/// them to a partner in chat.

const String taskPackExtension = 'taskpack';

String _fileName(String title) {
  final clean = title.toLowerCase().trim().replaceAll(RegExp(r'[^a-z0-9_]+'), '_');
  return '${clean.isEmpty ? 'task_lists' : clean}.$taskPackExtension';
}

String _packSummary(TaskListPack p) =>
    p.lists.length == 1 ? '${p.lists.first.tasks.length} tasks' : '${p.lists.length} lists · ${p.taskCount} tasks';

/// A pack of [lists], named after the list when there's only one.
TaskListPack taskListPackOf(List<TaskListTemplate> lists, {String? title, String author = ''}) => TaskListPack(
      title: title?.trim().isNotEmpty == true
          ? title!.trim()
          : (lists.length == 1 ? lists.first.title : '${lists.length} task lists'),
      description: lists.length == 1 ? lists.first.description : '',
      author: author,
      lists: lists,
    );

/// Lets the user tick which of [all] go in a pack. Null if cancelled.
Future<List<TaskListTemplate>?> pickTaskListsForPack(BuildContext context, List<TaskListTemplate> all,
    {String action = 'Export'}) {
  final chosen = <String>{};
  return showDialog<List<TaskListTemplate>>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text('$action task lists'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(shrinkWrap: true, children: [
            for (final t in all)
              CheckboxListTile(
                key: Key('task-pack-pick-${t.id}'),
                value: chosen.contains(t.id),
                title: Text(t.title),
                subtitle: Text('${t.tasks.length} tasks'),
                onChanged: (v) => setState(() => v == true ? chosen.add(t.id) : chosen.remove(t.id)),
              ),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () => setState(() =>
                chosen.length == all.length ? chosen.clear() : chosen.addAll(all.map((t) => t.id))),
            child: Text(chosen.length == all.length ? 'None' : 'All'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            key: const Key('task-pack-pick-done'),
            onPressed: chosen.isEmpty ? null : () => Navigator.pop(ctx, all.where((t) => chosen.contains(t.id)).toList()),
            child: Text(chosen.isEmpty ? action : '$action ${chosen.length}'),
          ),
        ],
      ),
    ),
  );
}

/// Saves [lists] as a pack: to a .taskpack file or the clipboard, with an
/// optional password.
Future<void> exportTaskLists(BuildContext context, TaskListService service, List<TaskListTemplate> lists,
    {String author = ''}) async {
  if (lists.isEmpty) return;
  final name = TextEditingController(text: taskListPackOf(lists).title);
  final pass = TextEditingController();
  final messenger = ScaffoldMessenger.of(context);
  String output() => service.exportPack(taskListPackOf(lists, title: name.text, author: author), pass.text);

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(lists.length == 1 ? 'Export "${lists.first.title}"' : 'Export ${lists.length} task lists'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Saved as a .$taskPackExtension file that anyone with the app can import.'),
          const SizedBox(height: 16),
          TextField(
            key: const Key('task-pack-name'),
            controller: name,
            decoration: const InputDecoration(labelText: 'Pack name', floatingLabelBehavior: FloatingLabelBehavior.always),
          ),
          const SizedBox(height: 16),
          TextField(
            key: const Key('task-pack-password'),
            controller: pass,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Password (optional)',
              hintText: 'Leave empty for no password',
              floatingLabelBehavior: FloatingLabelBehavior.always,
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        OutlinedButton.icon(
          key: const Key('task-pack-copy'),
          icon: const Icon(Icons.copy_rounded, size: 16),
          label: const Text('Copy'),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: output()));
            Navigator.pop(ctx);
            messenger.showSnackBar(const SnackBar(content: Text('Pack copied. Paste it into Import on the other device.')));
          },
        ),
        FilledButton.icon(
          key: const Key('task-pack-save'),
          icon: const Icon(Icons.save_alt_rounded, size: 18),
          label: const Text('Save file'),
          onPressed: () async {
            final text = output();
            final file = _fileName(name.text);
            Navigator.pop(ctx);
            try {
              final saved = await FilePicker.saveFile(
                dialogTitle: 'Save task list pack',
                fileName: file,
                bytes: utf8.encode(text),
                type: FileType.custom,
                allowedExtensions: [taskPackExtension, 'json'],
              );
              if (saved != null) messenger.showSnackBar(SnackBar(content: Text('Saved $file')));
            } catch (e) {
              messenger.showSnackBar(SnackBar(content: Text("Couldn't save the file: $e")));
            }
          },
        ),
      ],
    ),
  );
}

/// Imports task lists from a .taskpack file or pasted text; they're added to
/// "your lists".
Future<void> importTaskLists(BuildContext context, TaskListService service) async {
  final text = TextEditingController();
  final pass = TextEditingController();
  final messenger = ScaffoldMessenger.of(context);

  Future<bool> tryImport(String raw) async {
    try {
      final pack = TaskListService.readPack(raw, pass.text);
      final added = await service.importPack(pack);
      messenger.showSnackBar(SnackBar(
        content: Text(added == 1 ? 'Added "${pack.lists.first.title}" to your lists.' : 'Added $added task lists from "${pack.title}".'),
      ));
      return true;
    } on FormatException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
      return false;
    }
  }

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Import task lists'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          OutlinedButton.icon(
            key: const Key('task-pack-pick-file'),
            icon: const Icon(Icons.folder_open_rounded),
            label: const Text('Choose a .taskpack file'),
            onPressed: () async {
              try {
                final result = await FilePicker.pickFiles(
                  type: FileType.custom,
                  allowedExtensions: [taskPackExtension, 'json', 'txt'],
                );
                final path = result.isNotEmpty ? result.single.path : null;
                if (path == null) return;
                final raw = await File(path).readAsString();
                if (!raw.trim().startsWith('{') && pass.text.trim().isEmpty) {
                  // Locked: keep it here so the password can be typed.
                  text.text = raw.trim();
                  messenger.showSnackBar(const SnackBar(content: Text('This pack is locked. Enter its password, then Import.')));
                  return;
                }
                if (await tryImport(raw) && ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                messenger.showSnackBar(SnackBar(content: Text("Couldn't read the file: $e")));
              }
            },
          ),
          const SizedBox(height: 16),
          const Row(children: [
            Expanded(child: Divider()),
            Padding(padding: EdgeInsets.symmetric(horizontal: 8), child: Text('OR PASTE IT', style: TextStyle(fontSize: 11))),
            Expanded(child: Divider()),
          ]),
          const SizedBox(height: 16),
          TextField(
            key: const Key('task-pack-text'),
            controller: text,
            maxLines: 4,
            decoration: const InputDecoration(
              labelText: 'Pack',
              hintText: 'Paste a copied pack here',
              floatingLabelBehavior: FloatingLabelBehavior.always,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            key: const Key('task-pack-import-password'),
            controller: pass,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Password',
              hintText: 'Only if the pack has one',
              floatingLabelBehavior: FloatingLabelBehavior.always,
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
          key: const Key('task-pack-import'),
          onPressed: () async {
            if (text.text.trim().isEmpty) return;
            if (await tryImport(text.text) && ctx.mounted) Navigator.pop(ctx);
          },
          child: const Text('Import'),
        ),
      ],
    ),
  );
}

/// Sends [lists] to a partner as a pack in chat, for them to import. Only
/// partners whose app knows task lists can take one.
Future<void> sendTaskListsInChat(
    BuildContext context, SyncService sync, List<PartnerContact> people, List<TaskListTemplate> lists) async {
  final partners = people.where((c) => !c.isSelf).toList();
  final messenger = ScaffoldMessenger.of(context);
  if (partners.isEmpty) {
    messenger.showSnackBar(const SnackBar(content: Text('No partners to send it to.')));
    return;
  }
  final to = await showModalBottomSheet<PartnerContact>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        const ListTile(title: Text('Send pack in chat to', style: TextStyle(fontWeight: FontWeight.bold))),
        for (final c in partners)
          Builder(builder: (_) {
            final can = sync.partnerHas(c, SyncService.taskListsFeature);
            return ListTile(
              key: Key('task-pack-to-${c.pairingCode}'),
              leading: const Icon(Icons.chat_bubble_outline_rounded),
              title: Text(c.displayName),
              subtitle: can ? null : const Text('Their app needs updating to take task lists'),
              enabled: can,
              onTap: () => Navigator.pop(ctx, c),
            );
          }),
      ]),
    ),
  );
  if (to == null) return;
  final pack = taskListPackOf(lists, author: sync.nickname);
  final ok = await sync.sendChatMessage(
    to,
    'Shared Task List Pack: "${pack.title}" (${_packSummary(pack)})',
    packType: 'taskListPack',
    packTitle: pack.title,
    packItemCount: pack.lists.length,
    packData: jsonEncode(pack.toJson()),
  );
  messenger.showSnackBar(SnackBar(
    content: Text(ok ? 'Sent "${pack.title}" to ${to.displayName}.' : "Couldn't send it. Check your connection and try again."),
  ));
}

/// A preview of a pack someone sent in chat, with Import.
Future<void> showTaskListPackPreview(BuildContext context, TaskListService service, String packData) async {
  final messenger = ScaffoldMessenger.of(context);
  final TaskListPack pack;
  try {
    pack = TaskListService.readPack(packData);
  } on FormatException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text("Couldn't open this pack: ${e.message}")));
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(pack.title),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(shrinkWrap: true, children: [
          if (pack.description.isNotEmpty)
            Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(pack.description)),
          for (final l in pack.lists)
            Card(
              child: ExpansionTile(
                title: Text(l.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text('${l.tasks.length} tasks · ${taskListLengthLabel(l.lengthMinutes)}'
                    '${l.autoRepeat ? ' · repeats' : ''} · +${l.maxPoints} / −${l.maxPenalty}'),
                children: [
                  for (final t in l.tasks)
                    ListTile(
                      dense: true,
                      title: Text(t.title),
                      subtitle: Text('+${t.points} / −${t.penalty} · ${t.proof.label}'),
                    ),
                ],
              ),
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        FilledButton.icon(
          icon: const Icon(Icons.download_rounded, size: 16),
          label: const Text('Import'),
          onPressed: () async {
            Navigator.pop(ctx);
            await importTaskListPackData(messenger, service, packData);
          },
        ),
      ],
    ),
  );
}

/// Imports a pack sent in chat.
Future<void> importTaskListPackData(ScaffoldMessengerState messenger, TaskListService service, String packData) async {
  try {
    final pack = TaskListService.readPack(packData);
    final added = await service.importPack(pack);
    messenger.showSnackBar(SnackBar(
      content: Text(added == 1 ? 'Added "${pack.lists.first.title}" to your task lists.' : 'Added $added task lists from "${pack.title}".'),
    ));
  } on FormatException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text("Couldn't import it: ${e.message}")));
  }
}

/// Import, and Export (choosing which lists), under "your lists".
class TaskListPackButtons extends StatelessWidget {
  const TaskListPackButtons({super.key, required this.service, this.author = ''});

  final TaskListService service;
  final String author;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, children: [
        TextButton.icon(
          key: const Key('task-pack-import-open'),
          icon: const Icon(Icons.file_open_outlined, size: 18),
          label: const Text('Import'),
          onPressed: () => importTaskLists(context, service),
        ),
        if (service.templates.isNotEmpty)
          TextButton.icon(
            key: const Key('task-pack-export-open'),
            icon: const Icon(Icons.ios_share_rounded, size: 18),
            label: const Text('Export pack'),
            onPressed: () async {
              final lists = service.templates.length == 1
                  ? service.templates
                  : await pickTaskListsForPack(context, service.templates);
              if (lists != null && lists.isNotEmpty && context.mounted) {
                await exportTaskLists(context, service, lists, author: author);
              }
            },
          ),
      ]);
}

/// The menu on one of "your lists": export it, send it in chat (when
/// [onSendInChat] is given), or delete it.
class TaskListTemplateMenu extends StatelessWidget {
  const TaskListTemplateMenu({super.key, required this.service, required this.list, this.author = '', this.onSendInChat});

  final TaskListService service;
  final TaskListTemplate list;
  final String author;
  final VoidCallback? onSendInChat;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
        key: Key('task-template-menu-${list.id}'),
        tooltip: 'More',
        onSelected: (v) async {
          switch (v) {
            case 'export':
              await exportTaskLists(context, service, [list], author: author);
            case 'chat':
              onSendInChat?.call();
            case 'delete':
              final yes = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text('Delete "${list.title}"?'),
                  content: const Text('Runs already under way carry on.'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep')),
                    FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
                  ],
                ),
              );
              if (yes == true) await service.deleteTemplate(list.id);
          }
        },
        itemBuilder: (_) => [
          const PopupMenuItem(value: 'export', child: ListTile(leading: Icon(Icons.ios_share_rounded), title: Text('Export as pack'))),
          if (onSendInChat != null)
            const PopupMenuItem(value: 'chat', child: ListTile(leading: Icon(Icons.chat_bubble_outline_rounded), title: Text('Send pack in chat'))),
          const PopupMenuItem(value: 'delete', child: ListTile(leading: Icon(Icons.delete_outline_rounded), title: Text('Delete'))),
        ],
      );
}
