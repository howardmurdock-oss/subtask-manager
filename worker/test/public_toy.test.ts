// Toy control from a public profile page: the queue, turns, and the room.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  PT_GONE_MS,
  PT_GRACE_MS,
  PT_IDLE_MS,
  PT_OWNER_GONE_MS,
  PT_OWNER_TAG,
  PT_VISITOR_TAG,
  PublicToyRoom,
  advance,
  emptyState,
  holdOff,
  holdOn,
  join,
  nextDeadline,
  profileToyStatus,
  publicView,
  type PtState,
} from '../src/public_toy.ts';

const SEC = 1000;

function live(turnSecs = 60, keepWhenIdle = true): PtState {
  const s = emptyState();
  s.live = true;
  s.known = true;
  s.settings = { turnSecs, keepWhenIdle, chatWho: 'queue' };
  return s;
}

function add(s: PtState, who: string, now: number, name: string | null = who, showName = false) {
  const r = join(s, who, name, showName, now);
  assert.ok(r.ok);
  return r.member;
}

test('the first to join gets the controls; the rest wait in order', () => {
  const s = live();
  const a = add(s, 'a', 0);
  const b = add(s, 'b', 1);
  const c = add(s, 'c', 2);
  advance(s, 3);
  assert.equal(s.turn?.member.id, a.id);
  assert.deepEqual(s.waiting.map((m) => m.id), [b.id, c.id]);
  assert.equal(s.turn?.endsAt, 3 + 60 * SEC);
});

test('joining twice keeps your place', () => {
  const s = live();
  add(s, 'a', 0);
  const b = add(s, 'b', 1);
  add(s, 'c', 2);
  const again = add(s, 'b', 3, 'new name', true);
  assert.equal(again.id, b.id);
  assert.equal(s.waiting.length, 3);
  assert.equal(again.name, 'new name');
});

test('a turn ends on time when someone is waiting', () => {
  const s = live(60);
  const a = add(s, 'a', 0);
  const b = add(s, 'b', 0);
  advance(s, 0);
  s.turn!.lastInput = 59 * SEC;
  advance(s, 59 * SEC);
  assert.equal(s.turn?.member.id, a.id);
  advance(s, 60 * SEC);
  assert.equal(s.turn?.member.id, b.id);
});

test('with nobody waiting, an expired turn carries on; a newcomer gets it 30 seconds later', () => {
  const s = live(60, true);
  const a = add(s, 'a', 0);
  advance(s, 0);
  for (let t = 10; t <= 300; t += 10) {
    s.turn!.lastInput = t * SEC;
    advance(s, t * SEC);
  }
  assert.equal(s.turn?.member.id, a.id, 'overtime');
  assert.equal(nextDeadline(s, 300 * SEC), 300 * SEC + PT_IDLE_MS, 'only idling would end it');

  const b = add(s, 'b', 301 * SEC);
  advance(s, 301 * SEC);
  assert.equal(s.turn?.graceEndsAt, 301 * SEC + PT_GRACE_MS, 'the warning shows');
  assert.equal(publicView(s, 301 * SEC, a.id).turn?.graceEndsAt, 301 * SEC + PT_GRACE_MS);
  s.turn!.lastInput = 330 * SEC;
  advance(s, 330 * SEC);
  assert.equal(s.turn?.member.id, a.id);
  advance(s, 301 * SEC + PT_GRACE_MS);
  assert.equal(s.turn?.member.id, b.id);
  assert.equal(s.turn?.graceEndsAt, null);
});

test('without "keep control", a turn ends on time even with nobody waiting', () => {
  const s = live(60, false);
  add(s, 'a', 0);
  advance(s, 0);
  s.turn!.lastInput = 59 * SEC;
  advance(s, 60 * SEC);
  assert.equal(s.turn, null);
});

test('a minute without input loses the turn', () => {
  const s = live(600);
  add(s, 'a', 0);
  const b = add(s, 'b', 0);
  advance(s, 0);
  advance(s, PT_IDLE_MS - 1);
  assert.notEqual(s.turn?.member.id, b.id);
  advance(s, PT_IDLE_MS);
  assert.equal(s.turn?.member.id, b.id);
});

