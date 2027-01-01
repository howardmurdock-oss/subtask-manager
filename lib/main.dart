import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'core/theme/theme_provider.dart';
import 'core/security/security_service.dart';
import 'core/sound/sound_service.dart';
import 'core/notifications/notification_service.dart';
import 'services/order_engine.dart';
import 'services/sync_service.dart';
import 'services/toy/toy_remote.dart';
import 'services/toy/public_toy_host.dart';
import 'services/toy/toy_peer.dart';
import 'services/storage_service.dart';
import 'services/partner_service.dart';
import 'services/chat_service.dart';
import 'services/task_list_service.dart';
import 'services/quest_service.dart';
import 'services/schedule_service.dart';
import 'services/background_link_service.dart';
import 'services/push_service.dart';
import 'services/debug_settings.dart';
import 'services/chastity_timer_service.dart';
import 'views/home_screen.dart';
import 'views/disguise/panic_decoy_view.dart';
import 'views/security/pin_lock_screen.dart';
import 'services/public_order_bridge.dart';
import 'services/app_links.dart';
import 'services/public_visitor_service.dart';
import 'services/toy/toy_service.dart';
import 'views/toy/toy_partner_sections.dart';

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final themeProvider = ThemeProvider();
  await themeProvider.init();

  final securityService = SecurityService();
  await securityService.init();

  await SoundService.init();
  await NotificationService.init();
  await ToyService.instance.init();

  final storageService = StorageService();
  final orderEngine = OrderEngine(storage: storageService);
  await orderEngine.init();

  final partnerService = PartnerService();
  await partnerService.init();

  final chatService = ChatService();
  await chatService.init();

  final questService = QuestService();

  final syncService = SyncService(orderEngine);
  syncService.attachServices(partnerService, chatService, questService: questService);
  // Task lists: before init, so lists that arrived while the app was closed
  // reach them when the queue is drained.
  final taskListService = TaskListService();
  syncService.attachTaskLists(taskListService);
  await taskListService.load();
  taskListService.startTicking();
  final isPinLocked = securityService.isPinRequired && !securityService.isUnlocked;
  await DebugSettings.instance.load();
  await syncService.init(deferNetwork: isPinLocked);
  // After init, so partners are told this copy's features under the right
  // pairing code.
  syncService.startFeatureExchange();
  // Live toy control: partners you allow can steer your connected toy.
  // Sessions move onto a direct line (WebRTC through Cloudflare TURN) once
  // they start, so the Worker's room only introduces them.
  ToyPeer.factory = WebRtcToyPeer.new;
  syncService.startToyRemote();

  // The chastity timers this device can reach, kept up to date while it runs.
  final timerService = ChastityTimerService();
  await timerService.load();
  syncService.attachTimerService(timerService);
  timerService.refreshAll();
  timerService.startWatching();
  // Toy control from the player's public page: off until they switch it on,
  // and off again whenever the app closes.
  ToyRemoteHost.instance.publicGate = PublicToyHost.instance;
  PublicToyHost.instance.start(_ProfileToyContext(timerService));
  // subtaskmanager:// links ("Open in the app"), and this app as a visitor to
  // other people's public timers.
  await AppLinks.instance.init(args);
  final publicVisitor = PublicVisitorService();
  await publicVisitor.load();

  // Orders the public sends from a timer's page, carried into the player's
  // list and their results back.
  publicOrderBridge = PublicOrderBridge(engine: orderEngine, timers: timerService)..start();

  // Register for push once the pairing code is loaded, so the Worker learns
  // which topic this device answers to. The topic is the same hashed code the
  // relay uses, so no raw pairing code ever leaves the device.
  if (syncService.pairingCode.isNotEmpty) {
    PushService.init(topic: SyncService.getHashedTopic(syncService.pairingCode));
  }

  final scheduleService = ScheduleService();
  await scheduleService.init();
  // Claim scheduled-rule execution for this isolate before attaching, so the
  // background isolate stands down instead of racing the startup catch-up.
  await scheduleService.markForegroundAlive();
  scheduleService.attachDependencies(
    orderEngine: orderEngine,
    syncService: syncService,
    partnerService: partnerService,
  );

  // Initialize background foreground task service asynchronously after the first frame,
  // preventing Android IPC platform channel calls from blocking app launch.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    BackgroundLinkService.init();
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: themeProvider),
        ChangeNotifierProvider.value(value: securityService),
        ChangeNotifierProvider.value(value: orderEngine),
        ChangeNotifierProvider.value(value: partnerService),
        ChangeNotifierProvider.value(value: chatService),
        ChangeNotifierProvider.value(value: questService),
        ChangeNotifierProvider.value(value: taskListService),
        ChangeNotifierProvider.value(value: scheduleService),
        ChangeNotifierProvider.value(value: syncService),
        ChangeNotifierProvider.value(value: timerService),
        ChangeNotifierProvider.value(value: publicVisitor),
      ],
      child: const OrdersApp(),
    ),
  );
}

