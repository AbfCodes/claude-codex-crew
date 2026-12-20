import { block, button, empty, heading, refreshBar, row, table } from './components.js';
import { chart } from './charts.js';
import { duration, finite, h, jobDuration, jobName, jobTime, latency, list, num, pct, phaseName, plainCause, quantile, ratio, readable, shortName, text, timeLabel, timestamp, worker } from './lib.js';

const ranges = [['24h', '24 hours'], ['7d', '7 days'], ['30d', '30 days']];
const hours = { '24h': 24, '7d': 168, '30d': 720 };
const plot = (title, graphic, note) => block(title, h('div', { class: 'panel' }, note && h('p', {}, note), graphic));
const labelsForTime = stamps => {
  const short = stamps.at(-1) - stamps[0] < 25 * 3600000 ? { hour: 'numeric', minute: '2-digit' } : { month: 'short', day: 'numeric' };
  return stamps.map(stamp => ({ stamp, text: timeLabel(stamp), short: timeLabel(stamp, short) }));
};
const chartNote = 'Run more tasks in this range to see a useful pattern here.';

const dayKey = date => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;

export function dailyChart(samples, count) {
  const days = new Map();
  for (let offset = count - 1; offset >= 0; offset--) {
    const date = new Date();
    date.setDate(date.getDate() - offset);
    days.set(dayKey(date), { done: 0, failed: 0, other: 0 });
  }
  for (const sample of samples) {
    if (!sample.day) continue;
    if (!days.has(sample.day)) days.set(sample.day, { done: 0, failed: 0, other: 0 });
    const totals = days.get(sample.day);
    totals.done += sample.done ?? 0;
    totals.failed += sample.failed ?? 0;
    totals.other += (sample.refused ?? 0) + (sample.other ?? 0);
  }
  const keys = [...days.keys()].sort();
  return chart('Tasks per day', keys.map(day => ({ text: timeLabel(`${day}T00:00:00`, { dateStyle: 'medium' }), short: timeLabel(`${day}T00:00:00`, { month: 'short', day: 'numeric' }) })),
    [['Finished', 'done', 'blue'], ["Couldn't start or still open", 'other', 'neutral'], ['Failed', 'failed', 'critical']].map(([label, key, color]) => ({ label, color, values: keys.map(day => days.get(day)[key]) })));
}

const timeseries = (title, samples, series, options) => {
  const ordered = samples.filter(sample => finite(sample.ts)).sort((left, right) => left.ts - right.ts);
  return chart(title, labelsForTime(ordered.map(sample => sample.ts)), series.map(([label, value]) => ({ label, values: ordered.map(value) })), { type: 'line', ...options });
};

function network(data) {
  const hosts = list(data.network);
  const ticks = [...new Set(hosts.flatMap(host => list(host.samples).map(sample => sample.ts)).filter(finite))].sort((left, right) => left - right);
  return chart('Network response time', labelsForTime(ticks), hosts.map(host => {
    const index = new Map(list(host.samples).map(sample => [sample.ts, sample]));
    return { label: text(host.host, 'Unknown host'), values: ticks.map(stamp => index.get(stamp)?.reachable === false ? null : index.get(stamp)?.ttfbMs),
      notes: ticks.map(stamp => index.get(stamp)?.reachable === false ? 'Unreachable' : null) };
  }), { type: 'line', format: latency });
}

function slowTasks(ctx, data) {
  const jobs = list(data.slowJobs);
  return jobs.length ? table(['Task', 'Tier / model', 'Duration', 'Why it took longer'], jobs.map((job, index) => row(job.jobId ?? index, [
    job.jobId ? h('a', { href: ctx.taskHref(job.jobId) }, jobName(ctx.jobs.find(item => item.id === job.jobId) ?? { name: job.jobId })) : '—',
    [job.tier, job.model].filter(Boolean).join(' / ') || '—', duration(job.totalMs), list(job.causes).map(plainCause).join(' ') || 'No cause recorded'])), 'Slowest tasks')
    : empty('No slow tasks recorded', 'When a task runs longer than usual, its timing and likely reason appear here.');
}

function scorecard(data, jobs) {
  const scores = list(data.scorecard);
  return scores.length ? table(['Model', 'Category', 'Coverage', 'Accepted', 'Accepted first time', 'Typical time'], scores.map((item, index) => {
    const known = jobs.filter(job => job.model === item.model && job.category === item.category);
    const count = item.reviewed ?? known.filter(job => ['accepted', 'accepted-with-fixes', 'rejected'].includes(job.verdict?.result)).length;
    const coverage = finite(item.reviewed) || known.length === item.jobs ? `${num(count)} of ${num(item.jobs)} reviewed` : `At least ${num(count)} of ${num(item.jobs)} reviewed`;
    return row(index, [text(item.model), readable(item.category), coverage,
      finite(item.acceptanceRate) ? pct(item.acceptanceRate * 100) : '—', finite(item.cleanRate) ? pct(item.cleanRate * 100) : '—', duration(item.medianMs)]);
  }), 'Model scorecard') : empty('No model scores yet', 'Record task verdicts to compare models.');
}

