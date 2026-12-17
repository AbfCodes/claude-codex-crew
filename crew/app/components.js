import { colors, countFiles, duration, h, icon, jobDuration, jobName, jobStatus, jobTime, matches, modelLabel, num, projectName, readable, text, tokens, when, words, worker } from './lib.js';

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
export const table = (headers, rows, label) => h('div', { class: 'table-wrap' }, h('table', { 'aria-label': label },
  h('thead', {}, h('tr', {}, headers.map(header => h('th', { scope: 'col' }, header)))), h('tbody', {}, rows)));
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
