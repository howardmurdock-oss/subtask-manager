import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../core/security/encryption_helper.dart';
import '../models/task_list.dart';

/// What the task lists need from the rest of the app: points, and the
/// director's copy of how a list stands.
abstract class TaskListLink {
  /// Adds (or, negative, takes) points for one task.
  void award(int delta, {required String title, required String listTitle, required bool success, required String reason});

  /// A director's list changed on this device: tell the director.
  void runChanged(TaskListRun run);

  /// Proof for a task of a director's list, for them to check.
  void proofSubmitted(TaskListRun run, TaskItem task, TaskEntry entry);
}

/// Task lists on this device: the ones being done here (the player's side),
/// the lists written here, and - for a director - how each partner's lists
/// stand.
class TaskListService extends ChangeNotifier {
  TaskListService({DateTime Function()? clock, this.tickEvery = const Duration(minutes: 1)})
      : _clock = clock ?? DateTime.now;

  static const String templatesKey = 'task_list_templates_v1';
  static const String runsKey = 'task_list_runs_v1';
  static const String remoteKey = 'task_list_remote_v1';

  /// Runs kept once ended, for the history.
  static const int keepEnded = 60;

  /// The most periods made up at once for a repeating list, after the app
  /// has been closed for a long time. Each one missed is failed in full.
  static const int maxCatchUp = 31;

  final DateTime Function() _clock;
  final Duration tickEvery;
  TaskListLink? link;
  Timer? _ticker;

  final List<TaskListTemplate> _templates = [];
  final List<TaskListRun> _runs = [];

  /// Partner pairing code -> their runs, as they last told this device.
  final Map<String, List<TaskListRun>> _remote = {};

  DateTime get now => _clock();
  List<TaskListTemplate> get templates => List.unmodifiable(_templates);
  List<TaskListRun> get runs => List.unmodifiable(_runs);

  /// Runs not yet over: open now, or starting later.
  List<TaskListRun> get current => _runs.where((r) => !r.ended).toList()..sort((a, b) => a.endsAt.compareTo(b.endsAt));
  List<TaskListRun> get history => _runs.where((r) => r.ended).toList()..sort((a, b) => b.endsAt.compareTo(a.endsAt));

  /// A director's list is under way here: the hub lets the player in to do
  /// it without their own Patreon code, as with an assigned quest.
  bool get hasAssigned => _runs.any((r) => !r.isSelf && (!r.ended || r.awaitingReview > 0));

  TaskListRun? runById(String id) {
    for (final r in _runs) {
      if (r.id == id) return r;
    }
    return null;
  }

