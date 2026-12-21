export async function requestJobReview(id, action, body, confirmation, previewHash) {
  const options = { cache: 'no-store', signal: AbortSignal.timeout(60000) };
  if (body) Object.assign(options, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Crew-App': '1' }, body: JSON.stringify(body) });
  if (confirmation && body) options.headers['X-Crew-Review'] = confirmation;
  const query = previewHash ? `?patchHash=${encodeURIComponent(previewHash)}` : '';
  const response = await fetch(`/api/jobs/${encodeURIComponent(id)}/${action}${query}`, options);
  const result = await response.json();
  if (!response.ok && !(response.status === 409 && result.state)) throw new Error(result.error || 'The request did not complete. Check again before retrying.');
  return { ok: response.ok, result };
}

export function h(tag, props, ...children) {
  const svg = tag.startsWith('svg:');
  const node = svg ? document.createElementNS('http://www.w3.org/2000/svg', tag.slice(4)) : document.createElement(tag);
  for (const [key, value] of Object.entries(props ?? {})) {
    if (value == null) continue;
    if (key.startsWith('on')) listen(node, key.slice(2), value);
    else if (!svg && ['checked', 'value', 'selected', 'disabled'].includes(key)) node[key] = value;
    else node.setAttribute(key, value === true ? '' : value);
  }
  node.append(...children.flat(Infinity).filter(child => child != null && child !== false));
  return node;
}

function listen(node, event, handler) {
  node.handlers ??= {};
  if (!Object.hasOwn(node.handlers, event)) node.addEventListener(event, input => node.handlers[event]?.(input));
  node.handlers[event] = handler;
}

const control = node => ['INPUT', 'SELECT', 'TEXTAREA'].includes(node.nodeName);
const keyOf = node => node.nodeType === 1 ? node.getAttribute('data-key') : null;
const compatible = (left, right) => left.nodeName === right.nodeName && keyOf(left) === keyOf(right);

function update(node, draft) {
  if (node.nodeType === 3) {
    if (node.data !== draft.data) node.data = draft.data;
    return;
  }
  for (const attr of [...node.attributes]) {
    if (['open', 'style'].includes(attr.name)) continue;
    if (!draft.hasAttribute(attr.name)) node.removeAttribute(attr.name);
  }
  for (const attr of draft.attributes) if (node.getAttribute(attr.name) !== attr.value) node.setAttribute(attr.name, attr.value);
  for (const event of Object.keys(node.handlers ?? {})) if (!draft.handlers?.[event]) node.handlers[event] = null;
  for (const [event, handler] of Object.entries(draft.handlers ?? {})) listen(node, event, handler);
  if (node.localName === 'crew-chart') {
    node.updateChart(draft.chartData);
    return;
  }
  if ('disabled' in draft && node.disabled !== draft.disabled) node.disabled = draft.disabled;
  if ('checked' in draft && node.checked !== draft.checked) node.checked = draft.checked;
  const value = control(draft) ? draft.value : null;
  patch(node, [...draft.childNodes]);
  if (control(node) && node.renderedValue !== value) {
    if (node.value !== value) node.value = value;
    node.renderedValue = value;
  }
}

export function patch(parent, drafts) {
  const remaining = new Set(parent.childNodes);
  const keyed = new Map([...remaining].filter(node => keyOf(node) != null).map(node => [keyOf(node), node]));
  let cursor = parent.firstChild;
  for (const draft of drafts) {
    const key = keyOf(draft);
    const existing = key == null ? cursor : keyed.get(key);
    if (existing && remaining.has(existing) && compatible(existing, draft)) {
      if (existing !== cursor) parent.insertBefore(existing, cursor);
      remaining.delete(existing);
      update(existing, draft);
      cursor = existing.nextSibling;
    } else {
      if (control(draft)) draft.renderedValue = draft.value;
      parent.insertBefore(draft, cursor);
    }
  }
  for (const node of remaining) node.remove();
}

const paths = {
  home: 'M2 7l6-5 6 5v7H2z M6 14V9h4v5', tasks: 'M2 4h2m2 0h8M2 8h2m2 0h8M2 12h2m2 0h8',
  alerts: 'M8 2l7 12H1z M8 6v3m0 2v1', insights: 'M2 2v12h12M5 11V8m4 3V5m4 6V3',
  projects: 'M2 4h5l2 2h5v7H2z', system: 'M2 3h12v8H2z M5 14h6m-3-3v3',
  events: 'M3 2h10v12H3z M5 5h6m-6 3h6m-6 3h4', search: 'M11 7a4 4 0 1 1-8 0 4 4 0 0 1 8 0zm-1 3 4 4',
  running: 'M1 8h3l2-5 3 10 2-5h4', refresh: 'M13 3v4H9 M13 7A5 5 0 1 0 12 11',
  menu: 'M2 4h12M2 8h12M2 12h12', settings: 'M2 4h12m-12 4h12m-12 4h12M5 2v4m6 0v4m-5 0v4',
  down: 'M4 6l4 4 4-4', close: 'M4 4l8 8m0-8-8 8', back: 'M10 3L5 8l5 5', next: 'M6 3l5 5-5 5',
  good: 'M3 8l3 3 7-7', critical: 'M5 1h6l4 4v6l-4 4H5l-4-4V5z M8 4v5m0 2v1',
  info: 'M15 8a7 7 0 1 1-14 0 7 7 0 0 1 14 0z M8 7v5m0-8v1',
  dot: 'M12 8a4 4 0 1 1-8 0 4 4 0 0 1 8 0z', wait: 'M14 8A6 6 0 1 1 2 8a6 6 0 0 1 12 0z M8 4v4l3 2', pin: 'M5 2h6l-1 5 3 3H3l3-3z M8 10v4'
};
export const icon = name => h('svg:svg', { viewBox: '0 0 16 16', width: 16, height: 16, 'aria-hidden': 'true' },
  h('svg:path', { d: paths[name] ?? paths.info, fill: 'none', stroke: 'currentColor', 'stroke-width': 1.5, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' }));
export const sections = { home: 'Home', running: 'Running now', tasks: 'Tasks', alerts: 'Alerts', insights: 'Insights', projects: 'Projects', system: 'System', events: 'Event log' };
export const colors = ['blue', 'orange', 'aqua', 'yellow', 'magenta', 'green', 'violet', 'red'];
export const workers = { claude: 'Claude', codex: 'Codex', ollama: 'Local AI', local: 'Local AI' };
export const worker = value => workers[value] ?? 'Worker not recorded';
export const words = {
  starting: 'Starting', running: 'Running', queued: 'Waiting', done: 'Finished', review: 'Ready to review',
  refused: "Couldn't start", lost: 'Stopped unexpectedly', timeout: 'Ran out of time', failed: 'Failed',
  canceled: 'Cancelled', cancelled: 'Cancelled', accepted: 'Accepted', 'accepted-with-fixes': 'Accepted with fixes', rejected: 'Sent back',
  healthy: 'Healthy', attention: 'Needs attention', problem: 'Problem', unknown: 'No recent activity',
  critical: 'Critical', warning: 'Warning', info: 'Good to know',
  development: 'Development', staging: 'Staging', production: 'Production', none: 'None', high: 'High', normal: 'Normal', low: 'Low', quiet: 'Quiet', dormant: 'Dormant', active: 'Active',
  'job.requested': 'Task requested', 'job.queued': 'Task queued', 'job.dispatched': 'Task sent to a worker',
    'job.started': 'Task started', 'job.ended': 'Task ended', 'job.cancelled': 'Task cancelled', 'job.reviewed': 'Task reviewed', 'job.branched': 'Branch created', 'job.branch-deleted': 'Branch deleted', 'phase.end': 'Step finished'
};
const tierWords = { standard: 'Standard', normal: 'Standard', hard: 'Hard', review: 'Review', bulk: 'Bulk', local: 'Local', 'local-plus': 'Local plus' };
const effortWords = { medium: 'normal effort', high: 'high effort', xhigh: 'extra high effort', low: 'low effort' };
export function modelLabel(job, advanced) {
  if (!job.model || !job.effort) return 'Model not recorded';
  if (advanced) return `${job.model} · ${job.effort}`;
  return `${Object.hasOwn(tierWords, job.tier) ? tierWords[job.tier] : job.model} · ${Object.hasOwn(effortWords, job.effort) ? effortWords[job.effort] : job.effort}`;
}
export const modeWords = { normal: 'Plenty of room', 'claude-saver': 'Saving Claude allowance', 'claude-critical': 'Preserving Claude allowance', 'claude-out': 'Claude allowance used', 'codex-saver': 'Saving Codex allowance', 'codex-out': 'Codex allowance used', 'both-low': 'Both plans are low', 'local-only': 'Using only Local AI', 'unknown-usage': 'Allowance not fully known' };
export const usageAge = usage => Number.isFinite(usage?.ageMinutes)
  ? `${usage.stale ? 'Old reading,' : 'Updated'} ${num(usage.ageMinutes)} min ago` : 'No reading yet';
const acronyms = new Set(['ui', 'api', 'ci', 'cli', 'sql', 'url']);
export const readable = value => typeof value === 'string' && value ? value.replace(/[-_.]+/g, ' ').replace(/^./, initial => initial.toUpperCase())
  .replace(/^\w+$/, word => acronyms.has(word.toLowerCase()) ? word.toUpperCase() : word) : 'Not recorded';
// Shortens a long name for a chart axis while keeping both ends, so names that share a prefix stay distinct.
export const shortName = (value, max = 11) => {
  const name = typeof value === 'string' ? value.replace(/:latest$/, '') : '';
  return name.length <= max ? name : `${name.slice(0, Math.ceil((max - 1) / 2))}…${name.slice(-Math.floor((max - 1) / 2))}`;
};
export const phaseName = name => ({ lock_wait: 'Waiting for access', routing: 'Choosing a worker', model_ensure: 'Preparing the model', prompt_build: 'Preparing the brief', worktree_create: 'Preparing workspace', worker_run: 'Doing the work', collect: 'Collecting results', guard_check: 'Checking the brief’s boundaries', patch_write: 'Writing the patch' })[name] ?? readable(name);
export const eventName = event => event.type === 'phase.end' && event.name ? `Step finished: ${phaseName(event.name).toLocaleLowerCase()}` : words[event.type] ?? readable(event.type);
export const list = value => Array.isArray(value) ? value.filter(item => item != null) : [];
export const entries = value => Array.isArray(value) ? list(value) : value ? [value] : [];
export const text = (value, fallback = '—') => value == null || value === '' || Number.isNaN(value) ? fallback : String(value);
export const finite = value => typeof value === 'number' && Number.isFinite(value);
const numberFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const compactFormat = new Intl.NumberFormat('en', { notation: 'compact', maximumFractionDigits: 1 });
export const num = value => finite(value) ? numberFormat.format(value) : '—';
export const tokens = value => finite(value) ? compactFormat.format(value).toLowerCase() : '—';
export const pct = value => finite(value) ? `${num(value)}%` : '—';
export const ratio = (part, total) => finite(part) && finite(total) && total > 0 ? part / total * 100 : null;
export function duration(ms) {
  if (!finite(ms) || ms < 0) return '—';
  if (ms > 0 && ms < 1000) return `${num(Math.max(.1, ms / 1000))} s`;
  const seconds = Math.round(ms / 1000);
  if (seconds < 60) return `${num(seconds)} s`;
  const minutes = Math.floor(seconds / 60);
  const hours = Math.floor(minutes / 60);
  if (hours >= 48) return `${num(Math.floor(hours / 24))} d${hours % 24 ? ` ${hours % 24} h` : ''}`;
  return hours ? `${num(hours)} h${minutes % 60 ? ` ${num(minutes % 60)} min` : ''}` : `${num(minutes)} min`;
}
export const plainCause = cause => text(cause.detail ?? readable(cause.rule)).replace(/\b(\d+(?:\.\d+)?) ms\b/g, (match, ms) => duration(Number(ms)));
export const activeTask = status => status === 'running' || status === 'starting';
export const failedTask = status => ['failed', 'timeout', 'lost'].includes(status);
export const finishedTask = status => status === 'done' || status === 'cancelled' || failedTask(status);
export function crewElapsed(start, typical, now = Date.now()) {
  if (!finite(start)) return 'Time not recorded';
  const elapsed = Math.floor(Math.max(0, now - start) / 1000) * 1000;
  const label = duration(elapsed);
  if (!(typical > 0)) return label;
  if (elapsed <= typical) {
    const usual = duration(typical);
    return `${label.endsWith(' min') && usual.endsWith(' min') ? label.slice(0, -4) : label} of ~${usual}`;
  }
  const over = duration(elapsed - typical);
  return `${label}, ${over.endsWith(' min') && label.endsWith(' min') ? over.slice(0, -4) : over} over`;
}
export const latency = value => finite(value) && value >= 0 ? `${new Intl.NumberFormat(undefined, { maximumFractionDigits: 3 }).format(value / 1000)} s` : '—';
export const timestamp = value => finite(value) ? value : typeof value === 'string' && value ? Date.parse(value) : NaN;
export const timeLabel = (value, options = { dateStyle: 'medium', timeStyle: 'short' }) => {
  const stamp = timestamp(value);
  return finite(stamp) ? new Intl.DateTimeFormat(undefined, options).format(stamp) : '—';
};
export function when(value) {
  const stamp = timestamp(value);
  if (!finite(stamp)) return '—';
  const elapsed = Date.now() - stamp;
  const label = Math.abs(elapsed) < 30000 ? 'Just now' : elapsed < 0 ? `In ${duration(-elapsed)}` : elapsed < 86400000 ? `${duration(elapsed)} ago` : new Intl.RelativeTimeFormat(undefined, { numeric: 'always' }).format(-Math.floor(elapsed / 86400000), 'day');
  return h('time', { title: timeLabel(stamp, { dateStyle: 'long', timeStyle: 'long' }), datetime: new Date(stamp).toISOString() }, label);
}
export const jobTime = job => job.startTs ?? job.queuedTs ?? job.endTs ?? job.started ?? job.queuedAt ?? job.ended;
export const jobDuration = job => finite(job.durationSec) ? job.durationSec * 1000 : finite(job.endTs) && finite(job.startTs) ? job.endTs - job.startTs : null;
export const jobStatus = job => job.status === 'done' && job.needsReview && !job.verdict?.result ? 'review' : job.status;
export const jobGroup = job => ({ starting: 'running', running: 'running', queued: 'waiting', review: 'review', done: 'finished' })[jobStatus(job)] ?? 'problems';
export const jobName = job => text(job?.name, 'Untitled task');
export const projectName = project => text(project?.name, 'Unnamed project');
export const parentFolder = project => text(list(project?.locations)[0]?.path, '').replace(/[\\/][^\\/]+[\\/]*$/, '');
const orderHealth = project => ({ problem: 0, attention: 1 })[project.health] ?? (project.activity === 'running' ? 2 : 3);
export const byHealth = (left, right) => orderHealth(left) - orderHealth(right) || (right.lastActivityTs ?? 0) - (left.lastActivityTs ?? 0);
export const matches = (query, ...fields) => fields.some(field => text(field, '').toLocaleLowerCase().includes(query.toLocaleLowerCase()));
export const quantile = (values, fraction) => {
  const sorted = values.filter(finite).sort((left, right) => left - right);
  if (!sorted.length) return null;
  const index = (sorted.length - 1) * fraction;
  return sorted[Math.floor(index)] + (sorted[Math.ceil(index)] - sorted[Math.floor(index)]) * (index % 1);
};
export const countFiles = job => finite(job.filesChanged) ? job.filesChanged : entries(job.filesChanged).length;
export const dayLabel = stamp => {
  const now = new Date();
  if (new Date(stamp).toDateString() === now.toDateString()) return 'Today';
  now.setDate(now.getDate() - 1);
  return new Date(stamp).toDateString() === now.toDateString() ? 'Yesterday' : timeLabel(stamp, { dateStyle: 'medium' });
};
