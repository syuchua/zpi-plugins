import { createPanel } from './panel.mjs';
import { renderMarkdown } from './markdown.mjs';

const el = id => document.getElementById(id);
const messages = el('messages');
const status = el('status');
const turnMeta = el('turnMeta');
const prompt = el('prompt');
const attachmentsEl = el('attachments');
const imageInput = el('imageInput');

let token, state, busy = false, refreshPanel, activeController = null;
const pendingImages = []; // { mimeType, data, url, name }

// Theme toggle (light / dark persisted in localStorage; falls back to OS preference)
function applyTheme(theme) {
  if (theme === 'light' || theme === 'dark') {
    document.documentElement.dataset.theme = theme;
    el('theme').textContent = theme === 'dark' ? '☀︎' : '☾';
  } else {
    delete document.documentElement.dataset.theme;
    const isDark = matchMedia('(prefers-color-scheme: dark)').matches;
    el('theme').textContent = isDark ? '☀︎' : '☾';
  }
}
applyTheme(localStorage.getItem('zpi-theme'));
el('theme').onclick = () => {
  const current = document.documentElement.dataset.theme ||
    (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
  const next = current === 'dark' ? 'light' : 'dark';
  localStorage.setItem('zpi-theme', next);
  applyTheme(next);
};

async function request(action, body, signal) {
  const response = await fetch('/api/' + action, {
    method: 'POST', signal, credentials: 'omit', redirect: 'error',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: JSON.stringify(body ?? {}),
  });
  if (!response.ok) throw new Error((await response.json()).error);
  return response;
}
const api = async (action, body) => (await request(action, body)).json();

function node(tag, text = '', className = '') {
  const item = document.createElement(tag);
  if (text) item.textContent = text;
  if (className) item.className = className;
  return item;
}

function bottom() { messages.scrollTop = messages.scrollHeight; }

function fmtTokens(n) {
  if (!n) return '0';
  if (n >= 1_000_000) return (n / 1_000_000).toFixed(1) + 'M';
  if (n >= 1_000) return (n / 1_000).toFixed(1) + 'k';
  return String(n);
}

function fmtDuration(ms) {
  if (ms == null) return '';
  return ms >= 1000 ? (ms / 1000).toFixed(1) + 's' : Math.round(ms) + 'ms';
}

function updateContextBadge(snapshot) {
  const badge = el('ctxBadge');
  const stats = snapshot?.stats;
  if (!stats || !stats.contextWindow) {
    badge.hidden = true;
    return;
  }
  badge.hidden = false;
  const est = stats.contextTokensEstimate || 0;
  const win = stats.contextWindow || 0;
  const pct = win > 0 ? Math.min(100, Math.round((est / win) * 100)) : 0;
  badge.textContent = `ctx ${fmtTokens(est)}/${fmtTokens(win)} (${pct}%)`;
  badge.classList.toggle('warn', pct >= 75);
  badge.classList.toggle('danger', pct >= 90);
}

function summarizeTool(name, rawArgs) {
  let obj;
  try { obj = typeof rawArgs === 'string' ? JSON.parse(rawArgs) : rawArgs; } catch {}
  if (!obj || typeof obj !== 'object') return name;
  const pick = obj.path || obj.file_path || obj.command || obj.pattern || obj.query || obj.url || obj.target;
  if (typeof pick === 'string' && pick.trim()) {
    const clean = pick.replace(/\s+/g, ' ').trim();
    return `${name} · ${clean.length > 64 ? clean.slice(0, 64) + '…' : clean}`;
  }
  return name;
}

function prettyJson(raw) {
  if (typeof raw !== 'string') return JSON.stringify(raw ?? {}, null, 2);
  try { return JSON.stringify(JSON.parse(raw), null, 2); } catch { return raw; }
}

function makeToolCard(name, rawArgs, initialState = 'running') {
  const card = document.createElement('details');
  card.className = `tool-card state-${initialState}`;
  const summary = document.createElement('summary');
  const dot = node('span', '', 'tool-dot');
  const label = node('span', summarizeTool(name, rawArgs), 'tool-label');
  const meta = node('span', initialState === 'running' ? 'running…' : '', 'tool-meta');
  summary.append(dot, label, meta);

  const body = node('div', '', 'tool-body');
  if (rawArgs !== undefined && rawArgs !== '') {
    const argHead = node('small', 'Arguments', 'tool-sec');
    body.append(argHead, node('pre', prettyJson(rawArgs)));
  }
  card.append(summary, body);
  messages.append(card);
  let startedAt = performance.now();

  return {
    el: card,
    resetTimer() { startedAt = performance.now(); },
    finish(failed, resultText) {
      card.classList.remove('state-running');
      card.classList.add(failed ? 'state-fail' : 'state-ok');
      const dur = fmtDuration(performance.now() - startedAt);
      meta.textContent = (failed ? 'failed' : 'ok') + (dur ? ' · ' + dur : '');
      if (resultText) {
        body.append(node('small', failed ? 'Error' : 'Result', 'tool-sec'), node('pre', resultText));
      }
    },
  };
}

function makeThinkingBlock(initialText = '', open = false) {
  const details = document.createElement('details');
  details.className = 'thinking-block';
  details.open = open;
  const summary = node('summary', 'Thinking');
  const pre = node('pre', initialText);
  details.append(summary, pre);
  return {
    el: details,
    append(chunk) { pre.textContent += chunk; },
    finish(ms) {
      summary.textContent = ms ? `Thought (${fmtDuration(ms)})` : 'Thinking';
      details.open = false;
    },
  };
}

function makeCopyButton(getSource) {
  const copy = node('button', 'Copy Markdown', 'copy-md');
  copy.type = 'button';
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(getSource());
      copy.textContent = 'Copied';
      setTimeout(() => { copy.textContent = 'Copy Markdown'; }, 1400);
    } catch {
      copy.textContent = 'Select text';
    }
  };
  return copy;
}

