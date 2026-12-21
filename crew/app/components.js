import { colors, countFiles, crewElapsed, duration, finite, finishedTask, h, icon, jobDuration, jobName, jobStatus, jobTime, list, matches, modelLabel, num, pct, phaseName, projectName, readable, text, timeLabel, timestamp, tokens, when, words, worker } from './lib.js';

export const button = (label, onclick, props = {}) => h('button', { type: 'button', onclick, ...props }, label);
export const iconButton = (name, label, onclick, props) => button(icon(name), onclick, { class: 'icon-button', title: label, 'aria-label': label, ...props });
export const tile = (project, large = false) => {
  const name = projectName(project);
  const initials = name.match(/[\p{L}\p{N}]+/gu)?.slice(0, 2).map(part => [...part][0]).join('').toLocaleUpperCase() ?? '?';
  return h('span', { class: `tile${large ? ' tile-large' : ''}`, 'data-color': project ? colors.includes(project.color) ? project.color : 'blue' : null, 'aria-hidden': 'true' }, project ? initials : icon('projects'));
};
export const chip = (project, href, label = projectName(project)) => h(href ? 'a' : 'span', { class: 'chip', href }, tile(project), h('span', {}, label));
const signals = {
  critical: ['critical', 'critical'], problem: ['critical', 'critical'], failed: ['critical', 'critical'], lost: ['critical', 'critical'],
  warning: ['warning', 'alerts'], attention: ['warning', 'alerts'], timeout: ['warning', 'alerts'], refused: ['serious', 'alerts'],
  healthy: ['good', 'good'], done: ['good', 'good'], running: ['good', 'dot'], starting: ['good', 'dot'], queued: ['neutral', 'wait'], review: ['neutral', 'wait']
};
export function pill(value, label = words[value] ?? 'Not recorded', title) {
  const [tone, shape] = signals[value] ?? ['neutral', 'info'];
  return h('span', { class: `pill ${tone}${value === 'running' ? ' running' : ''}`, title }, icon(shape), h('span', {}, label));
}
export const empty = (title, description) => h('div', { class: 'empty' }, icon('info'), h('strong', {}, title), h('p', {}, description));
export const block = (title, content, action, key = title) => h('section', { class: 'block', 'data-key': key }, h('div', { class: 'section-heading' }, h('h2', {}, title), action), content);
export const heading = (title, description, action) => h('header', { class: 'view-heading', 'data-key': 'view-heading' }, h('div', {}, h('h1', {}, title), description && h('p', {}, description)), action);
export const facts = pairs => h('dl', { class: 'facts' }, pairs.map(([label, value]) => h('div', {}, h('dt', {}, label), h('dd', {}, value ?? '—'))));
// Each cell carries its column name, so the stacked layout on narrow screens can still say what a value is.
export const table = (headers, rows, label) => {
  const names = headers.map(header => typeof header === 'string' ? header : header?.textContent?.replace(/\s*[↑↓]$/, '') ?? '');
  for (const tableRow of rows) tableRow?.querySelectorAll?.(':scope > td').forEach((cell, index) => { if (names[index]) cell.dataset.label = names[index]; });
  return h('div', { class: 'table-wrap' }, h('table', { 'aria-label': label },
    h('thead', {}, h('tr', {}, headers.map(header => h('th', { scope: 'col' }, header)))), h('tbody', {}, rows)));
};
export const row = (key, cells, selected = false) => h('tr', { 'data-key': key, class: selected ? 'selected' : null }, cells.map(cell => h('td', {}, cell)));
export const select = (label, value, options, change) => h('label', { class: 'field' }, label,
  h('select', { onchange: event => change(event.currentTarget.value) }, options.map(([id, name]) => h('option', { value: id, selected: id === value }, name))));
export const search = (label, value, change) => h('label', { class: 'field search-field' }, h('span', { class: 'sr-only' }, label), icon('search'),
  h('input', { type: 'search', placeholder: label, value, oninput: event => change(event.currentTarget.value) }));
export function copy(value, toast, label = 'Copy', props = {}, success = 'Copied to clipboard') {
  return button(label, async () => {
    try { await navigator.clipboard.writeText(value); toast(success); }
    catch { toast('Could not copy. Select the text to copy it.'); }
  }, props);
}
export const command = (value, toast, label) => value && h('div', { class: 'command' }, label && h('span', {}, label), h('code', {}, value), copy(value, toast));

