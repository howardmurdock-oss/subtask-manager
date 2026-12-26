import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/models/task_list.dart';
import 'package:orders_app/services/task_list_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Task lists: a routine over a day or a week, with points for each task done
// and a penalty for each one left undone when the list ends.

class _Link implements TaskListLink {
  final awards = <(int, String)>[];
  final changed = <String>[];
  final proofs = <(String, String)>[];

  int get total => awards.fold(0, (s, a) => s + a.$1);

  @override
  void award(int delta, {required String title, required String listTitle, required bool success, required String reason}) =>
      awards.add((delta, title));

  @override
  void runChanged(TaskListRun run) => changed.add(run.id);

  @override
  void proofSubmitted(TaskListRun run, TaskItem task, TaskEntry entry) => proofs.add((task.title, entry.proofText ?? 'photo'));
}

void main() {
  late DateTime clock;
  late TaskListService svc;
  late _Link link;

  final start = DateTime(2027, 1, 1, 9);

  TaskListTemplate daily({bool repeat = false}) => TaskListTemplate(
        title: 'Morning routine',
        lengthMinutes: 24 * 60,
        autoRepeat: repeat,
        tasks: [
          TaskItem(id: 'bed', title: 'Make the bed', points: 5, penalty: 3),
          TaskItem(id: 'log', title: 'Write the log', points: 10, penalty: 10, proof: TaskProof.text),
          TaskItem(id: 'pic', title: 'Photo of the desk', points: 8, penalty: 4, proof: TaskProof.photo),
        ],
      );

  TaskListRun fromDirector(TaskListTemplate list, {DateTime? at}) => TaskListRun(
        list: list,
        startsAt: at ?? start,
        endsAt: (at ?? start).add(list.length),
        assignedByName: 'Sam',
        assignedByCode: 'SAM001',
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    clock = start;
    link = _Link();
    svc = TaskListService(clock: () => clock)..link = link;
    await svc.load();
  });

  test('a list of your own: each task done earns its points at once, proof or not', () {
    final run = svc.startSelf(daily())!;
    expect(run.endsAt, start.add(const Duration(hours: 24)));
    expect(svc.complete(run.id, 'bed'), isNull);
    expect(svc.complete(run.id, 'log'), 'needs-text', reason: 'a note task needs its note');
    expect(svc.complete(run.id, 'log', text: 'done it'), isNull);
    expect(svc.complete(run.id, 'bed'), 'already');
    expect(link.awards, [(5, 'Make the bed'), (10, 'Write the log')]);
    expect(link.changed, isEmpty, reason: 'nobody to tell about your own list');
  });

  test('when the time runs out, every task not done costs its penalty', () {
    final run = svc.startSelf(daily())!;
    svc.complete(run.id, 'bed');
    clock = start.add(const Duration(hours: 23, minutes: 59));
    expect(svc.tick(), false);
    clock = start.add(const Duration(hours: 24));
    expect(svc.tick(), true);
    expect(run.ended, true);
    expect(link.awards, [(5, 'Make the bed'), (-10, 'Write the log'), (-4, 'Photo of the desk')]);
    expect(run.net, 5 - 14);
    expect(svc.complete(run.id, 'pic', imageBase64: 'x'), 'closed');
  });

  test('a list set to start later cannot be done early', () {
    final run = svc.startSelf(daily(), startsAt: start.add(const Duration(hours: 2)))!;
    expect(run.isUpcoming(clock), true);
    expect(svc.complete(run.id, 'bed'), 'not-started');
    clock = start.add(const Duration(hours: 2));
    expect(svc.complete(run.id, 'bed'), isNull);
  });

  test('a director\'s list: proof waits for the director; ticked tasks count at once', () {
    final run = fromDirector(daily());
    svc.receive(run);
    expect(svc.hasAssigned, true);
    expect(svc.complete(run.id, 'bed'), isNull);
    expect(svc.complete(run.id, 'pic', imageBase64: 'abc'), isNull);
    expect(run.entryFor('pic').state, TaskState.submitted);
    expect(link.proofs, [('Photo of the desk', 'photo')]);
    expect(link.awards, [(5, 'Make the bed')], reason: 'the photo earns nothing until approved');
    expect(link.changed, isNotEmpty, reason: 'the director hears how it stands');

    svc.applyReview(run.id, 'pic', approved: true, note: 'tidy');
    expect(run.entryFor('pic').state, TaskState.done);
    expect(run.entryFor('pic').note, 'tidy');
    expect(link.awards.last, (8, 'Photo of the desk'));
  });

  test('proof sent back can be sent again while the list is open; after it closes, it fails', () {
    final run = fromDirector(daily());
    svc.receive(run);
    svc.complete(run.id, 'log', text: 'first go');
    svc.applyReview(run.id, 'log', approved: false, note: 'more detail');
    expect(run.entryFor('log').state, TaskState.rejected);
    expect(link.awards, isEmpty);
    expect(svc.complete(run.id, 'log', text: 'second go'), isNull);
    expect(link.proofs.last, ('Write the log', 'second go'));

    // Still waiting when the list ends: it waits for the decision, not the clock.
    clock = start.add(const Duration(days: 1));
    svc.tick();
    expect(run.entryFor('log').state, TaskState.submitted);
    expect(svc.hasAssigned, true, reason: 'still something to hear back about');
    svc.applyReview(run.id, 'log', approved: false);
    expect(run.entryFor('log').state, TaskState.failed);
    expect(link.awards.where((a) => a.$2 == 'Write the log'), [(-10, 'Write the log')]);
  });

  test('a repeating list starts again on its own, straight after the last one', () {
    final run = svc.startSelf(daily(repeat: true))!;
    clock = start.add(const Duration(days: 1, minutes: 5));
    svc.tick();
    expect(run.ended, true);
    final next = svc.current.single;
    expect(next.seriesId, run.seriesId);
    expect(next.period, 2);
    expect(next.startsAt, run.endsAt);
    expect(svc.complete(next.id, 'bed'), isNull);
  });

  test('days missed while the app was closed each count as failed', () {
    svc.startSelf(daily(repeat: true));
    clock = start.add(const Duration(days: 3, hours: 2));
    svc.tick();
    expect(svc.history, hasLength(3));
    expect(svc.current.single.period, 4);
    expect(link.total, -3 * (3 + 10 + 4));
  });

  test('stopping a repeating list lets the current run finish, then nothing follows', () {
    final run = svc.startSelf(daily(repeat: true))!;
    svc.stopRepeating(run.id);
    clock = start.add(const Duration(days: 2));
    svc.tick();
    expect(svc.current, isEmpty);
    expect(svc.history, hasLength(1));
  });

  test('ending your own list early fails what is left; a director\'s can only be called off by them', () {
    final mine = svc.startSelf(daily())!;
    svc.complete(mine.id, 'bed');
    svc.endNow(mine.id);
    expect(mine.ended, true);
    expect(link.total, 5 - 10 - 4);

    final theirs = fromDirector(daily(repeat: true));
    svc.receive(theirs);
    svc.endNow(theirs.id);
    expect(theirs.ended, false, reason: 'not the player\'s to end');
    svc.applyControl(theirs.seriesId, action: 'cancel');
    expect(theirs.ended, true);
    expect(theirs.entryFor('bed').state, TaskState.cancelled);
    expect(link.total, 5 - 10 - 4, reason: 'called off: nothing gained or lost');
    clock = start.add(const Duration(days: 2));
    svc.tick();
    expect(svc.current, isEmpty, reason: 'called off for good');
  });

  test('the director stopping a series ends the repeats but not the run under way', () {
    final theirs = fromDirector(daily(repeat: true));
    svc.receive(theirs);
    svc.applyControl(theirs.seriesId, action: 'stop');
    expect(theirs.ended, false);
    expect(svc.complete(theirs.id, 'bed'), isNull);
    clock = start.add(const Duration(days: 1));
    svc.tick();
    expect(svc.current, isEmpty);
  });

  test('the same list sent twice keeps its progress', () {
    final run = fromDirector(daily());
    svc.receive(run);
    svc.complete(run.id, 'bed');
    svc.receive(TaskListRun.fromJson(run.toJson()));
    expect(svc.runs, hasLength(1));
    expect(svc.runs.single.entryFor('bed').state, TaskState.done);
  });

  test('everything survives a restart', () async {
    final run = svc.startSelf(daily(repeat: true))!;
    svc.complete(run.id, 'bed');
    await svc.saveTemplate(daily());
    await Future<void>.delayed(Duration.zero);
    final again = TaskListService(clock: () => clock);
    await again.load();
    expect(again.templates, hasLength(1));
    expect(again.runs.single.entryFor('bed').state, TaskState.done);
    expect(again.runs.single.autoRepeat, true);
  });

  group('the director\'s side', () {
    test('a partner\'s report, their proof with its photo, and the decision', () {
      final run = fromDirector(daily());
      svc.recordRemote('PLAYER1', run);
      final proof = TaskEntry(taskId: 'pic', proofImageBase64: 'img', submittedAt: clock);
      svc.recordProof('PLAYER1', run.id, proof);
      expect(svc.pendingReviews.single.$3.title, 'Photo of the desk');

      // Their next report leaves the photo out: the copy here keeps it.
      final report = TaskListRun.fromJson(run.toJson(withImages: false));
      svc.recordRemote('PLAYER1', report);
      expect(svc.remoteFor('PLAYER1').single.entryFor('pic').proofImageBase64, 'img');

      svc.markReviewed('PLAYER1', run.id, 'pic', approved: true);
      expect(svc.pendingReviews, isEmpty);
      expect(svc.remoteFor('PLAYER1').single.entryFor('pic').pointsDelta, 8);
    });
  });

  test('a list travels whole: tasks, proof kinds, window and repeat', () {
    final run = fromDirector(daily(repeat: true));
    final back = TaskListRun.fromJson(run.toJson());
    expect(back.list.tasks.map((t) => t.proof), [TaskProof.honor, TaskProof.text, TaskProof.photo]);
    expect(back.endsAt, run.endsAt);
    expect(back.autoRepeat, true);
    expect(back.isSelf, false);
    expect(back.seriesId, run.seriesId);
  });

  group('packs', () {
    test('a pack of lists goes out and comes back whole, as new lists', () async {
      final a = daily(repeat: true);
      final b = TaskListTemplate(title: 'Weekly chores', lengthMinutes: 7 * 24 * 60, tasks: [TaskItem(title: 'Hoover', points: 20, penalty: 15)]);
      await svc.saveTemplate(a);
      final text = svc.exportPack(TaskListPack(title: 'My routines', author: 'Sam', lists: [a, b]));

      final pack = TaskListService.readPack(text);
      expect(pack.title, 'My routines');
      expect(pack.author, 'Sam');
      expect(pack.lists.map((l) => l.title), ['Morning routine', 'Weekly chores']);
      expect(pack.lists.first.autoRepeat, true);
      expect(pack.lists.first.tasks[1].proof, TaskProof.text);
      expect(pack.lists.last.lengthMinutes, 7 * 24 * 60);

      expect(await svc.importPack(pack), 2);
      expect(svc.templates.map((t) => t.title), ['Morning routine', 'Weekly chores', 'Morning routine']);
      expect(svc.templates.map((t) => t.id).toSet().length, 3, reason: 'importing never overwrites a list already here');
    });

    test('a password locks it', () {
      final text = svc.exportPack(TaskListPack(title: 'Locked', lists: [daily()]), 'hunter2');
      expect(text.trim().startsWith('{'), false);
      expect(() => TaskListService.readPack(text), throwsA(isA<FormatException>()));
      expect(() => TaskListService.readPack(text, 'wrong'), throwsA(isA<FormatException>()));
      expect(TaskListService.readPack(text, 'hunter2').lists.single.tasks.length, 3);
    });

    test('a single list on its own reads as a pack of one; other packs are turned away', () {
      final one = TaskListService.readPack(jsonEncode(daily().toJson()));
      expect(one.lists.single.title, 'Morning routine');
      expect(() => TaskListService.readPack('{"title":"Orders","orders":[]}'), throwsA(isA<FormatException>()));
      expect(() => TaskListService.readPack('{"format":"taskListPack","lists":[]}'), throwsA(isA<FormatException>()));
      expect(() => TaskListService.readPack('not a pack'), throwsA(isA<FormatException>()));
    });
  });

  test('clearing past lists: only ended ones, and never with proof still waiting', () {
    final own = svc.startSelf(daily())!;
    expect(svc.clearFromHistory(own.id), false, reason: 'still under way');
    svc.endNow(own.id);
    final lost = link.total;
    expect(svc.clearFromHistory(own.id), true);
    expect(svc.runById(own.id), isNull);
    expect(link.total, lost, reason: 'points stay as they were');

    final theirs = fromDirector(daily());
    svc.receive(theirs);
    svc.complete(theirs.id, 'log', text: 'done');
    clock = start.add(const Duration(days: 1, minutes: 1));
    svc.tick();
    expect(svc.runById(theirs.id)!.ended, true);
    expect(svc.clearFromHistory(theirs.id), false, reason: 'the note is still waiting for the director');
    svc.applyReview(theirs.id, 'log', approved: true);
    expect(svc.clearFromHistory(theirs.id), true);
  });
}
