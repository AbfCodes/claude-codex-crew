import { activeTask, byHealth, colors, crewElapsed, failedTask, h, icon, jobName, list, num, parentFolder, patch, pct, projectName, sections, text, timeLabel, usageAge, words } from './lib.js';
import { button, chip, empty, iconButton, layer, menu, picker, pill, tile } from './components.js';
import { viewHome } from './view-home.js';
import { keepTaskFilters, viewTasks } from './view-tasks.js';
import { viewAlerts } from './view-alerts.js';
import { viewInsights } from './view-insights.js';
import { viewProjects } from './view-projects.js';
import { allowanceLeft, viewSystem } from './view-system.js';
import { viewEvents } from './view-events.js';
import { taskPanel } from './task-panel.js';
import { viewRunning } from './view-running.js';
import { createFeeds, refreshAll as refreshFeeds } from './telemetry.js';

const views = { home: viewHome, running: viewRunning, tasks: viewTasks, alerts: viewAlerts, insights: viewInsights, projects: viewProjects, system: viewSystem, events: viewEvents };
const app = document.querySelector('#app');
const layers = document.querySelector('#layers');
const toasts = document.querySelector('#toasts');
const drawerMedia = matchMedia('(max-width: 899px)');
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
const preference = key => { try { return localStorage.getItem(`crew.${key}`); } catch { return null; } };
const remember = (key, value) => { try { localStorage.setItem(`crew.${key}`, value); } catch {} };
let advanced = preference('mode') === 'advanced';
let collapsed = preference('sidebar') === 'collapsed';
let theme = preference('theme') ?? 'system';
let drawer = false;
let state = {};
let usageRequest = false;
let lastConnected = null;
let failures = 0;
let stateRequest = 0;
let timer;
let crewTimer;
let liveFade;
let hiddenSnapshot;
let awaySnapshot;
let awaySummary;
const observedLoss = new Map();
let resourceTimer;
let visibleKey = '';
let previousView;
let previousTask;
let taskTrigger;
let route;
let jumpTimer;
let jumpPending = false;
let searchSession = null;
let jobRequest = null;
let refreshing = false;
let retrying = false;
let lastRefresh = null;
const feeds = createFeeds();
const resources = new Map();
const previousTaskAnalytics = new Map();
const details = new Map();

function href(projectId, section, values = {}) {
  const params = values instanceof URLSearchParams ? values : new URLSearchParams(Object.entries(values).filter(([, value]) => value != null && value !== ''));
  return `#/${projectId ? `p/${encodeURIComponent(projectId)}` : 'all'}/${section}${params.size ? `?${params}` : ''}`;
}

function parse(hash) {
  const [address, query] = hash.split('?');
  const match = /^#\/(all|p\/([^/]+))\/([a-z]+)$/.exec(address);
  if (!match || !Object.hasOwn(sections, match[3])) return { projectId: null, section: 'home', params: new URLSearchParams() };
  try { return { projectId: match[2] ? decodeURIComponent(match[2]) : null, section: match[3], params: new URLSearchParams(query) }; }
  catch { return { projectId: null, section: 'home', params: new URLSearchParams() }; }
}

function navigate(address, replace = false) {
  if (location.hash !== address) history[replace ? 'replaceState' : 'pushState'](null, '', address);
  routeChanged();
}

function set(values, typing = false) {
  const params = new URLSearchParams(route.params);
  for (const [key, value] of Object.entries(values)) {
    if (value == null || value === '') params.delete(key);
    else params.set(key, value);
  }
  const input = document.activeElement;
  const replace = typing && input === searchSession;
  searchSession = typing ? input : null;
  navigate(href(route.projectId, route.section, params), replace);
}

function scopeHref(id, section = route.section) {
  const params = new URLSearchParams();
  const keys = ['since', 'status', 'provider', 'tier', 'category', 'sort', 'by', 'layout', 'archived', 'projectSort'];
  if (section === 'tasks') keys.push('session', 'q', 'limit', 'model', 'effort');
  if (section === route.section) for (const key of keys) {
    if (route.params.has(key)) params.set(key, route.params.get(key));
  }
  if (id !== route.projectId && section === 'tasks') {
    const jobs = list(state.jobs).filter(job => !id || job.projectId === id);
    keepTaskFilters(params, jobs, new Map(list(state.projects).map(project => [project.id, project])), advanced);
  }
  return href(id, section, params);
}

