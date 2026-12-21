import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';

const port = Number(process.argv[2] ?? 4790);
const blank = process.argv[3] === 'empty';
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Choose a port between 1 and 65535.');
const origin = `http://127.0.0.1:${port}`;
const hosts = new Set([`127.0.0.1:${port}`, `localhost:${port}`]);
const minute = 60000;
const hour = minute * 60;
const day = hour * 24;
const started = Date.now();
let usageRefreshUntil = 0;
let usageRefreshedAt = 0;
const idPattern = /^[0-9]{4}-[0-9]{6}-[0-9a-f]{4}$/;
const colors = ['blue', 'orange', 'aqua', 'yellow', 'magenta', 'green', 'violet', 'red'];
const projectSeeds = [
  ['crochet', 'Crochet', 'Accessible patterns and tools for independent makers.', 'Mina', 'production', 'normal', 'aqua', 'running'],
  ['sortpilot', 'SortPilot', 'Keep the document import queue moving.', 'Sam', 'production', 'high', 'blue', 'active'],
  ['ledger', 'Ledger', 'Track billing events and reconcile invoices.', 'Mina', 'staging', 'high', 'orange', 'active'],
  ['harbor', 'Harbor', 'Shared sign-in and account preferences.', 'Lee', 'production', 'normal', 'violet', 'active'],
  ['fieldnotes', 'Field notes', null, null, 'development', 'low', 'yellow', 'quiet'],
  ['archive', 'Old catalog', 'The original product catalog, kept for reference.', 'Sam', 'none', 'low', 'green', 'dormant'],
  ['north-studio', 'Studio', 'Internal prototypes for the North team.', 'Lee', 'development', 'normal', 'magenta', 'active'],
  ['south-studio', 'Studio', 'Brand templates for the South team.', 'Anya', 'development', 'normal', 'red', 'active'],
  ['relay', 'Relay', 'Deliver account activity to connected systems.', 'Anya', 'production', 'normal', 'blue', 'active']
];
const titles = ['Brand and policy pages', 'Check the export format', 'Fix keyboard navigation', 'Document the onboarding flow', 'Review import validation',
  'Refresh the sample data', 'Trace a slow request', 'Tidy the settings labels', 'Verify the release checklist', 'Update the integration tests',
  'Make the activity list easier to scan', 'Compare the nightly reports', 'Check error messages', 'Prepare release notes', 'Audit the mobile layout'];
const providers = ['codex', 'codex', 'codex', 'codex', 'ollama', 'ollama'];
const tiers = ['standard', 'hard', 'review', 'bulk', 'local', 'local-plus'];
const models = ['gpt-6.2-sol', 'gpt-6.2-astra', 'gpt-6.2-sol', 'gpt-6-luna', 'crew-qwen3.5-4b:latest', 'crew-qwen3.5-9b:latest'];
const efforts = ['medium', 'high', 'high', 'medium', 'medium', 'medium'];
const statuses = ['running', 'failed', 'refused', 'queued', 'done', 'done', 'done', 'timeout', 'lost', 'done', 'done', 'done', 'starting', 'cancelled', 'done'];
const reasons = { failed: 'The output guard found a file outside the brief. Narrow the requested files and try again.', refused: 'No worker was available for this tier. Wait for the allowance to reset or select another tier.',
  queued: 'All worker slots are busy.', timeout: 'The worker reached its time limit. Split this task into smaller steps before retrying.', lost: 'The worker stopped responding. Check the background helpers before retrying.', cancelled: 'Cancelled by the user' };
const alternatives = ['Review', 'Follow up on', 'Verify'];
const verdicts = ['accepted', 'accepted-with-fixes', 'rejected', null, null];
const activeProjects = [0, 1, 2, 3, 6, 7, 8];
const activeSeeds = new Set([0, 4, 7, 12, 15]);
const queueSeeds = new Map([[1, 'slot'], [3, 'slot'], [5, 'slot'], [10, 'local-ai'], [11, 'other'], [18, 'codex-reset'],
  [28, 'slot'], [33, 'repository'], [45, 'slot'], [48, 'slot']]);
