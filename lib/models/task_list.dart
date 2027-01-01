import 'package:uuid/uuid.dart';

// ---------------------------------------------------------------------------
// Task Lists: a routine of tasks over a longer window - usually a day or a
// week - rather than a quest's session of chained orders. Each task done
// earns its points; each one left undone when the window closes costs its
// penalty. A list can start again on its own each period, or be run again
// by hand.
//
// A list comes from a director, or the player sets one for themselves.
// ---------------------------------------------------------------------------

/// How a task is shown to be done.
enum TaskProof {
  /// Ticked off, and that's that.
  honor,

  /// A short note about it.
  text,

  /// A photo.
  photo;

  String get label => switch (this) {
        TaskProof.honor => 'Tick it off',
        TaskProof.text => 'Note',
        TaskProof.photo => 'Photo',
      };

  static TaskProof fromName(Object? name) =>
      TaskProof.values.firstWhere((p) => p.name == name, orElse: () => TaskProof.honor);
}

/// One task on a list.
class TaskItem {
  TaskItem({
    String? id,
    required this.title,
    this.description = '',
    this.points = 5,
    this.penalty = 5,
    this.proof = TaskProof.honor,
  }) : id = id ?? const Uuid().v4();

  final String id;
  final String title;
  final String description;

  /// Earned when it's done.
  final int points;

  /// Lost when it isn't, by the time the list ends.
  final int penalty;
  final TaskProof proof;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'description': description,
        'points': points,
        'penalty': penalty,
        'proof': proof.name,
      };

  factory TaskItem.fromJson(Map<String, dynamic> json) => TaskItem(
        id: json['id'] as String?,
        title: json['title'] as String? ?? 'Task',
        description: json['description'] as String? ?? '',
        points: ((json['points'] as num?)?.toInt() ?? 5).clamp(0, 10000),
        penalty: ((json['penalty'] as num?)?.toInt() ?? 5).clamp(0, 10000),
        proof: TaskProof.fromName(json['proof']),
      );

  TaskItem copyWith({String? title, String? description, int? points, int? penalty, TaskProof? proof}) => TaskItem(
        id: id,
        title: title ?? this.title,
        description: description ?? this.description,
        points: points ?? this.points,
        penalty: penalty ?? this.penalty,
        proof: proof ?? this.proof,
      );
}

/// How long each run of a list lasts, to pick from.
const List<int> taskListLengthChoices = [24 * 60, 7 * 24 * 60];

String taskListLengthLabel(int minutes) {
  if (minutes == 24 * 60) return '24 hours';
  if (minutes == 7 * 24 * 60) return '1 week';
  if (minutes % (24 * 60) == 0) return '${minutes ~/ (24 * 60)} days';
  if (minutes % 60 == 0) return '${minutes ~/ 60} hours';
  return '$minutes minutes';
}

/// A list as it's written: its tasks, how long a run lasts, and whether it
/// starts again on its own.
class TaskListTemplate {
  TaskListTemplate({
    String? id,
    required this.title,
    this.description = '',
    List<TaskItem>? tasks,
    this.lengthMinutes = 24 * 60,
    this.autoRepeat = false,
    DateTime? createdAt,
  })  : id = id ?? const Uuid().v4(),
        tasks = tasks ?? [],
        createdAt = createdAt ?? DateTime.now();

  final String id;
  final String title;
  final String description;
  final List<TaskItem> tasks;

  /// The window each run of it is open for.
  final int lengthMinutes;

  /// Starts again on its own when a run ends; otherwise it's run again by hand.
  final bool autoRepeat;
  final DateTime createdAt;

  Duration get length => Duration(minutes: lengthMinutes);
  int get maxPoints => tasks.fold(0, (sum, t) => sum + t.points);
  int get maxPenalty => tasks.fold(0, (sum, t) => sum + t.penalty);

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'description': description,
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'lengthMinutes': lengthMinutes,
        'autoRepeat': autoRepeat,
        'createdAt': createdAt.toIso8601String(),
      };

  factory TaskListTemplate.fromJson(Map<String, dynamic> json) => TaskListTemplate(
        id: json['id'] as String?,
        title: json['title'] as String? ?? 'Task list',
        description: json['description'] as String? ?? '',
        tasks: ((json['tasks'] as List?) ?? const [])
            .whereType<Map>()
            .map((t) => TaskItem.fromJson(Map<String, dynamic>.from(t)))
            .toList(),
        lengthMinutes: ((json['lengthMinutes'] as num?)?.toInt() ?? 24 * 60).clamp(60, 31 * 24 * 60),
        autoRepeat: json['autoRepeat'] == true,
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
      );

  TaskListTemplate copyWith({
    String? id,
    String? title,
    String? description,
    List<TaskItem>? tasks,
    int? lengthMinutes,
    bool? autoRepeat,
  }) =>
      TaskListTemplate(
        id: id ?? this.id,
        title: title ?? this.title,
        description: description ?? this.description,
        tasks: tasks ?? List.of(this.tasks),
        lengthMinutes: lengthMinutes ?? this.lengthMinutes,
        autoRepeat: autoRepeat ?? this.autoRepeat,
        createdAt: createdAt,
      );
}