function toast(message, action) {
  const notice = h('div', { class: 'toast' }, message, action && button(action.label, () => { notice.remove(); action.run(); }));
  toasts.append(notice);
  setTimeout(() => notice.remove(), action ? 12000 : 4500);
}

async function request(path, body) {
  const options = { cache: 'no-store', signal: AbortSignal.timeout(9000) };
  if (body) Object.assign(options, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Crew-App': '1' }, body: JSON.stringify(body) });
  const response = await fetch(path, options);
  if (!response.ok) throw Object.assign(new Error(response.status === 400 ? 'The server could not accept these details. Check the values and try again.'
    : response.status === 404 ? 'This record is not available.' : 'The request did not complete. Try again.'), { status: response.status });
  return response.json();
}

function closeTask() { set({ task: null, tab: null, log: null }); }

async function saveProject(id, changes) {
  let project;
  try { project = await request(`/api/projects/${encodeURIComponent(id)}`, changes); }
  catch (error) { throw new Error(error.status ? error.message : 'Not connected. Run crew app and try again.'); }
  stateRequest++;
  state = { ...state, projects: list(state.projects).map(item => item.id === id ? project : item) };
  render();
  toast('Project details saved');
  pollState();
}

const pendingAlerts = new Set();
async function dismiss(alert, dismissed = !alert.dismissed) {
  if (pendingAlerts.has(alert.id)) return;
  pendingAlerts.add(alert.id);
  try {
    await request('/api/alerts/dismiss', { id: alert.id, dismissed });
    stateRequest++;
    state = { ...state, alerts: list(state.alerts).map(item => item.id === alert.id ? { ...item, dismissed } : item) };
    render();
    toast(dismissed ? 'Alert dismissed' : 'Alert restored', dismissed && { label: 'Undo', run: () => dismiss(alert, false) });
    pollState();
  } catch (error) { toast(error.status ? error.message : 'Not connected. Run crew app and try again.'); }
  finally { pendingAlerts.delete(alert.id); }
}

function context() {
  const { projectId, section, params } = route;
  const projects = list(state.projects);
  const allJobs = list(state.jobs);
  const allAlerts = list(state.alerts);
  const byId = new Map(projects.map(project => [project.id, project]));
  const scope = items => projectId ? items.filter(item => item.projectId === projectId) : items;
  const nameCounts = new Map();
  for (const project of projects) {
    const name = projectName(project).toLocaleLowerCase();
    nameCounts.set(name, (nameCounts.get(name) ?? 0) + 1);
  }
  const resource = resources.get(resourcePath());
  if (section === 'tasks' && resource?.data) previousTaskAnalytics.set(projectId, resource.data);
  const analytics = resource?.data ?? (section === 'tasks' ? previousTaskAnalytics.get(projectId) : undefined);
  const detail = details.get(params.get('task'));
  return { state, projectId, section, params, projects, byId, advanced, project: byId.get(projectId), allJobs, allAlerts, observedLoss,
    jobs: scope(allJobs), alerts: params.get('computer') === '1' && !projectId && section === 'alerts' ? allAlerts.filter(alert => !alert.projectId) : scope(allAlerts),
    duplicate: project => (nameCounts.get(projectName(project).toLocaleLowerCase()) ?? 0) > 1,
    range: range(), analytics, events: resource?.data, resourceError: resource?.error, detail: detail?.data, detailError: detail?.error,
    telemetry: { refreshing, lastRefresh, feeds: feeds.list() }, refreshAll, rerender: render,
    href, projectHref: scopeHref, taskHref: id => { const next = new URLSearchParams(params); next.set('task', id); next.delete('tab'); next.delete('log'); return href(projectId, section, next); },
    set, closeTask, toast, saveProject, dismiss, layers, refreshUsage, usageRefreshing: usageRequest || state.usageRefreshing };
}

function sectionLabel(key) { return key === 'projects' && route.projectId ? 'About this project' : sections[key]; }

function projectSwitcher(ctx, anchor) {
  const items = [...ctx.projects].sort(byHealth);
  const choice = project => ({ label: projectName(project), search: `${project.owner ?? ''} ${parentFolder(project)}`,
    content: [tile(project), h('span', { class: 'picker-identity' }, h('strong', {}, projectName(project)), h('small', {},
      [project.owner, ctx.duplicate(project) && parentFolder(project)].filter(Boolean).join(' · ') || 'No owner recorded')),
    pill(project.health)], run: () => navigate(scopeHref(project.id)) });
  const group = project => project.archived ? 'Archived' : ['problem', 'attention'].includes(project.health) ? 'Needs attention'
    : project.pinned ? 'Pinned' : ['active', 'running'].includes(project.activity) ? 'Active' : 'Quiet';
  picker(layers, 'Switch project', [{ items: [{ label: 'All projects', content: chip(null, null, 'All projects'), run: () => navigate(scopeHref(null)) }] },
    ...['Needs attention', 'Pinned', 'Active', 'Quiet', 'Archived'].map(label => ({ label, fold: label === 'Archived', items: items.filter(project => group(project) === label).map(choice) }))],
  { anchor, placeholder: 'Find a project' });
}

function palette() {
  const ctx = context();
  const projectChoices = [{ label: 'All projects', run: () => navigate(scopeHref(null)) }, ...ctx.projects.filter(project => project.id).map(project => ({
    label: projectName(project), search: parentFolder(project), content: [chip(project), ctx.duplicate(project) && h('small', {}, parentFolder(project))], run: () => navigate(scopeHref(project.id)) }))];
  const sectionChoices = Object.keys(sections).filter(key => advanced || key !== 'events').map(key => ({ label: sectionLabel(key), run: () => navigate(href(route.projectId, key)) }));
  const tasks = ctx.allJobs.filter(job => job.id).map(job => ({ label: jobName(job), search: job.id,
    content: [jobName(job), h('small', {}, ' · ', projectName(ctx.byId.get(job.projectId))), h('code', {}, job.id)],
    run: () => job.projectId === route.projectId || !route.projectId ? set({ task: job.id, tab: null, log: null }) : navigate(href(job.projectId, route.section, { task: job.id })) }));
  const actions = [{ label: `Switch to ${advanced ? 'Simple' : 'Advanced'}`, run: () => setMode(!advanced) },
    ...['system', 'light', 'dark'].map(mode => ({ label: `Use ${mode} theme`, run: () => setTheme(mode) })), { label: 'Refresh all telemetry', run: refreshAll }];
  picker(layers, 'Search or jump to', [{ label: 'Projects', items: projectChoices }, { label: 'Sections', items: sectionChoices },
    { label: 'Tasks', items: tasks }, { label: 'Actions', items: actions }]);
}

function shortcuts() {
  layer(layers, 'Keyboard shortcuts', h('dl', { class: 'dialog-body shortcut-list' }, [
    ['Ctrl K or /', 'Search or jump to'], ['g then h / t / a', 'Home / Tasks / Alerts'], ['g then i / p / s / r', 'Insights / Projects / System / Running now'], ['g then e', 'Event log (Advanced)'],
    ['[', 'Toggle sidebar'], ['Esc', 'Close the top layer'], ['?', 'Show keyboard shortcuts']].map(([key, label]) => h('div', {}, h('dt', {}, h('kbd', {}, key)), h('dd', {}, label)))));
}

function setTheme(next) {
  theme = next;
  document.documentElement.dataset.theme = next;
  remember('theme', next);
}

function setMode(next) {
  if (advanced === next) return;
  advanced = next;
  remember('mode', next ? 'advanced' : 'simple');
  if (!advanced && route.section === 'events') navigate(href(route.projectId, 'home', { task: route.params.get('task') }), true);
  else routeChanged();
}

function settings(anchor) {
  menu(layers, 'Settings', [...['system', 'light', 'dark'].map(mode => [`${mode[0].toUpperCase()}${mode.slice(1)} theme${mode === theme ? ' · current' : ''}`, () => setTheme(mode)]),
    [usageRequest || state.usageRefreshing ? 'Refreshing…' : 'Refresh now', refreshUsage], ['Keyboard shortcuts', shortcuts]], anchor);
}

function toggleSidebar() {
  if (drawerMedia.matches) drawer = !drawer;
  else { collapsed = !collapsed; remember('sidebar', collapsed ? 'collapsed' : 'expanded'); }
  render();
}

function sidebar(ctx) {
  const active = ctx.project;
  const activeCount = ctx.alerts.filter(alert => !alert.dismissed).length;
  const pinned = ctx.projects.filter(project => project.pinned && !project.archived);
  const quick = pinned.length ? pinned.sort(byHealth) : ctx.projects.filter(project => !project.archived && project.lastActivityTs != null)
    .sort((left, right) => right.lastActivityTs - left.lastActivityTs).slice(0, 5);
  const scope = ctx.projectId ? projectName(active) : 'All projects';
  const { claude, codex } = state.usage ?? {};
  const sharedAge = Number.isFinite(claude?.asOfTs) && Number.isFinite(codex?.asOfTs) &&
    Math.abs(claude.asOfTs - codex.asOfTs) <= 300000 && claude.stale === codex.stale;
  const older = sharedAge && (claude.asOfTs <= codex.asOfTs ? claude : codex);
  return h('aside', { class: 'sidebar', 'aria-label': 'Sidebar', id: 'sidebar', 'data-key': 'sidebar' },
    button([tile(active), h('span', {}, h('strong', { class: 'truncate' }, scope), h('small', {}, ctx.projectId ? words[active?.health] ?? 'Health not recorded' : `${num(ctx.projects.length)} ${ctx.projects.length === 1 ? 'project' : 'projects'}`)), icon('down')],
      event => projectSwitcher(ctx, event.currentTarget), { class: 'switcher', title: `Switch project: ${scope}`, 'aria-label': `Switch project: ${scope}`, 'aria-haspopup': 'dialog' }),
    h('nav', { 'aria-label': 'Sections' }, Object.keys(sections).filter(key => advanced || key !== 'events').map(key => h('a', {
      href: href(ctx.projectId, key), 'aria-current': key === ctx.section ? 'page' : null, 'aria-label': sectionLabel(key), title: sectionLabel(key), 'data-key': key },
    icon(key), h('span', { class: 'nav-label' }, sectionLabel(key)), key === 'alerts' && activeCount > 0 && h('span', { class: 'badge' }, num(activeCount))))),
    quick.length > 0 && h('div', { class: 'sidebar-group', 'data-key': 'quick-projects' }, h('h2', {}, pinned.length ? 'Pinned' : 'Recently active'), quick.map(project =>
      h('a', { class: 'quick-project', href: scopeHref(project.id), 'data-key': project.id, title: `${projectName(project)} · ${words[project.health] ?? 'Health not recorded'}` },
        tile(project), h('span', { class: 'truncate' }, projectName(project)), h('span', { class: 'quick-health' }, pill(project.health, words[project.health]))))),
    h('div', { class: 'sidebar-group allowance', 'data-key': 'allowance' }, h('h2', {}, 'Plan allowance'), ['Claude', 'Codex'].map(name => {
      const usage = state.usage?.[name.toLowerCase()];
      const remaining = allowanceLeft(usage);
      return h('a', { href: href(ctx.projectId, 'system'), class: usage?.stale ? 'usage-stale' : null, 'data-key': name },
        h('small', {}, `${name} ${remaining == null ? 'not recorded' : `${pct(remaining)} left`}`),
        remaining != null && h('meter', { max: 100, value: remaining, 'aria-label': `${name} allowance left` }),
        !sharedAge && h('small', { class: 'muted' }, usageAge(usage)));
    }), older && h('small', { class: 'allowance-age muted' }, usageAge(older))));
}

function topbar(ctx) {
  return h('header', { class: 'topbar', 'data-key': 'topbar' }, iconButton('menu', 'Toggle sidebar', toggleSidebar, { 'aria-controls': 'sidebar', 'aria-expanded': String(drawerMedia.matches ? drawer : !collapsed) }),
    ctx.projectId && iconButton('back', 'Back to all projects', () => navigate(scopeHref(null))),
    h('div', { class: 'breadcrumb' }, button(chip(ctx.project, null, ctx.projectId ? projectName(ctx.project) : 'All projects'),
      event => projectSwitcher(ctx, event.currentTarget), { 'aria-label': 'Switch project', 'aria-haspopup': 'dialog' }),
    h('span', { class: 'crumb-divider muted', 'aria-hidden': 'true' }, '/'), h('span', { class: 'crumb-section truncate' }, sectionLabel(ctx.section))),
    button([icon('search'), h('span', {}, 'Search or jump to…'), h('kbd', {}, 'Ctrl K')], palette, { class: 'top-search', 'aria-label': 'Search or jump to', 'aria-haspopup': 'dialog' }),
    h('div', { class: 'segments', role: 'group', 'aria-label': 'Interface mode' }, ['Simple', 'Advanced'].map((label, index) =>
      button(label, () => setMode(index === 1), { 'aria-pressed': String(advanced === (index === 1)) }))),
    h('span', { class: 'live-indicator', 'data-key': 'live' }, h('span', { class: lastConnected && !failures ? 'live-dot connected' : 'live-dot', 'aria-hidden': 'true' }),
      lastConnected && !failures ? 'Live' : 'Not connected'),
    iconButton('settings', 'Settings', event => settings(event.currentTarget), { 'aria-haspopup': 'dialog' }));
}

async function retryNow() {
  if (retrying) return;
  retrying = true;
  render();
  try { await pollState(); } finally { retrying = false; render(); }
}

function connection() {
  if (!failures) return null;
  return h('div', { class: 'connection', role: 'status', 'data-key': 'connection' }, h('p', {}, lastConnected ? `Not connected. Showing data from ${timeLabel(lastConnected, { hour: '2-digit', minute: '2-digit' })}. ` : 'Not connected. ',
    'Run ', h('code', {}, 'crew app'), ' to reconnect. This page keeps trying.'),
  button(retrying ? 'Retrying…' : 'Retry now', retryNow, { disabled: retrying }));
}

function awayNotice() {
  if (!awaySummary) return null;
  const parts = Object.entries(awaySummary).filter(([, count]) => count).flatMap(([label, count], index) => [index ? ', ' : '',
    label === 'failed' ? [`${num(count)} `, h('a', { href: href(null, 'tasks', { status: 'problems', since: 'all' }) }, 'failed')] : `${num(count)} ${label}`]);
  return h('div', { class: 'crew-away panel', 'data-key': 'away' }, h('p', { role: 'status' }, 'While you were away: ', parts, '.'),
    iconButton('close', 'Dismiss away summary', () => { awaySummary = null; render(); }));
}

function render() {
  const ctx = context();
  document.title = [sectionLabel(ctx.section), ctx.projectId && projectName(ctx.project), 'Crew Control Room'].filter(Boolean).join(' · ');
  const viewId = `${ctx.projectId ?? 'all'}/${ctx.section}`;
  const task = ctx.params.get('task');
  if (task && !previousTask) taskTrigger = document.activeElement;
  const view = lastConnected ? views[ctx.section](ctx) : [h('h1', {}, sectionLabel(ctx.section)), empty('Waiting for the crew', 'Project and task data appear here when the local server connects.')];
  const content = h('div', { class: 'content', 'data-key': viewId }, connection(), awayNotice(), view);
  const shell = h('div', { class: `shell${collapsed && !drawerMedia.matches ? ' collapsed' : ''}${drawer ? ' drawer-open' : ''}${document.hidden ? ' background' : ''}`,
    'data-key': 'shell', 'data-color': ctx.projectId ? colors.includes(ctx.project?.color) ? ctx.project.color : 'blue' : null },
  sidebar(ctx), topbar(ctx), h('main', { id: 'content', tabindex: '-1', 'data-key': 'main' }, content),
  drawer && button('', toggleSidebar, { class: 'drawer-shade', 'aria-label': 'Close sidebar', tabindex: '-1' }), taskPanel(ctx));
  patch(app, [shell]);
  if (previousView !== viewId) {
    const main = app.querySelector('main');
    main.scrollTop = 0;
    if (previousView && !task) main.focus({ preventScroll: true });
  }
  if (task && !previousTask) app.querySelector('[data-close-task]')?.focus({ preventScroll: true });
  if (!task && previousTask && taskTrigger?.isConnected) taskTrigger.focus({ preventScroll: true });
  previousView = viewId;
  previousTask = task;
}

function scheduleState() {
  clearTimeout(timer);
  const base = document.hidden ? 10000 : 3000;
  timer = setTimeout(pollState, Math.min(60000, base * 2 ** Math.min(failures, 5)));
}

async function pollState() {
  clearTimeout(timer);
  const sequence = ++stateRequest;
  try {
    const result = await request('/api/state');
    if (sequence !== stateRequest) return null;
    const previous = new Map(list(state.jobs).map(job => [job.id, job.status]));
    state = result ?? {};
    lastConnected = Date.now();
    failures = 0;
    feeds.succeeded('state', lastConnected);
    for (const [id, stamp] of observedLoss) if (stamp <= lastConnected - 600000) observedLoss.delete(id);
    for (const job of list(state.jobs)) {
      if (job.status === 'lost' && !job.ended && activeTask(previous.get(job.id))) observedLoss.set(job.id, lastConnected);
      else if (job.status !== 'lost') observedLoss.delete(job.id);
    }
    if (awaySnapshot && !document.hidden) {
      const counts = { finished: 0, failed: 0, started: 0 };
      for (const job of list(state.jobs)) {
        const before = awaySnapshot.statuses.get(job.id);
        if (before === job.status || (before == null && Math.max(job.startTs ?? 0, job.endTs ?? 0) < awaySnapshot.at)) continue;
        if (job.status === 'done') counts.finished++;
        else if (failedTask(job.status)) counts.failed++;
        else if (activeTask(job.status) && !activeTask(before)) counts.started++;
      }
      if (Object.values(counts).some(Boolean)) awaySummary = counts;
      awaySnapshot = null;
    }
  } catch {
    if (sequence !== stateRequest) return null;
    failures++;
    feeds.failed('state');
  }
  render();
  liveFade?.cancel();
  if (!failures && !document.hidden && !reducedMotion.matches) {
    liveFade = app.querySelector('.live-dot').animate([{ opacity: .35 }, { opacity: 1 }], 600);
  }
  if (!failures && !document.hidden) loadDetail();
  scheduleState();
  return !failures;
}

const range = () => {
  const since = route.params.get('since');
  if (route.section === 'tasks' && since === 'all') return '90d';
  if (route.section === 'tasks' && since === 'today') return `${Math.max(1, Math.ceil((Date.now() - new Date().setHours(0, 0, 0, 0)) / 3600000))}h`;
  return ['7d', '30d'].includes(since) || (route.section !== 'tasks' && since === '24h') ? since : '7d';
};
function analyticsPath() {
  const query = new URLSearchParams({ since: route.section === 'insights' || route.section === 'tasks' ? range() : '7d' });
  if (route.projectId) query.set('project', route.projectId);
  return `/api/analytics?${query}`;
}

function eventsPath() {
  const query = new URLSearchParams({ since: '30d' });
  if (route.projectId) query.set('project', route.projectId);
  query.set('limit', Math.max(1, Math.min(1000, Number(route.params.get('eventLimit')) || 300)));
  return `/api/events?${query}`;
}

function resourcePath() {
  const { section } = route;
  if (section === 'events') return eventsPath();
  return section === 'insights' || section === 'tasks' || (section === 'home' && advanced) ? analyticsPath() : '';
}

// Resolves true when the data was updated, false when the request failed (the last data is kept) and null when a newer request replaced it.
async function loadResource(path = resourcePath(), force = false) {
  if (!path || (document.hidden && !force)) return null;
  const started = { data: resources.get(path)?.data };
  resources.set(path, started);
  const feed = path.startsWith('/api/events') ? 'events' : 'analytics';
  let result;
  try { result = { data: await request(path) }; }
  catch { result = { ...started, error: 'Could not refresh this view. Check the connection or refresh now.' }; }
  if (resources.get(path) !== started) return null;
  resources.set(path, result);
  if (result.error) feeds.failed(feed);
  else feeds.succeeded(feed);
  if (path === resourcePath()) render();
  return !result.error;
}

function scheduleResource(force = false) {
  const key = resourcePath();
  if (!force && key === visibleKey) return;
  clearInterval(resourceTimer);
  visibleKey = key;
  if (!key || document.hidden) return;
  loadResource();
  resourceTimer = setInterval(loadResource, 60000);
}

async function loadDetail(force = false, opening = false) {
  const id = route.params.get('task');
  if (!id) return;
  const existing = details.get(id);
  const live = list(state.jobs).find(job => job.id === id);
  const version = live ? JSON.stringify(live) : null;
  const cached = existing?.data && existing.version === version;
  if (!force && (jobRequest?.id === id || (!opening && existing?.terminal) || (cached && (!opening || version)))) return;
  const token = { id };
  jobRequest = token;
  let result;
  try { result = { data: await request(`/api/job?id=${encodeURIComponent(id)}`), version }; }
  catch (error) {
    const terminal = [400, 404].includes(error.status);
    result = { ...(terminal ? {} : existing), error: terminal ? 'This task record is not available. Close the panel and choose another task.' : 'Could not load task details. Check the connection or refresh now.', terminal };
  }
  if (jobRequest !== token) return;
  jobRequest = null;
  details.set(id, result);
  if (route.params.get('task') === id) render();
}

// Reads every telemetry feed again. Only GET requests, so running tasks are not touched.
async function refreshAll() {
  if (refreshing) return;
  refreshing = true;
  render();
  let outcome;
  try {
    outcome = await refreshFeeds(feeds, { state: pollState, analytics: () => loadResource(analyticsPath(), true), events: () => loadResource(eventsPath(), true) });
    if (outcome.ok) lastRefresh = outcome.at;
    if (route.params.get('task')) await loadDetail(true);
  } finally {
    refreshing = false;
    render();
  }
  toast(outcome.ok ? 'Everything is up to date' : `Could not update ${outcome.stale.length} of ${feeds.list().length} sections. They show their last data.`);
}

async function refreshUsage() {
  if (usageRequest || state.usageRefreshing) return;
  usageRequest = true;
  render();
  try {
    await request('/api/usage/refresh', {});
    await pollState();
    if (!failures && !state.usageRefreshing && Object.values(state.usage ?? {}).some(reading => reading.error)) {
      toast('Check plan usage on System for retry and sign-in details.');
    }
  } catch { toast('Could not start the usage refresh. Try again.'); }
  finally { usageRequest = false; render(); }
}

function routeChanged() {
  const next = parse(location.hash);
  if (next.section === 'events' && !advanced) next.section = 'home';
  const canonical = href(next.projectId, next.section, next.params);
  if (location.hash !== canonical) history.replaceState(null, '', canonical);
  if (!route || route.section !== next.section || route.projectId !== next.projectId) drawer = false;
  const opening = route?.params.get('task') !== next.params.get('task');
  if (opening) jobRequest = null;
  route = next;
  remember('address', canonical);
  render();
  scheduleResource();
  if (!document.hidden) loadDetail(false, opening);
}

document.querySelector('#skip').addEventListener('click', () => app.querySelector('main')?.focus());
document.addEventListener('focusout', event => { if (searchSession === event.target) searchSession = null; });
function tickCrew() {
  const now = Date.now();
  for (const node of app.querySelectorAll('[data-crew-start]')) {
    const label = crewElapsed(Number(node.dataset.crewStart), Number(node.dataset.crewTypical), now);
    if (node.textContent !== label) node.textContent = label;
  }
  if ([...app.querySelectorAll('[data-crew-ended]')].some(node => now - Number(node.dataset.crewEnded) >= 600000)) render();
}

document.addEventListener('visibilitychange', () => {
  clearInterval(crewTimer);
  render();
  if (document.hidden) {
    liveFade?.cancel();
    hiddenSnapshot = lastConnected ? { at: Date.now(), statuses: new Map(list(state.jobs).map(job => [job.id, job.status])) } : null;
  } else {
    if (hiddenSnapshot && Date.now() - hiddenSnapshot.at >= 120000) {
      awaySnapshot ??= hiddenSnapshot;
      awaySummary = null;
    }
    hiddenSnapshot = null;
    tickCrew();
    crewTimer = setInterval(tickCrew, 1000);
    pollState();
  }
  scheduleState();
  scheduleResource(true);
});
drawerMedia.addEventListener('change', () => { drawer = false; render(); });
window.addEventListener('hashchange', routeChanged);
document.addEventListener('keydown', event => {
  if (layers.querySelector('dialog[open]')) return;
  if (event.key === 'Escape') {
    if (route.params.has('task')) closeTask();
    else if (drawer) toggleSidebar();
    return;
  }
  if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'k') { event.preventDefault(); palette(); return; }
  if (event.ctrlKey || event.altKey || event.metaKey || event.target.closest('input, textarea, select, [contenteditable]')) return;
  if (event.key === '/') { event.preventDefault(); palette(); }
  else if (event.key === '?') { event.preventDefault(); shortcuts(); }
  else if (event.key === '[') { event.preventDefault(); toggleSidebar(); }
  else if (event.key === 'g') {
    jumpPending = true;
    clearTimeout(jumpTimer);
    jumpTimer = setTimeout(() => { jumpPending = false; }, 850);
  } else if (jumpPending) {
    jumpPending = false;
    const next = { h: 'home', r: 'running', t: 'tasks', a: 'alerts', i: 'insights', p: 'projects', s: 'system', e: advanced ? 'events' : null }[event.key];
    if (next) { event.preventDefault(); navigate(href(route.projectId, next)); }
  }
});

setTheme(theme);
if (!location.hash) history.replaceState(null, '', preference('address') ?? '#/all/home');
routeChanged();
if (!document.hidden) crewTimer = setInterval(tickCrew, 1000);
pollState();