const slots = { codex: 4, ollama: 2 };
let activityMinute = 0;
const jobs = blank ? [] : Array.from({ length: 60 }, (_, index) => {
  const projectIndex = index === 58 ? 4 : index === 59 ? 5 : activeProjects[index % activeProjects.length];
  const [projectId, projectName] = projectSeeds[projectIndex];
  const seeded = statuses[index % statuses.length];
  const status = activeSeeds.has(index) ? index === 4 ? 'starting' : 'running' : queueSeeds.has(index) ? 'queued'
    : ['starting', 'running', 'queued'].includes(seeded) ? 'done' : seeded;
  const workerIndex = index % providers.length;
  const id = `1213-025102-${index.toString(16).padStart(4, '0')}`;
  const working = ['running', 'starting'].includes(status);
  const waiting = status === 'queued';
  const refused = status === 'refused';
  const cancelled = status === 'cancelled';
  const at = index === 58 ? started - 12 * day : index === 59 ? started - 70 * day : started - (working ? (index === 0 ? 3 : 9) * minute : index === 8 ? 5 * minute : index * 2.55 * hour + 14 * minute);
  const elapsed = waiting || refused || cancelled ? null : status === 'timeout' ? 782 : 28 + (index * 73 % 575);
  const startTs = waiting || refused || cancelled ? null : at;
  const endTs = waiting || working ? null : at + (elapsed ?? 0) * 1000;
  const result = status === 'done' ? verdicts[Math.floor(index / 3) % verdicts.length] : null;
  const filesChanged = status === 'done' ? ['src/welcome.js', 'docs/onboarding.md'] : [];
  const gitTop = `C:\\Work\\${projectName}`;
  return { id, name: index < titles.length ? titles[index] : `${alternatives[Math.floor(index / titles.length) - 1]} ${titles[index % titles.length].toLowerCase()}`,
    projectId, category: ['ui', 'docs', 'test', 'research'][index % 4], session: ['Release preparation', 'Maintenance', 'Product improvements'][index % 3],
    provider: providers[workerIndex], tier: tiers[workerIndex], model: models[workerIndex], effort: efforts[workerIndex], status, mode: filesChanged.length ? 'write' : 'read',
    reason: reasons[status] ?? null, startTs, endTs, queuedTs: at - (index % 5) * 28000, queuedAt: new Date(at - (index % 5) * 28000).toISOString(),
    waitingFor: queueSeeds.get(index), phase: working ? index === 4 ? 'model_ensure' : index === 7 ? 'guard_check' : 'worker_run' : undefined,
    phaseStartedTs: working ? started - 15000 : undefined,
    started: startTs === null ? null : new Date(startTs).toISOString(), ended: endTs === null ? null : new Date(endTs).toISOString(),
    durationSec: working ? null : elapsed, tokens: startTs === null ? null : 9750 + index * 2173, filesChanged,
    patch: filesChanged.length ? `C:\\Crew\\runs\\${id}\\changes.patch` : null, gitTop, branch: filesChanged.length ? `crew/${id}` : null,
    verdict: result ? { result, reason: result === 'rejected' ? 'The layout did not match the brief.' : 'Reviewed against the brief.', testsPassed: result !== 'rejected', ts: endTs + minute } : null,
    needsReview: status === 'done' && !result, exitCode: status === 'done' ? 0 : status === 'failed' ? 1 : null,
    linesAdded: filesChanged.length ? 12 : null, linesRemoved: filesChanged.length ? 3 : null, allowedFiles: filesChanged, bomStripped: [], outOfScope: status === 'failed' ? ['src/settings.js'] : [] };
}).sort((left, right) => right.queuedTs - left.queuedTs);

const jobIndex = new Map(jobs.map(job => [job.id, job]));
const queueFor = provider => jobs.filter(job => job.provider === provider && job.status === 'queued').sort((left, right) => left.queuedTs - right.queuedTs);

function advanceActivity(now) {
  while (activityMinute < Math.floor((now - started) / minute)) {
    const stamp = started + ++activityMinute * minute;
    const providers = activityMinute % 2 ? ['codex', 'ollama'] : ['ollama', 'codex'];
    for (const provider of providers) {
      const next = queueFor(provider).find(job => job.waitingFor === 'slot');
      const current = jobs.filter(job => job.provider === provider && ['running', 'starting'].includes(job.status)).sort((left, right) => left.startTs - right.startTs)[0];
      if (!next || !current) continue;
      const queued = { ...current, id: `1213-025103-${(activityMinute % 65536).toString(16).padStart(4, '0')}`, status: 'queued',
        queuedTs: stamp, queuedAt: new Date(stamp).toISOString(), waitingFor: 'slot', reason: reasons.queued,
        startTs: null, started: null, endTs: null, ended: null, durationSec: null, phase: undefined, phaseStartedTs: undefined, needsReview: false, verdict: null };
      Object.assign(current, { status: 'done', endTs: stamp, ended: new Date(stamp).toISOString(), durationSec: Math.floor((stamp - current.startTs) / 1000), needsReview: current.mode === 'write' });
      Object.assign(next, { status: 'running', startTs: stamp, started: new Date(stamp).toISOString(), phase: 'worker_run', phaseStartedTs: stamp, reason: null, waitingFor: undefined });
      jobs.push(queued);
      jobIndex.set(queued.id, queued);
      if (jobs.length > 200) {
        const retired = jobs.findIndex(job => job.id.startsWith('1213-025103-') && job.status === 'done' && job.endTs < stamp - 10 * minute);
        if (retired >= 0) jobIndex.delete(jobs.splice(retired, 1)[0].id);
      }
      break;
    }
  }
}
const alert = (id, projectId, severity, kind, title, detail, label, command = null, jobId = null) =>
  ({ id, projectId, severity, kind, title, detail, action: { label, command }, jobIds: jobId ? [jobId] : [], count: 1, sinceTs: started - 42 * minute, dismissed: false, technical: `${kind}: condition observed in the last sample` });
