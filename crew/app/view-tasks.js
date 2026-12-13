import { block, button, chip, empty, heading, row, search, select, table, taskRow } from './components.js';
import { countFiles, duration, h, jobDuration, jobGroup, jobName, jobTime, list, matches, num, pct, projectName, readable, timestamp, tokens, worker } from './lib.js';
import { allowanceLeft } from './view-system.js';

const groups = { all: 'All', running: 'Running', waiting: 'Waiting', review: 'Needs review', problems: 'Problems', finished: 'Finished' };
const taskFilters = ['provider', 'tier', 'category', 'session'];
const matchesTask = (query, job, byId) => matches(query, jobName(job), job.id, byId.get(job.projectId)?.name);
const basic = [['status', 'Status', jobGroup], ['name', 'Task', jobName], ['project', 'Project', job => job.projectId], ['worker', 'Worker', job => worker(job.provider)],
  ['when', 'When', job => timestamp(jobTime(job)) || 0], ['duration', 'Duration', jobDuration], ['files', 'Files changed', countFiles]];
const advanced = [['id', 'ID', job => job.id], ['tier', 'Tier / model', job => `${job.tier ?? ''} ${job.model ?? ''}`],
  ['verdict', 'Verdict', job => job.verdict?.result], ['tokens', 'Tokens', job => job.tokens]];
const compare = (left, right) => typeof left === 'number' && typeof right === 'number' ? left - right : String(left ?? '').localeCompare(String(right ?? ''));
const sum = (rows, field) => rows.reduce((total, row) => total + (row[field] ?? 0), 0);
const reviewCount = row => row.accepted + row.acceptedWithFixes + row.rejected;
const firstTime = row => reviewCount(row) ? `${num(row.accepted)} of ${num(reviewCount(row))} reviewed` : 'Not reviewed yet';
const rangeLabel = range => range === '30d' ? 'last 30 days' : range === '7d' ? 'last 7 days' : 'today';

function typicalTime(rows) {
  const timed = rows.filter(row => row.medianMs != null).sort((left, right) => left.medianMs - right.medianMs);
  const samples = sum(timed, 'tasks');
  let seen = 0;
  return timed.find(row => (seen += row.tasks) >= samples / 2)?.medianMs;
}

const crewFact = (label, value) => h('span', { class: 'crew-fact' }, label, h('strong', {}, value));
const crewFigure = (value, label) => h('span', { class: 'crew-figure' }, h('strong', {}, value), label);

function taskBreakdown(row) {
  const segments = [['Finished', row.done, 'good'], ['Problems', row.failed, 'critical'], ['Couldn\'t start', row.refused, 'serious'], ['Running or waiting', row.running + row.queued, 'neutral']];
  let offset = 0;
  return h('svg:svg', { class: 'crew-bar', viewBox: `0 0 ${row.tasks} 1`, preserveAspectRatio: 'none', role: 'img',
    'aria-label': segments.map(([label, count]) => `${label}: ${num(count)}`).join(', ') }, segments.map(([, count, color]) => {
    const start = offset;
    offset += count;
    return h('svg:rect', { x: start, width: count, height: 1, fill: `var(--${color})` });
  }));
}

