/**
 * The toy card on a player's public page (/p/<id>): whether their toy is
 * there, and - while they have opened it to visitors - the queue, joining it,
 * and the controls on your turn. See public_toy.ts for the room behind it.
 *
 * Pieces of publicPage(): markup, styles, and script that runs inside the
 * page's own closure (it uses $, store, adultCheck, siteKey, token, id).
 */

export const TOY_PATTERNS: Array<[string, string]> = [
  ['wave', 'Wave'],
  ['escalate', 'Escalate'],
  ['heartbeat', 'Heartbeat'],
  ['tease', 'Tease'],
  ['staircase', 'Staircase'],
];

export const toyCardCss = `
  .toy-card { margin-top:20px; padding:16px; border:1px solid var(--line); border-radius:16px; text-align:left; }
  .toy-card.live { border-color:var(--add); box-shadow:0 0 0 1px rgba(244,114,182,.25); }
  .toy-head { display:flex; justify-content:space-between; align-items:center; gap:8px; }
  .toy-pill { font-size:12px; font-weight:700; border-radius:999px; padding:3px 10px; background:var(--line); color:var(--muted); white-space:nowrap; }
  .toy-pill.on { background:rgba(52,211,153,.15); color:var(--remove); }
  .toy-pill.live { background:rgba(244,114,182,.15); color:var(--add); }
  .toy-line { font-size:14px; margin-top:8px; }
  .toy-muted { color:var(--muted); font-size:13px; }
  .toy-turn { margin-top:10px; padding:10px 12px; border-radius:12px; background:rgba(255,255,255,.04); font-size:14px; }
  .toy-turn strong { font-variant-numeric:tabular-nums; }
  .toy-queue { list-style:none; margin:8px 0 0; padding:0; counter-reset:q; }
  .toy-queue li { counter-increment:q; padding:5px 0; font-size:14px; border-bottom:1px solid var(--line); display:flex; gap:8px; }
  .toy-queue li:last-child { border-bottom:0; }
  .toy-queue li::before { content:counter(q); color:var(--muted); min-width:18px; font-variant-numeric:tabular-nums; }
  .toy-queue li.you { color:var(--accent); font-weight:700; }
  .toy-join { margin-top:12px; }
  .toy-join label { display:flex; gap:8px; align-items:center; font-size:13px; color:var(--muted); margin:2px 0 10px; }
  .toy-join input[type=checkbox] { width:18px; height:18px; }
  .toy-btns { display:flex; gap:10px; margin-top:10px; }
  .toy-btns button, .toy-join button { padding:12px; }
  .toy-go { background:var(--add); }
  .toy-app { display:block; margin-top:10px; padding:12px; border-radius:14px; border:2px solid var(--accent); color:var(--accent);
             text-align:center; font-weight:700; text-decoration:none; }
  .toy-app small { display:block; font-weight:400; color:var(--muted); font-size:12px; }
  .toy-controls { margin-top:12px; }
  .toy-stop { width:100%; background:#ef4444; color:#fff; letter-spacing:.08em; }
  .toy-row { display:flex; align-items:center; gap:10px; margin-top:12px; font-size:13px; }
  .toy-row input[type=range] { flex:1; accent-color:var(--add); }
  .toy-row .v { min-width:44px; text-align:right; font-variant-numeric:tabular-nums; font-weight:700; }
  .toy-hold { width:100%; margin-top:12px; background:var(--accent); user-select:none; -webkit-user-select:none; touch-action:none; }
  .toy-pats { display:grid; grid-template-columns:repeat(auto-fill, minmax(110px, 1fr)); gap:8px; margin-top:10px; }
  .toy-pats button { padding:10px 6px; background:var(--line); color:var(--text); font-weight:600; font-size:14px; }
  .toy-pats button.on { background:var(--add); color:#0e0f14; }
  .toy-meter { height:8px; border-radius:6px; background:var(--line); overflow:hidden; margin-top:8px; }
  .toy-meter > div { height:100%; width:0; background:var(--add); transition:width .2s; }
  .toy-warn { color:#fbbf24; font-size:13px; margin-top:6px; min-height:0; }
`;

