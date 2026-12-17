import { alertRow, block, chip, empty, facts, modelBadge, pill } from './components.js';
import { byHealth, dayLabel, duration, finite, h, jobDuration, jobGroup, jobName, jobTime, list, num, pct, projectName, quantile, ratio, timestamp, tokens, when, worker } from './lib.js';
import { projectCard, projectTable, projectSummary, dependencies } from './view-projects.js';
import { dailyChart } from './view-insights.js';

function runningItem(job, ctx) {
  const elapsed = jobDuration(job) ?? (finite(job.startTs) ? Math.max(0, Date.now() - job.startTs) : null);
  const typical = ctx.state.typicalMs?.[job.tier];
  return h('article', { class: 'running-item', 'data-key': job.id }, h('div', { class: 'section-heading' },
    h('a', { href: ctx.taskHref(job.id) }, jobName(job)), !ctx.projectId && chip(ctx.byId.get(job.projectId), ctx.projectHref(job.projectId, 'home'))),
  h('div', { class: 'item-meta' }, pill(job.status), worker(job.provider), modelBadge(job, ctx.advanced), elapsed != null && h('span', { class: 'muted' }, `${duration(elapsed)} elapsed`)),
  finite(typical) && typical > 0 && h('small', {}, elapsed > typical ? 'Taking longer than usual' : `Usually about ${duration(typical)}`),
  finite(typical) && typical > 0 && finite(elapsed) && h('progress', { max: typical, value: Math.min(typical, elapsed), 'aria-label': 'Elapsed time compared with typical duration', 'aria-valuetext': `${duration(elapsed)} elapsed; usually about ${duration(typical)}` }));
}

function recent(ctx) {
  const groups = new Map();
  const jobs = ctx.jobs.filter(job => finite(timestamp(job.endTs ?? job.ended ?? jobTime(job))))
    .sort((left, right) => timestamp(right.endTs ?? right.ended ?? jobTime(right)) - timestamp(left.endTs ?? left.ended ?? jobTime(left))).slice(0, 12);
  const verbs = { running: 'is working on', waiting: 'is waiting to start', review: 'finished', finished: 'finished', problems: 'could not complete' };
  for (const job of jobs) {
    const label = dayLabel(timestamp(job.endTs ?? job.ended ?? jobTime(job)));
    if (!groups.has(label)) groups.set(label, []);
    groups.get(label).push(h('div', { class: 'section-heading activity-row', 'data-key': job.id }, h('span', {}, `${worker(job.provider)} ${verbs[jobGroup(job)]} `,
      h('a', { href: ctx.taskHref(job.id) }, jobName(job))), h('small', { class: 'item-meta' }, !ctx.projectId && chip(ctx.byId.get(job.projectId), ctx.projectHref(job.projectId, 'home')), when(job.endTs ?? jobTime(job)))));
  }
  return groups.size ? h('div', { class: 'panel' }, [...groups].map(([label, items]) => h('div', { class: 'stack', 'data-key': label }, h('h3', { class: 'muted' }, label), items)))
    : empty('No recent activity', 'Start a task and its progress will appear here.');
}

function figures(ctx) {
  const stats = (ctx.projectId ? [ctx.project] : ctx.projects).map(project => project?.stats).filter(Boolean);
  const sum = key => stats.length ? stats.reduce((total, sample) => total + (sample[key] ?? 0), 0) : null;
  const reviewed = sum('accepted') + sum('acceptedWithFixes') + sum('rejected');
  const failed = sum('failed');
  const done = sum('done');
  const timings = list(ctx.analytics?.durations).flatMap(group => list(group.values));
  return h('div', { class: 'panel', 'data-key': 'figures' }, facts([['Tasks in 7 days', num(sum('tasks'))], ['Finished without errors', pct(ratio(done, done + failed))],
    ['Accepted first time', pct(ratio(sum('accepted'), reviewed))], ['Typical time', duration(quantile(timings, .5) ?? ctx.project?.stats?.medianMs)], ['Tokens', tokens(sum('tokens'))]]));
}

export function viewHome(ctx) {
  const running = ctx.jobs.filter(job => jobGroup(job) === 'running');
  const rank = { critical: 0, warning: 1, info: 2 };
  const alerts = ctx.alerts.filter(alert => !alert.dismissed).sort((left, right) => (rank[left.severity] ?? 2) - (rank[right.severity] ?? 2));
  const needs = alerts.filter(alert => alert.severity !== 'info').length;
  const projects = ctx.projects.filter(project => !project.archived).sort(byHealth);
  const runningProjects = new Set(running.map(job => job.projectId));
  const suffix = !ctx.projectId && runningProjects.size === 1 ? ` in ${projectName(ctx.byId.get(running[0].projectId))}` : '';
  const headline = needs ? `${num(needs)} ${needs === 1 ? 'thing needs' : 'things need'} you.` : running.length
    ? `All quiet. ${num(running.length)} ${running.length === 1 ? 'task is' : 'tasks are'} running${suffix}.` : 'All quiet. Nothing is running right now.';
  const main = [
    ctx.advanced && figures(ctx),
    ctx.advanced && block('Tasks per day', h('div', { class: 'panel' }, dailyChart(list(ctx.analytics?.daily), 7))),
    alerts.length > 0 && block('Needs you', h('div', { class: 'panel rows' }, alerts.slice(0, 5).map(alert => alertRow(alert, ctx))),
      h('a', { href: ctx.href(ctx.projectId, 'alerts') }, alerts.length > 5 ? `See all ${num(alerts.length)}` : 'Open alerts')),
    running.length > 0 && block('Running now', h('div', { class: 'grid' }, running.map(job => runningItem(job, ctx)))),
    !ctx.projectId && block('Projects', projects.length ? ctx.advanced ? projectTable(projects, ctx) : h('div', { class: 'grid' }, projects.map(project => projectCard(project, ctx)))
      : empty('No active projects', 'Start a task in a repository to add it here.'), h('a', { href: ctx.href(null, 'projects', { archived: '1' }) }, 'Browse including archived')),
    ...(ctx.project ? dependencies(ctx.project, ctx) : [])].filter(Boolean);
  return [ctx.project && projectSummary(ctx.project, ctx),
    h(ctx.project ? 'p' : 'h1', { class: 'headline', 'aria-live': 'polite', 'data-key': 'headline' }, headline),
    h('div', { class: main.length ? 'home' : null, 'data-key': 'home' }, main.length > 0 && h('div', { class: 'home-main' }, main), block('Recent activity', recent(ctx)))];
}