const failedIn = projectId => jobs.find(job => job.projectId === projectId && ['failed', 'timeout', 'lost'].includes(job.status))?.id ?? jobs.find(job => job.projectId === projectId)?.id;
const jobIn = (projectId, status) => jobs.find(job => job.projectId === projectId && (!status || job.status === status))?.id;
const alerts = blank ? [] : [
  alert('import', 'sortpilot', 'critical', 'task-failed', 'The import check did not finish', 'The task touched a file outside its brief.', 'Inspect the changes and narrow the brief.', `crew show ${failedIn('sortpilot')}`, failedIn('sortpilot')),
  alert('queue', 'ledger', 'warning', 'queue-stuck', 'A billing task is still waiting', 'No worker slot has opened for this task.', 'Check which workers have room.', 'crew jobs', jobIn('ledger')),
  alert('review', 'crochet', 'info', 'review-waiting', 'A patch is ready to review', 'The worker has written up its changes.', 'Open the task and read the result.', null, jobs.find(job => job.projectId === 'crochet' && job.needsReview)?.id),
  alert('disk', null, 'critical', 'computer', 'Worktree storage is nearly full', 'The computer has less than 8 GB free on the work drive.', 'Free some disk space before starting more work.'),
  alert('network', null, 'warning', 'network', 'The worker endpoint dropped a connection', 'A recent request could not reach the Codex host.', 'Check the network if this happens again.'),
  alert('usage', null, 'info', 'usage', 'Weekly allowance reset is coming up', 'The next reset is tomorrow.', 'Check the reset time on System.')
];

const jobStamp = job => job.endTs ?? job.startTs ?? job.queuedTs;
const elapsedMs = job => job.durationSec == null ? null : job.durationSec * 1000;
const median = values => {
  const sorted = values.filter(value => value != null).sort((left, right) => left - right);
  const middle = Math.floor(sorted.length / 2);
  return sorted.length ? (sorted[middle] + sorted[Math.floor((sorted.length - 1) / 2)]) / 2 : null;
};
const dayKey = stamp => new Date(stamp).toISOString().slice(0, 10);
const failure = job => ['failed', 'timeout', 'lost'].includes(job.status);
function daily(projectId, selected, count, now) {
  const days = Array.from({ length: count }, (_, index) => ({ day: dayKey(now - (count - index - 1) * day), projectId, done: 0, failed: 0, refused: 0, cancelled: 0, other: 0, tokens: 0 }));
  const lookup = new Map(days.map(sample => [sample.day, sample]));
  for (const job of selected) {
    const sample = lookup.get(dayKey(jobStamp(job)));
    if (!sample) continue;
    sample[failure(job) ? 'failed' : ['done', 'refused', 'cancelled'].includes(job.status) ? job.status : 'other']++;
    sample.tokens += job.tokens ?? 0;
  }
  return days;
}

const projects = blank ? new Map() : new Map(projectSeeds.map(([id, name, description, owner, environment, priority, color, activity], index) => {
  const defaults = { name, description, owner, environment, priority, color };
  const path = ['north-studio', 'south-studio'].includes(id) ? `C:\\Work\\${id.split('-')[0]}\\Studio` : `C:\\Work\\${name}`;
  const locations = [{ path, exists: id !== 'archive' }];
  if (id === 'crochet') locations.push({ path: 'D:\\Worktrees\\Crochet', exists: true });
  return [id, { id, defaults, overrides: id === 'crochet' ? { pinned: true } : {}, activity, locations, stack: index % 2 ? ['PowerShell'] : ['Node.js', 'TypeScript'],
    remote: id === 'archive' ? null : `github.com/example/${id}`, archivedByDefault: id === 'archive', dependsOn: ['sortpilot', 'relay'].includes(id) ? ['harbor'] : [] }];
}));

