import { toyCardCss, toyCardHtml, toyCardScript } from './public_toy_page.ts';
/**
 * The page behind a public timer link: what a stranger sees and votes on.
 *
 * Served by the Worker rather than the website, which is deployed from the
 * public repository on every release. Self-contained - no scripts or styles
 * from anywhere else, except Cloudflare Turnstile's once it is configured -
 * and kept out of search results.
 */

const escapeHtml = (s: string) =>
  s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);

/**
 * Tags that Discord, Slack, iMessage, X and the rest read to draw a preview
 * card when the link is pasted. Without them a pasted link was a bare URL.
 */
export function previewTags(p: { url: string; title: string; description: string; image: string; tone: string }): string {
  const e = (s: string) => escapeHtml(s);
  return `<meta name="description" content="${e(p.description)}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="(sub)Task Manager">
<meta property="og:url" content="${e(p.url)}">
<meta property="og:title" content="${e(p.title)}">
<meta property="og:description" content="${e(p.description)}">
<meta property="og:image" content="${e(p.image)}">
<meta property="og:image:width" content="800">
<meta property="og:image:height" content="418">
<meta property="og:image:alt" content="${e(p.title)}">
<meta name="twitter:card" content="summary_large_image">
<meta name="theme-color" content="${e(p.tone)}">`;
}

/**
 * A timer's page - or, with [opts.profile], a player's page (/p/<id>): the
 * same page, showing whichever of their timers is running, with their name,
 * any others running, and past ones if they show them.
 */