/// One or more task lists bundled to share: saved as a .taskpack file,
/// copied as text, or sent in chat. Importing adds them to "your lists".
class TaskListPack {
  TaskListPack({
    required this.title,
    this.description = '',
    this.author = '',
    DateTime? createdAt,
    required this.lists,
  }) : createdAt = createdAt ?? DateTime.now();

  /// Marks the JSON as a task list pack, so other pack kinds aren't taken
  /// for one.
  static const String format = 'taskListPack';

  /// Most lists, and tasks per list, taken from one pack.
  static const int maxLists = 100;
  static const int maxTasks = 200;

  final String title;
  final String description;
  final String author;
  final DateTime createdAt;
  final List<TaskListTemplate> lists;

  int get taskCount => lists.fold(0, (sum, l) => sum + l.tasks.length);

  Map<String, dynamic> toJson() => {
        'format': format,
        'version': 1,
        'title': title,
        'description': description,
        'author': author,
        'createdAt': createdAt.toIso8601String(),
        'lists': lists.map((l) => l.toJson()).toList(),
      };

  /// Reads a pack, or a single list on its own. Throws [FormatException]
  /// for anything else.
  factory TaskListPack.fromJson(Map<String, dynamic> json) {
    if (json['format'] == format && json['lists'] is List) {
      final lists = (json['lists'] as List)
          .whereType<Map>()
          .take(maxLists)
          .map((l) => _trimmed(TaskListTemplate.fromJson(Map<String, dynamic>.from(l))))
          .toList();
      if (lists.isEmpty) throw const FormatException('This pack has no task lists in it.');
      return TaskListPack(
        title: (json['title'] as String?)?.trim().isNotEmpty == true ? (json['title'] as String).trim() : 'Task lists',
        description: json['description'] as String? ?? '',
        author: json['author'] as String? ?? '',
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
        lists: lists,
      );
    }
    if (json['tasks'] is List && json.containsKey('lengthMinutes')) {
      final list = _trimmed(TaskListTemplate.fromJson(json));
      return TaskListPack(title: list.title, description: list.description, lists: [list]);
    }
    throw const FormatException("This isn't a task list pack.");
  }

  static TaskListTemplate _trimmed(TaskListTemplate l) =>
      l.tasks.length <= maxTasks ? l : l.copyWith(tasks: l.tasks.take(maxTasks).toList());
}

/// Where one task stands in a run.
enum TaskState {
  /// Not done yet.
  open,

  /// Proof sent, waiting for the director.
  submitted,

  /// Done: its points are earned.
  done,

  /// The director sent the proof back: it can be sent again while the list is open.
  rejected,

  /// Not done when the list ended: its penalty is taken.
  failed,

  /// The director called the list off: nothing gained or lost.
  cancelled;

  static TaskState fromName(Object? name) =>
      TaskState.values.firstWhere((s) => s.name == name, orElse: () => TaskState.open);
}

/// One task's progress in a run.
class TaskEntry {
  TaskEntry({
    required this.taskId,
    this.state = TaskState.open,
    this.proofText,
    this.proofImageBase64,
    this.submittedAt,
    this.decidedAt,
    this.note,
    this.pointsDelta = 0,
  });

  final String taskId;
  TaskState state;
  String? proofText;
  String? proofImageBase64;
  DateTime? submittedAt;
  DateTime? decidedAt;

  /// The director's word on it, if any.
  String? note;

  /// What it has added to or taken from the player's points.
  int pointsDelta;

  bool get settled => state == TaskState.done || state == TaskState.failed || state == TaskState.cancelled;

  Map<String, dynamic> toJson({bool withImage = true}) => {
        'taskId': taskId,
        'state': state.name,
        'proofText': proofText,
        if (withImage) 'proofImageBase64': proofImageBase64,
        'hasImage': proofImageBase64 != null && proofImageBase64!.isNotEmpty,
        'submittedAt': submittedAt?.toIso8601String(),
        'decidedAt': decidedAt?.toIso8601String(),
        'note': note,
        'pointsDelta': pointsDelta,
      };