function snapshot(project, now = Date.now()) {
  const own = jobs.filter(job => job.projectId === project.id);
  const recent = own.filter(job => jobStamp(job) >= now - 7 * day);
  const completed = own.filter(job => job.status === 'done' || failure(job)).slice(0, 5);
  const openAlerts = Object.fromEntries(['critical', 'warning', 'info'].map(severity => [severity, alerts.filter(alert => alert.projectId === project.id && !alert.dismissed && alert.severity === severity).length]));
  const lastActivityTs = own[0] ? jobStamp(own[0]) : null;
  const failedOften = completed.length >= 5 && completed.filter(failure).length >= completed.length / 2;
  const health = openAlerts.critical || failedOften ? 'problem' : openAlerts.warning ? 'attention' : lastActivityTs == null || lastActivityTs < now - 30 * day ? 'unknown' : 'healthy';
  const healthReason = openAlerts.critical ? 'An open critical alert needs a decision.' : failedOften ? 'At least half of the last five finished tasks failed.'
    : openAlerts.warning ? 'A warning needs a look.' : health === 'unknown' ? 'No task has been recorded in the last 30 days.' : 'No critical alerts or warnings are open.';
  const dependsOn = project.overrides.dependsOn ?? project.dependsOn;
  const usedBy = [...projects.values()].filter(peer => (peer.overrides.dependsOn ?? peer.dependsOn).includes(project.id)).map(peer => peer.id);
  const resultCount = result => recent.filter(job => job.verdict?.result === result).length;
  return { id: project.id, ...project.defaults, archived: project.archivedByDefault, pinned: false, ...project.overrides,
    defaults: project.defaults, overridden: Object.keys(project.overrides), stack: project.stack, remote: project.remote, locations: project.locations,
    health, healthReason, activity: project.activity, dependsOn, usedBy, lastActivityTs, openAlerts,
    stats: { tasks: recent.length, done: recent.filter(job => job.status === 'done').length, failed: recent.filter(failure).length,
      refused: recent.filter(job => job.status === 'refused').length, running: recent.filter(job => ['starting', 'running'].includes(job.status)).length,
      queued: recent.filter(job => job.status === 'queued').length, needsReview: recent.filter(job => job.needsReview).length,
      accepted: resultCount('accepted'), acceptedWithFixes: resultCount('accepted-with-fixes'), rejected: resultCount('rejected'),
      tokens: recent.reduce((sum, job) => sum + (job.tokens ?? 0), 0), medianMs: median(recent.filter(job => job.status === 'done').map(elapsedMs)),
      daily: daily(project.id, recent, 7, now).map(({ day, done, failed, refused, other }) => ({ day, done, failed, other: other + refused })) } };
}

const system = blank ? [] : Array.from({ length: 7 * 12 + 1 }, (_, index) => ({ ts: started - (84 - index) * 2 * hour,
  cpuPct: 12 + index * 17 % 57, ramUsedMB: 9420 + index * 511 % 7000, ramTotalMB: 32768, gpuUtilPct: index * 11 % 77,
  vramUsedMB: 4000 + index * 317 % 5100, vramTotalMB: 12288, gpuTempC: 43 + index % 15, diskFreeGB: 7.8, onAC: true, batteryPct: null }));
const network = ['api.anthropic.com', 'api.openai.com', 'github.com'].map((host, hostIndex) => ({ host,
  samples: system.map(({ ts }, index) => { const reachable = hostIndex !== 1 || index % 19 !== 0;
    return { ts, ttfbMs: reachable ? 75 + (index * 41 + hostIndex * 77) % 380 : null, ok: hostIndex !== 0 && reachable, reachable }; }) }));
const bandwidth = system.map(({ ts }, index) => ({ ts, mbps: 45 + index * 37 % 220 }));
const phasesFor = job => !job.endTs || !job.startTs ? {} : { routing: 450, worktree_create: 2650, worker_run: Math.max(0, elapsedMs(job) - 5200), collect: 1600, patch_write: 500 };
const cause = job => job.status === 'timeout' ? [{ rule: 'time-limit', detail: 'The worker reached its time limit before returning a result.' }]
  : elapsedMs(job) > 420000 ? [{ rule: 'long-worker-run', detail: 'The worker spent longer than usual producing the result.' }] : [];
const events = jobs.flatMap(job => {
  const base = { jobId: job.id, projectId: job.projectId, jobName: job.name, provider: job.provider };
  const markers = [{ ...base, ts: job.queuedTs, type: 'job.requested' }];
  if (job.startTs) markers.push({ ...base, ts: job.startTs, type: 'job.started' });
  if (job.endTs) markers.push({ ...base, ts: job.endTs, type: job.status === 'cancelled' ? 'job.cancelled' : failure(job) ? 'job.failed' : 'job.finished', status: job.status, durationMs: elapsedMs(job) });
  if (job.verdict) markers.push({ ...base, ts: job.verdict.ts, type: 'job.reviewed', result: job.verdict.result });
  return markers;
}).sort((left, right) => right.ts - left.ts);

