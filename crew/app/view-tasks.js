import { block, button, chip, empty, heading, search, select, table, taskRow } from './components.js';
import { countFiles, h, jobDuration, jobGroup, jobName, jobTime, matches, num, projectName, readable, timestamp, worker } from './lib.js';

const groups = { all: 'All', running: 'Running', waiting: 'Waiting', review: 'Needs review', problems: 'Problems', finished: 'Finished' };
const taskFilters = ['provider', 'tier', 'category', 'session'];
const matchesTask = (query, job, byId) => matches(query, jobName(job), job.id, byId.get(job.projectId)?.name);
const basic = [['status', 'Status', jobGroup], ['name', 'Task', jobName], ['project', 'Project', job => job.projectId], ['worker', 'Worker', job => worker(job.provider)],
  ['when', 'When', job => timestamp(jobTime(job)) || 0], ['duration', 'Duration', jobDuration], ['files', 'Files changed', countFiles]];
const advanced = [['id', 'ID', job => job.id], ['tier', 'Tier / model', job => `${job.tier ?? ''} ${job.model ?? ''}`],
  ['verdict', 'Verdict', job => job.verdict?.result], ['tokens', 'Tokens', job => job.tokens]];
const compare = (left, right) => typeof left === 'number' && typeof right === 'number' ? left - right : String(left ?? '').localeCompare(String(right ?? ''));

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
    filters.map(key => select(labels[key], ctx.params.get(key) ?? '', [['', `All ${labels[key].toLowerCase()}s`], ...[...new Set(ctx.jobs.map(job => job[key]).filter(Boolean))]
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
  return [heading('Tasks', 'Find work in progress, ready to review, or already finished.'), controls, tabs,
    ...(tables.length ? tables : [empty('No tasks to show', ctx.jobs.length ? 'Try changing the search or filters.' : 'Start work with the crew to see your tasks here.')]),
    selected.length > count && button(`Show more · ${num(selected.length - count)} remaining`, () => ctx.set({ limit: count + 50 }), { 'data-key': 'more' })];
}
