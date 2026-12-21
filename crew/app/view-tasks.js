import { block, button, chip, crewBoard, empty, heading, row, search, select, table, taskRow } from './components.js';
import { countFiles, duration, h, jobDuration, jobGroup, jobName, jobTime, list, matches, num, pct, projectName, readable, timestamp, tokens, worker } from './lib.js';
import { allowanceLeft } from './view-system.js';

const groups = { all: 'All', running: 'Running', waiting: 'Waiting', review: 'Needs review', problems: 'Problems', finished: 'Finished' };
const basicFilters = ['provider', 'model', 'effort'];
const taskFilters = [...basicFilters, 'tier', 'category', 'session'];
const labels = { provider: 'Worker', model: 'Model', effort: 'Effort', tier: 'Tier', category: 'Category', session: 'Session' };
const filterLabel = (key, value) => key === 'provider' ? worker(value) : ['category', 'tier'].includes(key) ? readable(value) : value;
const taskGroup = job => ['cancelled', 'canceled'].includes(job.status) ? 'finished' : jobGroup(job);
const matchesTask = (query, job, byId) => matches(query, jobName(job), job.id, byId.get(job.projectId)?.name);
const taskStamp = job => timestamp(job.endTs ?? job.ended ?? jobTime(job));
const columnsFor = (showProject, advanced) => [
  ['status', 'Status', job => job.status], ['name', 'Task', jobName], ...(showProject ? [['project', 'Project', job => job.projectId]] : []),
  ['worker', 'Worker', job => worker(job.provider)], ['model', 'Model', job => job.model],
  ...(advanced ? [['effort', 'Effort', job => job.effort], ['tier', 'Tier', job => job.tier]] : []),
  ['when', 'When', taskStamp], ['duration', 'Duration', jobDuration], ['files', 'Files', countFiles],
  ...(advanced ? [['tokens', 'Tokens', job => job.tokens], ['verdict', 'Verdict', job => job.verdict?.result], ['id', 'ID', job => job.id]] : [])];
const compare = (left, right) => typeof left === 'number' && typeof right === 'number' ? left - right : String(left ?? '').localeCompare(String(right ?? ''));
const sum = (rows, field) => rows.reduce((total, row) => total + (row[field] ?? 0), 0);
const reviewCount = row => row.accepted + row.acceptedWithFixes + row.rejected;
const firstTime = row => reviewCount(row) ? `${num(row.accepted)} of ${num(reviewCount(row))} reviewed` : 'Not reviewed yet';
const ranges = [['today', 'Today'], ['7d', '7 days'], ['30d', '30 days'], ['all', 'All time']];
const rangeLabel = range => range.endsWith('d') ? `last ${range.slice(0, -1)} days` : 'today (rounded to the hour)';

function filterChip(key, jobs, ctx) {
  const selected = ctx.params.get(key);
  const set = value => ctx.set({ [key]: value, limit: null });
  if (selected) return button(`${labels[key]}: ${filterLabel(key, selected)} ×`, () => set(null), {
    class: 'filter-chip', 'data-key': key, title: filterLabel(key, selected), 'aria-label': `Remove ${labels[key]} filter: ${filterLabel(key, selected)}` });
  const counts = new Map();
  for (const job of jobs) if (job[key]) counts.set(job[key], (counts.get(job[key]) ?? 0) + 1);
  return h('details', { class: 'task-filter', 'data-key': key }, h('summary', { class: 'button filter-chip' }, labels[key]),
    h('div', { class: 'filter-options' }, counts.size ? [...counts].sort(([left], [right]) => filterLabel(key, left).localeCompare(filterLabel(key, right)))
      .map(([value, count]) => button(`${filterLabel(key, value)} · ${num(count)}`, () => set(value), { 'data-key': value, title: filterLabel(key, value) })) : h('span', {}, 'No values in this range')));
}

function typicalTime(rows) {
  const timed = rows.filter(row => row.medianMs != null).sort((left, right) => left.medianMs - right.medianMs);
  const samples = sum(timed, 'tasks');
  let seen = 0;
  return timed.find(row => (seen += row.tasks) >= samples / 2)?.medianMs;
}

const crewFact = (label, value) => h('span', { class: 'crew-fact' }, label, h('strong', {}, value));
const crewFigure = (value, label) => h('span', { class: 'crew-figure' }, h('strong', {}, value), label);

function taskBreakdown(row) {
  const segments = [['Finished', row.done, 'good'], ['Problems', row.failed, 'critical'], ['Couldn\'t start', row.refused, 'serious'],
    ['Cancelled', row.cancelled, 'muted'], ['Running, starting or waiting', row.running + row.starting + row.queued, 'neutral']];
  let offset = 0;
  return h('svg:svg', { class: 'crew-bar', viewBox: `0 0 ${row.tasks} 1`, preserveAspectRatio: 'none', role: 'img',
    'aria-label': segments.map(([label, count]) => `${label}: ${num(count)}`).join(', ') }, segments.map(([, count, color]) => {
    const start = offset;
    offset += count;
    return h('svg:rect', { x: start, width: count, height: 1, fill: `var(--${color})` });
  }));
}

