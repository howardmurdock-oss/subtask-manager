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
      'turn': {'n': 1, 'ref': 'r1', 'name': 'Sam', 'showName': false, 'partner': false, 'connected': true, 'endsAt': now + 90000, 'idleAt': now + 60000},
      'waiting': [
        {'ref': 'r2', 'name': 'Robin', 'showName': true, 'partner': false, 'connected': true},
        {'ref': 'r3', 'name': null, 'showName': false, 'partner': false, 'connected': false},
      ],
    }));
    await tester.pump();

    expect(find.text('Sam is in control'), findsOneWidget);
    expect(find.text('Shown as Anonymous on your page.'), findsOneWidget);
    expect(find.textContaining('left'), findsOneWidget);
    expect(find.text('Robin'), findsOneWidget);
    expect(find.text('Anonymous'), findsOneWidget);
    expect(find.text('Page closed'), findsOneWidget);

    await tester.tap(find.byKey(const Key('public-toy-skip')));
    expect(chan.sent.where((m) => m['t'] == 'skip'), hasLength(1));

    await tester.tap(find.byKey(const Key('public-toy-turn-120')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    expect(host.turnSecs, 120);
    expect((chan.sent.lastWhere((m) => m['t'] == 'config')['settings'] as Map)['turnSecs'], 120);

    await tester.tap(find.byKey(const Key('public-toy-end')));
    await tester.pump();
    expect(host.live, false);
    await tester.runAsync(host.stopService);
  });
}