  factory TaskEntry.fromJson(Map<String, dynamic> json) => TaskEntry(
        taskId: json['taskId'] as String? ?? '',
        state: TaskState.fromName(json['state']),
        proofText: json['proofText'] as String?,
        proofImageBase64: json['proofImageBase64'] as String?,
        submittedAt: DateTime.tryParse(json['submittedAt'] as String? ?? ''),
        decidedAt: DateTime.tryParse(json['decidedAt'] as String? ?? ''),
        note: json['note'] as String?,
        pointsDelta: (json['pointsDelta'] as num?)?.toInt() ?? 0,
      );
}

/// One run of a list: its window, and how each task went.
class TaskListRun {
  TaskListRun({
    String? id,
    String? seriesId,
    required this.list,
    required this.startsAt,
    required this.endsAt,
    this.period = 1,
    bool? autoRepeat,
    this.stopped = false,
    this.ended = false,
    this.assignedByName,
    this.assignedByCode,
    Map<String, TaskEntry>? entries,
  })  : id = id ?? const Uuid().v4(),
        seriesId = seriesId ?? id ?? const Uuid().v4(),
        autoRepeat = autoRepeat ?? list.autoRepeat,
        entries = entries ?? {for (final t in list.tasks) t.id: TaskEntry(taskId: t.id)};

  final String id;

  /// Shared by every run of a repeating list, so stopping it reaches the
  /// run under way whichever period that is.
  final String seriesId;
  final TaskListTemplate list;
  final DateTime startsAt;
  final DateTime endsAt;

  /// Which run of the series this is, counting from 1.
  final int period;
  final bool autoRepeat;

  /// No more runs after this one.
  bool stopped;

  /// Its window has closed and every task is settled or waiting for review.
  bool ended;

  /// Null for a list the player set themselves.
  final String? assignedByName;
  final String? assignedByCode;
  final Map<String, TaskEntry> entries;

  bool get isSelf => assignedByCode == null || assignedByCode!.isEmpty;

  TaskEntry entryFor(String taskId) => entries.putIfAbsent(taskId, () => TaskEntry(taskId: taskId));

  bool isUpcoming(DateTime now) => now.isBefore(startsAt);
  bool isOpen(DateTime now) => !ended && !now.isBefore(startsAt) && now.isBefore(endsAt);

  /// Will another run follow this one by itself?
  bool get repeatsNext => autoRepeat && !stopped;

  int count(TaskState s) => list.tasks.where((t) => entryFor(t.id).state == s).length;
  int get doneCount => count(TaskState.done);
  int get awaitingReview => count(TaskState.submitted);
  int get pointsEarned => entries.values.where((e) => e.pointsDelta > 0).fold(0, (s, e) => s + e.pointsDelta);
  int get pointsLost => entries.values.where((e) => e.pointsDelta < 0).fold(0, (s, e) => s - e.pointsDelta);
  int get net => pointsEarned - pointsLost;

  Map<String, dynamic> toJson({bool withImages = true}) => {
        'id': id,
        'seriesId': seriesId,
        'list': list.toJson(),
        'startsAt': startsAt.toIso8601String(),
        'endsAt': endsAt.toIso8601String(),
        'period': period,
        'autoRepeat': autoRepeat,
        'stopped': stopped,
        'ended': ended,
        'assignedByName': assignedByName,
        'assignedByCode': assignedByCode,
        'entries': [for (final e in entries.values) e.toJson(withImage: withImages)],
      };

  factory TaskListRun.fromJson(Map<String, dynamic> json) {
    final list = TaskListTemplate.fromJson(Map<String, dynamic>.from(json['list'] as Map? ?? const {}));
    final entries = <String, TaskEntry>{
      for (final e in ((json['entries'] as List?) ?? const []).whereType<Map>())
        (e['taskId'] as String? ?? ''): TaskEntry.fromJson(Map<String, dynamic>.from(e)),
    }..remove('');
    final now = DateTime.now();
    return TaskListRun(
      id: json['id'] as String?,
      seriesId: json['seriesId'] as String?,
      list: list,
      startsAt: DateTime.tryParse(json['startsAt'] as String? ?? '') ?? now,
      endsAt: DateTime.tryParse(json['endsAt'] as String? ?? '') ?? now.add(list.length),
      period: (json['period'] as num?)?.toInt() ?? 1,
      autoRepeat: json['autoRepeat'] as bool?,
      stopped: json['stopped'] == true,
      ended: json['ended'] == true,
      assignedByName: json['assignedByName'] as String?,
      assignedByCode: json['assignedByCode'] as String?,
      entries: entries,
    );
  }
}
