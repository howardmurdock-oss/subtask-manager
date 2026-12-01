import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/services/toy/public_toy_host.dart';
import 'package:orders_app/services/toy/toy_models.dart';
import 'package:orders_app/services/toy/toy_player.dart';
import 'package:orders_app/services/toy/toy_remote.dart';
import 'package:orders_app/services/toy/toy_service.dart';
import 'package:orders_app/services/worker_socket_service.dart' show HubChannel;
import 'package:orders_app/views/toy/public_toy_lobby_view.dart';
import 'package:orders_app/views/toy/public_toy_section.dart';
import 'package:orders_app/views/toy/toy_partner_sections.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Out implements ToyOutput {
  @override
  void setSpeed(int speed) {}
  @override
  void stop() {}
}

class _Chan implements HubChannel {
  final sent = <Map<String, dynamic>>[];
  final _ctrl = StreamController<dynamic>();
  @override
  Stream<dynamic> get stream => _ctrl.stream;
  @override
  void send(String data) {
    if (data != 'ping') sent.add(Map<String, dynamic>.from(jsonDecode(data) as Map));
  }

  @override
  Future<void> close() => _ctrl.close();
}

class _Profile implements PublicToyContext {
  _Profile(this.profileId);
  @override
  final String? profileId;
  @override
  String? get profileKey => 'k';
  @override
  Listenable? get changes => null;
}