function appendUserMessage(text, images = []) {
  const card = node('article', '', 'msg msg-user');
  const head = node('div', '', 'msg-head');
  head.append(node('strong', 'You'));
  card.append(head);
  if (images.length) {
    const strip = node('div', '', 'msg-images');
    for (const img of images) {
      const im = document.createElement('img');
      im.src = img.url;
      im.alt = img.name || 'Attached image';
      strip.append(im);
    }
    card.append(strip);
  }
  if (text) card.append(node('div', text, 'msg-text'));
  messages.append(card);
  return card;
}

function appendAssistantMessage(initialText = '', thinkingText = '', streaming = false) {
  const card = node('article', '', 'msg msg-assistant' + (streaming ? ' streaming' : ''));
  let rawSource = initialText;
  const copyBtn = makeCopyButton(() => rawSource);
  copyBtn.hidden = !rawSource;
  const head = node('div', '', 'msg-head');
  head.append(node('strong', 'Zpi'), copyBtn);
  head.hidden = !rawSource && streaming;
  card.append(head);

  let thinking = null;
  if (thinkingText) {
    thinking = makeThinkingBlock(thinkingText, false);
    card.append(thinking.el);
  }

  const body = node('div', '', 'msg-body md');
  if (initialText) body.append(renderMarkdown(initialText));
  card.append(body);
  messages.append(card);

  let dirty = false;
  let rafId = 0;
  function flushRender() {
    rafId = 0;
    if (!dirty) return;
    dirty = false;
    const follow = messages.scrollHeight - messages.scrollTop - messages.clientHeight < 64;
    body.replaceChildren(renderMarkdown(rawSource));
    if (follow) bottom();
  }

  return {
    el: card,
    appendText(chunk) {
      rawSource += chunk;
      head.hidden = false;
      copyBtn.hidden = false;
      dirty = true;
      if (!rafId) rafId = requestAnimationFrame(flushRender);
    },
    appendThinking(chunk) {
      if (!thinking) {
        thinking = makeThinkingBlock('', true);
        body.before(thinking.el);
      }
      thinking.append(chunk);
    },
    finish(ms) {
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
      dirty = false;
      if (rawSource) {
        head.hidden = false;
        copyBtn.hidden = false;
        body.replaceChildren(renderMarkdown(rawSource));
      }
      card.classList.remove('streaming');
      if (thinking) thinking.finish(ms);
    },
  };
}

// Image attachments (paste, file input, drag-drop)
function renderAttachments() {
  attachmentsEl.replaceChildren();
  attachmentsEl.hidden = pendingImages.length === 0;
  pendingImages.forEach((img, idx) => {
    const chip = node('div', '', 'attach-chip');
    const thumb = document.createElement('img');
    thumb.src = img.url;
    thumb.alt = img.name;
    const rm = node('button', '×', 'attach-rm');
    rm.type = 'button';
    rm.ariaLabel = 'Remove image';
    rm.onclick = () => {
      URL.revokeObjectURL(img.url);
      pendingImages.splice(idx, 1);
      renderAttachments();
    };
    chip.append(thumb, node('span', img.name), rm);
    attachmentsEl.append(chip);
  });
}