export function publicPage(
  publicId: string,
  turnstileSiteKey: string | null,
  preview?: { title: string; description: string; state: 'locked' | 'unlocked' },
  opts: { profile?: boolean } = {},
): string {
  const id = escapeHtml(publicId);
  const siteKey = turnstileSiteKey ? escapeHtml(turnstileSiteKey) : '';
  const profile = opts.profile === true;
  const url = `https://subtaskmanager.com/${profile ? 'p' : 't'}/${publicId}`;
  const tags = preview
    ? previewTags({
        url,
        title: preview.title,
        description: preview.description,
        image: `${url}/preview.png?s=${preview.state}`,
        tone: preview.state === 'locked' ? '#f472b6' : '#34d399',
      })
    : '';
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
${tags}
<title>Chastity Timer</title>
${siteKey ? '<script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer></script>' : ''}
<style>
  :root { --bg:#0e0f14; --card:#171922; --line:#262a36; --text:#eef0f6; --muted:#9aa0b4; --accent:#22d3ee; --add:#f472b6; --remove:#34d399; }
  @media (prefers-color-scheme: light) { :root { --bg:#f5f6fa; --card:#fff; --line:#e3e5ee; --text:#161823; --muted:#5d6275; } }
  * { box-sizing: border-box; }
  body { margin:0; min-height:100vh; display:flex; padding:16px; box-sizing:border-box;
         background:var(--bg); color:var(--text); font:16px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  /* Centred, but never cut off at the top when taller than the window. */
  main { margin:auto; width:100%; max-width:420px; background:var(--card); border:1px solid var(--line); border-radius:20px; padding:28px 22px; text-align:center; }
  .left { margin-top:10px; font-size:13px; color:var(--muted); min-height:18px; }
  .cols { display:block; }
  /* A wide screen, with orders to show: the timer on the left, the orders on
     the right, as a grid of cards. */
  @media (min-width: 980px) {
    main.wide { max-width:1120px; padding:28px; }
    main.wide .cols { display:grid; grid-template-columns:400px 1fr; grid-template-rows:auto 1fr; column-gap:32px; align-items:start; }
    main.wide .col-timer { grid-column:1; grid-row:1; }
    main.wide .col-lists { grid-column:1; grid-row:2; }
    main.wide .orders { grid-column:2; grid-row:1 / span 2; margin-top:0; padding-top:0; border-top:0; padding-left:32px; border-left:1px solid var(--line); }
    main.wide #orderList { display:grid; grid-template-columns:repeat(auto-fill, minmax(250px, 1fr)); gap:12px; }
    main.wide #orderList .order { margin-top:0; display:flex; flex-direction:column; }
    main.wide #orderList .order button { margin-top:auto; flex:none; }
    main.wide #orderList .order .meta { margin-bottom:10px; }
  }
  .label { font-size:12px; font-weight:700; letter-spacing:.12em; text-transform:uppercase; color:var(--accent); }
  h1 { font-size:20px; margin:6px 0 18px; }
  .time { font-variant-numeric: tabular-nums; font-size:clamp(34px, 11vw, 52px); font-weight:800; letter-spacing:.02em; margin:4px 0; }
  .sub { color:var(--muted); font-size:14px; min-height:21px; }
  [hidden] { display:none !important; }
  .ran { color:var(--muted); font-size:13px; margin-top:6px; min-height:20px; font-variant-numeric:tabular-nums; }
  .buttons { display:flex; gap:12px; margin-top:22px; }
  button { flex:1; border:0; border-radius:14px; padding:16px 10px; font:inherit; font-weight:700; cursor:pointer; color:#0e0f14; }
  button:disabled { opacity:.45; cursor:not-allowed; }
  .add { background:var(--add); } .remove { background:var(--remove); }
  #cf { margin-top:16px; display:flex; justify-content:center; min-height:0; }
  .msg { margin-top:16px; font-size:14px; min-height:21px; }
  .foot { margin-top:22px; font-size:12px; color:var(--muted); }
  .made { margin-top:14px; padding-top:14px; border-top:1px solid var(--line); font-size:13px; color:var(--muted); }
  .made a { color:var(--accent); font-weight:700; text-decoration:none; }
  .made a:hover { text-decoration:underline; }
  .top-bar { display:flex; align-items:center; gap:10px; margin:-6px 0 20px; }
  .top-bar .openapp { margin:0; flex:1; }
  .openapp { display:flex; align-items:center; justify-content:center; gap:10px; flex-wrap:wrap;
             padding:10px 12px; border-radius:14px; border:1px solid var(--accent); color:var(--accent);
             font-weight:700; text-decoration:none; font-size:15px; }
  .openapp:hover { background:rgba(34,211,238,.1); }
  .openapp small { font-weight:400; color:var(--muted); font-size:12px; }
  .gear-btn { flex:none; width:44px; height:44px; border-radius:14px; border:1px solid var(--line);
              background:var(--card); color:var(--text); font-size:20px; display:flex; align-items:center;
              justify-content:center; cursor:pointer; padding:0; line-height:1; }
  .gear-btn:hover { border-color:var(--accent); color:var(--accent); background:rgba(34,211,238,.08); }
  .proof-alert { display:flex; align-items:center; gap:12px; background:rgba(245,158,11,.15); border:1px solid #f59e0b; border-radius:14px; padding:12px 14px; margin-bottom:14px; text-align:left; }
  .proof-alert-icon { font-size:24px; flex:none; }
  .proof-alert-content { flex:1; min-width:0; }
  .proof-alert-title { font-size:14px; font-weight:700; color:#fbbf24; }
  .proof-alert-sub { font-size:12px; color:var(--muted); margin-top:2px; }
  .proof-alert-btn { flex:none; padding:8px 14px; font-size:13px; font-weight:700; background:#f59e0b; color:#0e0f14; border-radius:10px; border:0; cursor:pointer; }
  .list { margin-top:20px; padding-top:14px; border-top:1px solid var(--line); text-align:left; }
  .list .label { font-size:11px; margin-bottom:6px; }
  .list ul { list-style:none; margin:0; padding:0; }
  .list li { display:flex; justify-content:space-between; gap:10px; padding:6px 0; font-size:14px; font-variant-numeric:tabular-nums; }
  .list li span:last-child { color:var(--muted); }
  .list a { color:var(--text); text-decoration:none; }
  .list a:hover { text-decoration:underline; }
  .orders { margin-top:22px; padding-top:16px; border-top:1px solid var(--line); text-align:left; }
  .orders > .label { font-size:11px; }
  .note { color:var(--muted); font-size:13px; margin:4px 0 10px; }
  .order { border:1px solid var(--line); border-radius:14px; padding:12px; margin-top:10px; }
  .order h3 { margin:0; font-size:15px; }
  .order p { margin:4px 0 0; color:var(--muted); font-size:13px; white-space:pre-line; }
  .order .meta { font-size:12px; color:var(--muted); margin-top:6px; }
  .order button { margin-top:10px; width:100%; padding:11px; background:var(--accent); }
  .feed { list-style:none; margin:8px 0 0; padding:0; }
  .feed li { display:flex; justify-content:space-between; align-items:center; gap:8px; padding:7px 0; font-size:14px; border-bottom:1px solid var(--line); }
  .feed li:last-child { border-bottom:0; }
  .feed .st { color:var(--muted); font-size:13px; white-space:nowrap; }
  .feed .st.ok { color:var(--remove); } .feed .st.bad { color:var(--add); }
  .feed button { flex:none; padding:6px 10px; font-size:12px; background:var(--accent); border-radius:10px; }
  .feed button.review-pending { background:#f59e0b; color:#0e0f14; font-weight:700; }
  .mine { font-size:11px; font-weight:700; color:var(--accent); margin-left:6px; }
  .overlay { position:fixed; inset:0; background:rgba(0,0,0,.75); display:flex; align-items:center; justify-content:center; padding:16px; z-index:10; }
  .sheet { width:100%; max-width:420px; max-height:90vh; overflow:auto; background:var(--card); border:1px solid var(--line); border-radius:20px; padding:22px; text-align:center; }
  .sheet h2 { margin:0 0 8px; font-size:20px; }
  .sheet p { color:var(--muted); margin:0 0 16px; }
  .sheet img { max-width:100%; border-radius:12px; }
  .sheet .row { display:flex; gap:10px; }
  .sheet button { background:var(--accent); }
  .sheet button.plain { background:var(--line); color:var(--text); }
  .bio { color:var(--text); font-size:14px; margin:6px 0 14px; opacity:0.9; line-height:1.4; word-break:break-word; }
  .socials { display:flex; flex-direction:column; gap:8px; margin:16px 0 20px; width:100%; }
  .social-pill { display:flex; align-items:center; justify-content:center; gap:8px; padding:12px 16px; border-radius:14px;
                 background:var(--line); color:var(--text); text-decoration:none; font-weight:600; font-size:14px;
                 transition:all 0.15s ease; border:1px solid transparent; }
  .social-pill:hover { background:rgba(34,211,238,0.12); border-color:var(--accent); color:var(--accent); }
  .chat-card { margin-top:20px; padding:16px; border:1px solid var(--line); border-radius:16px; background:rgba(255,255,255,0.02); text-align:left; display:flex; flex-direction:column; }
  .chat-header { display:flex; justify-content:space-between; align-items:center; margin-bottom:12px; }
  .chat-app-btn { font-size:12px; font-weight:600; color:var(--accent); background:rgba(34,211,238,0.1); border:1px solid rgba(34,211,238,0.3); border-radius:8px; padding:5px 9px; text-decoration:none; }
  .chat-app-btn:hover { background:rgba(34,211,238,0.2); }
  .chat-nick-bar { display:flex; justify-content:space-between; align-items:center; background:rgba(255,255,255,0.04); padding:6px 10px; border-radius:8px; font-size:12px; margin-bottom:10px; }
  .chat-nick-change-btn { background:none; border:none; color:var(--accent); font-size:12px; cursor:pointer; text-decoration:underline; padding:0; }
  .chat-nick-prompt { background:rgba(255,255,255,0.04); padding:12px; border-radius:10px; margin-bottom:10px; }
  .chat-messages { height:260px; overflow-y:auto; display:flex; flex-direction:column; gap:8px; padding:4px 0; margin-bottom:10px; }
  .chat-empty { color:var(--muted); font-size:13px; text-align:center; margin:auto 0; }
  .chat-bubble { max-width:85%; padding:8px 12px; border-radius:14px; font-size:14px; line-height:1.35; word-break:break-word; }
  .chat-bubble.player { align-self:flex-start; background:rgba(255,255,255,0.08); border:1px solid var(--line); color:var(--text); border-bottom-left-radius:3px; }
  .chat-bubble.visitor { align-self:flex-end; background:var(--accent); color:#050811; border-bottom-right-radius:3px; font-weight:500; }
  .chat-meta { display:flex; justify-content:space-between; gap:8px; font-size:11px; opacity:0.75; margin-bottom:3px; }
  .chat-name { font-weight:700; }
  .chat-input-bar { display:flex; gap:8px; align-items:center; }
  .chat-text-input { flex:1; border:1px solid var(--line); border-radius:10px; background:var(--bg); color:var(--text); padding:9px 12px; font:inherit; font-size:14px; }
  .chat-text-input:focus { outline:none; border-color:var(--accent); }
  .chat-send-btn { flex:none; width:40px; height:40px; border-radius:10px; background:var(--accent); color:#050811; border:0; display:flex; align-items:center; justify-content:center; cursor:pointer; padding:0; }
  .chat-send-btn:hover { opacity:0.9; }
  .msg-input { width:100%; border:1px solid var(--line); border-radius:10px; background:var(--bg); color:var(--text); padding:10px 12px; font:inherit; font-size:14px; margin-top:6px; margin-bottom:10px; }
  .msg-input:focus { outline:none; border-color:var(--accent); }
${profile ? toyCardCss : ''}
</style>
</head>
<body>
<main id="page">
  <div class="top-bar">
    <!-- The same timer in the app: vote and order there, get proof there, and
         be told when it ends. Without the app, this goes to the download. -->
    <a class="openapp" id="openApp" href="https://www.subtaskmanager.com/?from=open-in-app#downloads">Open in the app
      <small>vote, send orders and get told when it ends</small></a>
    <button id="settingsBtn" class="gear-btn" title="Settings" aria-label="Settings">⚙️</button>
  </div>
  <div class="cols">
  <section class="col-timer">
  <div class="label" id="pageLabel">Chastity Timer</div>
  <h1 id="headline">Someone is locked up</h1>
  <div class="bio" id="bio" hidden></div>
  <div class="socials" id="socials" hidden></div>
  <div class="time" id="time">&nbsp;</div>
  <div class="sub" id="sub">Loading…</div>
  <div class="ran" id="ran"></div>
  <div class="buttons" id="buttons">
    <button class="add" id="add" disabled>Add time</button>
    <button class="remove" id="remove" disabled hidden>Remove time</button>
  </div>
  <div class="left" id="votesLeft"></div>
  <div id="cf"></div>
  <div class="msg" id="msg" role="status"></div>
  <div class="foot" id="votefoot">Each vote counts once toward a daily limit set by the person who's locked.</div>
${profile ? toyCardHtml() : ''}
  <div class="chat-card" id="msgSection" hidden>
    <div class="chat-header">
      <div>
        <div class="label" style="font-size:11px;margin:0" id="chatTitle">Chat</div>
        <div class="chat-sub" style="font-size:12px;color:var(--muted)">Direct two-way chat</div>
      </div>
      <a class="chat-app-btn" id="openChatInApp" href="#" title="Open this chat in the SubTask Manager app">Open in App ↗</a>
    </div>

    <div class="chat-nick-bar" id="chatNickBar">
      <span>Chatting as <strong id="chatNickName">Guest</strong></span>
      <button class="chat-nick-change-btn" id="chatNickChangeBtn" type="button">Change nickname</button>
    </div>

    <div class="chat-nick-prompt" id="chatNickPrompt" hidden>
      <div style="font-size:13px;color:var(--text);margin-bottom:8px">Choose a nickname to start chatting:</div>
      <div style="display:flex;gap:8px">
        <input id="chatNickInput" class="msg-input" placeholder="Your nickname" maxlength="40" style="margin:0;flex:1">
        <button id="chatNickSaveBtn" style="flex:none;padding:8px 16px;border-radius:10px;background:var(--accent);color:#050811;font-weight:700">Join</button>
      </div>
    </div>

    <div class="chat-messages" id="chatMessages">
      <div class="chat-empty" id="chatEmpty">No messages yet. Say hello!</div>
    </div>

    <form class="chat-input-bar" id="chatInputBar" onsubmit="return false;">
      <input id="chatInput" class="chat-text-input" placeholder="Type a message…" maxlength="500" autocomplete="off">
      <button id="chatSendBtn" class="chat-send-btn" type="submit" aria-label="Send">
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><line x1="22" y1="2" x2="11" y2="13"></line><polygon points="22 2 15 22 11 13 2 9 22 2"></polygon></svg>
      </button>
    </form>
    <div id="chatStatus" class="sub" style="margin-top:6px;font-size:12px" role="status"></div>
  </div>
  </section>
  <section class="orders" id="orders" hidden>
    <div class="proof-alert" id="proofAlert" hidden>
      <div class="proof-alert-icon">📸</div>
      <div class="proof-alert-content">
        <div class="proof-alert-title">Proof waiting for your review!</div>
        <div class="proof-alert-sub" id="proofAlertSub"></div>
      </div>
      <button class="proof-alert-btn" id="proofAlertBtn">Check Proof</button>
    </div>
    <div class="label">Send an order</div>
    <div class="note" id="ordersNote"></div>
    <div id="orderList"></div>
    <div class="label" style="margin-top:18px">Orders so far</div>
    <ul class="feed" id="feedList"></ul>
    <div class="note" id="feedEmpty">None yet.</div>
  </section>
  <!-- After the orders on a phone; under the timer on a wide screen. -->
  <section class="col-lists">
  <div class="list" id="also" hidden><div class="label">Also running</div><ul id="alsoList"></ul></div>
  <div class="list" id="past" hidden><div class="label">Past timers</div><ul id="pastList"></ul></div>
  </section>
  </div>
  <!-- Back to the website: a link that goes wide brings people to the app.
       Tagged so those visits can be told apart from others. -->
  <div class="made">Made with <a href="https://subtaskmanager.com/?from=timer">(sub)Task Manager</a> · <a href="https://subtaskmanager.com/?from=timer">Get the app</a></div>
</main>
<div class="overlay" id="age" hidden>
  <div class="sheet">
    <h2>Adults only</h2>
    <p>This page is part of an adult's chastity play: it can take orders, show explicit photos, and let you control an adult toy. Are you of legal age where you live?</p>
    <div class="row"><button class="plain" id="ageNo">No</button><button id="ageYes">Yes, I am</button></div>
  </div>
</div>
<div class="overlay" id="shown" hidden>
  <div class="sheet"><div id="shownBody"></div><button class="plain" id="shownClose" style="margin-top:14px;width:100%">Close</button></div>
</div>
<div class="overlay" id="settingsSheet" hidden>
  <div class="sheet">
    <h2>Settings</h2>
    <div style="text-align:left;margin:16px 0;">
      <div style="font-weight:700;font-size:15px;margin-bottom:4px;">Browser Notifications</div>
      <p id="settingsNotifDesc" style="font-size:13px;margin:0 0 12px;color:var(--muted);"></p>
      <button id="settingsNotifToggle" style="width:100%;margin-bottom:8px;"></button>
    </div>
    <button class="plain" id="settingsClose" style="width:100%;margin-top:10px;">Done</button>
  </div>
</div>
<div class="overlay" id="notifyPrompt" hidden>
  <div class="sheet">
    <h2>Get notified?</h2>
    <p>Would you like browser notifications when photo proof for your order is submitted?</p>
    <div class="row">
      <button class="plain" id="notifyPromptNo">Not now</button>
      <button id="notifyPromptYes">Notify me</button>
    </div>
  </div>
</div>
<script>
(() => {
  const id = ${JSON.stringify(id)};
  const siteKey = ${JSON.stringify(siteKey)};
  const isProfile = ${profile ? 'true' : 'false'};
  const base = location.pathname.replace(/\\/$/, '');
  const $ = (x) => document.getElementById(x);
  // On a player's page, votes go to whichever timer is showing.
  let view = null, profile = null, voteBase = base, token = null, offset = 0;

  const human = (s) => {
    const m = Math.round(s / 60);
    if (m < 60) return m + ' min';
    const h = m / 60;
    return (Number.isInteger(h) ? h : h.toFixed(1)) + (h === 1 ? ' hour' : ' hours');
  };
  const clock = (ms) => {
    const s = Math.max(0, Math.floor(ms / 1000));
    const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60), sec = s % 60;
    const pad = (n) => String(n).padStart(2, '0');
    return (d ? d + 'd ' : '') + pad(h) + ':' + pad(m) + ':' + pad(sec);
  };
  const reasons = {
    'visitor-cap': "You've used your votes for today. Come back tomorrow.",
    'daily-cap': "Today's limit for this timer has been reached.",
    'not-running': 'This timer has finished.',
    'not-allowed': "Removing time isn't allowed on this timer.",
    'public-disabled': "This timer isn't taking votes.",
    'turnstile': 'Please complete the check below first.',
    'at-maximum': 'This timer is already at its maximum length.',
    'slow-down': 'Too many tries just now. Wait a minute, then try again.',
  };

  // "2d 4h", "35m": how long it has run.
  const span = (ms) => {
    const m = Math.max(0, Math.floor(ms / 60000));
    const d = Math.floor(m / 1440), h = Math.floor(m % 1440 / 60), min = m % 60;
    return d ? d + 'd ' + h + 'h' : h ? h + 'h ' + min + 'm' : min + 'm';
  };

  // A player's page: their other running timers, and past ones.
  function renderLists() {
    if (!profile) return;
    const nowMs = Date.now() + offset;
    const also = $('alsoList');
    also.replaceChildren(...profile.others.map((t) => {
      const li = document.createElement('li');
      const a = document.createElement('a');
      a.href = '/t/' + t.publicId;
      a.textContent = 'Another timer';
      const right = document.createElement('span');
      right.textContent = t.openEnded ? span(nowMs - t.startAt) + ' so far'
        : t.endAt == null ? 'time hidden' : clock(t.endAt - nowMs) + ' left';
      li.append(a, right);
      return li;
    }));
    $('also').hidden = profile.others.length === 0;
    const past = $('pastList');
    past.replaceChildren(...profile.history.map((h) => {
      const li = document.createElement('li');
      const when = document.createElement('span');
      when.textContent = new Date(h.closedAt).toLocaleDateString(undefined, { day: 'numeric', month: 'short', year: 'numeric' });
      const ran = document.createElement('span');
      ran.textContent = 'ran for ' + span(h.closedAt - h.startAt);
      li.append(when, ran);
      return li;
    }));
    $('past').hidden = profile.history.length === 0;
  }

  const platformIcon = (platform) => {
    const p = (platform || '').toLowerCase();
    if (p === 'reddit') return '💬';
    if (p === 'discord') return '🎮';
    if (p === 'onlyfans') return '⭐';
    if (p === 'fansly') return '💎';
    if (p === 'twitter' || p === 'x') return '𝕏';
    if (p === 'instagram') return '📷';
    if (p === 'bluesky') return '🦋';
    if (p === 'patreon') return '🎁';
    if (p === 'twitch') return '📺';
    if (p === 'youtube') return '▶️';
    if (p === 'tiktok') return '🎵';
    return '🔗';
  };

  function render() {
    renderLists();
    renderOrders();
    const who = profile && profile.name ? profile.name : null;
    if (isProfile) {
      if ($('bio')) {
        $('bio').textContent = profile && profile.bio ? profile.bio : '';
        $('bio').hidden = !profile || !profile.bio;
      }
      if ($('socials')) {
        if (profile && profile.socials && profile.socials.length) {
          $('socials').replaceChildren(...profile.socials.map((s) => {
            const a = document.createElement('a');
            a.className = 'social-pill';
            a.href = s.url;
            a.target = '_blank';
            a.rel = 'noopener noreferrer';
            const icon = document.createElement('span');
            icon.className = 'social-icon';
            icon.textContent = platformIcon(s.platform);
            const text = document.createElement('span');
            text.textContent = s.label;
            a.append(icon, text);
            return a;
          }));
          $('socials').hidden = false;
        } else {
          $('socials').hidden = true;
        }
      }
      if ($('msgSection')) {
        const canChat = Boolean(profile && profile.acceptMessages);
        $('msgSection').hidden = !canChat;
        if (canChat && $('chatTitle')) {
          $('chatTitle').textContent = who ? 'Chat with ' + who : 'Chat with them';
        }
      }
    }
    if (!view) {
      if (!profile) return;
      // Between timers: the page stays, and says so.
      $('headline').textContent = (who || 'They') + " isn't locked up right now";
      $('time').textContent = 'Unlocked';
      $('sub').textContent = (profile.orders && profile.orders.enabled) ? 'Accepting orders below · Check back later' : 'Check back later.';
      $('ran').textContent = '';
      $('buttons').hidden = $('votefoot').hidden = true;
      $('msg').textContent = '';
      return;
    }
    const running = view.status === 'running';
    const nowMs = Date.now() + offset;
    $('headline').textContent = running ? (who ? who + ' is locked up' : 'Someone is locked up') : 'This timer is over';
    $('ran').textContent = '';
    if (running && view.openEnded) {
      // No end time: it counts up, from the start.
      $('time').textContent = clock(nowMs - view.startAt);
      $('sub').textContent = "locked so far · it runs until it's ended";
    } else if (running && view.endAt != null) {
      $('time').textContent = clock(view.endAt - nowMs);
      $('sub').textContent = 'left on the timer';
      $('ran').textContent = 'Locked for ' + span(nowMs - view.startAt) + ' so far';
    } else if (running) {
      $('time').textContent = '??:??:??';
      $('sub').textContent = 'The time left is hidden';
      $('ran').textContent = 'Locked for ' + span(nowMs - view.startAt) + ' so far';
    } else {
      $('time').textContent = 'Unlocked';
      $('sub').textContent = view.closedAt ? 'Ran for ' + span(view.closedAt - view.startAt) : '';
    }
    // Nothing to vote on without an end to move.
    $('buttons').hidden = !!view.openEnded;
    $('votefoot').hidden = !!view.openEnded;
    const step = human(view.stepSeconds);
    $('add').textContent = 'Add ' + step;
    $('remove').textContent = 'Remove ' + step;
    $('remove').hidden = !view.allowRemove;
    // What this visitor has left today.
    const you = view.you || null;
    const votes = you && view.acceptingVotes && !view.openEnded ? you.votesLeft : null;
    $('votesLeft').textContent = votes == null ? ''
      : votes === 0 ? 'No votes left for you today. Come back tomorrow.'
      : 'You have ' + votes + ' vote' + (votes === 1 ? '' : 's') + ' left today.';
    const canVote = view.acceptingVotes && (!siteKey || token) && votes !== 0;
    $('add').disabled = !canVote || view.atMaximum;
    $('remove').disabled = !canVote;
    // Said outright: a greyed-out button alone looks broken.
    if (running && view.atMaximum && !$('msg').textContent) {
      $('msg').textContent = view.allowRemove
        ? 'This timer is at its maximum length. Time can only be removed.'
        : 'This timer is at its maximum length. No more time can be added.';
    }
  }

  async function load() {
    try {
      const r = await fetch(base + '/state', { cache: 'no-store' });
      // Gone while the page was open: the server now answers this address
      // with the "this timer has ended" page, so load that.
      if (r.status === 404) { location.reload(); return; }
      if (!r.ok) { $('sub').textContent = "Couldn't reach the timer. Try again in a moment."; return; }
      const s = await r.json();
      if (isProfile) {
        profile = s;
        // A different timer now showing: its own messages go with it.
        if (s.featured && (!view || view.publicId !== s.featured.publicId)) $('msg').textContent = '';
        view = s.featured;
        voteBase = view ? '/t/' + view.publicId : null;
      } else {
        view = s;
      }
      offset = s.now - Date.now();
      render();
      if (isProfile) {
        toyStatus(s.toy || null);
        if (s.toy && s.toy.status === 'live') adultCheck();
      }
      if (isProfile && profile && profile.acceptMessages) {
        updateNickUi();
        if (!chatPollScheduled) {
          chatPollScheduled = true;
          pollChat(false);
        }
      }
      const anyOrders = (view && view.orders) || (profile && profile.orders);
      if (anyOrders && anyOrders.enabled) adultCheck();
    } catch { $('sub').textContent = "Couldn't reach the timer. Check your connection."; }
  }

  async function vote(direction) {
    $('add').disabled = $('remove').disabled = true;
    $('msg').textContent = '';
    try {
      if (!voteBase) return;
      const r = await fetch(voteBase + '/vote', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ direction, turnstileToken: token }),
      });
      const body = await r.json();
      if (r.ok) {
        view = isProfile ? { ...body, publicId: view.publicId } : body;
        offset = body.now - Date.now();
        $('msg').textContent = direction > 0 ? 'Time added. Thanks for voting.' : 'Time removed. Thanks for voting.';
      } else {
        if (body.view) {
          view = isProfile ? { ...body.view, publicId: view.publicId } : body.view;
          offset = body.view.now - Date.now();
        }
        $('msg').textContent = reasons[body.error] || "That vote didn't go through.";
      }
    } catch { $('msg').textContent = "That vote didn't go through. Check your connection."; }
    if (siteKey && window.turnstile) { token = null; window.turnstile.reset('#cf'); }
    render();
  }

  // ---- Public orders --------------------------------------------------------
  // A visitor picks from the list the person approved. Proof for them comes
  // encrypted to a key made here, in this browser: only this browser can
  // open it, and only for a day.
  const store = {
    get(k, d) { try { const v = localStorage.getItem(k); return v ? JSON.parse(v) : d; } catch { return d; } },
    set(k, v) { try { localStorage.setItem(k, JSON.stringify(v)); } catch {} },
  };
  const MINE = 'stm-orders-v1', KEY = 'stm-proof-key-v1', ADULT = 'stm-adult-v1';
  const NOTIFY_PREF = 'stm-notify-pref-v1', NOTIFIED_PROOFS = 'stm-notified-proofs-v1';

  function openSettings() {
    renderSettings();
    $('settingsSheet').hidden = false;
  }
  function closeSettings() {
    $('settingsSheet').hidden = true;
  }
  $('settingsBtn').onclick = openSettings;
  $('settingsClose').onclick = closeSettings;

  function renderSettings() {
    const supported = 'Notification' in window;
    const desc = $('settingsNotifDesc');
    const btn = $('settingsNotifToggle');
    if (!supported) {
      desc.textContent = 'Browser notifications are not supported on this device or browser.';
      btn.disabled = true;
      btn.className = 'plain';
      btn.textContent = 'Not supported';
      return;
    }
    if (Notification.permission === 'denied') {
      desc.textContent = 'Notifications are blocked in your browser settings. To receive proof alerts, allow notifications for this site in your browser permissions.';
      btn.disabled = true;
      btn.className = 'plain';
      btn.textContent = 'Blocked by browser';
      return;
    }
    const pref = store.get(NOTIFY_PREF, null);
    if (pref === 'granted' && Notification.permission === 'granted') {
      desc.textContent = 'Notifications are enabled. You will be alerted when photo proof arrives.';
      btn.disabled = false;
      btn.className = 'plain';
      btn.textContent = 'Turn off notifications';
      btn.onclick = () => {
        store.set(NOTIFY_PREF, 'declined');
        renderSettings();
      };
    } else {
      desc.textContent = 'Get a browser notification when photo proof is submitted so you can verify it in time.';
      btn.disabled = false;
      btn.className = '';
      btn.textContent = 'Turn on notifications';
      btn.onclick = async () => {
        try {
          const perm = await Notification.requestPermission();
          store.set(NOTIFY_PREF, perm === 'granted' ? 'granted' : 'denied');
        } catch {
          store.set(NOTIFY_PREF, 'denied');
        }
        renderSettings();
      };
    }
  }

  function askNotificationPreference() {
    return new Promise((resolve) => {
      $('notifyPrompt').hidden = false;
      $('notifyPromptYes').onclick = () => {
        $('notifyPrompt').hidden = true;
        resolve(true);
      };
      $('notifyPromptNo').onclick = () => {
        $('notifyPrompt').hidden = true;
        resolve(false);
      };
    });
  }

  const timerId = () => (isProfile ? ((view && view.publicId) || id) : id);
  const ordersBase = () => (isProfile ? (voteBase || base) : base);
  const mine = () => store.get(MINE, []).filter((m) => Date.now() - m.at < 3 * 86400000);
  const b64 = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf)));
  const unb64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
  const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
  const statusText = { queued: ['waiting', ''], active: ['in progress', ''], reviewing: ['being checked', ''],
    completed: ['done \u2713', 'ok'], failed: ['failed', 'bad'],
    expired: ['ran out of time', 'bad'], skipped: ['skipped', ''], cancelled: ['cancelled', ''] };
  const orderReasons = {
    'visitor-cap': "You've sent all the orders you can today. Come back tomorrow.",
    'paused': "They've just skipped one, so orders are paused for a little while.",
    'full': 'Their order queue is full right now. Try again later.',
    'not-running': 'This timer has finished.',
    'orders-off': "This timer isn't taking orders.",
    'unknown-order': "That order isn't on the list any more.",
    'turnstile': 'Please complete the check first.',
    'bad-key': "Your browser couldn't make a key to receive proof.",
    'slow-down': 'Too many tries just now. Wait a minute, then try again.',
  };
  let ordersShown = '';

  function adultCheck() {
    if (store.get(ADULT, false)) return Promise.resolve(true);
    return new Promise((done) => {
      $('age').hidden = false;
      $('ageYes').onclick = () => { store.set(ADULT, true); $('age').hidden = true; done(true); };
      $('ageNo').onclick = () => {
        document.body.replaceChildren(Object.assign(document.createElement('main'), { textContent: "This page isn't for you." }));
        done(false);
      };
    });
  }

  function describe(o) {
    const bits = [];
    if ((o.durationType === 'deadlineCountdown' || o.durationType === 'actionWithDeadline') && o.deadlineMinutes) bits.push(o.deadlineMinutes + ' min to do it');
    if (o.actionSeconds && (o.durationType === 'actionTimer' || o.durationType === 'actionWithDeadline')) bits.push('for ' + human(o.actionSeconds));
    if (o.verification === 'photoProof') bits.push('photo proof');
    if (o.verification === 'noteProof') bits.push('written proof');
    if (o.rewardTokens) bits.push('+' + o.rewardTokens + ' tokens');
    if (o.penaltyTokens) bits.push('\u2212' + o.penaltyTokens + ' if failed');
    return bits.join(' \u00b7 ');
  }

  function renderOrders() {
    const o = (view && view.orders && view.orders.enabled)
      ? view.orders
      : (profile && profile.orders && profile.orders.enabled)
        ? profile.orders
        : null;
    $('orders').hidden = !(o && o.enabled);
    // Two columns on a wide screen - only when there are orders for one.
    $('page').classList.toggle('wide', !!(o && o.enabled));
    if (!o || !o.enabled) return;
    const ordersLeft = view && view.you
      ? view.you.ordersLeft
      : (profile && profile.orders && profile.orders.you)
        ? profile.orders.you.ordersLeft
        : null;
    const key = JSON.stringify(o) + (token ? 1 : 0) + mine().length;
    if (key === ordersShown) return;
    ordersShown = key;
    const notes = { 'paused': orderReasons.paused, 'full': orderReasons.full, 'not-running': orderReasons['not-running'] };
    $('ordersNote').textContent = o.accepting && ordersLeft === 0
      ? "You've sent all the orders you can today. Come back tomorrow."
      : o.accepting && o.list && o.list.length === 0
      ? "No directives are currently available."
      : o.accepting
      ? 'Pick one to send. They carry it out in the app, and how it went shows here.' +
        (ordersLeft != null ? ' You can send ' + ordersLeft + ' more today.' : '') +
        (o.proofTo === 'issuer'
          ? ' If it needs a photo, the photo comes to you - in this browser only, for a day.'
          : " Photo proof goes to the person who manages this timer, not to you.") +
        (o.waiting ? ' ' + o.waiting + ' waiting ahead of yours.' : '')
      : notes[o.reason] || '';
    $('orderList').replaceChildren(...(o.accepting && ordersLeft !== 0 ? o.list : []).map((def) => {
      const card = document.createElement('div');
      card.className = 'order';
      const h = document.createElement('h3'); h.textContent = def.title;
      const p = document.createElement('p'); p.textContent = def.description;
      const meta = document.createElement('div'); meta.className = 'meta'; meta.textContent = describe(def);
      const b = document.createElement('button');
      b.textContent = 'Send this order';
      b.disabled = !!siteKey && !token;
      b.onclick = () => sendOrder(def, b);
      card.append(h);
      if (def.description) card.append(p);
      if (meta.textContent) card.append(meta);
      card.append(b);
      return card;
    }));
    const ours = new Map(mine().filter((m) => m.pid === timerId()).map((m) => [m.no, m]));
    const notified = new Set(store.get(NOTIFIED_PROOFS, []));
    let proofWaiting = null;

    for (const f of o.feed) {
      if (ours.has(f.no) && f.status === 'reviewing' && f.hasProof) {
        if (!proofWaiting) proofWaiting = f;
        if (!notified.has(f.no)) {
          notified.add(f.no);
          store.set(NOTIFIED_PROOFS, [...notified]);
          if (store.get(NOTIFY_PREF, null) === 'granted' && 'Notification' in window && Notification.permission === 'granted') {
            try {
              const n = new Notification('Proof waiting for your review', {
                body: 'Proof for "' + (f.title || 'your order') + '" has arrived. Tap to verify it.',
                icon: '/favicon.ico',
              });
              n.onclick = () => {
                window.focus();
                showProof(ours.get(f.no), f);
              };
            } catch {}
          }
        }
      }
    }

    const alertBox = $('proofAlert');
    if (alertBox) {
      if (proofWaiting) {
        alertBox.hidden = false;
        $('proofAlertSub').textContent = 'Order #' + proofWaiting.no + ' ("' + proofWaiting.title + '") is waiting for your verdict.';
        $('proofAlertBtn').onclick = () => showProof(ours.get(proofWaiting.no), proofWaiting);
      } else {
        alertBox.hidden = true;
      }
    }

    const hasPending = o.feed.some((f) => ours.has(f.no) && (f.status === 'active' || f.status === 'queued' || f.status === 'reviewing'));
    setPollRate(hasPending ? 8000 : 30000);

    $('feedList').replaceChildren(...o.feed.map((f) => {
      const li = document.createElement('li');
      const left = document.createElement('span');
      left.textContent = f.title;
      if (ours.has(f.no)) { const tag = document.createElement('span'); tag.className = 'mine'; tag.textContent = 'YOURS'; left.append(tag); }
      const [label, tone] = statusText[f.status] || [f.status, ''];
      const right = document.createElement('span');
      right.className = 'st ' + tone;
      // Approved because nobody checked it in time.
      right.textContent = f.status === 'completed' && f.auto ? 'done \u2713 (not checked)' : label;
      li.append(left);
      if (f.hasProof && ours.has(f.no)) {
        const see = document.createElement('button');
        see.textContent = f.status === 'reviewing' ? 'Check proof' : 'See proof';
        if (f.status === 'reviewing') see.className = 'review-pending';
        see.onclick = () => showProof(ours.get(f.no), f);
        li.append(see);
      } else {
        li.append(right);
      }
      return li;
    }));
    $('feedEmpty').hidden = o.feed.length > 0;
  }

  async function issuerKey() {
    const saved = store.get(KEY, null);
    if (saved) return saved.pub;
    const pair = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
    const pub = b64(await crypto.subtle.exportKey('raw', pair.publicKey));
    store.set(KEY, { pub, priv: await crypto.subtle.exportKey('jwk', pair.privateKey) });
    return pub;
  }

  async function sendOrder(def, button) {
    if (!(await adultCheck())) return;
    if ('Notification' in window && Notification.permission !== 'denied' && store.get(NOTIFY_PREF, null) === null) {
      const wants = await askNotificationPreference();
      if (wants) {
        try {
          const p = await Notification.requestPermission();
          store.set(NOTIFY_PREF, p === 'granted' ? 'granted' : 'denied');
        } catch {
          store.set(NOTIFY_PREF, 'denied');
        }
      } else {
        store.set(NOTIFY_PREF, 'declined');
      }
    }
    button.disabled = true;
    $('msg').textContent = '';
    try {
      const receipt = hex(crypto.getRandomValues(new Uint8Array(32)));
      const receiptHash = hex(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(receipt)));
      const body = { orderId: def.id, turnstileToken: token, receiptHash };
      const currentOrders = (view && view.orders) || (profile && profile.orders);
      if (currentOrders && currentOrders.proofTo === 'issuer') body.issuerKey = await issuerKey();
      const r = await fetch(ordersBase() + '/order', {
        method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
      });
      const res = await r.json();
      if (res.orders && profile) { profile.orders = res.orders; }
      if (res.view) { view = isProfile ? { ...res.view, publicId: view.publicId } : res.view; offset = res.view.now - Date.now(); }
      if (r.ok) {
        store.set(MINE, [...mine(), { pid: timerId(), no: res.no, receipt, title: def.title, at: Date.now() }]);
        $('msg').textContent = 'Order sent. Watch for it under "Orders so far".';
      } else {
        $('msg').textContent = orderReasons[res.error] || "That order didn't go through.";
      }
    } catch { $('msg').textContent = "That order didn't go through. Check your connection."; }
    if (siteKey && window.turnstile) { token = null; window.turnstile.reset('#cf'); }
    ordersShown = '';
    render();
  }

  const VISITOR_ID_KEY = 'stm_chat_visitor_id';
  const NICK_KEY = 'stm_chat_nick';
  let visitorId = localStorage.getItem(VISITOR_ID_KEY);
  if (!visitorId) {
    visitorId = 'v_' + Math.random().toString(36).slice(2, 12) + Date.now().toString(36);
    localStorage.setItem(VISITOR_ID_KEY, visitorId);
  }
  let visitorNick = localStorage.getItem(NICK_KEY) || '';

  function updateNickUi() {
    if (!visitorNick) {
      if ($('chatNickPrompt')) $('chatNickPrompt').hidden = false;
      if ($('chatNickBar')) $('chatNickBar').hidden = true;
      if ($('chatInputBar')) $('chatInputBar').hidden = true;
    } else {
      if ($('chatNickPrompt')) $('chatNickPrompt').hidden = true;
      if ($('chatNickBar')) $('chatNickBar').hidden = false;
      if ($('chatNickName')) $('chatNickName').textContent = visitorNick;
      if ($('chatInputBar')) $('chatInputBar').hidden = false;
    }
  }

  let lastChatHash = '';
  let chatMsgCount = 0;
  let lastChatActivity = 0;
  let lastUserInteraction = Date.now();
  let chatPollTimeout = null;
  let chatPolling = false;
  let chatPollScheduled = false;

  function noteUserInteraction() {
    const wasDormant = (Date.now() - lastUserInteraction > 600000);
    lastUserInteraction = Date.now();
    if (wasDormant && !document.hidden && isProfile && profile && profile.acceptMessages) {
      pollChat(true);
    }
  }

  async function pollChat(forceActive) {
    if (chatPolling) return;
    if (!isProfile || !profile || !profile.acceptMessages) return;
    if (document.hidden) return;
    const now = Date.now();
    if (now - lastUserInteraction > 600000 && !forceActive) return;

    chatPolling = true;
    try {
      const r = await fetch(base + '/chat?visitorId=' + encodeURIComponent(visitorId));
      if (!r.ok) return;
      const res = await r.json();
      const msgs = res.messages || [];
      const hash = JSON.stringify(msgs.map((m) => m.id + m.readAt));
      if (msgs.length > chatMsgCount) {
        lastChatActivity = Date.now();
      }
      chatMsgCount = msgs.length;
      if (hash !== lastChatHash) {
        lastChatHash = hash;
        renderChat(msgs);
      }
    } catch {} finally {
      chatPolling = false;
      scheduleChatPoll();
    }
  }

  function scheduleChatPoll(immediate) {
    if (chatPollTimeout) clearTimeout(chatPollTimeout);
    if (document.hidden) return;
    if (!isProfile || !profile || !profile.acceptMessages) return;

    const now = Date.now();
    if (now - lastUserInteraction > 600000) return;

    if (immediate) {
      chatPollTimeout = setTimeout(() => pollChat(true), 50);
      return;
    }

    let delay = 15000;
    const chatRecency = now - lastChatActivity;
    if (chatRecency < 120000 && chatMsgCount > 0) {
      delay = 4000;
    } else if (chatRecency < 300000 && chatMsgCount > 0) {
      delay = 8000;
    } else {
      delay = 15000;
    }
    chatPollTimeout = setTimeout(() => pollChat(), delay);
  }

  function renderChat(msgs) {
    const list = $('chatMessages');
    if (!list) return;
    if (!msgs || msgs.length === 0) {
      list.innerHTML = '<div class="chat-empty">No messages yet. Say hello!</div>';
      return;
    }
    list.innerHTML = '';
    msgs.forEach((m) => {
      const bubble = document.createElement('div');
      const isYou = m.senderRole === 'visitor';
      bubble.className = 'chat-bubble ' + (isYou ? 'visitor' : 'player');

      const meta = document.createElement('div');
      meta.className = 'chat-meta';
      const name = document.createElement('span');
      name.className = 'chat-name';
      name.textContent = isYou ? (m.senderName || 'You') : (m.senderName || (profile && profile.name) || 'Host');
      const time = document.createElement('span');
      time.className = 'chat-time';
      const d = new Date(m.createdAt);
      time.textContent = d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
      meta.append(name, time);

      const text = document.createElement('div');
      text.className = 'chat-text';
      text.textContent = m.text;

      bubble.append(meta, text);
      list.appendChild(bubble);
    });
    list.scrollTop = list.scrollHeight;
  }

  async function sendChatMessage() {
    const input = $('chatInput');
    const text = input ? input.value.trim() : '';
    if (!text) return;
    if (!visitorNick) {
      updateNickUi();
      return;
    }
    const sendBtn = $('chatSendBtn');
    if (sendBtn) sendBtn.disabled = true;
    if ($('chatStatus')) $('chatStatus').textContent = '';

    try {
      const r = await fetch(base + '/chat', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          visitorId,
          senderName: visitorNick,
          text,
          turnstileToken: token,
        }),
      });
      const res = await r.json();
      if (r.ok) {
        if (input) input.value = '';
        lastChatActivity = Date.now();
        lastUserInteraction = Date.now();
        await pollChat(true);
      } else {
        if ($('chatStatus')) {
          $('chatStatus').textContent = res.error === 'turnstile' ? 'Please complete the check above first.' : "Couldn't send. Try again.";
        }
      }
    } catch {
      if ($('chatStatus')) $('chatStatus').textContent = "Couldn't send message. Check your connection.";
    }
    if (sendBtn) sendBtn.disabled = false;
    if (siteKey && window.turnstile) { token = null; window.turnstile.reset('#cf'); }
  }

  // Approve and Reject, while the proof waits to be checked.
  function verdict(m, f) {
    if (!f || f.status !== 'reviewing') return [];
    const row = document.createElement('div');
    row.className = 'row';
    row.style.marginTop = '14px';
    const no = Object.assign(document.createElement('button'), { className: 'plain', textContent: 'Reject' });
    const yes = Object.assign(document.createElement('button'), { textContent: 'Approve' });
    no.onclick = () => decide(m, false);
    yes.onclick = () => decide(m, true);
    row.append(no, yes);
    const left = f.reviewDue ? Math.max(0, Math.round((f.reviewDue - (Date.now() + offset)) / 60000)) : null;
    const note = Object.assign(document.createElement('p'), {
      textContent: 'Does it show the order was done?' + (left != null ? ' If you do not decide within ' + left + ' min, it is approved.' : ''),
    });
    note.style.margin = '14px 0 0';
    return [note, row];
  }

  function showSheet(...nodes) {
    $('shownBody').replaceChildren(...nodes);
    $('shown').hidden = false;
  }
  $('shownClose').onclick = () => { $('shown').hidden = true; $('shownBody').replaceChildren(); };

  // The sender's verdict on their order's proof.
  async function decide(m, approve) {
    try {
      const r = await fetch(ordersBase() + '/review', {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ no: m.no, receipt: m.receipt, verdict: approve ? 'approve' : 'reject' }),
      });
      const res = await r.json();
      const v = r.ok ? res : res.view;
      if (v) { view = isProfile ? { ...v, publicId: view.publicId } : v; offset = v.now - Date.now(); }
      $('msg').textContent = r.ok
        ? (approve ? 'Approved. They get the tokens for it.' : "Rejected. It counts as failed.")
        : 'Too late to decide - it has already been settled.';
    } catch { $('msg').textContent = "That didn't go through. Check your connection."; }
    $('shown').hidden = true;
    ordersShown = '';
    render();
  }

  async function showProof(m, f) {
    if (!(await adultCheck())) return;
    const text = (t) => Object.assign(document.createElement('p'), { textContent: t });
    try {
      const r = await fetch(ordersBase() + '/proof', {
        method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ no: m.no, receipt: m.receipt }),
      });
      if (!r.ok) { showSheet(text('This proof is no longer available. Proof is kept for a day.')); return; }
      const env = JSON.parse((await r.json()).proof);
      const saved = store.get(KEY, null);
      if (!saved) { showSheet(text("This browser no longer has the key to open it.")); return; }
      const priv = await crypto.subtle.importKey('jwk', saved.priv, { name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveBits']);
      const epk = await crypto.subtle.importKey('raw', unb64(env.epk), { name: 'ECDH', namedCurve: 'P-256' }, false, []);
      const bits = await crypto.subtle.deriveBits({ name: 'ECDH', public: epk }, priv, 256);
      const hk = await crypto.subtle.importKey('raw', bits, 'HKDF', false, ['deriveKey']);
      const aes = await crypto.subtle.deriveKey(
        { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: new TextEncoder().encode('stm-proof-v1') },
        hk, { name: 'AES-GCM', length: 256 }, false, ['decrypt']);
      const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(env.iv) }, aes, unb64(env.ct));
      const title = Object.assign(document.createElement('h2'), { textContent: m.title });
      if (['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(env.mime)) {
        const img = document.createElement('img');
        img.alt = 'Proof';
        img.src = URL.createObjectURL(new Blob([plain], { type: env.mime }));
        showSheet(title, img, ...verdict(m, f), text('Only this browser can open it, and only until a day after it was sent.'));
      } else {
        showSheet(title, text(new TextDecoder().decode(plain)), ...verdict(m, f));
      }
    } catch { showSheet(text("Couldn't open this proof.")); }
  }

  // Open in the app: its link opens it if it is installed. If the page is
  // still in front a moment later, it is not - so on to the download.
  (() => {
    const link = $('openApp');
    if (/iPhone|iPad|iPod/.test(navigator.userAgent)) { link.hidden = true; return; }
    const download = link.href;
    const path = location.pathname.endsWith('/') ? location.pathname.slice(0, -1) : location.pathname;
    link.href = 'subtaskmanager:/' + path;
    link.onclick = (e) => {
      e.preventDefault();
      let left = false;
      const away = () => { left = true; };
      window.addEventListener('blur', away, { once: true });
      document.addEventListener('visibilitychange', away, { once: true });
      location.href = link.href;
      setTimeout(() => { if (!left && !document.hidden) location.href = download; }, 1500);
    };
  })();

  $('add').onclick = () => vote(1);
  $('remove').onclick = () => vote(-1);

  if ($('chatNickSaveBtn')) {
    $('chatNickSaveBtn').onclick = () => {
      const val = $('chatNickInput').value.trim();
      if (val) {
        visitorNick = val.slice(0, 40);
        localStorage.setItem(NICK_KEY, visitorNick);
        updateNickUi();
        lastChatActivity = Date.now();
        noteUserInteraction();
        pollChat(true);
      }
    };
  }

  if ($('chatNickChangeBtn')) {
    $('chatNickChangeBtn').onclick = () => {
      if ($('chatNickInput')) $('chatNickInput').value = visitorNick;
      if ($('chatNickPrompt')) $('chatNickPrompt').hidden = false;
      if ($('chatNickBar')) $('chatNickBar').hidden = true;
      if ($('chatInputBar')) $('chatInputBar').hidden = true;
      if ($('chatNickInput')) $('chatNickInput').focus();
    };
  }

  if ($('chatInputBar')) {
    $('chatInputBar').onsubmit = (e) => {
      e.preventDefault();
      sendChatMessage();
      return false;
    };
  }

  if ($('openChatInApp')) {
    const chatLink = 'subtaskmanager://p/' + id + '/chat';
    $('openChatInApp').href = chatLink;
    $('openChatInApp').onclick = (e) => {
      e.preventDefault();
      let left = false;
      const away = () => { left = true; };
      window.addEventListener('blur', away, { once: true });
      document.addEventListener('visibilitychange', away, { once: true });
      location.href = chatLink;
      setTimeout(() => { if (!left && !document.hidden) location.href = 'https://www.subtaskmanager.com/?from=open-in-app#downloads'; }, 1500);
    };
  }

  if (siteKey) {
    window.onTurnstile = (t) => { token = t; ordersShown = ''; render(); if (typeof toyRender === 'function') toyRender(); };
    const wait = setInterval(() => {
      if (!window.turnstile) return;
      clearInterval(wait);
      window.turnstile.render('#cf', { sitekey: siteKey, callback: window.onTurnstile, 'expired-callback': () => { token = null; render(); if (typeof toyRender === 'function') toyRender(); } });
    }, 200);
  }

  let currentPollInterval = 30000;
  let pollTimer = setInterval(load, 30000);
  function setPollRate(ms) {
    if (ms === currentPollInterval && pollTimer) return;
    currentPollInterval = ms;
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = setInterval(load, ms);
  }

  ['pointerdown', 'keydown', 'scroll'].forEach((evt) => {
    window.addEventListener(evt, noteUserInteraction, { passive: true });
  });

  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) {
      lastUserInteraction = Date.now();
      if (isProfile && profile && profile.acceptMessages) {
        pollChat(true);
      }
    } else {
      if (chatPollTimeout) clearTimeout(chatPollTimeout);
    }
  });

  if ($('chatInput')) {
    $('chatInput').addEventListener('focus', () => {
      lastChatActivity = Date.now();
      noteUserInteraction();
      scheduleChatPoll(true);
    });
    $('chatInput').addEventListener('input', () => {
      lastChatActivity = Date.now();
      noteUserInteraction();
    });
  }
  if ($('chatNickInput')) {
    $('chatNickInput').addEventListener('focus', noteUserInteraction);
    $('chatNickInput').addEventListener('input', noteUserInteraction);
  }

