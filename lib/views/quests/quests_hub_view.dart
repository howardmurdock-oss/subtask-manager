import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/partner_contact.dart';
import '../../services/partner_service.dart';
import '../../services/sync_service.dart';
import '../../services/quest_service.dart';
import '../../services/task_list_service.dart';
import '../home_screen.dart';
import '../task_lists/director_task_lists_view.dart';
import '../task_lists/player_task_lists_view.dart';
import 'quest_gate_view.dart';
import 'player_quest_view.dart';
import 'director_quest_view.dart';

/// Quests and Task Lists, side by side. Both sit behind the Patreon code;
/// a player may still do whatever a director sent them without it.
class QuestsHubView extends StatelessWidget {
  final AppRole currentRole;

  const QuestsHubView({
    super.key,
    required this.currentRole,
  });

  @override
  Widget build(BuildContext context) {
    final questSvc = Provider.of<QuestService>(context);
    TaskListService? tasks;
    try {
      tasks = Provider.of<TaskListService>(context);
    } catch (_) {}

    // If player has an active assigned quest, grant direct access to their assigned duties
    final hasActiveAssignedQuest = questSvc.activeQuest != null && !questSvc.activeQuest!.isCompleted;

    // A director without the code may still come in when a partner of theirs
    // supports on Patreon; the studio then only sends quests to supporters.
    SyncService? sync;
    try {
      sync = Provider.of<SyncService>(context);
    } catch (_) {}
    final sponsored = currentRole == AppRole.director && (sync?.supporterContacts().isNotEmpty ?? false);

    final unlocked = questSvc.isUnlocked;
    final assignedTasks = tasks?.hasAssigned ?? false;

    if (!unlocked && !hasActiveAssignedQuest && !sponsored && !(currentRole == AppRole.player && assignedTasks)) {
      return const QuestGateView();
    }

    // Without task lists to hand (in tests), the quests alone.
    if (tasks == null || sync == null) {
      return currentRole == AppRole.director ? const DirectorQuestView() : const PlayerQuestView();
    }

    final Widget questsTab;
    final Widget tasksTab;
    if (currentRole == AppRole.director) {
      questsTab = const DirectorQuestView();
      final partners = Provider.of<PartnerService>(context, listen: false);
      final s = sync;
      tasksTab = DirectorTaskListsView(
        service: tasks,
        sync: s,
        // As for quests: anyone paired (and yourself) with your own code;
        // without it, only partners whose Patreon support covers it.
        recipients: () => unlocked
            ? <PartnerContact>[PartnerContact.self(), ...partners.unblockedContacts]
            : s.supporterContacts(),
      );
    } else {
      questsTab = unlocked || hasActiveAssignedQuest ? const PlayerQuestView() : const QuestGateView();
      tasksTab = PlayerTaskListsView(service: tasks, canSetOwn: unlocked);
    }

    return DefaultTabController(
      length: 2,
      // A player here only for a director's list lands on it.
      initialIndex: currentRole == AppRole.player && !unlocked && !hasActiveAssignedQuest ? 1 : 0,
      child: Scaffold(
        body: Column(children: [
          SafeArea(
            bottom: false,
            child: TabBar(
              key: const Key('quests-hub-tabs'),
              tabs: [
                const Tab(text: 'Quests'),
                Tab(
                  key: const Key('quests-hub-task-lists'),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Text('Task Lists'),
                    if (currentRole == AppRole.director && tasks.pendingReviews.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Badge(label: Text('${tasks.pendingReviews.length}')),
                    ],
                  ]),
                ),
              ],
            ),
          ),
          Expanded(
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: TabBarView(children: [questsTab, tasksTab]),
            ),
          ),
        ]),
      ),
    );
  }
}
