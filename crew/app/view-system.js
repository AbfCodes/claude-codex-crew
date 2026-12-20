import { block, button, empty, facts, heading, pill, refreshBar, row, table } from './components.js';
import { entries, finite, h, list, modeWords, num, pct, ratio, readable, text, usageAge, when, worker } from './lib.js';

// The window that runs out first is the one that matters.
export const allowanceLeft = usage => {
  const used = [usage?.fiveHour, usage?.weekly].filter(finite);
  return used.length ? Math.max(0, Math.round(100 - Math.max(...used))) : null;
};
const modeDetails = {
  normal: 'The crew can route new tasks normally.', 'claude-saver': 'The crew prefers other workers for hands-on work.',
  'claude-critical': 'Claude is reserved for reviewing changes and preparing short handoffs.', 'claude-out': 'Claude waits for its allowance to reset.',
  'codex-saver': 'The crew prefers Local AI and pauses the hard tier.', 'codex-out': 'New Codex work waits until its allowance resets.',
  'both-low': 'Claude is reserved for review and handoffs. Codex waits for its allowance to reset.',
  'local-only': 'The crew sends new work to Local AI where possible.', 'unknown-usage': 'Plan readings are incomplete, so the crew routes work conservatively.'
};

function workerCard(key, state) {
  const name = worker(key);
  const missing = Object.values(state.local?.tiers ?? {}).filter(model => model && !list(state.local?.models).includes(model)).length;
  if (key === 'ollama') return h('article', { class: 'panel', 'data-key': key }, h('h3', {}, name),
    state.local?.up == null ? pill('unknown', 'Not recorded') : !state.local.up ? pill('attention', 'Off') : missing ? pill('attention', `Running, ${num(missing)} ${missing === 1 ? 'model' : 'models'} missing`) : pill('healthy', 'Ready'),
    h('p', { class: 'muted' }, 'Runs models on this computer without a plan allowance.'));
  const usage = state.usage?.[key];
  const left = allowanceLeft(usage);
  const pace = usage?.pace;
  const source = { live: 'Live', log: 'Session log', 'status-line': 'Status line', manual: 'Manual' }[usage?.source];
  return h('article', { class: 'panel', 'data-key': key }, h('h3', {}, name),
    h('div', { class: usage?.stale ? 'usage-stale' : null },
    h('strong', {}, left == null ? 'Allowance not recorded' : `${pct(left)} left ${finite(usage.fiveHour) && usage.fiveHour >= (usage.weekly ?? 0) ? 'in this 5-hour window' : 'this week'}`),
    left != null && h('meter', { max: 100, value: left, 'aria-label': `${name} allowance left` }),
    facts([['5-hour window', finite(usage?.fiveHour) ? `${pct(Math.round(100 - usage.fiveHour))} left` : '—'], ['Resets', when(usage?.fiveHourResets)],
      ['This week', finite(usage?.weekly) ? `${pct(Math.round(100 - usage.weekly))} left` : '—'], ['Resets', when(usage?.weeklyResets)]]),
    h('p', { class: 'muted' }, pace?.overPace == null ? 'Weekly pace is not recorded.' : pace.overPace ? 'Using allowance faster than the week is passing.' : 'Using allowance no faster than the week is passing.'),
    h('p', { class: 'muted' }, usageAge(usage), source && ` · ${source}`)),
    usage?.error && h('p', { role: 'status' }, usage.error));
}