class OrdersApp extends StatefulWidget {
  const OrdersApp({super.key});

  @override
  State<OrdersApp> createState() => _OrdersAppState();
}

class _OrdersAppState extends State<OrdersApp> with WidgetsBindingObserver {
  bool _wasLocked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final security = Provider.of<SecurityService>(context, listen: false);
    _wasLocked = security.isPinRequired && !security.isUnlocked;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final security = Provider.of<SecurityService>(context, listen: false);
      final isLocked = security.isPinRequired && !security.isUnlocked;
      final engine = Provider.of<OrderEngine>(context, listen: false);
      engine.onAppResumed();

      // If user is currently looking at PIN lock screen, do NOT choke the event queue
      // with network requests and SharedPreferences decodes.
      if (!isLocked) {
        final sync = Provider.of<SyncService>(context, listen: false);
        sync.onAppResumed();
        final schedule = Provider.of<ScheduleService>(context, listen: false);
        // Resync rather than a plain check: while this isolate was frozen the
        // background isolate may have advanced rules and delivered orders, and
        // acting on the stale in-memory snapshot would re-fire them and then
        // persist the rollback.
        schedule.markForegroundAlive();
        schedule.resyncFromStorage();
        // Android can drop pending alarms across a long idle stretch; re-arming
        // on resume is the only thing that re-establishes them short of a full
        // cold start.
        schedule.rearmAllAlarms();
      }
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      final engine = Provider.of<OrderEngine>(context, listen: false);
      engine.onAppPaused();
      // Hand scheduled-rule execution back to the background isolate.
      final schedule = Provider.of<ScheduleService>(context, listen: false);
      schedule.markForegroundStopped();
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);
    final security = Provider.of<SecurityService>(context);

    final isLocked = security.isPinRequired && !security.isUnlocked;
    if (_wasLocked && !isLocked) {
      _wasLocked = false;
      // Post-unlock deferred sync: give the UI 300ms to smoothly complete the
      // transition from PIN pad to HomeScreen before starting network sync
      Future.delayed(const Duration(milliseconds: 300), () {
        if (mounted) {
          final sync = Provider.of<SyncService>(context, listen: false);
          sync.startForegroundSync();
          final schedule = Provider.of<ScheduleService>(context, listen: false);
          schedule.markForegroundAlive();
          schedule.resyncFromStorage();
        }
      });
    } else if (isLocked) {
      _wasLocked = true;
    }

    Widget rootScreen;
    if (security.isPanicModeActive) {
      rootScreen = const PanicDecoyView();
    } else if (isLocked) {
      rootScreen = const PinLockScreen();
    } else {
      rootScreen = const HomeScreen();
    }

    return MaterialApp(
      title: '(sub)Task Manager',
      debugShowCheckedModeBanner: false,
      theme: themeProvider.themeData,
      home: rootScreen,
      navigatorKey: appNavigatorKey,
      // While a partner controls your toy, say so on every screen - except
      // behind the PIN lock or the decoy, which must give nothing away.
      builder: (context, child) => security.isPanicModeActive || isLocked
          ? child!
          : ToyRemoteBanner(child: child!),
    );
  }
}

/// The player's public page, for toy control from it.
class _ProfileToyContext implements PublicToyContext {
  _ProfileToyContext(this._timers);
  final ChastityTimerService _timers;
  @override
  String? get profileId => _timers.profile?.profileId;
  @override
  String? get profileKey => _timers.profile?.key;
  @override
  Listenable? get changes => _timers;
}
