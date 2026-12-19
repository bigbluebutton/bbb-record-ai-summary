// Behaviour of the published ai-summary page. Inlined into the page when
// ai-summary.html.erb is rendered, so the page stays one file.
//
// Data comes from the page, in the inline script before this one:
//   I18N       strings for labels set by script
//   ICONS      svg markup of the icons set by script
//   CUES       transcript cues [{ start_ms, end_ms, speaker, text }]
//   CHAT       chat messages [{ timestamp_ms, sender, message }]
//   COPY_DATA  plain text of the sections that have a copy button

// Theme toggle
(function() {
  const html = document.documentElement;
  const btn = document.getElementById('themeBtn');

  function isDark() {
    const t = html.getAttribute('data-theme');
    return t ? t === 'dark' : window.matchMedia('(prefers-color-scheme: dark)').matches;
  }

  function updateBtn() {
    if (btn) btn.innerHTML = isDark() ? `${ICONS.sun} ${I18N.lightMode}` : `${ICONS.moon} ${I18N.darkMode}`;
  }

  // localStorage is shared by everything served from this host (the BBB
  // client, other playback formats), so the key carries this page's name.
  // Storage can be unavailable (private mode, blocked): the toggle then
  // works for the visit and is not remembered.
  const THEME_KEY = 'bbb-ai-summary:theme';
  let saved = null;
  try { saved = localStorage.getItem(THEME_KEY); } catch (e) { /* not available */ }
  if (saved === 'light' || saved === 'dark') html.setAttribute('data-theme', saved);
  html.classList.toggle('dark', isDark());
  updateBtn();

  btn?.addEventListener('click', () => {
    const next = isDark() ? 'light' : 'dark';
    html.setAttribute('data-theme', next);
    html.classList.toggle('dark', next === 'dark');
    try { localStorage.setItem(THEME_KEY, next); } catch (e) { /* not available */ }
    updateBtn();
  });
})();

// Print
document.getElementById('printBtn')?.addEventListener('click', () => window.print());

// Collapse transcript and discussion
document.getElementById('collapseBtn')?.addEventListener('click', () => {
  document.querySelectorAll('details.transcript').forEach(d => { d.open = !d.open; });
});

// Timeline helpers (top-level so copySection can share them)
function escHtml(s) {
  return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
}

function fmtMs(ms) {
  ms = Math.max(0, ms);
  const h   = Math.floor(ms / 3600000);
  const m   = Math.floor((ms % 3600000) / 60000);
  const s   = Math.floor((ms % 60000) / 1000);
  const mil = ms % 1000;
  return `${String(h).padStart(2,'0')}:${String(m).padStart(2,'0')}:${String(s).padStart(2,'0')}.${String(mil).padStart(3,'0')}`;
}

// The transcript and, when shown, the chat, in time order. Every cue keeps
// its own row and timestamp.
function timelineItems(showChat) {
  const cues = CUES.map(c => ({ type: 'transcript', timestamp_ms: c.start_ms, ...c }));
  const chat = showChat ? CHAT.map(m => ({ type: 'chat', ...m })) : [];
  return [...cues, ...chat].sort((a, b) => a.timestamp_ms - b.timestamp_ms);
}

// Consecutive cues of one speaker form a turn; a chat message shown in
// between ends it. Returns [{ type: 'turn', speaker, cues }, { type: 'chat', ... }].
function groupTurns(items) {
  const out = [];
  items.forEach(item => {
    const last = out[out.length - 1];
    if (item.type !== 'transcript') out.push(item);
    else if (last && last.type === 'turn' && last.speaker === item.speaker) last.cues.push(item);
    else out.push({ type: 'turn', speaker: item.speaker, cues: [item] });
  });
  return out;
}

// Copy to clipboard. Called from the copy buttons' onclick attributes.
function copySection(key, btn) {
  function flashBtn() {
    const prev = btn.innerHTML;
    btn.innerHTML = ICONS.copied;
    btn.style.color = 'var(--ok)';
    btn.style.borderColor = 'var(--ok)';
    setTimeout(() => { btn.innerHTML = prev; btn.style.color = ''; btn.style.borderColor = ''; }, 1500);
  }

  if (key === 'notes') {
    const el = document.getElementById('notes-content');
    if (!el || !el.innerHTML.trim()) return;
    const writePromise = (typeof ClipboardItem !== 'undefined')
      ? navigator.clipboard.write([new ClipboardItem({
          'text/html': new Blob([el.innerHTML], { type: 'text/html' }),
          'text/plain': new Blob([el.innerText], { type: 'text/plain' })
        })])
      : navigator.clipboard.writeText(el.innerText);
    writePromise.then(flashBtn);
    return;
  }

  let text;
  if (key === 'transcript') {
    const showChat = document.getElementById('show-chat')?.checked ?? false;
    text = timelineItems(showChat).map(item => item.type === 'transcript'
      ? `[${fmtMs(item.start_ms)}] ${item.speaker}: ${item.text}`
      : `(Chat)[${fmtMs(item.timestamp_ms)}] ${item.sender}: ${item.message}`).join('\n\n');
  } else {
    text = COPY_DATA[key] || '';
  }
  if (!text) return;
  navigator.clipboard.writeText(text).then(flashBtn);
}

// Timeline rendering
function renderTimeline() {
  const showChat = document.getElementById('show-chat')?.checked ?? false;
  const items = timelineItems(showChat);

  // One row per cue, each with its own time. The speaker's name is shown
  // once per turn: on a line of its own when the turn has several cues,
  // before the text when it has one.
  const html = groupTurns(items).map(entry => {
    if (entry.type === 'chat') {
      const item = entry;
      return `<div class="discussion-item chat-msg"><time>${fmtMs(item.timestamp_ms)}</time><div>${ICONS.chat}<span class="sender">${escHtml(item.sender)} <span class="pill" style="font-size:10px;padding:1px 5px;">${I18N.chatTag}</span>:</span> ${escHtml(item.message)}</div></div>`;
    }
    const name = `<span class="speaker">${escHtml(entry.speaker)}:</span>`;
    const rows = entry.cues.map((cue, i) => {
      const lead = i > 0 ? '' : (entry.cues.length > 1 ? `<div class="speaker-line">${name}</div>` : `${name} `);
      return `<div class="discussion-item transcript-cue"><time>${fmtMs(cue.start_ms)}</time><div>${lead}${escHtml(cue.text)}</div></div>`;
    }).join('');
    return `<div class="turn">${rows}</div>`;
  }).join('');

  const container = document.getElementById('timeline-container');
  if (container) container.innerHTML = html;
  const countEl = document.getElementById('timeline-count');
  if (countEl) countEl.textContent = items.length;
}

window.renderTimeline = renderTimeline;
renderTimeline();