export function viewSystem(ctx) {
  const state = ctx.state;
  const computer = state.computer;
  const notes = list(state.handoffs);
  const models = list(state.local?.models);
  const limits = state.limits;
  const dispatcher = state.dispatcher?.running;
  const heartbeat = state.heartbeat;
  return [heading('System', 'Shared by all projects', refreshBar(ctx)),
    block('Workers', h('div', { class: 'grid' }, ['claude', 'codex', 'ollama'].map(key => workerCard(key, state))),
      button(ctx.usageRefreshing ? 'Refreshing…' : 'Refresh now', ctx.refreshUsage,
        { class: 'usage-refresh', disabled: ctx.usageRefreshing, 'aria-busy': String(Boolean(ctx.usageRefreshing)) })),
    block('Current work mode', h('div', { class: 'panel' }, h('strong', {}, modeWords[state.mode] ?? (state.mode ? readable(state.mode) : 'Not recorded')),
      h('p', {}, modeDetails[state.mode] ?? 'The crew’s routing explanation appears when the server reports a work mode.'),
      ctx.advanced && state.modeReason && h('small', {}, state.modeReason))),
    block('Computer health', computer ? h('div', { class: 'panel' }, facts([['CPU', pct(computer.cpuPct)],
      ['RAM', pct(ratio(computer.ramUsedMB, computer.ramTotalMB))], ['GPU', pct(computer.gpuUtilPct)], ['VRAM', pct(ratio(computer.vramUsedMB, computer.vramTotalMB))],
      ['GPU temperature', finite(computer.gpuTempC) ? `${num(computer.gpuTempC)} °C` : '—'], ['Disk free', finite(computer.diskFreeGB) ? `${num(computer.diskFreeGB)} GB` : '—'],
      ['Power', computer.onAC == null ? '—' : computer.onAC ? 'Plugged in' : 'On battery'], ['Battery', pct(computer.batteryPct)], ['Sampled', when(computer.ts)]]))
      : empty('No computer reading yet', 'When telemetry is recorded, CPU, memory, disk, and power show here.')),
    block('Background helpers', h('div', { class: 'grid' }, h('article', { class: 'panel' }, h('h3', {}, 'Dispatcher'),
      dispatcher ? pill('healthy', 'Running') : ctx.allJobs.some(job => job.status === 'queued') ? pill('attention', 'Not running') : pill('info', 'Idle, nothing is waiting'), h('p', {}, 'Starts waiting tasks when a worker has room.')),
    h('article', { class: 'panel' }, h('h3', {}, 'Heartbeat'), pill(heartbeat === 'registered' ? 'healthy' : heartbeat === 'not registered' ? 'attention' : 'unknown',
      heartbeat === 'registered' ? 'Scheduled' : heartbeat === 'not registered' ? 'Not scheduled' : 'Not recorded'), h('p', {}, 'Checks the crew on a schedule and records computer readings.')))),
    block('Notes to resume', notes.length ? h('div', { class: 'grid' }, notes.map((note, index) => h('article', { class: 'panel', 'data-key': note.name ?? index },
      h('h3', {}, text(note.name, 'Handoff note')), entries(note.lines).map(line => h('p', {}, line))))) : empty('No handoff notes', 'Save a handoff through the crew to leave a note for the next session.')),
    ctx.advanced && block('Local models', models.length ? table(['Model', 'Tier'], models.map(model => row(model, [h('code', {}, model),
      Object.entries(state.local?.tiers ?? {}).filter(([, value]) => value === model).map(([key]) => readable(key)).join(', ') || '—'])), 'Local models') : empty('No local models listed', 'Start Local AI to make its configured models visible here.')),
    ctx.advanced && block('Limits', limits ? h('div', { class: 'panel' }, facts([['Concurrent tasks', num(limits.maxConcurrent)], ['Concurrent local tasks', num(limits.maxLocalConcurrent)],
      ['Hard tier today', num(limits.hardToday)], ['Hard tier daily limit', num(limits.hardPerDay)], ['Claude saver threshold', pct(limits.claudeSaverAt)], ['Claude reserve threshold', pct(limits.claudeCriticalAt)],
      ['Codex saver threshold', pct(limits.codexSaverAt)], ['Codex stop threshold', pct(limits.codexStopAt)]])) : empty('No limits available', 'The crew’s configured routing limits appear here.')),
    ctx.advanced && block('Dispatcher log', list(state.dispatcher?.log).length ? h('pre', {}, state.dispatcher.log.join('\n')) : empty('No dispatcher output', 'The latest dispatcher messages appear here when the helper records them.'))];
}