function crewBlock(ctx) {
  const analytics = ctx.analytics?.since === ctx.range ? ctx.analytics : null;
  const rows = list(analytics?.members);
  const reviews = analytics?.reviews;
  const total = sum(rows, 'tasks');
  const loading = ctx.analytics ? 'Loading new range…' : 'Loading crew figures…';
  const card = provider => {
    const memberRows = rows.filter(row => row.provider === provider);
    const totals = Object.fromEntries(['tasks', 'done', 'failed', 'refused', 'cancelled', 'running', 'starting', 'queued', 'tokens', 'workMs', 'accepted', 'acceptedWithFixes', 'rejected']
      .map(field => [field, sum(memberRows, field)]));
    const pressed = ctx.params.get('provider') === provider;
    return button([h('strong', { class: 'crew-name' }, worker(provider)), !analytics ? (ctx.resourceError ? 'Crew figures unavailable' : loading) : !totals.tasks
      ? 'No tasks in this range' : [crewFigure(num(totals.tasks), ` ${totals.tasks === 1 ? 'task' : 'tasks'} · ${pct(Math.round(100 * totals.tasks / total))} of all`),
        crewFact('Working time', duration(totals.workMs)), crewFact('Typical time', duration(typicalTime(memberRows))), crewFact('Tokens', tokens(totals.tokens)),
        crewFact('Accepted first time', firstTime(totals)), totals.cancelled > 0 && crewFact('Cancelled', num(totals.cancelled)), taskBreakdown(totals)]],
    () => ctx.set({ provider: pressed ? null : provider, limit: null }), { class: 'crew-card', 'aria-pressed': String(pressed), 'data-key': provider });
  };
  const left = allowanceLeft(ctx.state.usage?.claude);
  const modelRows = [...rows].sort((left, right) => right.tasks - left.tasks).map(item => row(`${item.provider}-${item.model}-${item.tier}`, [worker(item.provider), item.model ?? 'Not recorded', readable(item.tier), num(item.tasks), num(item.done), num(item.failed), num(item.cancelled ?? 0),
    duration(item.workMs), duration(item.medianMs), item.tokens ? tokens(item.tokens) : 'Not recorded', num(item.filesChanged), firstTime(item)]));
  return block('Crew', [h('p', { class: 'crew-scope' }, `${ctx.projectId ? projectName(ctx.project) : 'All projects'}, ${rangeLabel(ctx.range)}. Active and waiting tasks are always included. List filters don’t change these figures.`,
    h('span', { role: 'status', class: ctx.resourceError ? null : 'sr-only' },
      ctx.resourceError ? ` ${ctx.resourceError}` : !analytics ? loading : '')),
  h('div', { class: 'grid crew-grid' }, card('codex'), card('ollama'), h('div', { class: 'crew-card', 'data-key': 'claude' }, h('strong', { class: 'crew-name' }, 'Claude'),
    reviews && [crewFigure(num(reviews.total), reviews.total === 1 ? ' review' : ' reviews'), crewFact('Accepted', num(reviews.accepted)), crewFact('Accepted with fixes', num(reviews.acceptedWithFixes)),
      crewFact('Sent back', num(reviews.rejected))], crewFact('Allowance left', left == null ? 'Not available' : pct(left)),
    h('small', {}, 'Claude\'s own tokens are not recorded.'))),
  h('p', { class: 'crew-total' }, analytics && `${num(total)} ${total === 1 ? 'task' : 'tasks'} · ${duration(sum(rows, 'workMs'))} of work · ${tokens(sum(rows, 'tokens'))} tokens`),
  ctx.advanced && block('By model', modelRows.length ? table(['Worker', 'Model', 'Tier', 'Tasks', 'Finished', 'Problems', 'Cancelled', 'Working time', 'Typical time',
    'Tokens', 'Files changed', 'Accepted first time'], modelRows, 'By model') : h('p', {}, analytics ? 'No tasks in this range' : ctx.resourceError ? 'Crew figures unavailable' : loading))]);
}

export function keepTaskFilters(params, jobs, byId, advanced) {
  for (const key of ['provider', 'tier', 'category', 'session']) {
    if (!jobs.some(job => job[key] === params.get(key))) params.delete(key);
  }
  const status = params.get('status');
  if (status !== 'all' && !jobs.some(job => taskGroup(job) === status)) params.delete('status');
  const query = params.get('q');
  if (query && !jobs.some(job => matchesTask(query, job, byId))) params.delete('q');
  const filters = advanced ? taskFilters : basicFilters;
  const count = jobs.filter(job => (!params.get('q') || matchesTask(params.get('q'), job, byId)) &&
    (!params.has('status') || status === 'all' || taskGroup(job) === status) &&
    filters.every(key => !params.has(key) || params.get(key) === job[key])).length;
  if (count <= 50 || !(Number(params.get('limit')) > 50)) params.delete('limit');
}