export function toyCardHtml(): string {
  const pats = TOY_PATTERNS.map(([k, label]) => `<button type="button" data-p="${k}">${label}</button>`).join('');
  return `
  <div class="toy-card" id="toySection" hidden>
    <div class="toy-head"><div class="label" style="font-size:11px">Toy</div><span class="toy-pill" id="toyPill">Offline</span></div>
    <div class="toy-line" id="toyLine"></div>
    <div id="toyLive" hidden>
      <div class="toy-turn" id="toyTurn">Connecting…</div>
      <div class="toy-meter"><div id="toyMeter"></div></div>
      <div class="toy-muted" id="toyActivity" style="margin-top:4px"></div>
      <div id="toyControls" class="toy-controls" hidden>
        <button type="button" class="toy-stop" id="toyStop">STOP</button>
        <div class="toy-warn" id="toyWarn"></div>
        <div class="toy-row"><span>Level</span><input type="range" id="toyLevel" min="0" max="20" value="0"><span class="v" id="toyLevelV">0</span></div>
        <button type="button" class="toy-hold" id="toyHold">Hold to buzz</button>
        <div class="toy-row"><span>Strength</span><input type="range" id="toyStrength" min="1" max="20" value="12"><span class="v" id="toyStrengthV">12</span></div>
        <div class="toy-pats" id="toyPats">${pats}</div>
        <div class="toy-muted" style="margin-top:8px">The metronome is in the app.</div>
      </div>
      <div class="label" style="font-size:11px;margin-top:14px">Queue</div>
      <ul class="toy-queue" id="toyQueue"></ul>
      <div class="toy-muted" id="toyQueueEmpty">Nobody waiting.</div>
      <div class="toy-join" id="toyJoin">
        <input id="toyName" class="msg-input" placeholder="Your name (optional)" maxlength="40">
        <label><input type="checkbox" id="toyShowName"> Show my name in the queue</label>
        <button type="button" class="toy-go" id="toyJoinBtn" style="width:100%">Join the queue</button>
      </div>
      <div class="toy-btns" id="toyLeaveRow" hidden><button type="button" class="plain" id="toyLeave" style="background:var(--line);color:var(--text)">Leave the queue</button></div>
      <div class="msg" id="toyMsg" role="status"></div>
      <a class="toy-app" id="toyApp" href="#">Open in the app<small>full controls, including the metronome</small></a>
    </div>
  </div>`;
}