void main() {
  Future<(PublicToyHost, _Chan)> setUpHost(WidgetTester tester, {String? profile = 'p1'}) async {
    SharedPreferences.setMockInitialValues({});
    final chan = _Chan();
    final host = PublicToyHost(player: ToyPlayer(output: _Out()), connector: (_) async => chan);
    await tester.runAsync(() => host.start(_Profile(profile)));
    tester.view.physicalSize = const Size(500, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    return (host, chan);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }

  void someoneInControl(PublicToyHost host) {
    final now = DateTime.now().millisecondsSinceEpoch;
    host.handleFrame(jsonEncode({
      't': 'queue',
      'live': true,
      'hold': null,
      'turn': {'n': 1, 'ref': 'r1', 'name': null, 'label': 'Anonymous 1', 'showName': false, 'partner': false, 'connected': true, 'endsAt': now + 90000, 'idleAt': now + 60000},
      'waiting': [
        {'ref': 'r2', 'name': 'Robin', 'label': 'Robin', 'showName': true, 'partner': false, 'connected': true},
        {'ref': 'r3', 'name': null, 'label': 'Anonymous 2', 'showName': false, 'partner': false, 'connected': false},
      ],
    }));
  }

  testWidgets('no public page yet: it says how to make one', (tester) async {
    final (host, _) = await setUpHost(tester, profile: null);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: PublicToySection(host: host)))));
    expect(find.textContaining('Make your public page first'), findsOneWidget);
    expect(find.byKey(const Key('public-toy-enabled')), findsNothing);
  });

  testWidgets('the settings: allowing it shows the options, and going live is done elsewhere', (tester) async {
    final (host, chan) = await setUpHost(tester);
    var lobbyOpened = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(child: PublicToySection(host: host, onOpenLobby: (_) => lobbyOpened++)),
      ),
    ));
    expect(find.byKey(const Key('public-toy-turn-120')), findsNothing, reason: 'options only once allowed');
    await tester.tap(find.byKey(const Key('public-toy-enabled')));
    await settle(tester);
    expect(host.enabled, true);
    expect(host.live, false, reason: 'allowing it is not going live');

    await tester.ensureVisible(find.byKey(const Key('public-toy-turn-120')));
    await tester.tap(find.byKey(const Key('public-toy-turn-120')));
    await settle(tester);
    expect(host.turnSecs, 120);

    await tester.runAsync(() => host.setLive(true));
    await settle(tester);
    expect((chan.sent.lastWhere((m) => m['t'] == 'config')['settings'] as Map)['turnSecs'], 120);
    await tester.ensureVisible(find.byKey(const Key('public-toy-open-lobby')));
    await tester.tap(find.byKey(const Key('public-toy-open-lobby')));
    expect(lobbyOpened, 1);
    await tester.runAsync(host.stopService);
  });

  testWidgets('the lobby: who is in control, the queue, the controls, and the chat', (tester) async {
    final (host, chan) = await setUpHost(tester);
    await tester.runAsync(() => host.setEnabled(true));
    await tester.runAsync(() => host.setLive(true));
    await tester.pumpWidget(MaterialApp(home: PublicToyLobbyView(host: host)));
    await settle(tester);
    someoneInControl(host);
    await tester.pump();

    expect(find.text('Anonymous 1 is in control'), findsOneWidget);
    expect(find.textContaining('left'), findsOneWidget);
    expect(find.text('Robin'), findsOneWidget);
    expect(find.text('Anonymous 2'), findsOneWidget);
    expect(find.text('Page closed'), findsOneWidget);
    expect(find.byKey(const Key('public-chat')), findsOneWidget);

    await tester.tap(find.byKey(const Key('public-toy-skip')));
    expect(chan.sent.where((m) => m['t'] == 'skip'), hasLength(1));

    host.handleFrame(jsonEncode({
      't': 'chat',
      'msg': {'id': 1, 'at': 0, 'from': 'visitor', 'ref': 'r7', 'label': 'Anonymous 3', 'to': null, 'toLabel': null, 'text': 'hello?'},
    }));
    await tester.pump();
    expect(host.chatPopup, isNull, reason: 'the chat is on screen');

    await tester.enterText(find.byKey(const Key('public-chat-text')), 'hi everyone');
    await tester.tap(find.byKey(const Key('public-chat-send')));
    expect(chan.sent.lastWhere((m) => m['t'] == 'say'), {'t': 'say', 'text': 'hi everyone'});

    await tester.tap(find.textContaining('hello?'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('public-chat-reply')));
    await tester.pumpAndSettle();
    expect(find.text('Only to Anonymous 3'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('public-chat-text')), 'just you');
    await tester.tap(find.byKey(const Key('public-chat-send')));
    expect(chan.sent.lastWhere((m) => m['t'] == 'say'), {'t': 'say', 'text': 'just you', 'to': 'r7'});

    await tester.tap(find.textContaining('hello?'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('public-chat-block')));
    await tester.pumpAndSettle();
    expect(chan.sent.lastWhere((m) => m['t'] == 'block')['ref'], 'r7');

    await tester.ensureVisible(find.byKey(const Key('public-toy-end')));
    await tester.tap(find.byKey(const Key('public-toy-end')));
    await settle(tester);
    expect(host.live, false);
    expect(find.byKey(const Key('public-lobby-ended')), findsOneWidget);
    await tester.runAsync(host.stopService);
  });

  testWidgets('the main screen card: Go live once allowed, then a way into the chat', (tester) async {
    final (host, _) = await setUpHost(tester);
    final toy = ToyService.instance;
    toy.debugSetConnected(const ConnectedToyInfo(id: 'x', name: 'Lush 3', batteryLevel: 80));
    addTearDown(() => toy.debugSetConnected(null));
    final remote = ToyRemoteHost(player: ToyPlayer(output: _Out()));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: YourToyDashboardCard(host: remote, toy: toy, publicHost: host)),
    ));
    expect(find.byKey(const Key('dashboard-your-toy-live')), findsNothing, reason: 'not allowed yet');

    await tester.runAsync(() => host.setEnabled(true));
    await tester.pump();
    expect(find.byKey(const Key('dashboard-your-toy-chat')), findsNothing);
    await tester.tap(find.byKey(const Key('dashboard-your-toy-live')));
    await settle(tester);
    expect(host.live, true);
    someoneInControl(host);
    await tester.pump();
    expect(find.textContaining('Anonymous 1 is in control · 2 waiting'), findsOneWidget);

    await tester.tap(find.byKey(const Key('dashboard-your-toy-chat')));
    await tester.pumpAndSettle();
    expect(find.byType(PublicToyLobbyView), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('dashboard-your-toy-live')));
    await settle(tester);
    expect(host.live, false);
    await tester.runAsync(host.stopService);
  });

  testWidgets('in the lobby the steering banner stands aside, so it never covers the chat box', (tester) async {
    final (host, _) = await setUpHost(tester);
    final toy = ToyService.instance;
    toy.debugSetConnected(const ConnectedToyInfo(id: 'x', name: 'Lush 3', batteryLevel: 80));
    addTearDown(() => toy.debugSetConnected(null));
    final remote = ToyRemoteHost(player: ToyPlayer(output: _Out()));
    await tester.runAsync(() => host.setEnabled(true));
    await tester.runAsync(() => host.setLive(true));
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: nav,
      builder: (context, child) => ToyRemoteBanner(host: remote, publicHost: host, child: child!),
      home: const Scaffold(body: Text('home')),
    ));
    someoneInControl(host);
    host.handleFrame(jsonEncode({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 5}}));
    await tester.pump();
    expect(host.steering, true);
    expect(find.byKey(const Key('toy-remote-banner')), findsOneWidget, reason: 'elsewhere in the app it shows');

    nav.currentState!.push(PublicToyLobbyView.route(host: host));
    await tester.pumpAndSettle();
    expect(host.lobbyOpen, true);
    expect(find.byKey(const Key('toy-remote-banner')), findsNothing);
    expect(find.byKey(const Key('public-toy-skip')), findsOneWidget, reason: 'Skip is right there in the lobby');

    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(host.lobbyOpen, false);
    expect(find.byKey(const Key('toy-remote-banner')), findsOneWidget);
    await tester.runAsync(host.stopService);
  });
}
