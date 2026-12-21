import { button, empty, heading, modelBadge, pill, refreshBar, row, select, table, tile } from './components.js';
import { crewElapsed, finite, h, icon, jobName, num, parentFolder, phaseName, projectName, timeLabel } from './lib.js';
import { NO_MODEL, groupRunning } from './running.js';

// Groups the user has folded away; kept here so a refresh does not reopen them.
const folded = new Set();

function taskRow(job, ctx) {
  const started = finite(job.startTs) ? timeLabel(job.startTs, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }) : 'Not recorded';
  return row(job.id, [h('a', { href: ctx.taskHref(job.id) }, jobName(job)),
    modelBadge(job, ctx.advanced, () => ctx.set({ model: job.model || NO_MODEL })),
    h('span', { class: 'item-meta' }, pill(job.status), h('small', {}, phaseName(job.phase ?? 'worker_run'))),
    started, h('span', { 'data-crew-start': finite(job.startTs) ? job.startTs : null }, crewElapsed(job.startTs))]);
}

function groupPanel(group, ctx) {
  const open = !folded.has(group.id);
  const count = group.tasks.length;
  const name = group.project ? projectName(group.project) : 'No project assigned';
  const folder = group.project && ctx.duplicate(group.project) ? parentFolder(group.project) : '';
  const panelId = `running-${group.id}`;
  return h('section', { class: 'panel running-group', 'data-key': group.id },
    h('div', { class: 'section-heading' },
      count ? button([icon(open ? 'down' : 'next'), tile(group.project), h('strong', {}, name), folder && h('small', { class: 'muted truncate' }, folder)], () => { open ? folded.add(group.id) : folded.delete(group.id); ctx.rerender(); },
        { class: 'running-toggle', 'aria-expanded': String(open), 'aria-controls': panelId })
        : h('span', { class: 'running-toggle idle' }, tile(group.project), h('strong', {}, name), folder && h('small', { class: 'muted truncate' }, folder)),
      h('span', { class: 'badge', 'aria-label': `${num(count)} active ${count === 1 ? 'task' : 'tasks'}` }, num(count))),
    count ? open && h('div', { id: panelId }, table(['Task', 'Model', 'Status', 'Started', 'Elapsed'], group.tasks.map(job => taskRow(job, ctx)), `Running tasks in ${name}`))
      : h('p', { class: 'muted' }, 'No active tasks'),
    !group.project && h('small', { class: 'muted' }, 'These tasks have no project, or one the app does not know.'));
}

export function viewRunning(ctx) {
  const title = heading('Running now', 'Every task being worked on across all models, grouped by project.', refreshBar(ctx));
  if (!Array.isArray(ctx.state.jobs)) return [title, empty('Task telemetry unavailable', 'The server did not report any tasks. Use Refresh all, or check that crew app is running.')];
  const project = ctx.projectId ? '' : ctx.params.get('project') ?? '';
  const model = ctx.params.get('model') ?? '';
  const result = groupRunning(ctx.jobs, ctx.projects, { project, model });
  const keep = (options, value, label) => !value || options.some(([id]) => id === value) ? options : [...options, [value, `${label} (none running)`]];
  const named = result.projects.map(([id, label]) => [id, ctx.byId.get(id) && ctx.duplicate(ctx.byId.get(id)) ? `${label} · ${parentFolder(ctx.byId.get(id))}` : label]);
  const projects = keep(named, project, 'Project');
  const models = keep(result.models, model, model === NO_MODEL ? 'Model not recorded' : model);
  const filtering = Boolean(project || model);
  const projectCount = result.groups.filter(group => group.tasks.length).length;
  const summary = result.totalActive === 0 ? 'Nothing is running right now.'
    : `${num(result.total)}${filtering ? ` of ${num(result.totalActive)}` : ''} ${result.totalActive === 1 ? 'task' : 'tasks'} running across ${num(projectCount)} ${projectCount === 1 ? 'project' : 'projects'}.`;
  return [title,
    h('div', { class: 'toolbar', 'data-key': 'filters' }, !ctx.projectId && select('Project', project, [['', 'All projects'], ...projects], value => ctx.set({ project: value })),
      select('Model', model, [['', 'All models'], ...models], value => ctx.set({ model: value })),
      filtering && button('Clear filters', () => ctx.set({ project: null, model: null }))),
    h('p', { class: 'headline', role: 'status', 'data-key': 'summary' }, summary),
    result.groups.length ? h('div', { class: 'stack', 'data-key': 'groups' }, result.groups.map(group => groupPanel(group, ctx)))
      : empty(filtering ? 'No running tasks match these filters' : 'Nothing is running', filtering ? 'Clear the filters to see every running task.' : 'Tasks appear here as soon as a worker starts them.')];
}