function detail(job) {
  let offset = 0;
  const phaseBars = Object.entries(phasesFor(job)).map(([name, durationMs]) => {
    const bar = { name, durationMs, offsetMs: offset };
    offset += durationMs;
    return bar;
  });
  const timeline = events.filter(event => event.jobId === job.id).reverse().map(event => ({ ...event, offsetMs: event.ts - job.queuedTs }));
  const near = sample => Math.abs(sample.ts - jobStamp(job)) < 2 * hour;
  const systemSamples = system.filter(near);
  return { job, brief: `Update the first-run experience so a new teammate can tell what to do next. Keep the changes scoped to this repository.\n\n## What to check\n- Make the guidance concrete.\n- Keep the current keyboard behavior.\n- Report the checks you ran.`,
    result: job.status === 'done' ? '## Result\n\nAdded **clear next steps** to the welcome screen and revised onboarding notes.\n\n- Verified keyboard navigation.\n- Ran `node --check` on the updated module.\n\nSee [the onboarding guide](docs/onboarding.md) for the wording.' : null,
    patch: job.patch ? 'diff --git a/src/welcome.js b/src/welcome.js\n--- a/src/welcome.js\n+++ b/src/welcome.js\n@@ -1 +1 @@\n-export const welcome = "Welcome";\n+export const welcome = "Choose a project to see its tasks.";\ndiff --git a/docs/onboarding.md b/docs/onboarding.md\n--- a/docs/onboarding.md\n+++ b/docs/onboarding.md\n@@ -1 +1 @@\n-Open a task.\n+Choose a project, then open a task to see its result.' : null,
    patchTruncated: false, log: '[02:51:02] Workspace prepared\n[02:51:05] Worker started\n[02:53:29] Output checked', errors: job.reason, slowCauses: cause(job),
    analysis: { id: job.id, phaseBars, timeline, system: systemSamples, network: systemSamples.map(sample => ({ ts: sample.ts,
      endpoints: network.map(host => ({ host: host.host, ...host.samples.find(item => item.ts === sample.ts) })) })) } };
}

function analytics(now, since, cutoff, projectId) {
  const scoped = jobs.filter(job => !projectId || projectId === job.projectId);
  const selected = scoped.filter(job => jobStamp(job) >= cutoff);
  const done = selected.filter(job => job.status === 'done');
  const keys = projectId ? [projectId] : [...projects.keys()];
  const verdictCount = rows => ({ accepted: rows.filter(job => job.verdict?.result === 'accepted').length,
    acceptedWithFixes: rows.filter(job => job.verdict?.result === 'accepted-with-fixes').length,
    rejected: rows.filter(job => job.verdict?.result === 'rejected').length });
  const reviewed = scoped.filter(job => job.verdict?.ts >= cutoff && job.verdict.ts <= now);
  const members = tiers.flatMap((tier, index) => {
    const rows = scoped.filter(job => job.tier === tier && (['running', 'starting', 'queued'].includes(job.status) || jobStamp(job) >= cutoff));
    if (!rows.length) return [];
    const running = rows.filter(job => ['running', 'starting'].includes(job.status));
    const times = rows.map(job => running.includes(job) ? now - job.startTs : elapsedMs(job));
    return [{ provider: providers[index], model: models[index], tier, tasks: rows.length, running: running.filter(job => job.status === 'running').length,
      starting: running.filter(job => job.status === 'starting').length,
      queued: rows.filter(job => job.status === 'queued').length, done: rows.filter(job => job.status === 'done').length,
      failed: rows.filter(failure).length, refused: rows.filter(job => job.status === 'refused').length, cancelled: rows.filter(job => job.status === 'cancelled').length,
      tokens: rows.reduce((total, job) => total + (job.tokens ?? 0), 0), workMs: times.reduce((total, value) => total + (value ?? 0), 0),
      medianMs: median(times), filesChanged: rows.reduce((total, job) => total + job.filesChanged.length, 0), ...verdictCount(rows) }];
  });
  return { since, project: projectId, generatedTs: now,
    members, reviews: { total: reviewed.length, ...verdictCount(reviewed) },
    daily: keys.flatMap(id => daily(id, selected.filter(job => job.projectId === id), Math.ceil((now - cutoff) / day) + 1, now)),
    durations: tiers.flatMap((tier, index) => { const values = done.filter(job => job.tier === tier).map(elapsedMs); return values.length ? [{ tier, provider: providers[index], values }] : []; }),
    phases: selected.filter(job => job.startTs).slice(0, 30).map(job => ({ jobId: job.id, tier: job.tier, model: job.model, startTs: job.startTs, phases: phasesFor(job) })),
    queueWait: selected.filter(job => job.startTs).map(job => ({ ts: job.startTs, ms: job.startTs - job.queuedTs })),
    tokensPerSec: [...new Set(models)].flatMap(model => { const rates = done.filter(job => job.model === model).map(job => job.tokens / job.durationSec); return rates.length ? [{ model, median: median(rates), samples: rates.length }] : []; }),
    system: system.filter(sample => sample.ts >= cutoff), bandwidth: bandwidth.filter(sample => sample.ts >= cutoff),
    network: blank ? [] : network.map(host => ({ host: host.host, samples: host.samples.filter(sample => sample.ts >= cutoff) })),
    jobMarkers: selected.filter(job => job.startTs && job.endTs).map(({ id, startTs, endTs, provider }) => ({ jobId: id, startTs, endTs, provider })),
    slowJobs: selected.filter(job => elapsedMs(job) > 420000).sort((left, right) => elapsedMs(right) - elapsedMs(left)).slice(0, 5)
      .map(job => ({ jobId: job.id, tier: job.tier, model: job.model, totalMs: elapsedMs(job), causes: cause(job) })),
    scorecard: [...new Set(models)].flatMap(model => [...new Set(selected.filter(job => job.model === model).map(job => job.category))].map(category => {
      const tasks = selected.filter(job => job.model === model && job.category === category);
      const reviewed = tasks.filter(job => job.verdict);
      return { model, category, jobs: tasks.length, reviewed: reviewed.length,
        acceptanceRate: reviewed.length ? reviewed.filter(job => job.verdict.result !== 'rejected').length / reviewed.length : null,
        cleanRate: reviewed.length ? reviewed.filter(job => job.verdict.result === 'accepted').length / reviewed.length : null,
        medianMs: median(tasks.map(elapsedMs)), guardViolationsPerJob: 0, escalationRate: 0, medianTokensPerSec: null, verdict: 'not-enough-data' };
    })) };
}