function advanced(ctx, data, jobs) {
  const durations = list(data.durations);
  const phases = list(data.phases).filter(task => Object.values(task.phases ?? {}).some(finite));
  return [block('Duration by tier', durations.length ? table(['Tier', 'Worker', 'Minimum', 'Median', '90th percentile', 'Maximum'], durations.map((group, index) =>
    row(index, [readable(group.tier), worker(group.provider), ...[0, .5, .9, 1].map(fraction => duration(quantile(list(group.values), fraction)))])), 'Duration by tier') : empty('No tier timings yet', chartNote)),
  plot('Recent task phases', chart('Recent task phases', phases.map(task => ({ text: jobName(ctx.jobs.find(job => job.id === task.jobId) ?? { name: task.jobId }), short: text(task.jobId, 'Task').slice(-4) })),
    [...new Set(phases.flatMap(task => Object.keys(task.phases ?? {})))].map(name => ({ label: phaseName(name), values: phases.map(task => task.phases?.[name]) })), { format: duration })),
  plot('Queue wait', timeseries('Queue wait', list(data.queueWait), [['Wait', sample => sample.ms]], { format: duration })),
  plot('Tokens per second, including prompt', chart('Model throughput', list(data.tokensPerSec).map(item => ({ text: text(item.model), short: shortName(text(item.model)) })),
    [{ label: 'Tokens per second', values: list(data.tokensPerSec).map(item => item.median) }])),
  block('Model scorecard', scorecard(data, jobs)),
  h('h2', { 'data-key': 'shared-heading' }, 'Shared by all projects'),
  plot('Computer utilization', timeseries('Computer utilization', list(data.system), [['CPU', sample => sample.cpuPct], ['GPU', sample => sample.gpuUtilPct],
    ['RAM', sample => ratio(sample.ramUsedMB, sample.ramTotalMB)], ['VRAM', sample => ratio(sample.vramUsedMB, sample.vramTotalMB)]],
  { maximum: 100, format: pct, markers: list(data.jobMarkers).map(marker => ({ stamp: marker.startTs, label: jobName(ctx.jobs.find(job => job.id === marker.jobId) ?? { name: marker.jobId }) })) })),
  plot('Network response time', network(data), 'An HTTP response below 500 means the host was reached, even if the probe was not authorized.'),
  plot('Bandwidth', timeseries('Bandwidth', list(data.bandwidth), [['Mbps', sample => sample.mbps]], { format: value => finite(value) ? `${num(value)} Mbps` : '—' }))];
}

export function viewInsights(ctx) {
  const data = ctx.analytics ?? {};
  const range = ctx.range;
  const cutoff = (data.generatedTs ?? Date.now()) - hours[range] * 3600000;
  const jobs = ctx.jobs.filter(job => timestamp(jobTime(job)) >= cutoff);
  const samples = list(data.daily);
  const total = samples.reduce((sum, sample) => sum + (sample.done ?? 0) + (sample.failed ?? 0) + (sample.refused ?? 0) + (sample.other ?? 0), 0);
  const done = samples.reduce((sum, sample) => sum + (sample.done ?? 0), 0);
  const durations = new Map();
  for (const group of list(data.durations)) {
    const name = worker(group.provider);
    durations.set(name, [...(durations.get(name) ?? []), ...list(group.values)]);
  }
  if (!durations.size) for (const job of jobs.filter(job => job.status === 'done' && finite(jobDuration(job)))) {
    const name = worker(job.provider);
    durations.set(name, [...(durations.get(name) ?? []), jobDuration(job)]);
  }
  const outcomes = ['accepted', 'accepted-with-fixes', 'rejected', null].map(result => jobs.filter(job => job.status === 'done' && (job.verdict?.result ?? null) === result).length);
  const enough = total >= 5 || jobs.length >= 5;
  const typical = [...durations].map(([name, times]) => [name, quantile(times, .5)]).filter(([, value]) => finite(value));
  const quality = outcomes.slice(0, 3).reduce((sum, value) => sum + value, 0);
  return [heading('Insights', 'See how much gets done, how long it takes, and how often it needs another pass.', refreshBar(ctx)),
    h('div', { class: 'toolbar', role: 'group', 'aria-label': 'Time range', 'data-key': 'range' }, ranges.map(([id, label]) =>
      button(label, () => ctx.set({ since: id }), { 'aria-pressed': String(id === range), class: id === range ? 'primary' : null }))),
    ctx.resourceError && h('p', { class: 'connection' }, ctx.resourceError),
    !ctx.analytics && empty('Waiting for analytics', 'Task and computer summaries appear here once the server responds.'),
    ctx.analytics && (enough ? plot('How much got done', dailyChart(samples, hours[range] / 24 + (range === '24h' ? 1 : 0)), `${num(done)} of ${num(total)} recorded tasks finished in this range.`) : block('How much got done', empty('Fewer than five tasks', chartNote))),
    ctx.analytics && (enough ? plot('How long things take', chart('Typical time by worker', typical.map(([name]) => name), [{ label: 'Typical time', values: typical.map(([, ms]) => ms) }], { format: duration }),
      typical.length ? typical.map(([name, ms]) => `${name} typically takes ${duration(ms)}`).join('; ') + '.' : 'No finished task timings were recorded.') : block('How long things take', empty('Not enough tasks to compare', chartNote))),
    ctx.analytics && (enough ? plot('How good the work is', chart('Review outcomes', [{ text: 'Accepted first time', short: 'First time' }, { text: 'Needed fixes', short: 'Fixed' }, { text: 'Sent back', short: 'Sent back' }, { text: 'Not reviewed', short: 'Unreviewed' }],
      [{ label: 'Finished tasks', values: outcomes }]), quality ? `${num(outcomes[0])} of ${num(quality)} reviewed tasks were accepted first time.` : 'No verdicts have been recorded for finished tasks in this range.') : block('How good the work is', empty('Not enough tasks to compare', chartNote))),
    ctx.analytics && block('Slowest tasks', slowTasks(ctx, data)), ...(ctx.advanced && ctx.analytics ? advanced(ctx, data, jobs) : [])];
}