export function modelBadge(job, advanced, activate) {
  const label = modelLabel(job, advanced);
  const title = `${job.model || 'Model not recorded'} · ${job.effort || 'Effort not recorded'}`;
  const accessible = label === title ? title : `${label} (${title})`;
  const props = { class: 'model-badge', title, 'aria-label': activate ? `Filter by model: ${accessible}` : accessible };
  return activate ? button(label, activate, props) : h('span', { ...props, role: 'img' }, label);
}

function crewAllowance(usage) {
  if (!finite(usage?.weekly)) return 'Allowance not recorded';
  const reset = timestamp(usage.weeklyResets) > Date.now();
  return `week ${pct(usage.weekly)} used${reset ? ` · resets ${timeLabel(usage.weeklyResets, { weekday: 'short' })}` : ''}${usage.stale ? ' · reading is old' : ''}`;
}

function crewWait(job, now) {
  const eta = job.expectedStartTs;
  switch (job.waitingFor) {
    case 'slot': return eta == null ? 'Waiting for a slot' : eta <= now ? 'A slot is free; waiting for dispatch'
      : `${job.queuePosition === 1 ? 'Next when a slot frees' : 'Waiting for a slot'}, about ${duration(Math.ceil((eta - now) / 60000) * 60000)}`;
    case 'codex-reset': return eta > now ? `Codex resets at ${timeLabel(eta, { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })}` : 'Waiting for the Codex reset';
    case 'local-ai': return 'Local AI is off or not ready';
    case 'repository': return 'Another task is editing this folder';
    default: return 'Waiting for the dispatcher';
  }
}

// How many waiting tasks a lane lists before folding the rest away, so the board never pushes the page content out of sight.
const shownQueue = queued => queued.length > 4 ? 3 : queued.length;

export function crewBoard(ctx) {
  const now = Date.now();
  const pollTime = Date.parse(ctx.state.generated) || now;
  const jobs = new Map(ctx.jobs.map(job => [job.id, job]));
  const link = job => h('a', { href: ctx.taskHref(job.id) }, jobName(job));
  const project = job => chip(ctx.byId.get(job.projectId));
  const task = job => {
    const typical = ctx.state.typicalMs?.[job.tier];
    return h('li', { class: 'crew-task', 'data-key': job.id }, h('a', { class: 'crew-task-link', href: ctx.taskHref(job.id) },
      h('span', { class: 'crew-task-title' }, h('strong', {}, jobName(job)), project(job)),
      h('div', { class: 'item-meta' }, modelBadge(job, ctx.advanced), ctx.advanced && `#${job.id.slice(-4)} · ${readable(job.tier)}`),
      h('div', { class: 'item-meta' }, h('span', {}, `${job.status === 'starting' ? 'Starting · ' : ''}${phaseName(job.phase ?? 'worker_run')}`),
        h('span', { 'data-crew-start': job.startTs, 'data-crew-typical': typical }, crewElapsed(job.startTs, typical, now)))));
  };
  const waitingTask = job => h('li', { class: 'crew-task', 'data-key': job.id }, h('a', { class: 'crew-task-link', href: ctx.taskHref(job.id) },
    h('span', { class: 'crew-task-title' }, h('strong', {}, jobName(job)), project(job)),
    h('small', {}, `#${num(job.queuePosition)} · ${crewWait(job, pollTime)}`)));
  const lanes = list(ctx.state.crew).map(lane => {
    const active = [...lane.running, ...lane.starting].map(id => jobs.get(id)).filter(Boolean);
    const queued = lane.queued.map(id => jobs.get(id)).filter(Boolean);
    const waiting = ctx.projectId ? queued.length : lane.queued.length;
    const used = lane.running.length + lane.starting.length;
    const allowance = lane.provider === 'ollama' ? ctx.state.local?.up ? 'Local AI ready' : 'Local AI is off or not ready' : crewAllowance(ctx.state.usage?.codex);
    return h('section', { class: 'panel crew-lane', 'data-key': lane.provider },
      h('h3', {}, worker(lane.provider)),
      h('div', { class: 'item-meta' }, h('span', { class: 'crew-slots', 'aria-hidden': 'true' },
        Array.from({ length: lane.slots }, (_, index) => h('span', { class: index < used ? 'filled' : null }))),
      `${num(used)} of ${num(lane.slots)} ${lane.slots === 1 ? 'slot' : 'slots'} in use`), h('small', {}, allowance),
      active.length ? h('ul', { class: 'crew-list' }, active.map(task)) : h('p', { class: 'muted' }, 'No active tasks'),
      h('h4', {}, `Waiting ${num(waiting)}`), queued.length > 0 && h('ol', { class: 'crew-list' }, queued.slice(0, shownQueue(queued)).map(waitingTask)),
      queued.length > shownQueue(queued) && h('details', { class: 'crew-more', 'data-key': `more-${lane.provider}` },
        h('summary', {}, `Show ${num(queued.length - shownQueue(queued))} more waiting`), h('ol', { class: 'crew-list' }, queued.slice(shownQueue(queued)).map(waitingTask))),
      waiting > queued.length && h('small', {}, `${num(waiting - queued.length)} outside the task window`));
  });
  const reviews = ctx.jobs.filter(job => job.status === 'done' && job.needsReview && !job.verdict).length;
  const recent = ctx.jobs.filter(job => finishedTask(job.status)).map(job => [job, ctx.observedLoss.get(job.id) ?? job.endTs])
    .filter(([, end]) => finite(end) && end > now - 600000 && end <= now).sort((left, right) => right[1] - left[1]).slice(0, 5);
  return block('Crew board', [h('div', { class: 'crew-board' }, lanes,
    h('section', { class: 'panel crew-lane', 'data-key': 'claude' }, h('h3', {}, 'Claude'),
      h('a', { href: ctx.href(ctx.projectId, 'tasks', { status: 'review', since: 'all' }) }, `Reviewing · ${num(reviews)} awaiting review`),
      h('small', {}, crewAllowance(ctx.state.usage?.claude)))),
  recent.length > 0 && block('Just finished', h('ul', { class: 'crew-list crew-recent' }, recent.map(([job, end]) =>
    h('li', { class: 'crew-task', 'data-key': job.id, 'data-crew-ended': end }, pill(job.status), link(job),
      h('small', {}, `${worker(job.provider)} · ${duration(jobDuration(job))}`)))))]);
}

