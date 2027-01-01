import 'package:flutter/material.dart';

import '../../models/task_list.dart';

/// Writes or changes a task list: its tasks, how long a run lasts, and
/// whether it starts again on its own. Returns the list, or null if
/// cancelled.
class TaskListEditor extends StatefulWidget {
  const TaskListEditor({super.key, this.initial});

  final TaskListTemplate? initial;

  static Future<TaskListTemplate?> open(BuildContext context, {TaskListTemplate? initial}) =>
      Navigator.of(context).push<TaskListTemplate>(
        MaterialPageRoute(builder: (_) => TaskListEditor(initial: initial), fullscreenDialog: true),
      );

  @override
  State<TaskListEditor> createState() => _TaskListEditorState();
}

class _TaskListEditorState extends State<TaskListEditor> {
  late final TextEditingController _title = TextEditingController(text: widget.initial?.title ?? '');
  late final TextEditingController _description = TextEditingController(text: widget.initial?.description ?? '');
  late List<TaskItem> _tasks = List.of(widget.initial?.tasks ?? const []);
  late int _lengthMinutes = widget.initial?.lengthMinutes ?? 24 * 60;
  late bool _autoRepeat = widget.initial?.autoRepeat ?? false;

  @override
  void dispose() {
    _title.dispose();
    _description.dispose();
    super.dispose();
  }

  bool get _valid => _title.text.trim().isNotEmpty && _tasks.isNotEmpty;

  void _save() {
    if (!_valid) return;
    final base = widget.initial ?? TaskListTemplate(title: '');
    Navigator.of(context).pop(base.copyWith(
      title: _title.text.trim(),
      description: _description.text.trim(),
      tasks: _tasks,
      lengthMinutes: _lengthMinutes,
      autoRepeat: _autoRepeat,
    ));
  }

  Future<void> _editTask([int? index]) async {
    final task = await showDialog<TaskItem>(
      context: context,
      builder: (_) => _TaskDialog(initial: index == null ? null : _tasks[index]),
    );
    if (task == null) return;
    setState(() {
      if (index == null) {
        _tasks = [..._tasks, task];
      } else {
        _tasks = List.of(_tasks)..[index] = task;
      }
    });
  }

