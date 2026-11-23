/**
 * Toy control from a player's public page (/p/<id>): a queue of visitors
 * taking turns, run by a room the player's app joins while it is open.
 *
 * The room decides whose turn it is, and nothing else. Commands from the
 * visitor whose turn it is are handed to the player's app, which still has
 * the final word on what the toy does (its strength cap, its pause, stopping
 * when the visitor goes quiet). Commands from anyone else go nowhere.
 *
 * Turns: each visitor has the player's turn length. With "keep control while
 * nobody's waiting", a turn that runs out carries on until someone joins the
 * queue; they then get the controls 30 seconds later. A visitor whose turn it
 * is and who sends nothing for a minute loses it. A visitor whose page closes
 * keeps their place for 30 seconds, in case it was only a reload.
 *
 * The player's paired partners can be in the queue too: the player's app adds
 * and removes them, since they talk to it rather than to this room.
 *
 * Everything lives in one TopicHub instance per profile, named
 * `ptoy:<profileId>`, using the hibernation API: visitors waiting quietly in
 * the queue keep nothing awake.
 */

export const PT_OWNER_TAG = 'ptoy-owner';
export const PT_VISITOR_TAG = 'ptoy-vis';

export const PT_MAX_QUEUE = 50;
export const PT_MAX_VISITORS = 300;
/** How long the controls stay with someone who sends nothing. */
export const PT_IDLE_MS = 60_000;
/** The warning a visitor gets when their overtime ends. */
export const PT_GRACE_MS = 30_000;
/** How long a closed page keeps its place. */
export const PT_GONE_MS = 30_000;
/** How long the player's app may be away before the session ends. */
export const PT_OWNER_GONE_MS = 60_000;
export const PT_MAX_FRAME = 8 * 1024;
export const PT_MAX_PER_SECOND = 25;
export const PT_TURN_MIN = 30;
export const PT_TURN_MAX = 60 * 60;
export const PT_NAME_MAX = 40;
export const PT_TOYS_MAX = 10;

/** What a visitor's controls may send. */
export const PT_COMMANDS = new Set(['level', 'pattern', 'strength', 'stop', 'metronome', 'metronomeUpdate']);

export function publicToyRoomName(profileId: string): string {
  return `ptoy:${profileId}`;
}

export interface PtSettings {
  turnSecs: number;
  keepWhenIdle: boolean;
}

export interface PtMember {
  /** Secret: whoever holds it is this member. Never shown to anyone else. */
  id: string;
  /** Not secret: how the player's app points at someone (skip, block). */
  ref: string;
  /** Who they are, hashed (see visitorOf), for blocking. */
  who: string;
  name: string | null;
  showName: boolean;
  joinedAt: number;
  partner: boolean;
  /** When their page closed, while they keep their place. */
  goneAt: number | null;
}

export interface PtTurn {
  /** Counts up with each turn, so a command can't outlive the turn it was sent in. */
  n: number;
  member: PtMember;
  startedAt: number;
  endsAt: number;
  lastInput: number;
  /** When overtime ends because someone joined. */
  graceEndsAt: number | null;
}

export interface PtState {
  live: boolean;
  settings: PtSettings;
  waiting: PtMember[];
  turn: PtTurn | null;
  turnNo: number;
  /** The player paused, or a partner took over: the turn clock stands still. */
  hold: { by: 'owner' | 'partner' | 'away'; since: number } | null;
  /** Hashed visitors the player blocked, for this session. */
  blocked: string[];
  /** The player's app went away at this time, and has not come back. */
  ownerGoneAt: number | null;
  /** For the profile page, kept between sessions. */
  showToys: boolean;
  toys: string[];
  /** The toy right now, as the player's app last said. */
  toy: Record<string, unknown> | null;
  /** Whether the player's app has ever set this up: no card otherwise. */
  known: boolean;
}

export function emptyState(): PtState {
  return {
    live: false,
    settings: { turnSecs: 5 * 60, keepWhenIdle: true },
    waiting: [],
    turn: null,
    turnNo: 0,
    hold: null,
    blocked: [],
    ownerGoneAt: null,
    showToys: false,
    toys: [],
    toy: null,
    known: false,
  };
}