const policy = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
const assets = new Set('index.html styles.css icon.svg manifest.webmanifest main.js lib.js charts.js components.js task-panel.js view-home.js view-tasks.js view-alerts.js view-insights.js view-projects.js view-system.js view-events.js view-running.js running.js telemetry.js'.split(' '));
const media = { html: 'text/html; charset=utf-8', css: 'text/css; charset=utf-8', svg: 'image/svg+xml', webmanifest: 'application/manifest+json', js: 'text/javascript; charset=utf-8' };
const json = (response, status, body) => { response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' }); response.end(JSON.stringify(body)); };
const fail = (response, status, error) => json(response, status, { error });
const options = { color: colors, environment: ['development', 'staging', 'production', 'none'], priority: ['high', 'normal', 'low'] };
const textFields = { name: 60, owner: 60, description: 300 };

function projectUpdate(project, body) {
  const changes = { ...project.overrides };
  for (const [key, value] of Object.entries(body)) {
    if (!Object.hasOwn(textFields, key) && !Object.hasOwn(options, key) && !['pinned', 'archived', 'dependsOn'].includes(key)) return null;
    if (value === null) { delete changes[key]; continue; }
    if (Object.hasOwn(textFields, key)) {
      if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value) || value.trim().length > textFields[key]) return null;
      changes[key] = value.trim();
    } else if (Object.hasOwn(options, key)) {
      if (!options[key].includes(value)) return null;
      changes[key] = value;
    } else if (key === 'dependsOn') {
      if (!Array.isArray(value) || value.some(id => id === project.id || !projects.has(id))) return null;
      changes[key] = [...new Set(value)];
    } else {
      if (typeof value !== 'boolean') return null;
      changes[key] = value;
    }
  }
  return changes;
}

// Review and apply stand-ins, held in memory so the verdict form and the branch flow can be walked through without a repository.
const patchHash = 'f'.repeat(64);
const branches = new Set();
const applyView = job => ({ state: branches.has(job.id) ? 'branched' : 'ready', repo: job.gitTop, baseCommit: '4f79799', branch: `crew/${job.id}`, patchHash,
  commit: branches.has(job.id) ? '8c1e2a7' : null, canDelete: branches.has(job.id), currentBranch: 'main', confirmation: 'fixture-confirmation', warnings: [], blockers: [],
  files: job.filesChanged.map(path => ({ path, added: 4, removed: 1 })) });