  Future<void> _customLength() async {
    final days = TextEditingController(text: '${_lengthMinutes ~/ (24 * 60)}');
    final hours = TextEditingController(text: '${(_lengthMinutes % (24 * 60)) ~/ 60}');
    final minutes = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('How long each run lasts'),
        content: Row(children: [
          Expanded(
            child: TextField(
              key: const Key('task-list-custom-days'),
              controller: days,
              keyboardType: TextInputType.number,
              decoration: _labelled('Days'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              key: const Key('task-list-custom-hours'),
              controller: hours,
              keyboardType: TextInputType.number,
              decoration: _labelled('Hours'),
            ),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final d = int.tryParse(days.text.trim()) ?? 0;
              final h = int.tryParse(hours.text.trim()) ?? 0;
              Navigator.pop(ctx, (d * 24 + h) * 60);
            },
            child: const Text('Set'),
          ),
        ],
      ),
    );
    if (minutes != null) setState(() => _lengthMinutes = minutes.clamp(60, 31 * 24 * 60));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    final custom = !taskListLengthChoices.contains(_lengthMinutes);
    final maxPoints = _tasks.fold(0, (s, t) => s + t.points);
    final maxPenalty = _tasks.fold(0, (s, t) => s + t.penalty);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.initial == null ? 'New task list' : 'Edit task list'),
        actions: [
          TextButton(
            key: const Key('task-list-save'),
            onPressed: _valid ? _save : null,
            child: const Text('Save'),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                TextField(
                  key: const Key('task-list-title'),
                  controller: _title,
                  maxLength: 60,
                  decoration: _labelled('Name', hint: 'e.g. Morning routine', noCounter: true),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 16),
                TextField(
                  key: const Key('task-list-description'),
                  controller: _description,
                  maxLines: 2,
                  decoration: _labelled('Description (optional)'),
                ),
                const SizedBox(height: 16),
                const Text('Each run lasts', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final m in taskListLengthChoices)
                    ChoiceChip(
                      key: Key('task-list-length-$m'),
                      label: Text(taskListLengthLabel(m)),
                      selected: _lengthMinutes == m,
                      onSelected: (_) => setState(() => _lengthMinutes = m),
                    ),
                  ChoiceChip(
                    key: const Key('task-list-length-custom'),
                    label: Text(custom ? 'Custom: ${taskListLengthLabel(_lengthMinutes)}' : 'Custom'),
                    selected: custom,
                    onSelected: (_) => _customLength(),
                  ),
                ]),
                SwitchListTile(
                  key: const Key('task-list-repeat'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Start again on its own'),
                  subtitle: Text(_autoRepeat
                      ? 'When a run ends, the next one starts straight away, until it\'s stopped.'
                      : 'When a run ends, it can be run again by hand.'),
                  value: _autoRepeat,
                  onChanged: (v) => setState(() => _autoRepeat = v),
                ),
                const Divider(height: 24),
                Row(children: [
                  Text('Tasks (${_tasks.length})', style: const TextStyle(fontWeight: FontWeight.w600)),
                  const Spacer(),
                  if (_tasks.isNotEmpty) Text('+$maxPoints / −$maxPenalty', style: TextStyle(color: muted, fontSize: 12)),
                ]),
                Text('Each task done earns its points; each one not done when the run ends costs its penalty.',
                    style: TextStyle(color: muted, fontSize: 12)),
                const SizedBox(height: 6),
                if (_tasks.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text('No tasks yet.', style: TextStyle(color: muted)),
                  ),
                ReorderableListView(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  onReorder: (from, to) => setState(() {
                    final list = List.of(_tasks);
                    final item = list.removeAt(from);
                    list.insert(to > from ? to - 1 : to, item);
                    _tasks = list;
                  }),
                  children: [
                    for (final (i, t) in _tasks.indexed)
                      ListTile(
                        key: ValueKey(t.id),
                        contentPadding: EdgeInsets.zero,
                        leading: ReorderableDragStartListener(index: i, child: const Icon(Icons.drag_indicator_rounded)),
                        title: Text(t.title),
                        subtitle: Text('+${t.points} done · −${t.penalty} missed · ${t.proof.label}'),
                        onTap: () => _editTask(i),
                        trailing: IconButton(
                          tooltip: 'Remove',
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: () => setState(() => _tasks = List.of(_tasks)..removeAt(i)),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const Key('task-list-add-task'),
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Add a task'),
                  onPressed: () => _editTask(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TaskDialog extends StatefulWidget {
  const _TaskDialog({this.initial});
  final TaskItem? initial;

  @override
  State<_TaskDialog> createState() => _TaskDialogState();
}

class _TaskDialogState extends State<_TaskDialog> {
  late final TextEditingController _title = TextEditingController(text: widget.initial?.title ?? '');
  late final TextEditingController _description = TextEditingController(text: widget.initial?.description ?? '');
  late final TextEditingController _points = TextEditingController(text: '${widget.initial?.points ?? 5}');
  late final TextEditingController _penalty = TextEditingController(text: '${widget.initial?.penalty ?? 5}');
  late TaskProof _proof = widget.initial?.proof ?? TaskProof.honor;

  @override
  void dispose() {
    _title.dispose();
    _description.dispose();
    _points.dispose();
    _penalty.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.initial == null ? 'New task' : 'Edit task'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
            key: const Key('task-title'),
            controller: _title,
            autofocus: true,
            maxLength: 80,
            decoration: _labelled('Task', hint: 'What needs doing', noCounter: true),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          TextField(
            key: const Key('task-description'),
            controller: _description,
            maxLines: 2,
            decoration: _labelled('Details (optional)'),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: TextField(
                key: const Key('task-points'),
                controller: _points,
                keyboardType: TextInputType.number,
                decoration: _labelled('Reward', hint: 'Points if done'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                key: const Key('task-penalty'),
                controller: _penalty,
                keyboardType: TextInputType.number,
                decoration: _labelled('Penalty', hint: 'Points if missed'),
              ),
            ),
          ]),
          const SizedBox(height: 12),
          const Text('Shown done by'),
          const SizedBox(height: 4),
          Wrap(spacing: 6, children: [
            for (final p in TaskProof.values)
              ChoiceChip(
                key: Key('task-proof-${p.name}'),
                label: Text(p.label),
                selected: _proof == p,
                onSelected: (_) => setState(() => _proof = p),
              ),
          ]),
          const SizedBox(height: 4),
          Text(
            switch (_proof) {
              TaskProof.honor => 'Counts as soon as it\'s ticked off.',
              TaskProof.text => 'A note goes to the director to approve (on your own list, it counts at once).',
              TaskProof.photo => 'A photo goes to the director to approve (on your own list, it counts at once).',
            },
            style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.65)),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const Key('task-save'),
          onPressed: _title.text.trim().isEmpty
              ? null
              : () {
                  final base = widget.initial ?? TaskItem(title: '');
                  Navigator.pop(
                    context,
                    base.copyWith(
                      title: _title.text.trim(),
                      description: _description.text.trim(),
                      points: (int.tryParse(_points.text.trim()) ?? 0).clamp(0, 10000),
                      penalty: (int.tryParse(_penalty.text.trim()) ?? 0).clamp(0, 10000),
                      proof: _proof,
                    ),
                  );
                },
          child: const Text('Done'),
        ),
      ],
    );
  }
}

/// The app theme hides field labels once something is typed; here every
/// field keeps its label above it so the numbers stay readable.
InputDecoration _labelled(String label, {String? hint, bool noCounter = false}) => InputDecoration(
      labelText: label,
      hintText: hint,
      counterText: noCounter ? '' : null,
      floatingLabelBehavior: FloatingLabelBehavior.always,
    );
