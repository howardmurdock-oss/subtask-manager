import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:orders_app/core/security/encryption_helper.dart';
import 'package:orders_app/models/partner_contact.dart';
import 'package:orders_app/services/toy/public_toy_host.dart';
import 'package:orders_app/services/toy/toy_models.dart';
import 'package:orders_app/services/toy/toy_player.dart';
import 'package:orders_app/services/toy/toy_remote.dart';
import 'package:orders_app/services/toy/toy_service.dart';
import 'package:orders_app/services/worker_socket_service.dart' show HubChannel;
import 'package:shared_preferences/shared_preferences.dart';

// Toy control from the player's public page, on the player's device: what it
// tells the room, and which commands it carries out.

class _Recorder implements ToyOutput {
  final List<int> speeds = [];
  int stops = 0;
  @override
  void setSpeed(int speed) => speeds.add(speed);
  @override
  void stop() => stops++;
}

/// The profile's room, as far as the player's app can tell: what it was sent.
class _Room {
  final List<Map<String, dynamic>> sent = [];
  final List<Uri> urls = [];
  _Chan? open;

  Future<HubChannel> connect(Uri url) async {
    urls.add(url);
    return open = _Chan(this);
  }

  List<Map<String, dynamic>> of(String t) => sent.where((m) => m['t'] == t).toList();
}

class _Chan implements HubChannel {
  _Chan(this.room);
  final _Room room;
  final _ctrl = StreamController<dynamic>();
  bool closed = false;
  @override
  Stream<dynamic> get stream => _ctrl.stream;
  @override
  void send(String data) {
    if (data == 'ping') return;
    room.sent.add(Map<String, dynamic>.from(jsonDecode(data) as Map));
  }

  @override
  Future<void> close() async {
    closed = true;
    await _ctrl.close();
  }
}

class _Profile implements PublicToyContext {
  String? id = 'profile123';
  String? key = 'secret-key';
  final notifier = ChangeNotifier();
  @override
  String? get profileId => id;
  @override
  String? get profileKey => key;
  @override
  Listenable? get changes => notifier;
}

Map<String, dynamic> _queue({
  bool live = true,
  int? n,
  String ref = 'r1',
  String? name = 'Sam',
  bool showName = false,
  bool partner = false,
  bool connected = true,
  String? hold,
  List<Map<String, dynamic>> waiting = const [],
}) =>
    {
      't': 'queue',
      'live': live,
      'hold': hold,
      'turn': n == null
          ? null
          : {
              'n': n,
              'ref': ref,
              'name': name,
              'showName': showName,
              'partner': partner,
              'connected': connected,
              'endsAt': DateTime.now().add(const Duration(minutes: 1)).millisecondsSinceEpoch,
              'graceEndsAt': null,
              'idleAt': DateTime.now().add(const Duration(minutes: 1)).millisecondsSinceEpoch,
            },
      'waiting': waiting,
    };