async function post(request, response, path) {
  const match = /^\/api\/projects\/([^/]+)$/.exec(path);
  const review = /^\/api\/jobs\/([^/]+)\/(verdict|apply)$/.exec(path);
  if (!match && !review && !['/api/alerts/dismiss', '/api/usage/refresh'].includes(path)) return fail(response, 405, 'POST is not supported here.');
  if (request.headers.origin !== `http://${request.headers.host}` || request.headers['x-crew-app'] !== '1') return fail(response, 403, 'Origin or app header not allowed.');
  if (!/^application\/json(?:\s*;|\s*$)/i.test(request.headers['content-type'] ?? '')) return fail(response, 415, 'Expected JSON.');
  const cap = 16 * 1024;
  if (Number(request.headers['content-length']) > cap) return fail(response, 413, 'Body too large.');
  const chunks = [];
  let size = 0;
  for await (const chunk of request) { size += chunk.length; if (size <= cap) chunks.push(chunk); }
  if (size > cap) return fail(response, 413, 'Body too large.');
  let body;
  try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { return fail(response, 400, 'Malformed JSON.'); }
  if (!body || typeof body !== 'object' || Array.isArray(body)) return fail(response, 400, 'Expected a JSON object.');
  if (path === '/api/usage/refresh') {
    if (Object.keys(body).length) return fail(response, 400, 'Expected an empty JSON object.');
    const now = Date.now();
    if (now < usageRefreshUntil) return json(response, 200, { started: false });
    usageRefreshedAt = usageRefreshUntil;
    usageRefreshUntil = now + 1800;
    return json(response, 200, { started: true });
  }
  if (review) {
    const job = jobIndex.get(decodeURIComponent(review[1]));
    if (!job) return fail(response, 404, 'Unknown task.');
    if (review[2] === 'verdict') {
      if (!['accepted', 'accepted-with-fixes', 'rejected'].includes(body.result)) return fail(response, 400, 'Choose a verdict.');
      job.verdict = { result: body.result, reason: String(body.reason ?? ''), testsPassed: body.testsPassed === true, ts: Date.now() };
      job.needsReview = false;
      return json(response, 200, { job });
    }
    if (body.patchHash !== patchHash || request.headers['x-crew-review'] !== 'fixture-confirmation') return fail(response, 409, 'The patch changed. Refresh and read the new diff.');
    if (body.action === 'branch') branches.add(job.id); else branches.delete(job.id);
    return json(response, 200, applyView(job));
  }
  if (match) {
    const project = projects.get(decodeURIComponent(match[1]));
    if (!project) return fail(response, 404, 'Unknown project.');
    const next = projectUpdate(project, body);
    if (!next) return fail(response, 400, 'Invalid project details.');
    project.overrides = next;
    return json(response, 200, snapshot(project));
  }
  if (typeof body.id !== 'string' || typeof body.dismissed !== 'boolean') return fail(response, 400, 'Invalid dismissal.');
  const item = alerts.find(alert => alert.id === body.id);
  if (!item) return fail(response, 404, 'Unknown alert.');
  item.dismissed = body.dismissed;
  return json(response, 200, { ok: true });
}

