import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orders_app/services/public_visitor_service.dart';
import 'package:orders_app/services/toy/public_toy_host.dart';
import 'package:orders_app/services/toy/public_toy_visitor.dart';
import 'package:orders_app/services/worker_socket_service.dart' show HubChannel;

// This app as a visitor to someone's public page: the chat, and joining it
// with a name or with none.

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

class _Service extends PublicVisitorService {
  final joins = <Map<String, Object?>>[];
  @override
  Future<VisitorResponse> joinToyQueue(String publicId, {String? name, required bool showName, bool chatOnly = false}) async {
    joins.add({'name': name, 'showName': showName, 'chatOnly': chatOnly});
    return const VisitorResponse(200, {'member': 'secret'});
  }
}

void main() {
  late _Chan chan;
  late _Service service;
  late PublicToyVisitor visitor;

  void frame(Map<String, dynamic> m) => visitor.handleFrame(jsonEncode(m));
  Map<String, dynamic> queue({String chatWho = 'queue', bool joined = false, bool canSay = false, String? label}) => {
        't': 'queue',
        'live': true,
        'hold': null,
        'settings': {'turnSecs': 60, 'keepWhenIdle': true, 'chatWho': chatWho},
        'turn': null,
        'waiting': [],
        'you': {'joined': joined, 'canSay': canSay, 'label': label, 'inQueue': false, 'position': null, 'control': false},
      };

  setUp(() async {
    chan = _Chan();
    service = _Service();
    visitor = PublicToyVisitor(publicId: 'abc123', visitorService: service, connector: (_) async => chan);
    await visitor.open();
  });

  tearDown(() async {
    await visitor.close();
    visitor.dispose();
  });

  test('anonymous sends no name at all; a chat-only join says so', () async {
    await visitor.join(name: 'Robin', showName: false);
    await visitor.join(name: 'Robin', showName: true, chatOnly: true);
    expect(service.joins, [
      {'name': 'Robin', 'showName': false, 'chatOnly': false},
      {'name': 'Robin', 'showName': true, 'chatOnly': true},
    ]);
    expect(chan.sent.where((m) => m['t'] == 'claim').map((m) => m['member']), ['secret', 'secret']);
  });

  test('the chat: who may talk, what was said, and saying something', () async {
    frame(queue(chatWho: 'everyone'));
    expect(visitor.chatWho, PublicChatWho.everyone);
    expect(visitor.canSay, false);
    frame({
      't': 'chatlog',
      'msgs': [
        {'id': 1, 'at': 0, 'from': 'player', 'label': null, 'you': false, 'private': false, 'text': 'welcome'},
      ],
    });
    frame({'t': 'chat', 'msg': {'id': 2, 'at': 0, 'from': 'visitor', 'label': 'Anonymous 1', 'you': true, 'private': false, 'text': 'hi'}});
    expect(visitor.chat.map((c) => c.text), ['welcome', 'hi']);
    expect(visitor.chat.first.fromPlayer, true);

    frame(queue(chatWho: 'everyone', joined: true, canSay: true, label: 'Anonymous 1'));
    expect(visitor.youLabel, 'Anonymous 1');
    visitor.say('  more  ');
    expect(chan.sent.last, {'t': 'say', 'text': 'more'});
    frame({'t': 'chaterr', 'error': 'slow-down'});
    expect(visitor.chatError, 'A little slower.');

    frame({...queue(), 'live': false});
    expect(visitor.chat, isEmpty, reason: 'nothing kept after the session');
  });

  test('leaving the queue keeps you in the chat; an id from an old session is dropped', () async {
    await visitor.join(name: null, showName: false, chatOnly: true);
    visitor.leave();
    expect(chan.sent.last, {'t': 'leave'});
    frame({'t': 'claimed', 'ok': false});
    await visitor.close();
    expect(chan.sent.where((m) => m['t'] == 'leave'), hasLength(1), reason: 'nothing to leave once forgotten');
  });
}
