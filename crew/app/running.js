import { activeTask, finite, list, projectName, text } from './lib.js';

export const UNASSIGNED = 'none';
export const NO_MODEL = 'unrecorded';

export const modelKey = job => text(job.model, '') || NO_MODEL;
const startOrder = job => finite(job.startTs) ? job.startTs : Infinity;

// Running tasks grouped by project. A task whose project is missing or unknown goes to its own group.
// Projects with nothing running are listed (with no tasks) only while no filter is set.
export function groupRunning(jobs, projects, { project = '', model = '' } = {}) {
  const known = new Map(list(projects).filter(item => item.id).map(item => [item.id, item]));
  const active = list(jobs).filter(job => job.id && activeTask(job.status));
  const groupId = job => known.has(job.projectId) ? job.projectId : UNASSIGNED;
  const shown = active.filter(job => (!project || groupId(job) === project) && (!model || modelKey(job) === model));
  const byGroup = new Map();
  for (const job of shown) byGroup.set(groupId(job), [...(byGroup.get(groupId(job)) ?? []), job]);
  const groups = [...byGroup].map(([id, tasks]) => ({ id, project: known.get(id) ?? null, tasks: tasks.sort((left, right) => startOrder(left) - startOrder(right)) }));
  if (!project && !model) {
    for (const item of known.values()) if (!item.archived && !byGroup.has(item.id)) groups.push({ id: item.id, project: item, tasks: [] });
  }
  const label = group => group.project ? projectName(group.project) : 'No project assigned';
  groups.sort((left, right) => Boolean(right.tasks.length) - Boolean(left.tasks.length) || (left.id === UNASSIGNED) - (right.id === UNASSIGNED)
    || right.tasks.length - left.tasks.length || label(left).localeCompare(label(right)));
  const models = new Map(active.map(job => [modelKey(job), job.model]));
  return { groups, total: shown.length, totalActive: active.length,
    projects: [...new Set(active.map(groupId))].map(id => [id, id === UNASSIGNED ? 'No project assigned' : projectName(known.get(id))]),
    models: [...models].map(([key, name]) => [key, name || 'Model not recorded']) };
}
