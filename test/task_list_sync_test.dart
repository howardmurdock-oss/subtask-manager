import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/models/partner_contact.dart';
import 'package:orders_app/models/sync_message.dart';
import 'package:orders_app/models/task_list.dart';
import 'package:orders_app/services/order_engine.dart';
import 'package:orders_app/services/partner_service.dart';
import 'package:orders_app/services/sync_service.dart';
import 'package:orders_app/services/task_list_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Task lists between a director's device and their player's: sending one,
// the player's progress and proof coming back, and the director's decisions.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const directorCode = 'DIR001';
  const playerCode = 'PLAY01';
  const strangerCode = 'DIR002';

  PartnerContact contact(String code, PartnerRole role) => PartnerContact(
        id: 'c_$code',
        pairingCode: code,
        pairingSecret: 'SEC_$code',
        displayName: 'Partner $code',
        role: role,
      );

  Future<(SyncService, TaskListService, OrderEngine, PartnerService)> device(String myCode, List<PartnerContact> contacts) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pairing_code', myCode);
    await prefs.setString('pairing_secret', 'MY_SECRET');
    final engine = OrderEngine();
    await engine.init();
    final partners = PartnerService();
    await partners.init();
    for (final c in contacts) {
      await partners.addContact(c);
    }
    final sync = SyncService(engine, partnerService: partners);
    final tasks = TaskListService();
    sync.attachTaskLists(tasks);
    await sync.init(deferNetwork: true);
    sync.debugSentMessages.clear();
    return (sync, tasks, engine, partners);
  }

  TaskListTemplate routine() => TaskListTemplate(
        title: 'Daily routine',
        tasks: [
          TaskItem(id: 'bed', title: 'Make the bed', points: 5, penalty: 3),
          TaskItem(id: 'pic', title: 'Desk photo', points: 8, penalty: 4, proof: TaskProof.photo),
        ],
      );

  List<SyncMessage> sent(SyncService s, SyncMessageType type) => s.debugSentMessages.where((m) => m.type == type).toList();

  test('a list goes to the player, and their progress and proof come back to be decided', () async {
    final (director, dTasks, _, dPartners) = await device(directorCode, [contact(playerCode, PartnerRole.submissive)]);
    final (player, pTasks, pEngine, _) = await device(playerCode, [
      contact(directorCode, PartnerRole.dominant),
      contact(strangerCode, PartnerRole.dominant),
    ]);

    await director.sendTaskList(dPartners.findContactByCode(playerCode)!, routine());
    final dispatch = sent(director, SyncMessageType.dispatchTaskList).single;
    expect(dispatch.targetCode, playerCode);

    await player.handleIncomingSyncMessage(dispatch);
    final run = pTasks.current.single;
    expect(run.assignedByCode, directorCode, reason: 'from whoever sent it');
    expect(run.isSelf, false);

    // Ticked: points at once, and a report goes back.
    final before = pEngine.stats.tokens;
    expect(pTasks.complete(run.id, 'bed'), isNull);
    expect(pEngine.stats.tokens, before + 5);
    expect(pEngine.stats.history.first.orderTitle, '[Daily routine] Make the bed');
    final report = sent(player, SyncMessageType.taskListState).last;
    expect(report.targetCode, directorCode);
    await director.handleIncomingSyncMessage(report);
    expect(dTasks.remoteFor(playerCode).single.entryFor('bed').state, TaskState.done);

    // Photo: it goes with the proof, never with the reports.
    pTasks.complete(run.id, 'pic', imageBase64: 'PHOTO');
    final proof = sent(player, SyncMessageType.taskListProof).single;
    expect(proof.payload.toString(), contains('PHOTO'));
    expect(sent(player, SyncMessageType.taskListState).last.payload.toString(), isNot(contains('PHOTO')));
    await director.handleIncomingSyncMessage(proof);
    await director.handleIncomingSyncMessage(sent(player, SyncMessageType.taskListState).last);
    final (code, pending, task) = director.taskLists!.pendingReviews.single;
    expect(code, playerCode);
    expect(pending.entryFor('pic').proofImageBase64, 'PHOTO');

    // Approved: the player gets the points.
    await director.reviewTaskProof(code, pending, task, approved: true, note: 'Nice');
    expect(dTasks.pendingReviews, isEmpty);
    await player.handleIncomingSyncMessage(sent(director, SyncMessageType.taskListReview).single);
    expect(run.entryFor('pic').state, TaskState.done);
    expect(run.entryFor('pic').note, 'Nice');
    expect(pEngine.stats.tokens, before + 5 + 8);
  });

  test('only the director who sent a list can decide on it or stop it', () async {
    final (director, _, _, dPartners) = await device(directorCode, [contact(playerCode, PartnerRole.submissive)]);
    final (player, pTasks, _, _) = await device(playerCode, [
      contact(directorCode, PartnerRole.dominant),
      contact(strangerCode, PartnerRole.dominant),
    ]);
    await director.sendTaskList(dPartners.findContactByCode(playerCode)!, routine().copyWith(autoRepeat: true));
    await player.handleIncomingSyncMessage(sent(director, SyncMessageType.dispatchTaskList).single);
    final run = pTasks.current.single;
    pTasks.complete(run.id, 'pic', imageBase64: 'PHOTO');

    SyncMessage from(String code, SyncMessageType type, Map<String, dynamic> payload) =>
        SyncMessage(type: type, senderId: 'device_$code', payload: {...payload, 'senderCode': code});

    await player.handleIncomingSyncMessage(from(strangerCode, SyncMessageType.taskListReview, {
      'runId': run.id,
      'taskId': 'pic',
      'approved': true,
    }));
    expect(run.entryFor('pic').state, TaskState.submitted, reason: 'not theirs to approve');

    await player.handleIncomingSyncMessage(from(strangerCode, SyncMessageType.taskListControl, {
      'seriesId': run.seriesId,
      'action': 'cancel',
    }));
    expect(run.ended, false, reason: 'not theirs to call off');

    await player.handleIncomingSyncMessage(from(directorCode, SyncMessageType.taskListControl, {
      'seriesId': run.seriesId,
      'action': 'stop',
    }));
    expect(run.stopped, true);
    expect(run.ended, false, reason: 'stopping lets the current run finish');
  });

  test('a report of a list the director never sent is ignored', () async {
    final (director, dTasks, _, _) = await device(directorCode, [contact(playerCode, PartnerRole.submissive)]);
    final someoneElses = TaskListRun(
      list: routine(),
      startsAt: DateTime.now(),
      endsAt: DateTime.now().add(const Duration(days: 1)),
      assignedByCode: strangerCode,
    );
    await director.handleIncomingSyncMessage(SyncMessage(
      type: SyncMessageType.taskListState,
      senderId: 'device_$playerCode',
      payload: {'run': someoneElses.toJson(), 'senderCode': playerCode},
    ));
    expect(dTasks.remoteFor(playerCode), isEmpty);
  });

  test('copies that take task lists say so', () {
    expect(SyncService.myFeatures, contains(SyncService.taskListsFeature));
  });
}