async function serve(request, response) {
  response.setHeader('Cache-Control', 'no-store');
  response.setHeader('Content-Security-Policy', policy);
  response.setHeader('X-Content-Type-Options', 'nosniff');
  if (request.socket.remoteAddress !== '127.0.0.1' || !hosts.has(request.headers.host)) return fail(response, 403, 'Loopback only.');
  const url = new URL(request.url, origin);
  const path = url.pathname;
  if (request.method === 'POST') return post(request, response, path);
  if (request.method !== 'GET') return fail(response, 405, 'Method not allowed.');
  const now = Date.now();
  advanceActivity(now);
  if (path === '/api/state') {
    const id = url.searchParams.get('job');
    const detailJob = id && jobIndex.get(id);
    const usageRefreshing = now < usageRefreshUntil;
    const refreshedAt = usageRefreshing ? usageRefreshedAt : usageRefreshUntil;
    const usage = blank ? {} : Object.fromEntries(['claude', 'codex'].map((name, index) => {
      const asOfTs = refreshedAt || started - (index ? 48 : 2) * minute;
      const ageMinutes = Math.floor((now - asOfTs) / minute);
      return [name, { weekly: 30 + index * 12, fiveHour: 12 + index * 7, asOfTs, ageMinutes,
        source: refreshedAt || !index ? 'live' : 'log', stale: now - asOfTs > 15 * minute,
        error: index && !refreshedAt ? 'Codex is not signed in. Run codex login.' : null,
        weeklyResets: started + day, fiveHourResets: started + 3 * hour, pace: { elapsedPct: 54, overPace: false } }];
    }));
    const queue = new Map();
    const crew = Object.entries(slots).map(([provider, capacity]) => {
      const active = jobs.filter(job => job.provider === provider);
      const queued = queueFor(provider).map((job, index) => {
        queue.set(job.id, { queuePosition: index + 1, expectedStartTs: job.waitingFor === 'slot' ? now + (index + 1) * minute
          : job.waitingFor === 'codex-reset' ? now + hour : null });
        return job.id;
      });
      return { provider, slots: capacity, running: active.filter(job => job.status === 'running').map(job => job.id),
        starting: active.filter(job => job.status === 'starting').map(job => job.id), queued };
    });
    const projected = job => ['running', 'starting'].includes(job.status) ? { ...job, durationSec: Math.floor((now - job.startTs) / 1000) } : { ...job, hasPatch: job.status === 'done' && Boolean(job.patch), ...queue.get(job.id) };
    return json(response, 200, { version: '0.3.1', generated: new Date(now).toISOString(), mode: 'normal', modeReason: 'Plan allowance is available.', usage, usageRefreshing,
      local: { up: !blank, models: blank ? [] : models.slice(-2), tiers: blank ? {} : { local: models[4], 'local-plus': models[5] } },
      dispatcher: { running: !blank, log: blank ? [] : ['[02:51:02] Waiting for a worker slot', '[02:52:29] One slot available'] }, heartbeat: blank ? 'not registered' : 'registered',
      handoffs: blank ? [] : [{ name: 'Catalog handoff', lines: ['The catalog import was reviewed.', 'Next session: follow up on the keyboard check.'] }],
      jobs: jobs.slice(0, 200).map(projected), crew, projects: [...projects.values()].map(project => snapshot(project, now)), alerts,
      computer: system.at(-1) ?? null, limits: { maxConcurrent: slots.codex, maxLocalConcurrent: slots.ollama, hardPerDay: 3, hardToday: blank ? 0 : 1, claudeSaverAt: 70, claudeCriticalAt: 85, codexSaverAt: 75, codexStopAt: 95 },
      typicalMs: Object.fromEntries(tiers.map(tier => [tier, median(jobs.filter(job => job.tier === tier && job.status === 'done').map(elapsedMs))])),
      detail: detailJob ? { id, job: projected(detailJob), brief: detail(detailJob).brief, result: detail(detailJob).result } : null });
  }
  const reviewRoute = /^\/api\/jobs\/([^/]+)\/apply$/.exec(path);
  if (reviewRoute) {
    const job = jobIndex.get(decodeURIComponent(reviewRoute[1]));
    return job?.patch ? json(response, 200, applyView(job)) : fail(response, 404, 'Unknown task.');
  }
  if (path === '/api/job') {
    const id = url.searchParams.get('id') ?? '';
    if (!idPattern.test(id)) return fail(response, 400, 'Malformed task ID.');
    const job = jobIndex.get(id);
    return job ? json(response, 200, { ...detail(job), job: { ...detail(job).job, hasPatch: job.status === 'done' && Boolean(job.patch) }, patchHash: job.patch ? patchHash : null }) : fail(response, 404, 'Unknown task.');
  }
  if (path === '/api/analytics' || path === '/api/events') {
    const since = url.searchParams.get('since') ?? '7d';
    const match = /^([1-9]\d{0,2})([hd])$/.exec(since);
    const project = url.searchParams.get('project');
    if (!match || (project && !projects.has(project))) return fail(response, 400, 'Invalid range or project.');
    const cutoff = now - Number(match[1]) * (match[2] === 'd' ? day : hour);
    if (path === '/api/analytics') return json(response, 200, analytics(now, since, cutoff, project));
    const job = url.searchParams.get('job');
    const limit = url.searchParams.get('limit') ?? '300';
    if (!/^(?:[1-9]\d{0,2}|1000)$/.test(limit) || (job && !idPattern.test(job))) return fail(response, 400, 'Invalid limit or task ID.');
    const filtered = events.filter(event => event.ts >= cutoff && (!project || project === event.projectId) && (!job || job === event.jobId));
    return json(response, 200, { events: filtered.slice(0, Number(limit)), total: filtered.length, truncated: filtered.length > Number(limit) });
  }
  const asset = path === '/' ? 'index.html' : /^\/app\/([^/]+)$/.exec(path)?.[1];
  if (!assets.has(asset)) return fail(response, 404, 'Not found.');
  const content = await readFile(new URL(`../${asset}`, import.meta.url));
  response.writeHead(200, { 'Content-Type': media[asset.split('.').at(-1)] });
  response.end(content);
}

createServer((request, response) => serve(request, response).catch(error => {
  if (!response.headersSent) fail(response, error instanceof URIError ? 400 : 500, 'Could not serve the request.');
  else response.end();
})).listen(port, '127.0.0.1', () => console.log(`Control Room fixture: ${origin}${blank ? '/?case=empty' : '/'}`));