function crewBlock(ctx) {
  const rows = list(ctx.analytics?.members);
  const reviews = ctx.analytics?.reviews;
  const total = sum(rows, 'tasks');
  const range = ctx.range.endsWith('h') ? 'today' : ctx.range;
  const loading = ctx.analytics ? 'Loading new range…' : 'Loading crew figures…';
  const card = provider => {
    const memberRows = rows.filter(row => row.provider === provider);
    const totals = Object.fromEntries(['tasks', 'done', 'failed', 'refused', 'running', 'queued', 'tokens', 'workMs', 'accepted', 'acceptedWithFixes', 'rejected']
      .map(field => [field, sum(memberRows, field)]));
    const pressed = ctx.params.get('provider') === provider;
    return button([h('strong', { class: 'crew-name' }, worker(provider)), !ctx.analytics ? (ctx.resourceError ? 'Crew figures unavailable' : loading) : !totals.tasks
      ? 'No tasks in this range' : [crewFigure(num(totals.tasks), ` ${totals.tasks === 1 ? 'task' : 'tasks'} · ${pct(Math.round(100 * totals.tasks / total))} of all`),
        crewFact('Working time', duration(totals.workMs)), crewFact('Typical time', duration(typicalTime(memberRows))), crewFact('Tokens', tokens(totals.tokens)),
        crewFact('Accepted first time', firstTime(totals)), taskBreakdown(totals)]],
    () => ctx.set({ provider: pressed ? null : provider, limit: null }), { class: 'crew-card', 'aria-pressed': String(pressed), 'data-key': provider });
  };
  const left = allowanceLeft(ctx.state.usage?.claude);
  const modelRows = [...rows].sort((left, right) => right.tasks - left.tasks).map(item => row(`${item.provider}-${item.model}-${item.tier}`, [worker(item.provider), item.model ?? 'Not recorded', readable(item.tier), num(item.tasks), num(item.done), num(item.failed),
    duration(item.workMs), duration(item.medianMs), item.tokens ? tokens(item.tokens) : 'Not recorded', num(item.filesChanged), firstTime(item)]));
  return block('Crew', [h('p', { class: 'crew-scope' }, `${ctx.projectId ? projectName(ctx.project) : 'All projects'}, ${rangeLabel(ctx.analytics?.since ?? ctx.range)}. List filters don’t change these figures.`,
    h('span', { role: 'status', class: ctx.resourceError ? null : 'sr-only' },
      ctx.resourceError ? ` ${ctx.resourceError}` : !ctx.analytics || ctx.analytics.since !== ctx.range ? loading : '')),
  h('div', { class: 'grid crew-grid' }, card('codex'), card('ollama'), h('div', { class: 'crew-card', 'data-key': 'claude' }, h('strong', { class: 'crew-name' }, 'Claude'),
    reviews && [crewFigure(num(reviews.total), reviews.total === 1 ? ' review' : ' reviews'), crewFact('Accepted', num(reviews.accepted)), crewFact('Accepted with fixes', num(reviews.acceptedWithFixes)),
      crewFact('Sent back', num(reviews.rejected))], crewFact('Allowance left', left == null ? 'Not available' : pct(left)),
    h('small', {}, 'Claude\'s own tokens are not recorded.'))),
  h('p', { class: 'crew-total' }, ctx.analytics && `${num(total)} ${total === 1 ? 'task' : 'tasks'} · ${duration(sum(rows, 'workMs'))} of work · ${tokens(sum(rows, 'tokens'))} tokens`),
  ctx.advanced && block('By model', modelRows.length ? table(['Worker', 'Model', 'Tier', 'Tasks', 'Finished', 'Problems', 'Working time', 'Typical time',
    'Tokens', 'Files changed', 'Accepted first time'], modelRows, 'By model') : h('p', {}, ctx.analytics ? 'No tasks in this range' : ctx.resourceError ? 'Crew figures unavailable' : loading))],
  select('Range', range, [['today', 'Today'], ['7d', '7 days'], ['30d', '30 days']], value => ctx.set({ since: value })));
}

export function keepTaskFilters(params, jobs, byId, advanced) {
  for (const key of taskFilters) {
    if (!jobs.some(job => job[key] === params.get(key))) params.delete(key);
  }
  const status = params.get('status');
  if (status !== 'all' && !jobs.some(job => jobGroup(job) === status)) params.delete('status');
  const query = params.get('q');
  if (query && !jobs.some(job => matchesTask(query, job, byId))) params.delete('q');
  const filters = advanced ? taskFilters : ['provider'];
  const count = jobs.filter(job => (!params.get('q') || matchesTask(params.get('q'), job, byId)) &&
    (!params.has('status') || status === 'all' || jobGroup(job) === status) &&
    filters.every(key => !params.has(key) || params.get(key) === job[key])).length;
  if (count <= 50 || !(Number(params.get('limit')) > 50)) params.delete('limit');
}