test('a closed page keeps its place for 30 seconds', () => {
  const s = live(600);
  add(s, 'a', 0);
  const b = add(s, 'b', 0);
  const c = add(s, 'c', 0);
  advance(s, 0);
  b.goneAt = 1 * SEC;
  advance(s, 1 * SEC + PT_GONE_MS - 1);
  assert.equal(s.waiting.length, 2);
  b.goneAt = null; // came back
  advance(s, 1 * SEC + PT_GONE_MS);
  assert.deepEqual(s.waiting.map((m) => m.id), [b.id, c.id]);
  b.goneAt = 40 * SEC;
  s.turn!.lastInput = 60 * SEC;
  advance(s, 40 * SEC + PT_GONE_MS);
  assert.deepEqual(s.waiting.map((m) => m.id), [c.id]);
});

test('a pause stops the clocks; they pick up where they were', () => {
  const s = live(60);
  add(s, 'a', 0);
  add(s, 'b', 0);
  advance(s, 0);
  holdOn(s, 'owner', 30 * SEC);
  advance(s, 500 * SEC);
  assert.equal(s.turn?.member.who, 'a', 'nothing moves while held');
  holdOff(s, 500 * SEC);
  assert.equal(s.turn?.endsAt, 60 * SEC + 470 * SEC);
  s.turn!.lastInput = 520 * SEC;
  advance(s, 529 * SEC);
  assert.equal(s.turn?.member.who, 'a');
  advance(s, 530 * SEC);
  assert.equal(s.turn?.member.who, 'b');
});

test('blocked visitors cannot join; an offline session takes nobody', () => {
  const s = live();
  s.blocked.push('bad');
  assert.deepEqual(join(s, 'bad', null, false, 0), { ok: false, error: 'blocked' });
  s.live = false;
  assert.deepEqual(join(s, 'a', null, false, 0), { ok: false, error: 'offline' });
});

test('the queue shows names only where people chose to', () => {
  const s = live();
  const a = add(s, 'a', 0, 'Alice', true);
  const b = add(s, 'b', 0, 'Bob', false);
  add(s, 'c', 0, null, true);
  advance(s, 0);
  const view = publicView(s, 0, b.id);
  assert.equal(view.turn?.name, 'Alice');
  assert.deepEqual(view.waiting, [
    { name: null, label: 'Anonymous 1', you: true },
    { name: null, label: 'Anonymous 2', you: false },
  ]);
  assert.deepEqual(view.you, { joined: true, label: 'Anonymous 1', canSay: true, inQueue: true, position: 1, control: false });
  assert.ok(!JSON.stringify(view).includes(a.id), 'nobody learns another member\'s id');
  assert.ok(!JSON.stringify(view).includes('Bob'), 'an anonymous name never leaves the room');
  assert.equal(publicView(s, 0, a.id).you.control, true);
});

test('the profile card: live, connected, offline - and nothing if never set up', () => {
  const s = emptyState();
  assert.equal(profileToyStatus(s, true), null);
  s.known = true;
  s.toys = ['Lush 3', 'Edge 2'];
  s.toy = { name: 'Lush 3' };
  assert.deepEqual(profileToyStatus(s, true), { status: 'offline', toys: [] }, 'private: just offline');
  s.showToys = true;
  assert.deepEqual(profileToyStatus(s, true), { status: 'connected', toy: 'Lush 3', toys: ['Lush 3', 'Edge 2'] });
  assert.deepEqual(profileToyStatus(s, false), { status: 'offline', toy: null, toys: ['Lush 3', 'Edge 2'] });
  s.live = true;
  assert.equal(profileToyStatus(s, true)?.status, 'live');
  assert.equal(profileToyStatus(s, false)?.status, 'offline', 'live only with the app there');
});

test('the session ends a minute after the player\'s app goes away', () => {
  const s = live();
  add(s, 'a', 0);
  advance(s, 0);
  s.ownerGoneAt = 10 * SEC;
  holdOn(s, 'away', 10 * SEC);
  advance(s, 10 * SEC + PT_OWNER_GONE_MS - 1);
  assert.equal(s.live, true);
  advance(s, 10 * SEC + PT_OWNER_GONE_MS);
  assert.equal(s.live, false);
  assert.equal(s.turn, null);
});

// ---------------------------------------------------------------------------
// The room, with stand-ins for the hibernation API and storage.
// ---------------------------------------------------------------------------

