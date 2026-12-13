import { block, button, chip, command, copy, empty, facts, iconButton, pill, row, table } from './components.js';
import { duration, entries, eventName, finite, h, jobDuration, jobGroup, jobName, jobStatus, jobTime, latency, list, matches, num, pct, phaseName, readable, text, tokens, when, words, worker } from './lib.js';

const tabs = ['Overview', 'Timeline', 'Changes', 'Logs', 'Record'];
const nextSteps = {
  running: 'Check back when the worker finishes.', waiting: 'The task will start when a worker is available.',
  review: 'Read the result and inspect the changes before applying them.',
  problems: 'Read the reason below, resolve it, then start the task again if needed.',
  finished: 'Read the result below. Record a verdict after reviewing the work if you have not already.'
};

function inline(value) {
  return value.split(/(\*\*[^*]+\*\*|`[^`]+`|\[[^\]]+\]\([^)]*\))/g).map(part => {
    if (part.startsWith('**') && part.endsWith('**') && part.length > 4) return h('strong', {}, part.slice(2, -2));
    if (part.startsWith('`') && part.endsWith('`') && part.length > 2) return h('code', {}, part.slice(1, -1));
    const link = /^\[([^\]]+)\]\(([^)]*)\)$/.exec(part);
    return link ? `${link[1]} (${link[2]})` : part;
  });
}

function markdown(value) {
  const lines = value.split(/\r?\n/);
  const parts = [];
  let index = 0;
  const pattern = /^(?:\s*([-*+]|\d+\.)\s+)(.*)$/;
  while (index < lines.length) {
    const line = lines[index++];
    if (!line.trim()) continue;
    if (line.startsWith('```')) {
      const code = [];
      while (index < lines.length && !lines[index].startsWith('```')) code.push(lines[index++]);
      index++;
      parts.push(h('pre', {}, h('code', {}, code.join('\n'))));
    } else if (/^#{1,6}\s/.test(line)) {
      parts.push(h('h3', {}, inline(line.replace(/^#+\s+/, ''))));
    } else if (pattern.test(line)) {
      const group = /^\s*\d/.test(line) ? 'ol' : 'ul';
      const items = [h('li', {}, inline(line.match(pattern)[2]))];
      while (index < lines.length && pattern.test(lines[index]) && (/^\s*\d/.test(lines[index]) === (group === 'ol'))) {
        items.push(h('li', {}, inline(lines[index++].match(pattern)[2])));
      }
      parts.push(h(group, {}, items));
    } else {
      const paragraph = [line];
      while (index < lines.length && lines[index].trim() && !/^(#{1,6}\s|```)/.test(lines[index]) && !pattern.test(lines[index])) paragraph.push(lines[index++]);
      parts.push(h('p', {}, inline(paragraph.join(' '))));
    }
  }
  return h('div', { class: 'markdown' }, parts);
}

function overview(job, detail, ctx) {
  const brief = typeof detail.brief === 'string' ? detail.brief.trim() : '';
  const [first, ...rest] = brief.split(/\r?\n\s*\r?\n/);
  const id = typeof job.id === 'string' && /^[0-9]{4}-[0-9]{6}-[0-9a-f]{4}$/.test(job.id) ? job.id : null;
  const group = jobGroup(job);
  const message = group === 'review' || group === 'finished' ? `${worker(job.provider)} finished the task.`
    : group === 'running' ? `${worker(job.provider)} is working on the task.` : group === 'waiting' ? 'The task is waiting to start.' : `The task did not finish. ${words[job.status] ?? 'No status was recorded.'}`;
  const canApply = [job.gitTop, job.patch].every(path => typeof path === 'string' && path && !/[\r\n\x00]/.test(path));
  const quote = path => `'${path.replace(/'/g, "''")}'`;
  return [block('What was asked', first ? h('div', { class: 'stack' }, markdown(first), rest.length && h('details', {}, h('summary', {}, 'Read full brief'), markdown(rest.join('\n\n'))))
    : empty('No brief recorded', 'A task started with a brief shows the request here.')),
  block('What happened', h('div', { class: 'stack' }, h('p', {}, message), detail.result ? markdown(detail.result)
    : empty('No result recorded', 'The worker’s written result appears here when available.'))),
  block('What to do next', h('div', { class: 'stack' }, h('p', {}, nextSteps[group]), (group === 'problems' || group === 'waiting') && h('p', {}, text(job.reason, 'No reason recorded. Check the task details for more information.')),
    id && command(`crew show ${id}`, ctx.toast, 'Inspect this task in the terminal'),
    group === 'review' && canApply && command(`git -C ${quote(job.gitTop)} apply --3way ${quote(job.patch)}`, ctx.toast, 'Run this after you have reviewed the changes'),
    id && !job.verdict?.result && ['finished', 'review'].includes(group) && command(`crew verdict ${id} -Result accepted`, ctx.toast, 'Record an accepted verdict'))),
  block('Task facts', facts([['Worker', worker(job.provider)], ['When', when(jobTime(job))], ['Duration', duration(jobDuration(job))],
    ...(ctx.advanced ? [['ID', h('code', {}, text(job.id))], ['Model', text(job.model)], ['Tier', readable(job.tier)], ['Branch', text(job.branch)],
      ['Verdict', words[job.verdict?.result]], ['Tokens', tokens(job.tokens)], ['Lines added', num(job.linesAdded)], ['Lines removed', num(job.linesRemoved)]] : [])]))];
}

function timeline(detail) {
  const analysis = detail.analysis ?? {};
  const phases = list(analysis.phaseBars).filter(phase => finite(phase.durationMs));
  let elapsed = 0;
  const bars = phases.map(phase => {
    const start = phase.offsetMs ?? elapsed;
    elapsed = Math.max(elapsed, start + phase.durationMs);
    return { ...phase, start };
  });
  const markers = list(analysis.timeline);
  const system = list(analysis.system);
  const network = list(analysis.network);
  const causes = list(detail.slowCauses);
  return [block('Phase waterfall', bars.length ? h('div', { class: 'panel' }, bars.map((phase, index) => {
    const track = h('span', { class: 'waterfall-track' }, h('span', { class: 'waterfall-mark' }));
    track.firstChild.style.marginLeft = `${Math.max(0, phase.start / (elapsed || 1) * 100)}%`;
    track.firstChild.style.width = `${Math.max(1, phase.durationMs / (elapsed || 1) * 100)}%`;
    return h('div', { 'data-key': index, class: 'waterfall-row' }, h('span', {}, phaseName(phase.name), ' ', h('code', {}, text(phase.name))), track,
      h('span', {}, duration(phase.durationMs)));
  })) : empty('No phase timings', 'Tasks with recorded timings show their phases here.')),
  block('Markers', markers.length ? table(['When', 'Event', 'Offset'], markers.map((event, index) => row(index, [when(event.ts), eventName(event), duration(event.offsetMs)])), 'Timeline markers')
    : empty('No timeline markers', 'Markers appear here when the task records events.')),
  block('Why it took longer', causes.length ? h('ul', { class: 'panel' }, causes.map(cause => h('li', {}, typeof cause === 'string' ? cause : cause.detail ?? readable(cause.rule))))
    : empty('No slow cause recorded', 'When timing and computer samples explain a delay, the reason appears here.')),
  block('Computer near this task', system.length || network.length ? table(['When', 'CPU', 'Network'], [
    ...system.map((sample, index) => row(`system-${index}`, [when(sample.ts), pct(sample.cpuPct), '—'])),
    ...network.map((sample, index) => row(`network-${index}`, [when(sample.ts), '—', list(sample.endpoints).map(endpoint => `${text(endpoint.host)}: ${endpoint.reachable === false ? 'Unreachable' : latency(endpoint.ttfbMs)}`).join(' · ') || '—']))], 'Nearby computer samples')
    : empty('No nearby samples', 'Computer readings appear here when they were recorded around the task.'))];
}

function changes(job, detail) {
  const warnings = [['Outside the brief', job.outOfScope], ['Byte order mark removed', job.bomStripped]];
  const patch = typeof detail.patch === 'string' ? detail.patch : '';
  const files = entries(job.filesChanged).filter(file => typeof file === 'string');
  return [block('Files changed', files.length ? h('div', { class: 'panel' }, files.map(file => button(file, event => {
    const lines = [...event.currentTarget.closest('.task-body').querySelectorAll('[data-patch-file]')];
    const target = lines.find(line => line.getAttribute('data-patch-file') === file);
    if (target) { target.focus({ preventScroll: true }); target.scrollIntoView({ block: 'nearest' }); }
  }, { disabled: !patch.includes(` b/${file}`), class: 'quiet-button' })), warnings.map(([label, values]) => entries(values).length > 0 && h('p', {}, pill('warning', label), ': ', entries(values).join(', '))))
    : empty('No files listed', 'The crew lists changed files here when it collects a patch.')),
  block('Patch', patch ? h('div', { class: 'stack' }, detail.patchTruncated && h('p', {}, pill('warning', 'Patch preview shortened')),
    h('pre', {}, patch.split(/\r?\n/).map(line => {
      const file = /^diff --git .+ b\/(.+)$/.exec(line)?.[1];
      const tone = line.startsWith('+') ? ' addition good' : line.startsWith('-') ? ' deletion critical' : '';
      return h('span', { class: `patch-line${tone}`, 'data-patch-file': file, tabindex: file ? '-1' : null }, line);
    }))) : empty('No patch available', 'A patch appears here when work produces changes for review.'))];
}

function logs(detail, ctx) {
  const query = ctx.params.get('log') ?? '';
  return [h('label', { class: 'field', 'data-key': 'log-search' }, 'Search logs', h('input', { value: query, type: 'search', oninput: event => ctx.set({ log: event.currentTarget.value }, true) })),
    ...[['Worker log', detail.log], ['Errors', detail.errors]].map(([label, raw]) => {
      const value = entries(raw).map(item => text(item, '')).join('\n');
      const content = value.split(/\r?\n/).filter(line => matches(query, line)).join('\n');
      return block(label, content ? h('pre', {}, content) : empty(value ? 'No matching lines' : 'Nothing recorded', value ? 'Try a different search.' : 'Output from the worker appears here when it is recorded.'), value && copy(value, ctx.toast));
    })];
}

function resize(event) {
  const handle = event.currentTarget;
  const panel = handle.parentElement;
  const move = pointer => panel.style.setProperty('--panel-width', `${Math.min(innerWidth, Math.max(360, innerWidth - pointer.clientX))}px`);
  handle.setPointerCapture(event.pointerId);
  handle.addEventListener('pointermove', move);
  handle.addEventListener('lostpointercapture', () => handle.removeEventListener('pointermove', move), { once: true });
}

export function taskPanel(ctx) {
  const id = ctx.params.get('task');
  if (!id) return null;
  const detail = ctx.detail ?? {};
  const job = detail.job ?? ctx.allJobs.find(item => item.id === id);
  const range = ctx.jobs.some(item => item.id === id) ? ctx.jobs : ctx.allJobs;
  const index = range.findIndex(item => item.id === id);
  const navigate = offset => ctx.set({ task: range[index + offset]?.id, tab: null, log: null });
  const tab = ctx.advanced && tabs.includes(ctx.params.get('tab')) ? ctx.params.get('tab') : 'Overview';
  let body;
  const error = ctx.detailError && h('p', { class: 'connection', 'data-key': 'task-error' }, ctx.detailError);
  if (!job || !ctx.detail) body = [error, empty('Waiting for task details', 'Keep this panel open to load the brief, result, and timing.')];
  else if (tab === 'Timeline') body = timeline(detail);
  else if (tab === 'Changes') body = changes(job, detail);
  else if (tab === 'Logs') body = logs(detail, ctx);
  else if (tab === 'Record') {
    const json = JSON.stringify(job, null, 2);
    body = [block('Task record', h('pre', {}, json), copy(json, ctx.toast, 'Copy record'))];
  } else body = overview(job, detail, ctx);
  return h('aside', { class: `task-panel${ctx.advanced ? ' advanced' : ''}`, 'data-key': 'task-panel', 'aria-label': 'Task details' },
    h('div', { class: 'resize-handle', onpointerdown: resize, 'aria-hidden': 'true' }),
    h('header', { class: 'task-heading' }, h('div', { class: 'stack' }, job && chip(ctx.byId.get(job.projectId), ctx.projectHref(job.projectId, 'home')),
      h('h2', {}, job ? jobName(job) : 'Task details'), job && pill(jobStatus(job))),
    h('div', { class: 'actions' }, iconButton('back', 'Previous task', () => navigate(-1), { disabled: index <= 0 }),
      iconButton('next', 'Next task', () => navigate(1), { disabled: index < 0 || index + 1 >= range.length }),
      iconButton('close', 'Close task', ctx.closeTask, { 'data-close-task': '' }))),
    ctx.advanced && h('div', { class: 'segments', role: 'group', 'aria-label': 'Task detail view', 'data-key': 'task-tabs' }, tabs.map(label =>
      button(label, () => ctx.set({ tab: label === 'Overview' ? null : label }), { 'aria-pressed': String(tab === label) }))),
    h('div', { class: 'task-body', 'data-key': `${id}-${tab}` }, body));
}