export function viewTasks(ctx) {
  const query = ctx.params.get('q') ?? '';
  const status = ctx.params.get('status') ?? 'all';
  const filters = ctx.advanced ? taskFilters : ['provider'];
  const labels = { provider: 'Worker', tier: 'Tier', category: 'Category', session: 'Session' };
  const filtered = ctx.jobs.filter(job => matchesTask(query, job, ctx.byId) &&
    filters.every(key => !ctx.params.get(key) || ctx.params.get(key) === job[key]));
  const grouped = !ctx.projectId && (ctx.params.get('group') ? ctx.params.get('group') === 'project' : new Set(ctx.jobs.map(job => job.projectId)).size > 1);
  const showProject = !ctx.projectId && !grouped;
  const columns = [...basic.filter(([key]) => key !== 'project' || showProject), ...(ctx.advanced ? advanced : [])];
  const sort = ctx.params.get('sort') ?? '-when';
  const sortKey = sort.replace(/^-/, '');
  const value = columns.find(([key]) => key === sortKey)?.[2] ?? (job => timestamp(jobTime(job)) || 0);
  const selected = filtered.filter(job => status === 'all' || jobGroup(job) === status)
    .sort((left, right) => compare(value(left), value(right)) * (sort.startsWith('-') ? -1 : 1));
  const count = Math.max(50, Number(ctx.params.get('limit')) || 50);
  const displayed = selected.slice(0, count);
  const byProject = new Map();
  for (const job of displayed) {
    const key = grouped ? job.projectId : '';
    if (!byProject.has(key)) byProject.set(key, []);
    byProject.get(key).push(job);
  }
  const controls = h('div', { class: 'toolbar', 'data-key': 'filters' }, search('Search tasks', query, input => ctx.set({ q: input, limit: null }, true)),
    filters.map(key => select(labels[key], ctx.params.get(key) ?? '', [['', key === 'category' ? 'All categories' : `All ${labels[key].toLowerCase()}s`], ...[...new Set(ctx.jobs.map(job => job[key]).filter(Boolean))]
      .sort().map(id => [id, key === 'provider' ? worker(id) : key === 'session' ? id : readable(id)])], input => ctx.set({ [key]: input, limit: null }))),
    !ctx.projectId && h('label', { class: 'check' }, h('input', { type: 'checkbox', checked: grouped, onchange: event => ctx.set({ group: event.currentTarget.checked ? 'project' : 'none' }) }), 'Group by project'));
  const tabs = h('div', { class: 'toolbar', role: 'group', 'aria-label': 'Task status', 'data-key': 'status' }, Object.entries(groups).map(([key, label]) =>
    button(`${label} · ${num(key === 'all' ? filtered.length : filtered.filter(job => jobGroup(job) === key).length)}`, () => ctx.set({ status: key === 'all' ? null : key, limit: null }), { 'aria-pressed': String(key === status), class: key === status ? 'primary' : null })));
  const headers = columns.map(([key, name]) => ctx.advanced ? button(`${name}${sortKey === key ? sort.startsWith('-') ? ' ↓' : ' ↑' : ''}`,
    () => ctx.set({ sort: sortKey === key && !sort.startsWith('-') ? `-${key}` : key })) : name);
  const tables = [...byProject].map(([id, jobs]) => {
    const body = table(headers, jobs.map(job => taskRow(job, ctx, showProject)), id ? `${projectName(ctx.byId.get(id))} tasks` : 'Tasks');
    body.classList.add('tasks-table');
    body.setAttribute('data-key', `tasks-${id}`);
    return id ? block(chip(ctx.byId.get(id), ctx.projectHref(id, 'tasks')), body, h('small', {}, `${num(jobs.length)} shown`), `project-${id}`) : body;
  });
  return [heading('Tasks', 'Find work in progress, ready to review, or already finished.'), crewBlock(ctx), controls, tabs,
    ...(tables.length ? tables : [empty('No tasks to show', ctx.jobs.length ? 'Try changing the search or filters.' : 'Start work with the crew to see your tasks here.')]),
    selected.length > count && button(`Show more · ${num(selected.length - count)} remaining`, () => ctx.set({ limit: count + 50 }), { 'data-key': 'more' })];
}