class FakeSocket {
  sent: string[] = [];
  closed: number | null = null;
  attachment: unknown = null;
  tags: string[] = [];
  send(m: string) {
    if (this.closed !== null) throw new Error('closed');
    this.sent.push(m);
  }
  close(code: number) {
    this.closed = code;
  }
  serializeAttachment(v: unknown) {
    this.attachment = structuredClone(v);
  }
  deserializeAttachment() {
    return structuredClone(this.attachment);
  }
  last(type?: string) {
    const frames = this.sent.filter((f) => f.startsWith('{')).map((f) => JSON.parse(f));
    return type ? frames.filter((f) => f.t === type).at(-1) : frames.at(-1);
  }
}

function fakeRoom() {
  let now = 1_000_000;
  const sockets: FakeSocket[] = [];
  const store = new Map<string, unknown>();
  let alarm: number | null = null;
  const ctx = {
    acceptWebSocket(ws: FakeSocket, tags: string[]) {
      ws.tags.push(...tags);
      sockets.push(ws);
    },
    getWebSockets(tag?: string) {
      return sockets.filter((s) => s.closed === null && (!tag || s.tags.includes(tag)));
    },
    getTags(ws: FakeSocket) {
      return ws.tags;
    },
    storage: {
      async get(k: string) {
        return structuredClone(store.get(k));
      },
      async put(k: string, v: unknown) {
        store.set(k, structuredClone(v));
      },
      async setAlarm(t: number) {
        alarm = t;
      },
      async deleteAlarm() {
        alarm = null;
      },
    },
  };
  const g = globalThis as any;
  g.WebSocketPair = class {
    0 = new FakeSocket();
    1 = new FakeSocket();
  };
  const RealResponse = g.Response;
  g.Response = class extends RealResponse {
    constructor(body: any, init: any) {
      super(body, init?.status === 101 ? { status: 200 } : init);
    }
  };
  const room = new PublicToyRoom(ctx as unknown as DurableObjectState, () => now);
  const ws = (s: FakeSocket) => s as unknown as WebSocket;
  return {
    room,
    store,
    tick: (ms: number) => (now += ms),
    get now() {
      return now;
    },
    get alarm() {
      return alarm;
    },
    owner() {
      room.acceptOwner();
      return sockets[sockets.length - 1];
    },
    async visitor(who: string) {
      await room.acceptVisitor(who);
      return sockets[sockets.length - 1];
    },
    say: (s: FakeSocket, body: unknown) => room.message(ws(s), JSON.stringify(body)),
    close: async (s: FakeSocket) => {
      s.closed = 1000;
      await room.closed(ws(s));
    },
  };
}

test('room: a session from switching on to a visitor steering the toy', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true, settings: { turnSecs: 120, keepWhenIdle: true }, showToys: true, toys: ['Lush 3'] });
  assert.equal((await r.room.status())?.status, 'live');

  const page = await r.visitor('v1');
  assert.equal(page.last('queue').live, true);
  const joined = await r.room.join('v1', 'Sam', false);
  assert.ok(joined.ok);
  await r.say(page, { t: 'claim', member: joined.id });
  assert.equal(page.last('queue').you.control, true);

  const ownerView = owner.last('queue');
  assert.equal(ownerView.turn.name, null, 'anonymous to everyone, the player too');
  assert.equal(ownerView.turn.label, 'Anonymous 1');
  assert.ok(!JSON.stringify(r.store.get('ptoy')).includes('Sam'), 'the name was never kept');
  assert.equal(ownerView.turn.connected, true);

  owner.sent = [];
  await r.say(page, { t: 'cmd', cmd: { t: 'level', v: 9 } });
  assert.deepEqual(owner.last(), { t: 'cmd', n: ownerView.turn.n, cmd: { t: 'level', v: 9 } });
  await r.say(page, { t: 'cmd', cmd: { t: 'selfdestruct' } });
  assert.equal(owner.sent.length, 1, 'only toy commands pass');
});

test('room: someone waiting cannot steer, and a paused session passes nothing', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true });
  const first = await r.visitor('v1');
  const second = await r.visitor('v2');
  const a = await r.room.join('v1', null, false);
  const b = await r.room.join('v2', null, false);
  assert.ok(a.ok && b.ok);
  await r.say(first, { t: 'claim', member: a.id });
  await r.say(second, { t: 'claim', member: b.id });
  assert.equal(second.last('queue').you.position, 1);

  owner.sent = [];
  await r.say(second, { t: 'cmd', cmd: { t: 'level', v: 20 } });
  assert.equal(owner.sent.length, 0);

  await r.say(owner, { t: 'config', paused: true });
  owner.sent = [];
  await r.say(first, { t: 'cmd', cmd: { t: 'level', v: 20 } });
  assert.equal(owner.sent.length, 0);
  assert.equal(first.last('queue').hold, 'owner');
});