async function addImageFiles(fileList) {
  for (const file of fileList) {
    if (pendingImages.length >= 4) {
      status.textContent = 'Up to 4 images per message.';
      break;
    }
    if (!file.type || !file.type.startsWith('image/')) continue;
    if (file.size > 4 * 1024 * 1024) {
      status.textContent = 'Image exceeds 4 MiB limit.';
      continue;
    }
    const base64 = await new Promise((resolve, reject) => {
      const fr = new FileReader();
      fr.onload = () => {
        const res = String(fr.result || '');
        const comma = res.indexOf(',');
        resolve(comma >= 0 ? res.slice(comma + 1) : res);
      };
      fr.onerror = () => reject(new Error('Failed to read image.'));
      fr.readAsDataURL(file);
    });
    pendingImages.push({
      mimeType: file.type,
      data: base64,
      url: URL.createObjectURL(file),
      name: file.name || 'image.' + (file.type.split('/')[1] || 'png'),
    });
  }
  renderAttachments();
}

el('attach').onclick = () => imageInput.click();
imageInput.onchange = () => {
  if (imageInput.files?.length) void addImageFiles(imageInput.files);
  imageInput.value = '';
};
prompt.addEventListener('paste', event => {
  const items = event.clipboardData?.items;
  if (!items) return;
  const files = [];
  for (const item of items) {
    if (item.kind === 'file' && item.type.startsWith('image/')) {
      const f = item.getAsFile();
      if (f) files.push(f);
    }
  }
  if (files.length) {
    event.preventDefault();
    void addImageFiles(files);
  }
});
el('compose').addEventListener('dragover', e => {
  if (e.dataTransfer?.types?.includes('Files')) {
    e.preventDefault();
    el('compose').classList.add('dragover');
  }
});
el('compose').addEventListener('dragleave', () => el('compose').classList.remove('dragover'));
el('compose').addEventListener('drop', e => {
  e.preventDefault();
  el('compose').classList.remove('dragover');
  if (e.dataTransfer?.files?.length) void addImageFiles(e.dataTransfer.files);
});

function lock(value) {
  busy = value;
  for (const [id, command] of Object.entries({
    history: 'list_sessions',
    new: 'new_session',
    model: 'set_model',
    thinking: 'set_thinking_level',
    plan: 'set_plan_mode',
    compact: 'compact',
  })) {
    const control = el(id);
    if (control) control.disabled = value || !state?.commands?.includes(command);
  }
  el('send').disabled = value;
  el('attach').disabled = value;
}

function render(snapshot) {
  state = snapshot;
  el('project').textContent = state.root;
  document.title = state.root + ' · Zpi';
  el('policy').textContent = state.security + ' · ' + state.sandbox.replaceAll('_', '-');
  el('model').textContent = state.model.provider + '/' + state.model.id + ' ▾';
  el('thinking').value = state.thinking;
  el('plan').ariaPressed = String(!!state.planMode);
  el('plan').textContent = state.planMode ? 'Plan · ON' : 'Plan';
  updateContextBadge(state);

  messages.replaceChildren();
  if (!state.total) {
    const intro = node('div', '', 'intro');
    intro.id = 'intro';
    intro.append(
      node('small', 'LOCAL RPC · ZPI ' + state.version),
      node('h1', 'Work in ' + state.root),
      node('p', 'Stream replies with Markdown & thinking, approve tools safely, attach screenshots, browse files, and inspect Git diffs.'),
    );
    messages.append(intro);
  } else {
    if (state.total > state.messages.length) {
      messages.append(node('small', 'Showing the latest 60 messages.', 'history-note'));
    }
    for (const item of state.messages) {
      if (item.role === 'tool_result') {
        const card = makeToolCard(item.name || 'Tool', undefined, 'ok');
        card.finish(false, item.text);
      } else if (item.text || item.thinking) {
        if (item.role === 'user') appendUserMessage(item.text);
        else appendAssistantMessage(item.text, item.thinking || '', false);
      }
    }
  }
  lock(false);
  bottom();
  status.textContent = state.session || 'In memory';
  prompt.focus();
}

