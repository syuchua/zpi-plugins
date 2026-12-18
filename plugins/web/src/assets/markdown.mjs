// Zero-dependency, XSS-safe DOM Markdown renderer (no innerHTML).
// Supports headings, paragraphs, fenced code blocks with copy buttons,
// pipe tables, blockquotes, ordered/unordered lists, rules, and inline styles.

function safeHref(raw) {
  try {
    const u = new URL(raw);
    return (u.protocol === 'https:' || u.protocol === 'http:') ? u.href : null;
  } catch { return null; }
}

function appendInline(parent, text) {
  // Tokenize inline code, links, bold, italic, strikethrough safely.
  const re = /(`[^`\n]+`)|(\[([^\]\n]+)\]\(([^)\s]+)\))|(\*\*([^*\n]+)\*\*)|(__([^_\n]+)__)|(~~([^~\n]+)~~)|(\*([^*\n]+)\*)/g;
  let last = 0;
  for (const m of text.matchAll(re)) {
    if (m.index > last) parent.append(document.createTextNode(text.slice(last, m.index)));
    if (m[1]) {
      const code = document.createElement('code');
      code.textContent = m[1].slice(1, -1);
      parent.append(code);
    } else if (m[2]) {
      const href = safeHref(m[4]);
      if (href) {
        const a = document.createElement('a');
        a.href = href;
        a.target = '_blank';
        a.rel = 'noopener noreferrer';
        a.textContent = m[3];
        parent.append(a);
      } else {
        parent.append(document.createTextNode(m[2]));
      }
    } else if (m[5] || m[7]) {
      const strong = document.createElement('strong');
      appendInline(strong, m[6] ?? m[8]);
      parent.append(strong);
    } else if (m[9]) {
      const del = document.createElement('del');
      appendInline(del, m[10]);
      parent.append(del);
    } else if (m[11]) {
      const em = document.createElement('em');
      appendInline(em, m[12]);
      parent.append(em);
    }
    last = m.index + m[0].length;
  }
  if (last < text.length) parent.append(document.createTextNode(text.slice(last)));
}

function makeCodeBlock(lang, codeText) {
  const wrap = document.createElement('div');
  wrap.className = 'md-code';
  const bar = document.createElement('div');
  bar.className = 'md-code-bar';
  const label = document.createElement('span');
  label.textContent = lang || 'text';
  const btn = document.createElement('button');
  btn.type = 'button';
  btn.className = 'md-copy-btn';
  btn.textContent = 'Copy';
  btn.onclick = async () => {
    try {
      await navigator.clipboard.writeText(codeText);
      btn.textContent = 'Copied';
      setTimeout(() => { btn.textContent = 'Copy'; }, 1400);
    } catch {
      btn.textContent = 'Failed';
    }
  };
  bar.append(label, btn);
  const pre = document.createElement('pre');
  const code = document.createElement('code');
  code.textContent = codeText;
  pre.append(code);
  wrap.append(bar, pre);
  return wrap;
}

function splitTableRow(line) {
  const trimmed = line.trim().replace(/^\|/, '').replace(/\|$/, '');
  return trimmed.split('|').map(cell => cell.trim());
}

function isTableSeparator(line) {
  return /^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$/.test(line);
}

export function renderMarkdown(source) {
  const frag = document.createDocumentFragment();
  if (!source) return frag;
  const lines = source.replace(/\r\n/g, '\n').split('\n');
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];

    // Blank line
    if (!line.trim()) { i++; continue; }

    // Fenced code block (``` or ~~~)
    const fence = /^(\s*)(`{3,}|~{3,})\s*([^\s`~]*)\s*$/.exec(line);
    if (fence) {
      const marker = fence[2][0];
      const minLen = fence[2].length;
      const lang = fence[3];
      const body = [];
      i++;
      while (i < lines.length) {
        const closeRe = new RegExp(`^\\s*${marker}{${minLen},}\\s*$`);
        if (closeRe.test(lines[i])) { i++; break; }
        body.push(lines[i]);
        i++;
      }
      frag.append(makeCodeBlock(lang, body.join('\n')));
      continue;
    }

    // ATX Heading (# .. ######), including partial streaming prefix like "### "
    const heading = /^(#{1,6})\s+(.*)$/.exec(line);
    if (heading) {
      const h = document.createElement('h' + Math.min(heading[1].length + 1, 6));
      h.className = 'md-h';
      const title = heading[2].replace(/\s+#+$/, '');
      if (title) appendInline(h, title);
      frag.append(h);
      i++;
      continue;
    }

    // Horizontal rule
    if (/^\s*(?:---+|\*\*\*+|___+)\s*$/.test(line)) {
      frag.append(document.createElement('hr'));
      i++;
      continue;
    }

    // Pipe table
    if (line.includes('|') && i + 1 < lines.length && isTableSeparator(lines[i + 1])) {
      const headers = splitTableRow(line);
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].includes('|') && lines[i].trim()) {
        rows.push(splitTableRow(lines[i]));
        i++;
      }
      const wrap = document.createElement('div');
      wrap.className = 'md-table-wrap';
      const table = document.createElement('table');
      const thead = document.createElement('thead');
      const hr = document.createElement('tr');
      for (const cell of headers) {
        const th = document.createElement('th');
        appendInline(th, cell);
        hr.append(th);
      }
      thead.append(hr);
      const tbody = document.createElement('tbody');
      for (const row of rows) {
        const tr = document.createElement('tr');
        for (let c = 0; c < headers.length; c++) {
          const td = document.createElement('td');
          appendInline(td, row[c] ?? '');
          tr.append(td);
        }
        tbody.append(tr);
      }
      table.append(thead, tbody);
      wrap.append(table);
      frag.append(wrap);
      continue;
    }

    // Blockquote
    if (/^\s*>\s?/.test(line)) {
      const bqLines = [];
      while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
        bqLines.push(lines[i].replace(/^\s*>\s?/, ''));
        i++;
      }
      const bq = document.createElement('blockquote');
      bq.append(renderMarkdown(bqLines.join('\n')));
      frag.append(bq);
      continue;
    }

    // Unordered or ordered list (handles partial streaming prefixes like "- " or "1. ")
    const ulMatch = /^\s*[-*+]\s+(.*)$/.exec(line);
    const olMatch = /^\s*\d+\.\s+(.*)$/.exec(line);
    if (ulMatch || olMatch) {
      const ordered = !!olMatch;
      const list = document.createElement(ordered ? 'ol' : 'ul');
      const itemRe = ordered ? /^\s*\d+\.\s+(.*)$/ : /^\s*[-*+]\s+(.*)$/;
      while (i < lines.length) {
        const m = itemRe.exec(lines[i]);
        if (!m) break;
        const li = document.createElement('li');
        if (m[1]) appendInline(li, m[1]);
        list.append(li);
        i++;
      }
      frag.append(list);
      continue;
    }

    // Paragraph (collect consecutive plain lines; guaranteed to consume >= 1 line)
    const para = [];
    while (
      i < lines.length &&
      lines[i].trim() &&
      !/^\s*(`{3,}|~{3,})/.test(lines[i]) &&
      !/^#{1,6}\s+/.test(lines[i]) &&
      !/^\s*>\s?/.test(lines[i]) &&
      !/^\s*(?:[-*+]|\d+\.)\s+/.test(lines[i]) &&
      !/^\s*(?:---+|\*\*\*+|___+)\s*$/.test(lines[i]) &&
      !(lines[i].includes('|') && i + 1 < lines.length && isTableSeparator(lines[i + 1]))
    ) {
      para.push(lines[i]);
      i++;
    }
    if (para.length === 0) {
      para.push(lines[i]);
      i++;
    }
    const p = document.createElement('p');
    para.forEach((pl, idx) => {
      if (idx > 0) p.append(document.createElement('br'));
      appendInline(p, pl);
    });
    frag.append(p);
  }
  return frag;
}