test('room: skip and block from the player', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true });
  const page = await r.visitor('troll');
  const a = await r.room.join('troll', 'x', true);
  const b = await r.room.join('v2', 'y', true);
  assert.ok(a.ok && b.ok);
  await r.say(page, { t: 'claim', member: a.id });

  await r.say(owner, { t: 'block', ref: owner.last('queue').turn.ref });
  assert.equal(page.last()?.t === 'blocked' || page.sent.some((f) => f.includes('"blocked"')), true);
  assert.equal(owner.last('queue').turn.name, 'y');
  assert.deepEqual(await r.room.join('troll', 'x', true), { ok: false, error: 'blocked' });

  await r.say(owner, { t: 'skip' });
  assert.equal(owner.last('queue').turn, null);
});

test('room: the app going away holds things, and coming back carries on', async () => {
  const r = fakeRoom();
  let owner = r.owner();
  await r.say(owner, { t: 'config', live: true });
  const page = await r.visitor('v1');
  const a = await r.room.join('v1', null, false);
  assert.ok(a.ok);
  await r.say(page, { t: 'claim', member: a.id });

  await r.close(owner);
  assert.equal(page.last('queue').hold, 'away');
  r.tick(20 * SEC);
  owner = r.owner();
  await r.say(owner, { t: 'hello' });
  assert.equal(page.last('queue').hold, null);
  assert.equal(page.last('queue').you.control, true);

  await r.close(owner);
  r.tick(PT_OWNER_GONE_MS);
  await r.room.alarm();
  assert.equal(page.last('queue').live, false, 'gone for a minute: the session is over');
});

test('room: partners join through the player\'s app', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true });
  await r.say(owner, { t: 'pjoin', ref: 'p_abc', name: 'Partner', showName: false });
  const view = owner.last('queue');
  assert.equal(view.turn.partner, true);
  assert.equal(view.turn.ref, 'p_abc');
  await r.say(owner, { t: 'pleave', ref: 'p_abc' });
  assert.equal(owner.last('queue').turn, null);
});

test('room: an idle turn passes on by the alarm', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true, settings: { turnSecs: 600 } });
  const a = await r.room.join('v1', 'a', true);
  const b = await r.room.join('v2', 'b', true);
  assert.ok(a.ok && b.ok);
  assert.equal(r.alarm, r.now + PT_IDLE_MS);
  r.tick(PT_IDLE_MS);
  await r.room.alarm();
  assert.equal(owner.last('queue').turn.name, 'b');
});

test('room: a reload keeps your turn', async () => {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true });
  let page = await r.visitor('v1');
  const a = await r.room.join('v1', null, false);
  assert.ok(a.ok);
  await r.say(page, { t: 'claim', member: a.id });
  await r.close(page);
  assert.equal(owner.last('queue').turn.connected, false, 'the player\'s app stops the toy');
  r.tick(3 * SEC);
  page = await r.visitor('v1');
  await r.say(page, { t: 'claim', member: a.id });
  assert.equal(page.last('queue').you.control, true);
  assert.equal(owner.last('queue').turn.connected, true);
});

test('socket tags', () => {
  assert.notEqual(PT_OWNER_TAG, PT_VISITOR_TAG);
});

// ---- Chat ------------------------------------------------------------------

async function chatRoom(chatWho: string) {
  const r = fakeRoom();
  const owner = r.owner();
  await r.say(owner, { t: 'config', live: true, settings: { turnSecs: 60, chatWho } });
  return { r, owner };
}

const chats = (s: { sent: string[] }) =>
  s.sent.map((f) => JSON.parse(f)).filter((m: any) => m.t === 'chat').map((m: any) => m.msg);