export function taskRow(job, ctx, showProject = !ctx.projectId) {
  const project = ctx.byId.get(job.projectId);
  const cells = [['status', pill(jobStatus(job))], ['name', h('a', { href: ctx.taskHref(job.id) }, jobName(job))],
    ...(showProject ? [['project', chip(project, ctx.projectHref(job.projectId, 'home')), projectName(project)]] : []), ['worker', worker(job.provider)],
    ['model', modelBadge(job, ctx.advanced, job.model ? () => ctx.set({ model: job.model, limit: null }) : null)],
    ...(ctx.advanced ? [['effort', job.effort || 'Not recorded'], ['tier', readable(job.tier)]] : []),
    ['when', when(job.endTs ?? job.ended ?? jobTime(job))], ['duration', duration(jobDuration(job))], ['files', num(countFiles(job))],
    ...(ctx.advanced ? [['tokens', tokens(job.tokens)], ['verdict', words[job.verdict?.result] ?? '—'], ['id', job.id
      ? copy(job.id, ctx.toast, h('code', {}, job.id.slice(-4)), { title: job.id, 'aria-label': `Copy task ID ${job.id}` }, 'Copied') : '—']] : [])];
  return h('tr', { 'data-key': job.id, class: ctx.params.get('task') === job.id ? 'selected' : null }, cells.map(([key, value, title]) =>
    h('td', { 'data-key': key, title: title ?? value.title ?? value.textContent ?? String(value) }, value)));
}

export function alertRow(alert, ctx) {
  const task = alert.jobIds?.find(Boolean);
  return h('article', { class: 'alert-row', 'data-key': alert.id }, pill(alert.severity),
    h('div', {}, h('h3', {}, text(alert.title, 'Untitled alert')), h('p', { class: 'muted' }, text(alert.detail, 'No detail recorded.'))),
    !ctx.projectId && (alert.projectId ? chip(ctx.byId.get(alert.projectId), ctx.projectHref(alert.projectId, 'home')) : h('span', { class: 'muted' }, 'This computer')),
    h('a', { class: 'button', href: task ? ctx.taskHref(task) : ctx.href(null, 'alerts') }, task ? 'Open task' : 'See next step'));
}

export function alertItem(alert, ctx) {
  const project = ctx.byId.get(alert.projectId);
  const task = alert.jobIds?.find(Boolean);
  const action = alert.action;
  return h('article', { class: 'alert-item', 'data-key': alert.id },
    h('div', { class: 'item-meta' }, pill(alert.severity), alert.projectId ? chip(project, ctx.projectHref(alert.projectId, 'home')) : h('span', { class: 'muted' }, 'This computer')),
    h('h3', {}, text(alert.title, 'Untitled alert')), h('p', {}, text(alert.detail, 'No detail recorded.')),
    command(action?.command, ctx.toast, action?.label), ctx.advanced && h('p', { class: 'muted' }, readable(alert.kind), ' · ', when(alert.sinceTs), alert.technical && h('code', {}, ` · ${alert.technical}`)),
    h('div', { class: 'actions' }, task && h('a', { class: 'button', href: ctx.taskHref(task) }, 'Open task'),
      alert.id && button(alert.dismissed ? 'Restore' : 'Dismiss', () => ctx.dismiss(alert))));
}