export function cleanSettings(raw: any, fallback: PtSettings): PtSettings {
  const secs = Number(raw?.turnSecs);
  return {
    turnSecs: Number.isFinite(secs) ? Math.round(Math.min(PT_TURN_MAX, Math.max(PT_TURN_MIN, secs))) : fallback.turnSecs,
    keepWhenIdle: typeof raw?.keepWhenIdle === 'boolean' ? raw.keepWhenIdle : fallback.keepWhenIdle,
  };
}

export function cleanPtName(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const text = raw.replace(/[\u0000-\u001f\u007f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, PT_NAME_MAX).trim();
  return text.length > 0 ? text : null;
}

export function cleanToys(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const t of raw) {
    const name = cleanPtName(t);
    if (name && !out.includes(name)) out.push(name);
    if (out.length >= PT_TOYS_MAX) break;
  }
  return out;
}

function randomId(bytes: number): string {
  const raw = crypto.getRandomValues(new Uint8Array(bytes));
  return btoa(String.fromCharCode(...raw)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

// ---------------------------------------------------------------------------
// The queue itself: plain functions over PtState, so they can be tested
// without a room around them.
// ---------------------------------------------------------------------------

export type JoinResult =
  | { ok: true; member: PtMember }
  | { ok: false; error: 'offline' | 'blocked' | 'full' };

/** Adds someone to the back of the queue - or finds them already in it. */
export function join(
  s: PtState,
  who: string,
  name: string | null,
  showName: boolean,
  now: number,
  opts: { partner?: boolean; ref?: string } = {},
): JoinResult {
  if (!s.live) return { ok: false, error: 'offline' };
  if (s.blocked.includes(who)) return { ok: false, error: 'blocked' };
  const existing = s.turn?.member.who === who ? s.turn.member : s.waiting.find((m) => m.who === who);
  if (existing) {
    existing.name = name;
    existing.showName = showName;
    existing.goneAt = null;
    return { ok: true, member: existing };
  }
  if (s.waiting.length >= PT_MAX_QUEUE) return { ok: false, error: 'full' };
  const member: PtMember = {
    id: randomId(18),
    ref: opts.ref ?? randomId(6),
    who,
    name,
    showName,
    joinedAt: now,
    partner: opts.partner === true,
    goneAt: null,
  };
  s.waiting.push(member);
  return { ok: true, member };
}

export function findMember(s: PtState, pred: (m: PtMember) => boolean): PtMember | null {
  if (s.turn && pred(s.turn.member)) return s.turn.member;
  return s.waiting.find(pred) ?? null;
}

/** Takes someone out, wherever they are. True if they had the controls. */
export function remove(s: PtState, pred: (m: PtMember) => boolean): boolean {
  s.waiting = s.waiting.filter((m) => !pred(m));
  if (s.turn && pred(s.turn.member)) {
    s.turn = null;
    return true;
  }
  return false;
}

export function holdOn(s: PtState, by: 'owner' | 'partner' | 'away', now: number): void {
  if (s.hold) {
    s.hold.by = by;
    return;
  }
  s.hold = { by, since: now };
}

/** The clocks pick up where they stopped. */
export function holdOff(s: PtState, now: number): void {
  if (!s.hold) return;
  const held = Math.max(0, now - s.hold.since);
  s.hold = null;
  if (s.turn) {
    s.turn.endsAt += held;
    s.turn.lastInput += held;
    if (s.turn.graceEndsAt != null) s.turn.graceEndsAt += held;
  }
}

/** Ends the session: everyone out, the player's settings kept. */
export function endSession(s: PtState): void {
  s.live = false;
  s.waiting = [];
  s.turn = null;
  s.hold = null;
  s.blocked = [];
  s.ownerGoneAt = null;
}

/** Hands the controls on to the next in line. */
export function nextTurn(s: PtState, now: number): void {
  s.turn = null;
  while (s.waiting.length > 0) {
    const member = s.waiting.shift()!;
    if (member.goneAt != null) continue;
    s.turnNo += 1;
    s.turn = {
      n: s.turnNo,
      member,
      startedAt: now,
      endsAt: now + s.settings.turnSecs * 1000,
      lastInput: now,
      graceEndsAt: null,
    };
    return;
  }
}

/**
 * When the controls pass from the current turn, as things stand: null while
 * nothing would end it (overtime with nobody waiting).
 */
export function handoverAt(s: PtState): number | null {
  const t = s.turn;
  if (!t) return null;
  const present = s.waiting.filter((m) => m.goneAt == null);
  if (present.length === 0) return s.settings.keepWhenIdle ? null : t.endsAt;
  if (!s.settings.keepWhenIdle) return t.endsAt;
  const first = Math.min(...present.map((m) => m.joinedAt));
  // Someone who was already waiting knew when the turn would end; someone
  // who joined during overtime gives the warning.
  return first <= t.endsAt ? t.endsAt : first + PT_GRACE_MS;
}

/** Moves everything on to [now]. True if anything changed. */
export function advance(s: PtState, now: number): boolean {
  const before = JSON.stringify([s.live, s.turn?.n, s.turn?.graceEndsAt, s.waiting.length, s.hold]);

  if (s.live && s.ownerGoneAt != null && now - s.ownerGoneAt >= PT_OWNER_GONE_MS) endSession(s);
  if (!s.live) {
    s.waiting = [];
    s.turn = null;
  }

  s.waiting = s.waiting.filter((m) => m.goneAt == null || now - m.goneAt < PT_GONE_MS);
  if (s.turn) {
    const m = s.turn.member;
    if (m.goneAt != null && now - m.goneAt >= PT_GONE_MS) s.turn = null;
  }

  if (s.live && !s.hold) {
    if (s.turn) {
      const t = s.turn;
      const at = handoverAt(s);
      const overtime = now >= t.endsAt;
      t.graceEndsAt = overtime && at != null && at > t.endsAt ? at : null;
      if (now - t.lastInput >= PT_IDLE_MS || (at != null && now >= at)) {
        s.turn = null;
      }
    }
    if (!s.turn) nextTurn(s, now);
  }

  const after = JSON.stringify([s.live, s.turn?.n, s.turn?.graceEndsAt, s.waiting.length, s.hold]);
  return before !== after;
}

/** The next moment something may change by itself, for the room's alarm. */
export function nextDeadline(s: PtState, now: number): number | null {
  const times: number[] = [];
  if (s.live && s.ownerGoneAt != null) times.push(s.ownerGoneAt + PT_OWNER_GONE_MS);
  for (const m of s.waiting) if (m.goneAt != null) times.push(m.goneAt + PT_GONE_MS);
  const t = s.turn;
  if (t) {
    if (t.member.goneAt != null) times.push(t.member.goneAt + PT_GONE_MS);
    if (!s.hold) {
      times.push(t.lastInput + PT_IDLE_MS);
      const at = handoverAt(s);
      if (at != null) times.push(at);
      // Overtime starts: the page shows it.
      times.push(t.endsAt);
    }
  }
  // Anything already past has been dealt with by advance().
  const ahead = times.filter((x) => x > now);
  return ahead.length > 0 ? Math.min(...ahead) : null;
}

// ---------------------------------------------------------------------------
// What each side is told
// ---------------------------------------------------------------------------

/** The player's view: everyone's real name, and refs to act on. */
export function ownerView(s: PtState, now: number, connected: (m: PtMember) => boolean) {
  const t = s.turn;
  return {
    t: 'queue',
    live: s.live,
    now,
    settings: s.settings,
    hold: s.hold?.by ?? null,
    turn: t
      ? {
          n: t.n,
          ref: t.member.ref,
          name: t.member.name,
          showName: t.member.showName,
          partner: t.member.partner,
          connected: connected(t.member),
          startedAt: t.startedAt,
          endsAt: t.endsAt,
          graceEndsAt: t.graceEndsAt,
          idleAt: t.lastInput + PT_IDLE_MS,
        }
      : null,
    waiting: s.waiting.map((m) => ({
      ref: m.ref,
      name: m.name,
      showName: m.showName,
      partner: m.partner,
      joinedAt: m.joinedAt,
      connected: connected(m),
    })),
  };
}

/** A name as the queue shows it: only if its owner chose to. */
function shownName(m: PtMember): string | null {
  return m.showName ? m.name : null;
}

/** What the page shows a visitor: names only where people chose to show them. */
export function publicView(s: PtState, now: number, you: string | null) {
  const t = s.turn;
  const mine = (m: PtMember) => you != null && m.id === you;
  const place = s.waiting.findIndex(mine);
  return {
    t: 'queue',
    live: s.live,
    now,
    settings: s.settings,
    hold: s.hold?.by ?? null,
    turn: t
      ? {
          name: shownName(t.member),
          you: mine(t.member),
          startedAt: t.startedAt,
          endsAt: t.endsAt,
          graceEndsAt: t.graceEndsAt,
          idleAt: mine(t.member) ? t.lastInput + PT_IDLE_MS : null,
        }
      : null,
    waiting: s.waiting.map((m) => ({ name: shownName(m), you: mine(m) })),
    you: {
      inQueue: place >= 0 || (t != null && mine(t.member)),
      position: place >= 0 ? place + 1 : null,
      control: t != null && mine(t.member),
      ...(t != null && mine(t.member) ? { turnNo: t.n } : {}),
    },
    toy: s.toy,
  };
}

/** What the profile page's state carries about the toy. */
export function profileToyStatus(s: PtState, ownerOnline: boolean) {
  if (!s.known) return null;
  if (s.live && ownerOnline) {
    return {
      status: 'live' as const,
      toy: typeof s.toy?.name === 'string' ? s.toy.name : null,
      waiting: s.waiting.length,
      busy: s.turn != null,
      settings: s.settings,
      toys: s.showToys ? s.toys : [],
    };
  }
  if (!s.showToys) return { status: 'offline' as const, toys: [] as string[] };
  const connected = ownerOnline && s.toy != null && typeof s.toy.name === 'string';
  return {
    status: connected ? ('connected' as const) : ('offline' as const),
    toy: connected ? (s.toy!.name as string) : null,
    toys: s.toys,
  };
}

// ---------------------------------------------------------------------------
// The room: sockets, storage and the alarm around the queue.
// ---------------------------------------------------------------------------

interface VisitorTag {
  /** Hashed visitor, from the Worker. */
  who: string;
  /** Their member id, once they have joined or rejoined. */
  member: string | null;
  w: number;
  n: number;
}

const STORAGE_KEY = 'ptoy';

/** One per TopicHub instance: holds the state between messages. */
export class PublicToyRoom {
  private readonly ctx: DurableObjectState;
  private state: PtState | null = null;
  private lastSaved = 0;
  private readonly clock: () => number;

  constructor(ctx: DurableObjectState, clock: () => number = Date.now) {
    this.ctx = ctx;
    this.clock = clock;
  }

  static isSocket(ctx: DurableObjectState, ws: WebSocket): boolean {
    const tags = ctx.getTags(ws);
    return tags.includes(PT_OWNER_TAG) || tags.includes(PT_VISITOR_TAG);
  }

  private async load(): Promise<PtState> {
    if (!this.state) {
      const stored = (await this.ctx.storage.get(STORAGE_KEY)) as PtState | undefined;
      this.state = stored ? { ...emptyState(), ...stored } : emptyState();
    }
    return this.state;
  }

  private async save(): Promise<void> {
    if (!this.state) return;
    this.lastSaved = this.clock();
    await this.ctx.storage.put(STORAGE_KEY, this.state);
    const due = nextDeadline(this.state, this.clock());
    if (due != null) {
      await this.ctx.storage.setAlarm(Math.max(due, this.clock() + 50));
    } else {
      await this.ctx.storage.deleteAlarm();
    }
  }

  private owners(except?: WebSocket): WebSocket[] {
    return this.ctx.getWebSockets(PT_OWNER_TAG).filter((ws) => ws !== except);
  }

  private visitors(except?: WebSocket): WebSocket[] {
    return this.ctx.getWebSockets(PT_VISITOR_TAG).filter((ws) => ws !== except);
  }

  private tagOf(ws: WebSocket): VisitorTag {
    return (ws.deserializeAttachment() as VisitorTag | null) ?? { who: '', member: null, w: 0, n: 0 };
  }

  private memberConnected(m: PtMember, except?: WebSocket): boolean {
    if (m.partner) return m.goneAt == null;
    return this.visitors(except).some((ws) => this.tagOf(ws).member === m.id);
  }

  /** Tells everyone how things stand, each their own view. */
  private broadcast(except?: WebSocket): void {
    const s = this.state!;
    const now = this.clock();
    const ownerFrame = JSON.stringify(ownerView(s, now, (m) => this.memberConnected(m, except)));
    for (const ws of this.owners(except)) send(ws, ownerFrame);
    for (const ws of this.visitors(except)) send(ws, JSON.stringify(publicView(s, now, this.tagOf(ws).member)));
  }

  /** Moves the clocks on, then saves and tells everyone if anything changed. */
  private async settle(force: boolean, except?: WebSocket): Promise<void> {
    const s = await this.load();
    const changed = advance(s, this.clock());
    if (changed || force) {
      await this.save();
      this.broadcast(except);
    }
  }

  // ---- Requests from the Worker ------------------------------------------

  async status(): Promise<ReturnType<typeof profileToyStatus>> {
    // Anything due is passed on to everyone, not just moved along here.
    await this.settle(false);
    return profileToyStatus(this.state!, this.owners().length > 0);
  }

  async join(who: string, name: string | null, showName: boolean): Promise<JoinResult> {
    await this.settle(false);
    const s = this.state!;
    if (!s.live || this.owners().length === 0) return { ok: false, error: 'offline' };
    const r = join(s, who, name, showName, this.clock());
    if (r.ok) await this.settle(true);
    return r;
  }

  acceptOwner(): Response {
    const pair = new WebSocketPair();
    for (const old of this.owners()) {
      try {
        old.close(4000, 'replaced');
      } catch {
        // Already gone.
      }
    }
    this.ctx.acceptWebSocket(pair[1], [PT_OWNER_TAG]);
    pair[1].serializeAttachment({ who: 'owner', member: null, w: 0, n: 0 } satisfies VisitorTag);
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  async acceptVisitor(who: string): Promise<Response> {
    if (this.visitors().length >= PT_MAX_VISITORS) {
      return new Response(JSON.stringify({ error: 'room-full' }), { status: 429 });
    }
    const pair = new WebSocketPair();
    this.ctx.acceptWebSocket(pair[1], [PT_VISITOR_TAG]);
    pair[1].serializeAttachment({ who, member: null, w: 0, n: 0 } satisfies VisitorTag);
    await this.settle(false);
    send(pair[1], JSON.stringify(publicView(this.state!, this.clock(), null)));
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  // ---- Socket traffic -----------------------------------------------------

  async message(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    if (typeof raw !== 'string') return;
    if (raw === 'ping') {
      send(ws, 'pong');
      return;
    }
    if (raw.length > PT_MAX_FRAME) return;
    const tag = this.tagOf(ws);
    const now = this.clock();
    if (now - tag.w >= 1000) {
      tag.w = now;
      tag.n = 0;
    }
    if (tag.n >= PT_MAX_PER_SECOND) return;
    tag.n += 1;
    ws.serializeAttachment(tag);

    let body: any;
    try {
      body = JSON.parse(raw);
    } catch {
      return;
    }
    if (!body || typeof body !== 'object') return;

    if (this.ctx.getTags(ws).includes(PT_OWNER_TAG)) {
      await this.fromOwner(body);
    } else {
      await this.fromVisitor(ws, tag, body);
    }
  }

  private async fromOwner(body: any): Promise<void> {
    const s = await this.load();
    const now = this.clock();
    switch (body.t) {
      case 'hello': {
        // The player's app, (re)connected: the session goes on if it was live.
        s.ownerGoneAt = null;
        if (s.hold?.by === 'away') holdOff(s, now);
        await this.settle(true);
        return;
      }
      case 'config': {
        s.known = true;
        s.settings = cleanSettings(body.settings ?? body, s.settings);
        if (typeof body.showToys === 'boolean') s.showToys = body.showToys;
        if ('toys' in body) s.toys = cleanToys(body.toys);
        if (typeof body.live === 'boolean' && body.live !== s.live) {
          if (body.live) {
            s.live = true;
            s.ownerGoneAt = null;
          } else {
            endSession(s);
          }
        }
        if (typeof body.paused === 'boolean') {
          if (body.paused) holdOn(s, 'owner', now);
          else if (s.hold?.by === 'owner') holdOff(s, now);
        }
        await this.settle(true);
        return;
      }
      case 'toy': {
        // The toy's state for the page: passed on as it is, never stored.
        const toy = body.toy && typeof body.toy === 'object' ? body.toy : null;
        const hadToy = (s.toy == null) !== (toy == null);
        s.toy = toy;
        if (hadToy) await this.save();
        const frame = JSON.stringify({ t: 'toy', toy });
        for (const ws of this.visitors()) send(ws, frame);
        return;
      }
      case 'hold': {
        // A partner of the player's has taken over, or let go.
        if (body.on === true) holdOn(s, 'partner', now);
        else if (s.hold?.by === 'partner') holdOff(s, now);
        await this.settle(true);
        return;
      }
      case 'skip':
        if (s.turn) s.turn = null;
        await this.settle(true);
        return;
      case 'block': {
        const m = typeof body.ref === 'string' ? findMember(s, (x) => x.ref === body.ref) : null;
        if (m) {
          if (!m.partner && !s.blocked.includes(m.who)) s.blocked.push(m.who);
          remove(s, (x) => x.ref === m.ref);
          for (const ws of this.visitors()) {
            const tag = this.tagOf(ws);
            if (tag.member === m.id || tag.who === m.who) {
              send(ws, JSON.stringify({ t: 'blocked' }));
              tag.member = null;
              ws.serializeAttachment(tag);
            }
          }
        }
        await this.settle(true);
        return;
      }
      case 'remove': {
        // Out of the queue, without blocking.
        if (typeof body.ref === 'string') remove(s, (x) => x.ref === body.ref);
        await this.settle(true);
        return;
      }
      case 'pjoin': {
        // A partner joining through the player's app.
        const ref = typeof body.ref === 'string' && /^p_[A-Za-z0-9_-]{1,40}$/.test(body.ref) ? body.ref : null;
        if (!ref) return;
        const r = join(s, `partner:${ref}`, cleanPtName(body.name), body.showName === true, now, { partner: true, ref });
        if (r.ok) await this.settle(true);
        return;
      }
      case 'pleave':
        if (typeof body.ref === 'string') remove(s, (x) => x.partner && x.ref === body.ref);
        await this.settle(true);
        return;
      case 'pinput': {
        // The partner whose turn it is did something.
        if (s.turn?.member.partner && s.turn.member.ref === body.ref) s.turn.lastInput = now;
        return;
      }
    }
  }

  private async fromVisitor(ws: WebSocket, tag: VisitorTag, body: any): Promise<void> {
    const s = await this.load();
    const now = this.clock();
    switch (body.t) {
      case 'claim': {
        // A joined visitor's page, after joining or reloading.
        const m = typeof body.member === 'string' ? findMember(s, (x) => x.id === body.member && !x.partner) : null;
        tag.member = m ? m.id : null;
        ws.serializeAttachment(tag);
        if (m) m.goneAt = null;
        await this.settle(true);
        if (!m) send(ws, JSON.stringify(publicView(s, now, null)));
        return;
      }
      case 'leave': {
        if (tag.member) remove(s, (x) => x.id === tag.member);
        tag.member = null;
        ws.serializeAttachment(tag);
        await this.settle(true);
        return;
      }
      case 'hb':
      case 'cmd': {
        const t = s.turn;
        if (!t || !tag.member || t.member.id !== tag.member || !s.live) return;
        if (body.t === 'cmd') {
          const cmd = body.cmd;
          if (!cmd || typeof cmd !== 'object' || !PT_COMMANDS.has(cmd.t) || s.hold) return;
          t.lastInput = now;
          for (const owner of this.owners()) send(owner, JSON.stringify({ t: 'cmd', n: t.n, cmd }));
          // Saved now and then, not on every slider move.
          if (now - this.lastSaved > 5000) await this.save();
        } else {
          for (const owner of this.owners()) send(owner, JSON.stringify({ t: 'hb', n: t.n }));
        }
        return;
      }
    }
  }

  async closed(ws: WebSocket): Promise<void> {
    const s = await this.load();
    const now = this.clock();
    if (this.ctx.getTags(ws).includes(PT_OWNER_TAG)) {
      if (this.owners(ws).length === 0 && s.live) {
        // The app closed - or lost its connection for a moment. The toy stops
        // with it; the queue waits a minute before the session ends.
        s.ownerGoneAt = now;
        holdOn(s, 'away', now);
      }
      await this.settle(true, ws);
      return;
    }
    const tag = this.tagOf(ws);
    if (tag.member && !this.visitors(ws).some((v) => this.tagOf(v).member === tag.member)) {
      const m = findMember(s, (x) => x.id === tag.member);
      if (m) m.goneAt = now;
      await this.settle(true, ws);
    }
  }

  async alarm(): Promise<void> {
    await this.settle(false);
    // Saved either way, which sets the next alarm.
    await this.save();
  }
}

function send(ws: WebSocket, frame: string): void {
  try {
    ws.send(frame);
  } catch {
    // Gone; its close handler deals with it.
  }
}