export function viewTasks(ctx) {
  const query = ctx.params.get('q') ?? '';
  const status = ctx.params.get('status') ?? 'all';
  const filters = ctx.advanced ? taskFilters : basicFilters;
  const allTime = ctx.params.get('since') === 'all';
  const range = allTime ? 'all' : ctx.range.endsWith('h') ? 'today' : ctx.range;
  const now = (ctx.analytics?.since === ctx.range ? ctx.analytics.generatedTs : null) ?? Date.now();
  const cutoff = now - Number(ctx.range.slice(0, -1)) * (ctx.range.endsWith('d') ? 86400000 : 3600000);
  const inRange = allTime ? ctx.jobs : ctx.jobs.filter(job => ['running', 'waiting'].includes(taskGroup(job)) || taskStamp(job) >= cutoff);
  const filtered = inRange.filter(job => matchesTask(query, job, ctx.byId) &&
    filters.every(key => !ctx.params.get(key) || ctx.params.get(key) === job[key]));
  const grouped = !ctx.projectId && (ctx.params.get('group') ? ctx.params.get('group') === 'project' : new Set(inRange.map(job => job.projectId)).size > 1);
  const showProject = !grouped;
  const columns = columnsFor(showProject, ctx.advanced);
  const sort = ctx.params.get('sort') ?? '-when';
  const sortKey = sort.replace(/^-/, '');
  const value = columns.find(([key]) => key === sortKey)?.[2] ?? taskStamp;
  const selected = filtered.filter(job => status === 'all' || taskGroup(job) === status)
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
    filters.map(key => filterChip(key, inRange, ctx)),
    (query || status !== 'all' || taskFilters.some(key => ctx.params.has(key))) && button('Clear filters', () =>
      ctx.set(Object.fromEntries([...taskFilters, 'q', 'status', 'limit'].map(key => [key, null])))),
    !ctx.projectId && h('label', { class: 'check' }, h('input', { type: 'checkbox', checked: grouped, onchange: event => ctx.set({ group: event.currentTarget.checked ? 'project' : 'none' }) }), 'Group by project'));
  const tabs = h('div', { class: 'toolbar', role: 'group', 'aria-label': 'Task status', 'data-key': 'status' }, Object.entries(groups).map(([key, label]) =>
    button(`${label} · ${num(key === 'all' ? filtered.length : filtered.filter(job => taskGroup(job) === key).length)}`, () => ctx.set({ status: key === 'all' ? null : key, limit: null }), { 'aria-pressed': String(key === status), class: key === status ? 'primary' : null })));
  const headers = columns.map(([key, name]) => ctx.advanced ? button(`${name}${sortKey === key ? sort.startsWith('-') ? ' ↓' : ' ↑' : ''}`,
    () => ctx.set({ sort: sortKey === key && !sort.startsWith('-') ? `-${key}` : key })) : name);
  const tables = [...byProject].map(([id, jobs]) => {
    const body = table(headers, jobs.map(job => taskRow(job, ctx, showProject)), id ? `${projectName(ctx.byId.get(id))} tasks` : 'Tasks');
    body.classList.add('tasks-table');
    if (ctx.advanced) body.classList.add('tasks-table-advanced');
    body.firstElementChild.prepend(h('colgroup', {}, columns.map(([key]) => h('col', { 'data-key': key }))));
    body.setAttribute('data-key', `tasks-${id}`);
    return id ? block(chip(ctx.byId.get(id), ctx.projectHref(id, 'tasks')), body, h('small', {}, `${num(jobs.length)} shown`), `project-${id}`) : body;
  });
  const summary = `${num(selected.length)} ${selected.length === 1 ? 'task' : 'tasks'} ${allTime ? 'in total' : range === 'today' ? 'today' : `in the ${rangeLabel(ctx.range)}`}`;
  return [heading('Tasks', 'Find work in progress, ready to review, or already finished.', select('Range', range, ranges, value => ctx.set({ since: value, limit: null }))),
    crewBoard(ctx), crewBlock(ctx), controls, tabs, block(summary, tables.length ? tables : empty('No tasks to show', ctx.jobs.length ? 'Try changing the range, search or filters.' : 'Start work with the crew to see your tasks here.'), null, 'task-list'),
    selected.length > count && button(`Show more · ${num(selected.length - count)} remaining`, () => ctx.set({ limit: count + 50 }), { 'data-key': 'more' })];
}