export function layer(root, title, body, { anchor, className = '', initialFocus } = {}) {
  const previous = document.activeElement;
  const dialog = h('dialog', { class: `layer ${className}`, 'aria-label': title },
    h('header', { class: 'layer-heading' }, h('h2', {}, title), iconButton('close', 'Close', () => dialog.close())), body);
  root.append(dialog);
  dialog.addEventListener('close', () => { dialog.remove(); if (previous?.isConnected) previous.focus({ preventScroll: true }); });
  dialog.addEventListener('click', event => { if (event.target === dialog) dialog.close(); });
  dialog.showModal();
  if (anchor && matchMedia('(min-width: 640px)').matches) {
    const rect = anchor.getBoundingClientRect();
    dialog.style.left = `${Math.max(8, Math.min(rect.left, innerWidth - dialog.offsetWidth - 8))}px`;
    dialog.style.top = `${rect.bottom + 6}px`;
    dialog.classList.add('anchored');
  }
  (initialFocus ?? dialog.querySelector('input') ?? dialog.querySelector('button'))?.focus();
  return dialog;
}

export function picker(root, title, groups, { anchor, placeholder = 'Find a project, task, or action' } = {}) {
  let active = 0;
  let options = [];
  const results = h('div', { class: 'picker-results' });
  const input = h('input', { type: 'search', placeholder, 'aria-label': placeholder });
  function mark(scroll) {
    options.forEach((option, index) => option.classList.toggle('highlight', index === active));
    if (scroll) options[active]?.scrollIntoView({ block: 'nearest' });
  }
  function refresh() {
    const query = input.value.trim();
    results.replaceChildren();
    for (const group of groups) {
      const choices = group.items.filter(item => matches(query, item.label, item.search));
      if (!choices.length) continue;
      const items = choices.map(item => button(item.content ?? item.label, () => { dialog.close(); item.run(); }, { class: 'picker-choice' }));
      results.append(group.fold ? h('details', query ? { open: true } : {}, h('summary', {}, group.label), items) : h('section', {}, group.label && h('h3', {}, group.label), items));
    }
    if (!results.childElementCount) results.append(empty('No matches', 'Try a shorter name or search by task ID.'));
    collect();
  }
  function collect() {
    options = [...results.querySelectorAll('.picker-choice')].filter(option => !option.closest('details:not([open])'));
    active = 0;
    mark(false);
  }
  const dialog = layer(root, title, h('div', { class: 'picker' }, input, results), { anchor });
  input.addEventListener('input', refresh);
  results.addEventListener('toggle', collect, true);
  dialog.addEventListener('keydown', event => {
    if (!options.length) return;
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault();
      active = (active + (event.key === 'ArrowDown' ? 1 : -1) + options.length) % options.length;
      mark(true);
    } else if (event.key === 'Enter' && event.target === input) {
      event.preventDefault();
      options[active]?.click();
    }
  });
  refresh();
}

export function menu(root, title, choices, anchor) {
  return layer(root, title, h('div', { class: 'menu' }, choices.map(([label, run]) => button(label, event => {
    event.currentTarget.closest('dialog').close();
    run();
  }))), { anchor, className: 'menu-layer' });
}

// One button that reloads every telemetry feed, with its progress and any section that kept old data.
export function refreshBar(ctx) {
  const { refreshing, lastRefresh, feeds } = ctx.telemetry;
  const stale = feeds.filter(feed => feed.stale);
  const clock = { hour: '2-digit', minute: '2-digit', second: '2-digit' };
  return h('div', { class: 'refresh-bar', 'data-key': 'refresh-bar' },
    button([icon('refresh'), h('span', {}, refreshing ? 'Refreshing…' : 'Refresh all')], ctx.refreshAll,
      { class: 'refresh-all', disabled: refreshing, 'aria-busy': String(refreshing) }),
    h('small', { class: 'muted', role: 'status' }, refreshing ? 'Updating every section…'
      : lastRefresh ? `Last successful refresh ${timeLabel(lastRefresh, clock)}` : 'Not refreshed yet'),
    stale.length > 0 && h('ul', { class: 'stale-list' }, stale.map(feed => h('li', { 'data-key': feed.id }, pill('warning', 'Stale'),
      h('span', {}, `${feed.label}: ${feed.at ? `showing data from ${timeLabel(feed.at, clock)}` : 'no data yet'}`)))));
}