${profile ? toyCardScript : ''}
  load();
  setInterval(render, 1000);
})();
</script>
</body>
</html>`;
}

/**
 * What any /t/ address shows when there is no live timer behind it: it ended
 * and was deleted (30 days after the end), its link was switched off or
 * replaced, or the address was never real. Links get shared around and found
 * late, so it says what was there and points to the app rather than leaving
 * a dead end.
 */
export function expiredPage(): string {
  const site = 'https://www.subtaskmanager.com/?from=timer-ended';
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
${previewTags({
  url: 'https://www.subtaskmanager.com/',
  title: 'Chastity Timer · Timer ended',
  description: 'There was a chastity timer here. Get (sub)Task Manager to run your own.',
  // A path no real link can have (they are 12 characters), so it always
  // answers with the "ended" picture.
  image: 'https://subtaskmanager.com/t/timer-ended/preview.png',
  tone: '#22d3ee',
})}
<title>Chastity Timer</title>
<style>
  :root { --bg:#0e0f14; --card:#171922; --line:#262a36; --text:#eef0f6; --muted:#9aa0b4; --accent:#22d3ee; }
  @media (prefers-color-scheme: light) { :root { --bg:#f5f6fa; --card:#fff; --line:#e3e5ee; --text:#161823; --muted:#5d6275; } }
  * { box-sizing: border-box; }
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; padding:16px;
         background:var(--bg); color:var(--text); font:16px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  main { width:100%; max-width:420px; background:var(--card); border:1px solid var(--line); border-radius:20px; padding:28px 22px; text-align:center; }
  .label { font-size:12px; font-weight:700; letter-spacing:.12em; text-transform:uppercase; color:var(--accent); }
  h1 { font-size:22px; margin:8px 0 10px; }
  p { color:var(--muted); margin:0 0 14px; }
  .icon { font-size:40px; line-height:1; margin:6px 0 4px; }
  .cta { display:block; margin-top:20px; padding:15px 10px; border-radius:14px; background:var(--accent); color:#0e0f14;
         font-weight:700; text-decoration:none; }
  .cta:hover { filter:brightness(1.08); }
  .site { margin-top:12px; font-size:13px; }
  .site a { color:var(--accent); text-decoration:none; }
</style>
</head>
<body>
<main>
  <div class="label">Chastity Timer</div>
  <div class="icon" aria-hidden="true">&#128275;</div>
  <h1>This timer has ended</h1>
  <p>There was a chastity timer here, but it has expired, or its link has been switched off.</p>
  <p>Want to run one of your own? Set up a timer, share a link, and let people add or take away time.</p>
  <a class="cta" href="${site}">Get (sub)Task Manager</a>
  <div class="site"><a href="${site}">www.subtaskmanager.com</a></div>
</main>
</body>
</html>`;
}

/** A player's page address that no longer works: replaced, or never real. */
export function profileGonePage(): string {
  return expiredPage()
    .replace('<h1>This timer has ended</h1>', '<h1>This link no longer works</h1>')
    .replace(
      '<p>There was a chastity timer here, but it has expired, or its link has been switched off.</p>',
      '<p>This page has moved to a new link, or been taken down.</p>',
    );
}
