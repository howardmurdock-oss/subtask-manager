import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/models/task_list.dart';
import 'package:orders_app/services/task_list_service.dart';
import 'package:orders_app/views/task_lists/player_task_lists_view.dart';
import 'package:orders_app/views/task_lists/task_list_editor.dart';
import 'package:orders_app/views/task_lists/task_list_run_view.dart';
import 'package:orders_app/views/task_lists/task_lists_dashboard_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Link implements TaskListLink {
  int total = 0;
  @override
  void award(int delta, {required String title, required String listTitle, required bool success, required String reason}) =>
      total += delta;
  @override
  void runChanged(TaskListRun run) {}
  @override
  void proofSubmitted(TaskListRun run, TaskItem task, TaskEntry entry) {}
}

void main() {
  late TaskListService svc;
  late _Link link;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    link = _Link();
    svc = TaskListService()..link = link;
    await svc.load();
  });

  void bigScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(600, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('writing a list: name, a task with a note for proof, a week, repeating', (tester) async {
    bigScreen(tester);
    TaskListTemplate? saved;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(onPressed: () async => saved = await TaskListEditor.open(context), child: const Text('open')),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final save = find.byKey(const Key('task-list-save'));
    expect(tester.widget<TextButton>(save).onPressed, isNull, reason: 'needs a name and a task');
    await tester.enterText(find.byKey(const Key('task-list-title')), 'Weekly chores');
    await tester.tap(find.byKey(const Key('task-list-length-${7 * 24 * 60}')));
    await tester.tap(find.byKey(const Key('task-list-repeat')));
    await tester.tap(find.byKey(const Key('task-list-add-task')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('task-title')), 'Journal');
    await tester.enterText(find.byKey(const Key('task-points')), '12');
    await tester.enterText(find.byKey(const Key('task-penalty')), '6');
    await tester.tap(find.byKey(const Key('task-proof-text')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('task-save')));
    await tester.pumpAndSettle();
    expect(find.text('+12 done · −6 missed · Note'), findsOneWidget);

    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved!.title, 'Weekly chores');
    expect(saved!.lengthMinutes, 7 * 24 * 60);
    expect(saved!.autoRepeat, true);
    expect(saved!.tasks.single.proof, TaskProof.text);
    expect(saved!.tasks.single.points, 12);
  });

  testWidgets('doing a list: tick one off, write a note for another', (tester) async {
    bigScreen(tester);
    final run = svc.startSelf(TaskListTemplate(title: 'Evening', tasks: [
      TaskItem(id: 'a', title: 'Stretch', points: 4),
      TaskItem(id: 'b', title: 'Reflect', points: 6, proof: TaskProof.text),
    ]))!;
    await tester.pumpWidget(MaterialApp(home: TaskListRunView(service: svc, runId: run.id)));
    expect(find.textContaining('0/2 done'), findsOneWidget);

    await tester.tap(find.byKey(const Key('task-do-a')));
    await tester.pump();
    expect(link.total, 4);
    expect(find.byKey(const Key('task-do-a')), findsNothing);

    await tester.tap(find.byKey(const Key('task-do-b')));
    await tester.pumpAndSettle();
    final send = find.byKey(const Key('task-proof-send'));
    expect(tester.widget<FilledButton>(send).onPressed, isNull, reason: 'a note task needs its note');
    await tester.enterText(find.byKey(const Key('task-proof-text')), 'Calm day');
    await tester.pump();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(link.total, 10);
    expect(find.textContaining('2/2 done'), findsOneWidget);
  });

  testWidgets('the player\'s tab: a director\'s list under way, no own lists without the code', (tester) async {
    bigScreen(tester);
    svc.receive(TaskListRun(
      list: TaskListTemplate(title: 'From Sam', tasks: [TaskItem(title: 'Water')]),
      startsAt: DateTime.now(),
      endsAt: DateTime.now().add(const Duration(days: 1)),
      assignedByName: 'Sam',
      assignedByCode: 'SAM001',
    ));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlayerTaskListsView(service: svc, canSetOwn: false))));
    expect(find.text('From Sam'), findsOneWidget);
    expect(find.textContaining('needs the Patreon code'), findsOneWidget);
    expect(find.byKey(const Key('task-list-new')), findsNothing);
  });

  testWidgets('the main screen shows lists under way, and nothing when there are none', (tester) async {
    bigScreen(tester);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: TaskListsDashboardCard(service: svc))));
    expect(find.byKey(const Key('dashboard-task-lists')), findsNothing);
    svc.startSelf(TaskListTemplate(title: 'Daily', tasks: [TaskItem(title: 'One'), TaskItem(title: 'Two')]));
    await tester.pump();
    expect(find.byKey(const Key('dashboard-task-lists')), findsOneWidget);
    expect(find.text('0/2'), findsOneWidget);
  });

  testWidgets('importing a pasted pack adds its lists; a list\'s menu offers export', (tester) async {
    bigScreen(tester);
    final text = svc.exportPack(TaskListPack(title: 'Shared', lists: [
      TaskListTemplate(title: 'Evening wind-down', tasks: [TaskItem(title: 'Lights out')]),
    ]));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlayerTaskListsView(service: svc, canSetOwn: true))));
    expect(find.byKey(const Key('task-pack-export-open')), findsNothing, reason: 'nothing to export yet');

    await tester.tap(find.byKey(const Key('task-pack-import-open')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('task-pack-text')), text);
    await tester.tap(find.byKey(const Key('task-pack-import')));
    await tester.pumpAndSettle();

    expect(svc.templates.single.title, 'Evening wind-down');
    expect(find.text('Evening wind-down'), findsOneWidget);
    expect(find.textContaining('Added "Evening wind-down"'), findsOneWidget);
    expect(find.byKey(const Key('task-pack-export-open')), findsOneWidget);

    await tester.tap(find.byKey(Key('task-template-menu-${svc.templates.single.id}')));
    await tester.pumpAndSettle();
    expect(find.text('Export as pack'), findsOneWidget);
    expect(find.text('Send pack in chat'), findsNothing, reason: 'the player view has no chat send');
    await tester.tap(find.text('Export as pack'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('task-pack-save')), findsOneWidget);
    expect(find.byKey(const Key('task-pack-copy')), findsOneWidget);
  });

  testWidgets('a past list\'s menu: run it again, or clear it from past lists', (tester) async {
    bigScreen(tester);
    final run = svc.startSelf(TaskListTemplate(title: 'Daily', tasks: [TaskItem(title: 'One')]))!;
    svc.endNow(run.id);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlayerTaskListsView(service: svc, canSetOwn: true))));
    await tester.tap(find.byKey(Key('task-run-${run.id}')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('task-run-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Run it again'), findsOneWidget);
    await tester.tap(find.text('Run it again'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('task-start-now')));
    await tester.pumpAndSettle();
    expect(svc.current.single.list.title, 'Daily', reason: 'a fresh run is under way');

    // Back to the old one and clear it.
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('task-run-${run.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('task-run-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear from past lists'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('task-run-clear-confirm')));
    await tester.pumpAndSettle();
    expect(svc.runById(run.id), isNull);
    expect(svc.history, isEmpty);
    expect(find.byKey(Key('task-run-${run.id}')), findsNothing, reason: 'back on the tab, and it is gone');
  });
}