test('chat: everyone on the page reads it; who may talk follows the setting', async () => {
  const { r, owner } = await chatRoom('queue');
  const watcher = await r.visitor('w');
  const inLine = await r.visitor('q');
  const q = await r.room.join('q', 'Quinn', true);
  assert.ok(q.ok);
  await r.say(inLine, { t: 'claim', member: q.id });
  assert.equal(inLine.last('queue').you.canSay, true);
  assert.equal(watcher.last('queue').you.canSay, false);

  await r.say(inLine, { t: 'say', text: '  hello\nthere  ' });
  assert.deepEqual(
    chats(watcher).map((m: any) => [m.label, m.text, m.you]),
    [['Quinn', 'hello there', false]],
  );
  assert.equal(chats(inLine)[0].you, true);
  assert.equal(chats(owner)[0].ref, owner.last('queue').turn.ref);

  // Watching only: nothing said.
  const w = await r.room.join('w', null, false, true);
  assert.ok(w.ok);
  await r.say(watcher, { t: 'claim', member: w.id });
  await r.say(watcher, { t: 'say', text: 'me too' });
  assert.equal(watcher.last()?.t, 'chaterr');
  assert.equal(chats(owner).length, 1);

  // Open to everyone: now they can.
  await r.say(owner, { t: 'config', settings: { chatWho: 'everyone' } });
  assert.equal(watcher.last('queue').you.canSay, true);
  await r.say(watcher, { t: 'say', text: 'me too' });
  assert.equal(chats(owner)[1].label, 'Anonymous 1');

  // Only the one in control.
  const q2 = await r.room.join('q2', 'Second', true);
  assert.ok(q2.ok);
  const second = await r.visitor('q2');
  await r.say(second, { t: 'claim', member: q2.id });
  await r.say(owner, { t: 'config', settings: { chatWho: 'control' } });
  assert.equal(inLine.last('queue').you.canSay, true);
  assert.equal(second.last('queue').you.canSay, false);

  await r.say(owner, { t: 'config', settings: { chatWho: 'off' } });
  assert.equal(inLine.last('queue').you.canSay, false);
});

test('chat: a private reply reaches only that person; the player speaks to all otherwise', async () => {
  const { r, owner } = await chatRoom('queue');
  const a = await r.visitor('a');
  const b = await r.visitor('b');
  const ja = await r.room.join('a', 'Ann', true);
  const jb = await r.room.join('b', null, false);
  assert.ok(ja.ok && jb.ok);
  await r.say(a, { t: 'claim', member: ja.id });
  await r.say(b, { t: 'claim', member: jb.id });
  const annRef = owner.last('queue').turn.ref;

  await r.say(owner, { t: 'say', text: 'welcome all' });
  await r.say(owner, { t: 'say', text: 'just for you', to: annRef });
  assert.deepEqual(chats(a).map((m: any) => [m.from, m.text, m.private]), [
    ['player', 'welcome all', false],
    ['player', 'just for you', true],
  ]);
  assert.deepEqual(chats(b).map((m: any) => m.text), ['welcome all']);
  assert.equal(chats(owner)[1].toLabel, 'Ann');

  // Arriving later: the log, without other people's private replies.
  const late = await r.visitor('late');
  const log = late.sent.map((f) => JSON.parse(f)).find((m: any) => m.t === 'chatlog');
  assert.deepEqual(log.msgs.map((m: any) => m.text), ['welcome all']);
  const again = await r.visitor('a');
  await r.say(again, { t: 'claim', member: ja.id });
  const mine = again.sent.map((f) => JSON.parse(f)).filter((m: any) => m.t === 'chatlog').pop();
  assert.deepEqual(mine.msgs.map((m: any) => m.text), ['welcome all', 'just for you']);
});

test('chat: too fast is refused; blocking takes what they said with them; the session end clears it', async () => {
  const { r, owner } = await chatRoom('everyone');
  const page = await r.visitor('t');
  const j = await r.room.join('t', 'Troll', true, true);
  assert.ok(j.ok);
  await r.say(page, { t: 'claim', member: j.id });
  await r.say(page, { t: 'say', text: 'one' });
  await r.say(page, { t: 'say', text: 'two' });
  assert.equal(page.last()?.t, 'chaterr');
  assert.equal(chats(owner).length, 1);

  const ref = chats(owner)[0].ref;
  await r.say(owner, { t: 'block', ref });
  assert.ok(owner.sent.some((f) => f.includes('"chatdel"')));
  assert.deepEqual(await r.room.join('t', 'Troll', true, true), { ok: false, error: 'blocked' });

  await r.say(owner, { t: 'say', text: 'bye all' });
  await r.say(owner, { t: 'config', live: false });
  await r.say(owner, { t: 'config', live: true });
  const late = await r.visitor('n');
  const log = late.sent.map((f) => JSON.parse(f)).find((m: any) => m.t === 'chatlog');
  assert.deepEqual(log.msgs, [], 'nothing kept after the session');
});