  // ---- Storage --------------------------------------------------------------

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _templates
        ..clear()
        ..addAll(_decodeList(prefs.getString(templatesKey)).map(TaskListTemplate.fromJson));
      _runs
        ..clear()
        ..addAll(_decodeList(prefs.getString(runsKey)).map(TaskListRun.fromJson));
      _remote.clear();
      final rawRemote = prefs.getString(remoteKey);
      if (rawRemote != null) {
        final decoded = jsonDecode(rawRemote);
        if (decoded is Map) {
          decoded.forEach((code, list) {
            if (list is List) {
              _remote[code as String] = list.whereType<Map>().map((m) => TaskListRun.fromJson(Map<String, dynamic>.from(m))).toList();
            }
          });
        }
      }
    } catch (e) {
      if (kDebugMode) print('TaskListService load: $e');
    }
    tick();
    notifyListeners();
  }

  /// Checks the clock every [tickEvery], so a list closes on time while the
  /// app is open. On opening, [load] does the same for anything that ended
  /// while it was closed.
  void startTicking() {
    _ticker?.cancel();
    _ticker = Timer.periodic(tickEvery, (_) => tick());
  }

  static List<Map<String, dynamic>> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(templatesKey, jsonEncode(_templates.map((t) => t.toJson()).toList()));
      await prefs.setString(runsKey, jsonEncode(_runs.map((r) => r.toJson()).toList()));
      await prefs.setString(
        remoteKey,
        jsonEncode(_remote.map((code, list) => MapEntry(code, list.map((r) => r.toJson()).toList()))),
      );
    } catch (e) {
      if (kDebugMode) print('TaskListService save: $e');
    }
  }

  void _changed({TaskListRun? run}) {
    if (run != null && !run.isSelf) link?.runChanged(run);
    _save();
    notifyListeners();
  }

  // ---- Lists written here ------------------------------------------------------

  Future<void> saveTemplate(TaskListTemplate t) async {
    final i = _templates.indexWhere((x) => x.id == t.id);
    if (i >= 0) {
      _templates[i] = t;
    } else {
      _templates.insert(0, t);
    }
    _changed();
  }

  Future<void> deleteTemplate(String id) async {
    _templates.removeWhere((t) => t.id == id);
    _changed();
  }

  // ---- Packs ---------------------------------------------------------------------

  /// [pack] as text to save or share; encrypted when [password] is given.
  String exportPack(TaskListPack pack, [String? password]) {
    final raw = jsonEncode(pack.toJson());
    final pass = password?.trim() ?? '';
    return pass.isEmpty ? raw : EncryptionHelper.encryptString(raw, pass);
  }

  /// Reads a pack (or a single list) from [raw] without adding it. Throws
  /// [FormatException] when it can't be read, or needs a password.
  static TaskListPack readPack(String raw, [String? password]) {
    var text = raw.trim();
    final pass = password?.trim() ?? '';
    if (!text.startsWith('{')) {
      if (pass.isEmpty) throw const FormatException('This pack is locked. Enter its password.');
      try {
        text = EncryptionHelper.decryptString(text, pass);
      } catch (_) {
        throw const FormatException("That password doesn't open this pack.");
      }
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      throw const FormatException("This isn't a task list pack.");
    }
    if (decoded is! Map) throw const FormatException("This isn't a task list pack.");
    return TaskListPack.fromJson(Map<String, dynamic>.from(decoded));
  }

  /// Adds every list in [pack] to the lists written here, each as a new list
  /// so nothing already here is overwritten. Returns how many were added.
  Future<int> importPack(TaskListPack pack) async {
    for (final l in pack.lists.reversed) {
      _templates.insert(0, l.copyWith(id: const Uuid().v4()));
    }
    _changed();
    return pack.lists.length;
  }

  // ---- The player's side ---------------------------------------------------------

  /// A list the player sets themselves, from [startsAt] (now if null).
  TaskListRun? startSelf(TaskListTemplate list, {DateTime? startsAt}) {
    if (list.tasks.isEmpty) return null;
    final from = startsAt ?? now;
    final run = TaskListRun(list: list, startsAt: from, endsAt: from.add(list.length));
    _runs.add(run);
    _changed();
    return run;
  }

  /// A list a director sent. The same run sent twice keeps its progress.
  void receive(TaskListRun run) {
    if (run.list.tasks.isEmpty) return;
    final existing = runById(run.id);
    if (existing != null) {
      _changed(run: existing);
      return;
    }
    _runs.add(run);
    tick();
    _changed(run: run);
  }

  /// The player says a task is done. Ticked tasks, and anything on a list
  /// they set themselves, count at once; proof for a director's list waits
  /// for the director. Null when it worked, otherwise why not.
  String? complete(String runId, String taskId, {String? text, String? imageBase64}) {
    final run = runById(runId);
    if (run == null) return 'missing';
    final task = run.list.tasks.where((t) => t.id == taskId).firstOrNull;
    if (task == null) return 'missing';
    final t = now;
    if (run.isUpcoming(t)) return 'not-started';
    if (!run.isOpen(t)) return 'closed';
    final e = run.entryFor(taskId);
    if (e.state != TaskState.open && e.state != TaskState.rejected) return 'already';
    final note = text?.trim();
    if (task.proof == TaskProof.text && (note == null || note.isEmpty)) return 'needs-text';
    if (task.proof == TaskProof.photo && (imageBase64 == null || imageBase64.isEmpty)) return 'needs-photo';

    e
      ..proofText = (note == null || note.isEmpty) ? null : note
      ..proofImageBase64 = imageBase64
      ..submittedAt = t
      ..note = null;
    if (task.proof == TaskProof.honor || run.isSelf) {
      _settle(run, task, e, TaskState.done, reason: 'Task done');
    } else {
      e.state = TaskState.submitted;
      link?.proofSubmitted(run, task, e);
    }
    _changed(run: run);
    return null;
  }

  /// The director's decision on proof. Sent back while the list is open, it
  /// can be done again; after it closed, it counts as failed.
  void applyReview(String runId, String taskId, {required bool approved, String? note}) {
    final run = runById(runId);
    if (run == null) return;
    final task = run.list.tasks.where((t) => t.id == taskId).firstOrNull;
    if (task == null) return;
    final e = run.entryFor(taskId);
    if (e.state != TaskState.submitted) return;
    e.note = (note == null || note.trim().isEmpty) ? null : note.trim();
    if (approved) {
      _settle(run, task, e, TaskState.done, reason: 'Proof approved');
    } else if (run.ended || !now.isBefore(run.endsAt)) {
      _settle(run, task, e, TaskState.failed, reason: 'Proof sent back after the list closed');
    } else {
      e
        ..state = TaskState.rejected
        ..decidedAt = now;
    }
    _changed(run: run);
  }

  /// From the director: [stop] means no more runs after the current one;
  /// [cancel] also ends the current one now, with nothing more gained or lost.
  void applyControl(String seriesId, {required String action}) {
    TaskListRun? touched;
    for (final r in _runs.where((r) => r.seriesId == seriesId && !r.isSelf)) {
      r.stopped = true;
      if (action == 'cancel' && !r.ended) {
        for (final e in r.entries.values) {
          if (e.state == TaskState.open || e.state == TaskState.rejected || e.state == TaskState.submitted) {
            e
              ..state = TaskState.cancelled
              ..decidedAt = now;
          }
        }
        r.ended = true;
      }
      touched = r;
    }
    if (touched != null) _changed(run: touched);
  }

  /// A list the player set themselves: no more runs after this one.
  void stopRepeating(String runId) {
    final run = runById(runId);
    if (run == null || !run.isSelf) return;
    for (final r in _runs.where((r) => r.seriesId == run.seriesId)) {
      r.stopped = true;
    }
    _changed();
  }

  /// Ends a list the player set themselves now: what isn't done is failed,
  /// as it would be when the time ran out. A director's list can only be
  /// called off by the director.
  void endNow(String runId) {
    final run = runById(runId);
    if (run == null || !run.isSelf || run.ended) return;
    run.stopped = true;
    _close(run);
    _changed();
  }

  /// A list the player set themselves, run again from now.
  TaskListRun? runAgain(String runId, {DateTime? startsAt}) {
    final run = runById(runId);
    if (run == null || !run.isSelf) return null;
    return startSelf(run.list, startsAt: startsAt);
  }

  /// Whether [run] can be cleared from the past lists: it has ended, and no
  /// proof on it is still waiting for the director.
  static bool canClear(TaskListRun run) => run.ended && run.awaitingReview == 0;

  /// Takes an ended list out of the past lists. Points it gave or took stay
  /// as they are, and in the points history.
  bool clearFromHistory(String runId) {
    final run = runById(runId);
    if (run == null || !canClear(run)) return false;
    _runs.remove(run);
    _changed();
    return true;
  }

  /// Settles whatever is due: lists whose time ran out, and the next run of
  /// any that repeat. True if anything changed.
  bool tick() {
    final t = now;
    var changed = false;
    final next = <TaskListRun>[];
    for (final run in List.of(_runs)) {
      if (run.ended || t.isBefore(run.endsAt)) continue;
      _close(run);
      changed = true;
      if (!run.isSelf) link?.runChanged(run);
      // The next runs follow on from the end of this one, without a gap -
      // and every period missed while the app was closed counts.
      var last = run;
      var made = 0;
      while (last.repeatsNext && made < maxCatchUp) {
        final nextRun = TaskListRun(
          seriesId: last.seriesId,
          list: last.list,
          startsAt: last.endsAt,
          endsAt: last.endsAt.add(last.list.length),
          period: last.period + 1,
          autoRepeat: true,
          assignedByName: last.assignedByName,
          assignedByCode: last.assignedByCode,
        );
        made++;
        if (t.isBefore(nextRun.endsAt)) {
          next.add(nextRun);
          break;
        }
        _close(nextRun);
        next.add(nextRun);
        last = nextRun;
      }
    }
    for (final r in next) {
      _runs.add(r);
      if (!r.isSelf) link?.runChanged(r);
    }
    if (changed) {
      _trimHistory();
      _save();
      notifyListeners();
    }
    return changed;
  }

  void _close(TaskListRun run) {
    for (final task in run.list.tasks) {
      final e = run.entryFor(task.id);
      // Proof waiting for the director stays waiting: their decision settles it.
      if (e.state == TaskState.open || e.state == TaskState.rejected) {
        _settle(run, task, e, TaskState.failed, reason: 'Not done before the list ended');
      }
    }
    run.ended = true;
  }

  void _settle(TaskListRun run, TaskItem task, TaskEntry e, TaskState state, {required String reason}) {
    e
      ..state = state
      ..decidedAt = now;
    final delta = state == TaskState.done ? task.points : (state == TaskState.failed ? -task.penalty : 0);
    e.pointsDelta = delta;
    if (delta != 0) {
      link?.award(delta, title: task.title, listTitle: run.list.title, success: delta > 0, reason: reason);
    }
  }

  void _trimHistory() {
    final ended = history;
    if (ended.length <= keepEnded) return;
    final drop = ended.skip(keepEnded).where((r) => r.awaitingReview == 0).map((r) => r.id).toSet();
    _runs.removeWhere((r) => drop.contains(r.id));
  }

  // ---- The director's side ---------------------------------------------------------

  /// A partner's lists, as they last said.
  List<TaskListRun> remoteFor(String code) => List.unmodifiable(_remote[code] ?? const []);
  Map<String, List<TaskListRun>> get remote => Map.unmodifiable(_remote);

  /// Proof waiting for this director, across partners: (code, run, task).
  List<(String, TaskListRun, TaskItem)> get pendingReviews => [
        for (final entry in _remote.entries)
          for (final run in entry.value)
            for (final task in run.list.tasks)
              if (run.entryFor(task.id).state == TaskState.submitted) (entry.key, run, task),
      ];

  /// A partner's run, as they reported it. The proof photo, which their
  /// reports leave out, is kept from the proof message.
  void recordRemote(String code, TaskListRun run) {
    final list = _remote.putIfAbsent(code, () => []);
    final i = list.indexWhere((r) => r.id == run.id);
    if (i >= 0) {
      final old = list[i];
      for (final e in run.entries.values) {
        final before = old.entries[e.taskId];
        if ((e.proofImageBase64 == null || e.proofImageBase64!.isEmpty) && before?.proofImageBase64 != null && e.state == TaskState.submitted) {
          e.proofImageBase64 = before!.proofImageBase64;
        }
      }
      list[i] = run;
    } else {
      list.add(run);
    }
    list.sort((a, b) => b.startsAt.compareTo(a.startsAt));
    if (list.length > keepEnded) list.removeRange(keepEnded, list.length);
    _changed();
  }

  /// Proof from a partner: kept with its photo until decided.
  void recordProof(String code, String runId, TaskEntry entry) {
    final run = (_remote[code] ?? const <TaskListRun>[]).where((r) => r.id == runId).firstOrNull;
    if (run == null) return;
    run.entries[entry.taskId] = entry..state = TaskState.submitted;
    _changed();
  }

  /// The director decided: their copy shows it straight away; the player's
  /// report follows.
  void markReviewed(String code, String runId, String taskId, {required bool approved, String? note}) {
    final run = (_remote[code] ?? const <TaskListRun>[]).where((r) => r.id == runId).firstOrNull;
    if (run == null) return;
    final task = run.list.tasks.where((t) => t.id == taskId).firstOrNull;
    final e = run.entryFor(taskId);
    final closed = run.ended || !now.isBefore(run.endsAt);
    e
      ..state = approved ? TaskState.done : (closed ? TaskState.failed : TaskState.rejected)
      ..note = note
      ..decidedAt = now
      ..proofImageBase64 = null;
    if (task != null) {
      e.pointsDelta = approved ? task.points : (closed ? -task.penalty : 0);
    }
    _changed();
  }

  /// Stops or calls off a series in the director's copy.
  void markControlled(String code, String seriesId, {required String action}) {
    for (final r in _remote[code] ?? const <TaskListRun>[]) {
      if (r.seriesId != seriesId) continue;
      r.stopped = true;
      if (action == 'cancel' && !r.ended) {
        for (final e in r.entries.values) {
          if (!e.settled) e.state = TaskState.cancelled;
        }
        r.ended = true;
      }
    }
    _changed();
  }

  void forgetRemote(String code, String runId) {
    _remote[code]?.removeWhere((r) => r.id == runId);
    _changed();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}