Future<void> _settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  late _Room room;
  late _Profile profile;
  late ToyPlayer player;
  late _Recorder out;
  late PublicToyHost host;
  final toy = ToyService.instance;

  void frame(Map<String, dynamic> m) => host.handleFrame(jsonEncode(m));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    room = _Room();
    profile = _Profile();
    out = _Recorder();
    player = ToyPlayer(output: out, patternTick: const Duration(milliseconds: 20));
    toy.outputCap = null;
    toy.debugSetConnected(const ConnectedToyInfo(id: 'x', name: 'Lush 3', batteryLevel: 80));
    host = PublicToyHost(player: player, connector: room.connect, quietLimit: const Duration(milliseconds: 600));
    await host.start(profile);
    await host.setEnabled(true);
  });

  tearDown(() async {
    await host.stopService();
    player.stop();
    toy.outputCap = null;
    toy.debugSetConnected(null);
  });

  test('off and private: nothing joins the room', () async {
    await _settle();
    expect(room.urls, isEmpty);
  });

  test('showing your toys joins the room as the profile, and says which toys', () async {
    await host.setShowToys(true);
    await _settle();
    expect(room.urls.single.path, '/profile/profile123/toy');
    final config = room.of('config').last;
    expect(config['live'], false);
    expect(config['showToys'], true);
    expect(config['toys'], ['Lush 3']);
    expect(room.of('toy').last['toy'], {'name': 'Lush 3'}, reason: 'no more than the name while not live');
  });

  test('going live needs it allowed in the settings; disallowing it ends a session', () async {
    await host.setEnabled(false);
    await host.setLive(true);
    expect(host.live, false);
    await host.setEnabled(true);
    await host.setLive(true);
    expect(host.live, true);
    await host.setEnabled(false);
    expect(host.live, false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(PublicToyHost.enabledKey), false);
  });

  test('switching on needs a public page', () async {
    profile.id = null;
    await host.setLive(true);
    expect(host.live, false);
  });

  test('only the visitor whose turn it is reaches the toy, under the visitors\' cap', () async {
    await host.setCap(12);
    await host.setLive(true);
    await _settle();
    expect(room.of('config').last['live'], true);

    frame(_queue(n: 1));
    frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 9}});
    expect(player.level, 9);
    expect(toy.outputCap, 12);
    expect(host.steering, true);

    frame({'t': 'cmd', 'n': 7, 'cmd': {'t': 'level', 'v': 20}});
    expect(player.level, 9, reason: 'a command from another turn goes nowhere');

    // The turn passes on: the toy stops, the cap comes off.
    frame(_queue(n: 2, ref: 'r2'));
    expect(player.activity, ToyActivity.idle);
    expect(toy.outputCap, isNull);
    expect(host.steering, false);
  });

  test('the toy stops when the visitor goes quiet, or their page closes', () async {
    await host.setLive(true);
    await _settle();
    frame(_queue(n: 1));
    frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 9}});
    await _settle(400);
    frame({'t': 'hb', 'n': 1});
    await _settle(400);
    expect(player.level, 9, reason: 'heartbeats keep it going');
    await _settle(1400);
    expect(player.activity, ToyActivity.idle);

    frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 5}});
    expect(player.level, 5);
    frame(_queue(n: 1, connected: false));
    expect(player.activity, ToyActivity.idle);
  });

  test('paused: nothing reaches the toy, and the room is told', () async {
    await host.setLive(true);
    await _settle();
    frame(_queue(n: 1));
    host.setPaused(true);
    expect(room.of('config').last['paused'], true);
    frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 9}});
    expect(player.activity, ToyActivity.idle);
  });

  test('a visitor\'s metronome is kept within bounds, and silent here', () {
    final c = PublicToyHost.safeMetronome({'bpm': 9000, 'minBpm': 1, 'maxBpm': 5000, 'enableAudio': true, 'waveCount': 99});
    expect(c.bpm, 240);
    expect(c.minBpm, 20);
    expect(c.maxBpm, 240);
    expect(c.waveCount, 10);
    expect(c.enableAudio, false);
    expect(c.enableHaptics, false);
  });

  test('switching off stops the toy and tells the room', () async {
    await host.setLive(true);
    await _settle();
    frame(_queue(n: 1));
    frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 9}});
    await host.setLive(false);
    expect(player.activity, ToyActivity.idle);
    await _settle();
    expect(room.open?.closed, true, reason: 'nothing to show once off and private');
  });

  test('skip and block go to the room by ref', () async {
    await host.setLive(true);
    await _settle();
    frame(_queue(n: 1, waiting: [
      {'ref': 'r9', 'name': 'Bob', 'showName': false, 'partner': false, 'connected': true},
    ]));
    host.skip();
    expect(room.of('skip'), hasLength(1));
    host.block(host.waiting.single);
    expect(room.of('block').single['ref'], 'r9');
  });

  group('chat', () {
    Map<String, dynamic> line(int id, String text, {String? ref = 'r1', String? label = 'Sam', String from = 'visitor'}) =>
        {'id': id, 'at': 0, 'from': from, 'ref': ref, 'label': label, 'to': null, 'toLabel': null, 'text': text};

    test('who may talk goes to the room with the other settings, and is kept', () async {
      await host.setLive(true);
      await _settle();
      await host.setChatWho(PublicChatWho.control);
      expect((room.of('config').last['settings'] as Map)['chatWho'], 'control');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(PublicToyHost.chatWhoKey), 'control');
    });

    test('saying something: to everyone, or privately to one person', () async {
      await host.setLive(true);
      await _settle();
      host.say('  hi all ');
      host.say('just you', to: 'r1');
      expect(room.of('say').map((m) => [m['text'], m['to']]), [
        ['hi all', null],
        ['just you', 'r1'],
      ]);
      await host.setLive(false);
      host.say('nobody hears this');
      expect(room.of('say'), hasLength(2));
    });

    test('the log, new lines, blocked people\'s lines going, and nothing after the session', () async {
      await host.setLive(true);
      await _settle();
      frame({'t': 'chatlog', 'msgs': [line(1, 'one'), line(2, 'hello', from: 'player', ref: null, label: null)]});
      frame({'t': 'chat', 'msg': line(3, 'three', ref: 'r2', label: 'Anonymous 1')});
      expect(host.chat.map((c) => c.text), ['one', 'hello', 'three']);
      expect(host.chat[1].fromPlayer, true);
      frame({'t': 'chatdel', 'ids': [1]});
      expect(host.chat.map((c) => c.text), ['hello', 'three']);
      host.blockRef('r2');
      expect(room.of('block').single['ref'], 'r2');
      await host.setLive(false);
      expect(host.chat, isEmpty);
    });

    test('a visitor\'s message pops up unless the chat is on screen', () async {
      await host.setLive(true);
      await _settle();
      frame({'t': 'chat', 'msg': line(1, 'hey')});
      expect(host.chatPopup?.text, 'hey');
      host.chatShown();
      expect(host.chatPopup, isNull);
      frame({'t': 'chat', 'msg': line(2, 'again')});
      expect(host.chatPopup, isNull);
      host.chatHidden();
      frame({'t': 'chat', 'msg': line(3, 'from you', from: 'player', ref: null, label: null)});
      expect(host.chatPopup, isNull, reason: 'your own words don\'t pop up');
    });

    test('anonymous people carry their number everywhere', () {
      final m = PublicQueueMember.fromJson({'ref': 'r1', 'name': null, 'label': 'Anonymous 2', 'showName': false});
      expect(m.label, 'Anonymous 2');
    });
  });

  group('partners', () {
    final alex = PartnerContact(displayName: 'Alex', pairingCode: 'ALEX01', pairingSecret: 'a' * 32);

    test('with public control on, a partner queues like everyone else', () async {
      await host.setLive(true);
      await _settle();
      frame(_queue(n: 1));
      expect(host.partnerMayControl(alex), false);
      host.partnerJoin(alex, showName: false);
      final join = room.of('pjoin').single;
      expect(join['ref'], PublicToyHost.partnerRef('ALEX01'));
      expect(join['name'], 'Alex');

      frame(_queue(n: 2, ref: PublicToyHost.partnerRef('ALEX01'), name: 'Alex', partner: true));
      expect(host.partnerMayControl(alex), true, reason: 'their turn');
      host.partnerSteering(alex);
      expect(room.of('pinput'), hasLength(1));
    });

    test('allowed to skip the queue: they take over and the visitor waits', () async {
      await host.setPartnerOverride(true);
      await host.setLive(true);
      await _settle();
      frame(_queue(n: 1));
      frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 9}});
      expect(host.partnerMayControl(alex), true);
      host.partnerSteering(alex);
      expect(room.of('hold').last['on'], true);
      expect(host.steering, false, reason: 'the visitor lost the toy');
      frame({'t': 'cmd', 'n': 1, 'cmd': {'t': 'level', 'v': 3}});
      expect(player.level, isNot(3), reason: 'nor do they get it back while the partner has it');
      host.partnerReleased();
      expect(room.of('hold').last['on'], false);
    });

    test('a partner sees the queue as the page shows it', () async {
      await host.setLive(true);
      await _settle();
      frame(_queue(n: 1, name: 'Sam', showName: false, waiting: [
        {'ref': 'r2', 'name': 'Robin', 'showName': true, 'partner': false, 'connected': true},
        {'ref': PublicToyHost.partnerRef('ALEX01'), 'name': 'Alex', 'showName': false, 'partner': true, 'connected': true},
      ]));
      final view = host.partnerView(alex)!;
      expect((view['turn'] as Map)['name'], isNull, reason: 'Sam chose not to show it');
      expect(view['waiting'], [
        {'name': 'Robin', 'label': 'Robin', 'you': false},
        {'name': null, 'label': 'Anonymous', 'you': true},
      ]);
      expect(view['position'], 2);
    });

    test('the partner host asks the public queue before letting a partner in', () async {
      final remote = ToyRemoteHost(player: player, connector: (_) async => _Chan(_Room()));
      remote.publicGate = host;
      final owner = PartnerContact(displayName: 'Alex', pairingCode: 'ALEX01', pairingSecret: 'a' * 32);
      await remote.start(_RemoteCtx([owner]));
      await remote.setAllowed(owner, true);
      await host.setLive(true);
      await _settle();
      frame(_queue(n: 1));

      String seal(Map<String, dynamic> body) => EncryptionHelper.encryptString(jsonEncode(body), owner.pairingSecret, version: 2);
      remote.handleFrame(seal({'t': 'level', 'v': 7}));
      expect(player.level, isNot(7), reason: 'not their turn');
      expect(remote.controller, isNull);

      remote.handleFrame(seal({'t': 'queueJoin', 'showName': true}));
      expect(room.of('pjoin').single['showName'], true);

      frame(_queue(n: 2, ref: PublicToyHost.partnerRef('ALEX01'), name: 'Alex', partner: true));
      remote.handleFrame(seal({'t': 'level', 'v': 7}));
      expect(player.level, 7, reason: 'their turn now');
      expect(remote.controller?.displayName, 'Alex');

      // The turn moves on: the partner stops steering.
      frame(_queue(n: 3, ref: 'r5'));
      expect(remote.controller, isNull);
      expect(player.activity, ToyActivity.idle);
      await remote.stopService();
    });
  });
}

class _RemoteCtx implements ToyRemoteContext {
  _RemoteCtx(this.partners);
  @override
  final List<PartnerContact> partners;
  @override
  String get myCode => 'OWNER1';
  @override
  String get myName => 'Owner';
  @override
  Future<void> sendToyStatus(PartnerContact partner, {required bool online, String? toyName}) async {}
  @override
  String topicFor(String code) => 'topic-for-$code';
}