/** Runs inside publicPage's closure. */
export const toyCardScript = `
  // ---- The player's toy -----------------------------------------------------
  const TOY_MEMBER = 'stm-ptoy-member-' + id;
  const toyReasons = {
    offline: 'Their toy just went offline.',
    blocked: "You can't join this queue.",
    full: 'The queue is full right now. Try again in a bit.',
    turnstile: 'Please complete the check first.',
    'slow-down': 'Too many tries just now. Wait a minute, then try again.',
  };
  let toyWs = null, toyWanted = false, toyBackoff = 1000, toyQ = null, toyToy = null, toyHad = false;
  let toyHb = null, toyLevelAt = 0, toyLevelTimer = null, toyPendingLevel = null, toyTitle = document.title, toyFlash = null;
  let toyMember = store.get(TOY_MEMBER, null);

  function toySend(body) { try { if (toyWs && toyWs.readyState === 1) toyWs.send(JSON.stringify(body)); } catch {} }
  function toyCmd(cmd) { toySend({ t: 'cmd', cmd }); }

  function toyConnect() {
    if (toyWs || !toyWanted) return;
    const ws = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + base + '/toy');
    toyWs = ws;
    ws.onopen = () => { toyBackoff = 1000; if (toyMember) toySend({ t: 'claim', member: toyMember }); };
    ws.onmessage = (e) => {
      if (typeof e.data !== 'string' || e.data === 'pong') return;
      let m; try { m = JSON.parse(e.data); } catch { return; }
      if (m.t === 'queue') { toyQ = m; if (m.toy !== undefined) toyToy = m.toy; toyRender(); }
      else if (m.t === 'toy') { toyToy = m.toy; toyRender(); }
      else if (m.t === 'blocked') { toyMember = null; store.set(TOY_MEMBER, null); $('toyMsg').textContent = "You've been taken out of the queue."; }
    };
    ws.onclose = () => {
      toyWs = null;
      if (!toyWanted) return;
      setTimeout(toyConnect, toyBackoff);
      toyBackoff = Math.min(30000, toyBackoff * 2);
    };
  }
  // Answered by the room without waking it.
  setInterval(() => { try { if (toyWs && toyWs.readyState === 1) toyWs.send('ping'); } catch {} }, 25000);

  function toyStatus(t) {
    const sec = $('toySection');
    if (!t) { sec.hidden = true; toyWanted = false; if (toyWs) toyWs.close(); return; }
    sec.hidden = false;
    const live = t.status === 'live';
    sec.classList.toggle('live', live);
    const pill = $('toyPill');
    pill.className = 'toy-pill' + (live ? ' live' : t.status === 'connected' ? ' on' : '');
    pill.textContent = live ? 'Open to you' : t.status === 'connected' ? 'Connected' : 'Offline';
    const who = profile && profile.name ? profile.name : 'They';
    const toys = (t.toys || []).join(' · ');
    $('toyLine').textContent = live
      ? who + (who === 'They' ? ' have' : ' has') + ' opened ' + (t.toy || 'their toy') + ' to visitors. Join the queue to take a turn.'
      : t.status === 'connected' ? (t.toy || 'Toy') + ' is connected.' + (toys && toys !== t.toy ? ' Toys: ' + toys : '')
      : toys ? 'Toys: ' + toys : '';
    $('toyLine').hidden = !$('toyLine').textContent;
    $('toyLive').hidden = !live;
    toyWanted = live;
    if (live) toyConnect(); else if (toyWs) toyWs.close();
  }

  const mmss = (ms) => { const s = Math.max(0, Math.ceil(ms / 1000)); return Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0'); };

  function toyRender() {
    const q = toyQ;
    if (!q) return;
    const nowMs = Date.now() + offset;
    const you = q.you || {};
    const turn = q.turn;
    let text;
    if (!q.live) text = 'Their toy isn\\'t open right now.';
    else if (q.hold === 'owner') text = 'Paused by ' + ((profile && profile.name) || 'them') + '.';
    else if (q.hold === 'partner') text = 'Their partner has taken over for now. The turn clock has stopped.';
    else if (q.hold === 'away') text = 'Reconnecting to their app…';
    else if (!turn) text = 'Nobody in control. Join the queue to take a turn.';
    else {
      const name = turn.you ? 'You are' : (turn.name || 'Anonymous') + ' is';
      const grace = turn.graceEndsAt;
      const left = turn.endsAt - nowMs;
      text = name + ' in control · ' + (grace ? 'hands over in ' + mmss(grace - nowMs)
        : left > 0 ? mmss(left) + ' left' : 'until someone joins');
    }
    $('toyTurn').textContent = text;

    const items = (q.waiting || []).map((m) => {
      const li = document.createElement('li');
      li.textContent = m.you ? 'You' + (m.name ? ' (' + m.name + ')' : '') : (m.name || 'Anonymous');
      if (m.you) li.className = 'you';
      return li;
    });
    $('toyQueue').replaceChildren(...items);
    $('toyQueueEmpty').hidden = items.length > 0;

    const inQueue = !!you.inQueue;
    $('toyJoin').hidden = inQueue || !q.live;
    $('toyLeaveRow').hidden = !inQueue;
    $('toyJoinBtn').disabled = !!siteKey && !token;
    $('toyJoinBtn').textContent = siteKey && !token ? 'Complete the check above to join' : 'Join the queue';
    if (inQueue && !you.control && you.position) $('toyMsg').textContent = "You're number " + you.position + ' in the queue. Keep this page open.';

    const mine = !!you.control && !q.hold;
    $('toyControls').hidden = !mine;
    if (mine && !toyHad) toyYourTurn();
    if (!mine && toyHad) toyTurnOver();
    toyHad = mine;
    if (mine) {
      const idle = turn && turn.idleAt ? turn.idleAt - nowMs : null;
      $('toyWarn').textContent = turn && turn.graceEndsAt ? 'Someone joined: your turn ends in ' + mmss(turn.graceEndsAt - nowMs) + '.'
        : idle != null && idle < 20000 ? 'Do something, or your turn passes on in ' + mmss(idle) + '.' : '';
      $('toyMsg').textContent = "It's your turn.";
    }
    const cap = toyToy && toyToy.cap ? toyToy.cap : 20;
    $('toyLevel').max = String(cap);
    $('toyStrength').max = String(cap);
    const speed = toyToy && typeof toyToy.speed === 'number' ? toyToy.speed : 0;
    $('toyMeter').style.width = Math.round(Math.min(1, speed / 20) * 100) + '%';
    const act = toyToy && toyToy.activity;
    $('toyActivity').textContent = !toyToy ? 'Toy not connected right now.'
      : act === 'level' ? 'Holding at ' + toyToy.level + '/20'
      : act === 'pattern' ? 'Playing ' + (toyToy.pattern || 'a pattern')
      : act === 'metronome' ? 'Metronome' + (toyToy.bpm ? ' · ' + toyToy.bpm + ' BPM' : '') : 'Still';
    document.querySelectorAll('#toyPats button').forEach((b) => b.classList.toggle('on', act === 'pattern' && toyToy.pattern === b.dataset.p));
  }

  function toyChime() {
    try {
      const ctx = new (window.AudioContext || window.webkitAudioContext)();
      [0, 0.18].forEach((d, i) => {
        const o = ctx.createOscillator(), g = ctx.createGain();
        o.frequency.value = i ? 1046 : 784;
        g.gain.setValueAtTime(0.0001, ctx.currentTime + d);
        g.gain.exponentialRampToValueAtTime(0.25, ctx.currentTime + d + 0.02);
        g.gain.exponentialRampToValueAtTime(0.0001, ctx.currentTime + d + 0.35);
        o.connect(g).connect(ctx.destination);
        o.start(ctx.currentTime + d);
        o.stop(ctx.currentTime + d + 0.4);
      });
    } catch {}
  }

  function toyYourTurn() {
    toyChime();
    if (toyFlash) clearInterval(toyFlash);
    let on = false;
    toyFlash = setInterval(() => { on = !on; document.title = on ? '\\u{1F514} Your turn!' : toyTitle; }, 900);
    const stopFlash = () => { if (toyFlash) clearInterval(toyFlash); toyFlash = null; document.title = toyTitle; };
    window.addEventListener('focus', stopFlash, { once: true });
    window.addEventListener('pointerdown', stopFlash, { once: true });
    if (toyHb) clearInterval(toyHb);
    toyHb = setInterval(() => toySend({ t: 'hb' }), 2000);
  }

  function toyTurnOver() {
    if (toyHb) clearInterval(toyHb);
    toyHb = null;
    if (toyFlash) clearInterval(toyFlash);
    toyFlash = null;
    document.title = toyTitle;
    $('toyLevel').value = '0';
    $('toyLevelV').textContent = '0';
    $('toyMsg').textContent = toyQ && toyQ.you && toyQ.you.inQueue ? '' : 'Your turn is over. Thanks!';
  }

  function toyLevel(v) {
    toyPendingLevel = v;
    $('toyLevelV').textContent = String(v);
    const now = Date.now();
    const flush = () => { toyLevelTimer = null; if (toyPendingLevel == null) return; toyLevelAt = Date.now(); toyCmd({ t: 'level', v: toyPendingLevel }); toyPendingLevel = null; };
    if (now - toyLevelAt >= 100) flush();
    else if (!toyLevelTimer) toyLevelTimer = setTimeout(flush, 100 - (now - toyLevelAt));
  }

  $('toyLevel').oninput = (e) => toyLevel(Number(e.target.value));
  $('toyStrength').oninput = (e) => {
    $('toyStrengthV').textContent = e.target.value;
    if (toyToy && toyToy.activity === 'pattern') toyCmd({ t: 'strength', v: Number(e.target.value) });
  };
  $('toyStop').onclick = () => { $('toyLevel').value = '0'; $('toyLevelV').textContent = '0'; toyPendingLevel = null; toyCmd({ t: 'stop' }); };
  let toyHolding = false;
  const holdOn = (e) => { e.preventDefault(); toyHolding = true; toyCmd({ t: 'level', v: Number($('toyStrength').value) }); };
  const holdOff = () => { if (!toyHolding) return; toyHolding = false; toyCmd({ t: 'level', v: 0 }); };
  $('toyHold').addEventListener('pointerdown', holdOn);
  ['pointerup', 'pointerleave', 'pointercancel'].forEach((ev) => $('toyHold').addEventListener(ev, holdOff));
  document.querySelectorAll('#toyPats button').forEach((b) => {
    b.onclick = () => toyCmd({ t: 'pattern', p: b.dataset.p, v: Number($('toyStrength').value) });
  });

  $('toyName').value = store.get('stm-ptoy-name', '') || (typeof visitorNick === 'string' ? visitorNick : '');
  $('toyShowName').checked = store.get('stm-ptoy-show', false);
  $('toyJoinBtn').onclick = async () => {
    if (!(await adultCheck())) return;
    $('toyJoinBtn').disabled = true;
    $('toyMsg').textContent = '';
    const name = $('toyName').value.trim();
    const showName = $('toyShowName').checked;
    store.set('stm-ptoy-name', name);
    store.set('stm-ptoy-show', showName);
    try {
      const r = await fetch(base + '/toy-join', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ name, showName, turnstileToken: token }),
      });
      const body = await r.json().catch(() => ({}));
      if (r.ok && body.member) {
        toyMember = body.member;
        store.set(TOY_MEMBER, toyMember);
        toySend({ t: 'claim', member: toyMember });
      } else {
        $('toyMsg').textContent = toyReasons[body.error] || "Couldn't join the queue. Try again.";
      }
    } catch { $('toyMsg').textContent = "Couldn't join the queue. Check your connection."; }
    if (siteKey && window.turnstile) { token = null; window.turnstile.reset('#cf'); }
    toyRender();
  };
  $('toyLeave').onclick = () => {
    toySend({ t: 'leave' });
    toyMember = null;
    store.set(TOY_MEMBER, null);
    $('toyMsg').textContent = '';
  };

  const toyLink = 'subtaskmanager://p/' + id + '/toy';
  $('toyApp').href = toyLink;
  $('toyApp').onclick = (e) => {
    e.preventDefault();
    let left = false;
    const away = () => { left = true; };
    window.addEventListener('blur', away, { once: true });
    document.addEventListener('visibilitychange', away, { once: true });
    location.href = toyLink;
    setTimeout(() => { if (!left && !document.hidden) location.href = 'https://www.subtaskmanager.com/?from=open-in-app#downloads'; }, 1500);
  };
  setInterval(() => { if (toyQ && toyQ.turn) toyRender(); }, 1000);
`;