async function connectWithToken(code) {
  token = code;
  const snapshot = await api('state');
  el('code').value = '';
  el('pair').hidden = true;
  el('controls').hidden = el('desk').hidden = false;
  render(snapshot);
  refreshPanel = createPanel(api, snapshot);
}

el('pair').onsubmit = async event => {
  event.preventDefault();
  if (token) return;
  try {
    await connectWithToken(el('code').value.trim());
  } catch (error) {
    token = '';
    el('pairError').textContent = error.message;
  }
};

// Auto-pair from `#pair=<token>` (used by `zpi web --open`), stripping hash immediately.
if (location.hash.startsWith('#pair=')) {
  const hashCode = decodeURIComponent(location.hash.slice('#pair='.length)).trim();
  history.replaceState(null, '', '/');
  if (hashCode) {
    connectWithToken(hashCode).catch(error => {
      token = '';
      el('pairError').textContent = error.message;
    });
  }
}

async function change(action, params) {
  if (busy) return;
  lock(true);
  try { render(await api(action, params)); }
  catch (error) { status.textContent = error.message; if (state) el('thinking').value = state.thinking; }
  finally { lock(false); }
}

for (const level of ['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']) {
  el('thinking').add(new Option('Thinking · ' + level, level));
}
el('thinking').onchange = event => change('thinking', { level: event.target.value });
el('new').onclick = () => { turnMeta.textContent = ''; void change('new'); };
el('plan').onclick = () => change('plan', { enabled: !state.planMode });
el('compact').onclick = async () => {
  if (busy) return;
  lock(true);
  status.textContent = 'Compacting context…';
  try {
    const res = await api('compact', {});
    render(res.snapshot);
    status.textContent = res.compacted ? 'Context compacted.' : 'Nothing to compact.';
  } catch (error) {
    status.textContent = error.message;
  } finally {
    lock(false);
  }
};

async function choose(sessions) {
  if (busy || !state) return;
  lock(true);
  try {
    const items = await api(sessions ? 'sessions' : 'models');
    el('title').textContent = sessions ? 'Workspace sessions' : 'Choose model';
    const filter = el('filter');
    filter.value = '';
    filter.oninput = () => {
      const list = el('options');
      list.replaceChildren();
      for (const item of items) {
        const label = sessions ? (item.preview || item.basename) + ' · ' + item.messageCount + ' messages'
          : item.provider + '/' + item.id;
        if (!label.toLowerCase().includes(filter.value.toLowerCase())) continue;
        const button = node('button', label);
        button.onclick = () => {
          el('picker').close();
          if (sessions) void change('resume', { session: item.basename });
          else void change('model', { id: item.id, provider: item.provider });
        };
        list.append(button);
      }
      if (!list.childElementCount) list.append(node('p', 'No matching entries.'));
    };
    filter.oninput();
    el('picker').showModal();
    filter.focus();
  } catch (error) { status.textContent = error.message; }
  finally { lock(false); }
}
el('history').onclick = () => choose(true);
el('model').onclick = () => choose(false);
el('closePicker').onclick = () => el('picker').close();

// Keyboard shortcuts: Cmd/Ctrl+K switches model, Esc stops active turn.
window.addEventListener('keydown', event => {
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    if (!token || busy) return;
    event.preventDefault();
    void choose(false);
  } else if (event.key === 'Escape' && activeController && !el('picker').open) {
    event.preventDefault();
    activeController.abort();
  }
});

// Resizable side panel splitter
const resizer = el('resizer');
const desk = el('desk');
let dragging = false;
resizer.addEventListener('pointerdown', e => {
  if (el('panel').hidden) return;
  dragging = true;
  resizer.setPointerCapture(e.pointerId);
  document.body.classList.add('resizing');
});
resizer.addEventListener('pointermove', e => {
  if (!dragging) return;
  const rect = desk.getBoundingClientRect();
  const panelPx = Math.max(300, Math.min(rect.width - 360, rect.right - e.clientX));
  desk.style.setProperty('--panel-width', Math.round(panelPx) + 'px');
});
resizer.addEventListener('pointerup', () => {
  dragging = false;
  document.body.classList.remove('resizing');
});

