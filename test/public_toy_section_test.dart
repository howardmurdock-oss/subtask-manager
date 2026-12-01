import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/services/toy/public_toy_host.dart';
import 'package:orders_app/services/toy/toy_player.dart';
import 'package:orders_app/services/worker_socket_service.dart' show HubChannel;
import 'package:orders_app/views/toy/public_toy_section.dart';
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
  Future<(PublicToyHost, _Chan)> pump(WidgetTester tester, {String? profile = 'p1'}) async {
    SharedPreferences.setMockInitialValues({});
    final chan = _Chan();
    final host = PublicToyHost(player: ToyPlayer(output: _Out()), connector: (_) async => chan);
    await tester.runAsync(() => host.start(_Profile(profile)));
    tester.view.physicalSize = const Size(500, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: PublicToySection(host: host))),
    ));
    return (host, chan);
  }

  testWidgets('no public page yet: it says how to make one', (tester) async {
    await pump(tester, profile: null);
    expect(find.textContaining('Make your public page first'), findsOneWidget);
    expect(find.byKey(const Key('public-toy-live')), findsNothing);
  });

  testWidgets('switched on: who is in control, the queue, and the controls for them', (tester) async {
    final (host, chan) = await pump(tester);
    await tester.tap(find.byKey(const Key('public-toy-live')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(host.live, true);

    final now = DateTime.now().millisecondsSinceEpoch;
    host.handleFrame(jsonEncode({
      't': 'queue',
      'live': true,
      'hold': null,
      'turn': {'n': 1, 'ref': 'r1', 'name': null, 'label': 'Anonymous 1', 'showName': false, 'partner': false, 'connected': true, 'endsAt': now + 90000, 'idleAt': now + 60000},
      'waiting': [
        {'ref': 'r2', 'name': 'Robin', 'showName': true, 'partner': false, 'connected': true},
        {'ref': 'r3', 'name': null, 'showName': false, 'partner': false, 'connected': false},
      ],
    }));
    await tester.pump();

    expect(find.text('Anonymous 1 is in control'), findsOneWidget);
    expect(find.textContaining('left'), findsOneWidget);
    expect(find.text('Robin'), findsOneWidget);
    expect(find.text('Anonymous'), findsOneWidget);
    expect(find.text('Page closed'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('public-toy-skip')));
    await tester.tap(find.byKey(const Key('public-toy-skip')));
    expect(chan.sent.where((m) => m['t'] == 'skip'), hasLength(1));

    await tester.ensureVisible(find.byKey(const Key('public-toy-turn-120')));
    await tester.tap(find.byKey(const Key('public-toy-turn-120')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    expect(host.turnSecs, 120);
    expect((chan.sent.lastWhere((m) => m['t'] == 'config')['settings'] as Map)['turnSecs'], 120);

    await tester.ensureVisible(find.byKey(const Key('public-toy-end')));
    await tester.tap(find.byKey(const Key('public-toy-end')));
    await tester.pump();
    expect(host.live, false);
    await tester.runAsync(host.stopService);
  });

  testWidgets('the chat: replying to everyone, privately to one, and blocking from a message', (tester) async {
    final (host, chan) = await pump(tester);
    await tester.tap(find.byKey(const Key('public-toy-live')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    host.handleFrame(jsonEncode({'t': 'queue', 'live': true, 'hold': null, 'turn': null, 'waiting': []}));
    host.handleFrame(jsonEncode({
      't': 'chat',
      'msg': {'id': 1, 'at': 0, 'from': 'visitor', 'ref': 'r7', 'label': 'Anonymous 3', 'to': null, 'toLabel': null, 'text': 'hello?'},
    }));
    await tester.pump();
    expect(find.byKey(const Key('public-chat')), findsOneWidget);
    expect(host.chatPopup, isNull, reason: 'the chat is on screen');
    expect(find.textContaining('hello?'), findsOneWidget);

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
    expect(find.text('Only to Anonymous 3'), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('public-toy-chat-off')));
    await tester.tap(find.byKey(const Key('public-toy-chat-off')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(find.byKey(const Key('public-chat')), findsNothing);
    await tester.runAsync(host.stopService);
  });
}