function approval(event, runningTools) {
  // On narrow viewports where the Files panel overlays the viewport, close it so approval cards are never occluded.
  if (matchMedia('(max-width: 860px)').matches && !el('panel').hidden) {
    el('closePanel').click();
  }
  const card = node('section', '', 'approval-card');
  const head = node('div', '', 'approval-head');
  head.append(node('strong', event.capability), node('span', event.source, 'chip'));
  card.append(head, node('pre', event.target || event.targetKind));
  const row = node('div', '', 'approval-actions');
  for (const [decision, label] of [['deny', 'Deny'], ['allow_once', 'Allow once'], ['allow_session', 'Allow session']]) {
    if (!event.scopeOptions.includes(decision)) continue;
    const button = node('button', label, 'decision-' + decision);
    button.onclick = async () => {
      for (const option of card.querySelectorAll('button')) option.disabled = true;
      for (const t of runningTools.values()) t.resetTimer();
      try { await api('approval', { requestId: event.requestId, decision }); card.remove(); }
      catch (error) {
        status.textContent = error.message;
        for (const option of card.querySelectorAll('button')) option.disabled = false;
      }
    };
    row.append(button);
  }
  card.append(row);
  el('approvals').append(card);
}

async function* events(response) {
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
  let buffer = '';
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) return;
      buffer += value;
      const lines = buffer.split('\n');
      buffer = lines.pop();
      for (const line of lines) if (line.trim()) yield JSON.parse(line);
    }
  } finally { await reader.cancel().catch(() => {}); }
}

el('compose').onsubmit = async event => {
  event.preventDefault();
  const text = prompt.value;
  if (busy || (!text.trim() && pendingImages.length === 0)) return;
  const tools = new Map();
  const controller = new AbortController();
  activeController = controller;
  el('stop').onclick = () => controller.abort();
  el('send').hidden = true;
  el('stop').hidden = false;
  lock(true);

  const attached = pendingImages.splice(0, pendingImages.length);
  renderAttachments();
  prompt.value = '';
  el('intro')?.remove();
  appendUserMessage(text, attached);
  bottom();
  status.textContent = 'Working…';
  turnMeta.textContent = '';

  const payload = { text };
  if (attached.length) {
    payload.images = attached.map(({ mimeType, data }) => ({ mimeType, data }));
  }

  let reply = null;
  let completed = false;
  const turnStart = performance.now();
  try {
    const response = await request('turn', payload, controller.signal);
    for await (const item of events(response)) {
      const follow = messages.scrollHeight - messages.scrollTop - messages.clientHeight < 64;
      if (item.type === 'thinking') {
        if (!reply) reply = appendAssistantMessage('', '', true);
        reply.appendThinking(item.text);
      } else if (item.type === 'delta') {
        if (!reply) reply = appendAssistantMessage('', '', true);
        reply.appendText(item.text);
      } else if (item.type === 'tool') {
        if (reply) { reply.finish(); reply = null; }
        tools.set(item.id, makeToolCard(item.name, item.args, 'running'));
      } else if (item.type === 'result') {
        const card = tools.get(item.id);
        if (card) card.finish(item.failed, item.text);
      } else if (item.type === 'approval_request') {
        approval(item, tools);
      } else if (item.type === 'error') {
        throw new Error(item.text);
      } else if (item.type === 'done') {
        const elapsed = item.elapsedMs ?? (performance.now() - turnStart);
        if (reply) { reply.finish(elapsed); reply = null; }
        const u = item.usage;
        const parts = [];
        if (u?.totalTokens) parts.push(`${fmtTokens(u.totalTokens)} tok`);
        if (u?.cacheReadTokens && u?.inputTokens) {
          const hit = Math.round((u.cacheReadTokens / Math.max(1, u.inputTokens + u.cacheReadTokens)) * 100);
          parts.push(`cache ${hit}%`);
        }
        if (elapsed) parts.push(fmtDuration(elapsed));
        status.textContent = 'Done';
        turnMeta.textContent = parts.join(' · ');
        // Refresh context usage stats in background.
        api('stats').then(s => { if (state) { state.stats = s; updateContextBadge(state); } }).catch(() => {});
        completed = true;
      }
      if (follow) bottom();
    }
    if (!completed) throw new Error('Bridge disconnected.');
  } catch (error) {
    if (reply) { reply.finish(); reply = null; }
    const reason = controller.signal.aborted ? 'Stopped.' : error.message;
    messages.append(node('small', reason, 'turn-error'));
    status.textContent = reason;
    bottom();
  } finally {
    activeController = null;
    el('approvals').replaceChildren();
    lock(false);
    el('send').hidden = false;
    el('stop').hidden = true;
    refreshPanel?.();
    prompt.focus();
  }
};

prompt.onkeydown = event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    el('compose').requestSubmit();
  }
};
