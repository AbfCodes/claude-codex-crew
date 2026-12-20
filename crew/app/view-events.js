import { button, chip, empty, facts, heading, refreshBar, search, select } from './components.js';
import { duration, eventName, h, list, matches, num, readable, text, timeLabel, when, words } from './lib.js';

function fieldValue(key, value) {
  if (key === 'ts' || key.endsWith('Ts')) return timeLabel(value);
  if (key.endsWith('Ms')) return duration(value);
  if (value && typeof value === 'object') return h('code', {}, JSON.stringify(value));
  return text(value);
}

export function viewEvents(ctx) {
  const data = ctx.events;
  const events = list(data?.events);
  const query = ctx.params.get('q') ?? '';
  const type = ctx.params.get('type') ?? '';
  const types = [...new Set(events.map(event => event.type).filter(Boolean))].sort();
  const shown = events.filter(event => (!type || event.type === type) && matches(query, event.type, event.jobId, event.jobName, ctx.byId.get(event.projectId)?.name, JSON.stringify(event)));
  return [heading('Event log', 'A chronological record of what the crew did.', refreshBar(ctx)),
    h('div', { class: 'toolbar', 'data-key': 'filters' }, search('Search events', query, input => ctx.set({ q: input }, true)), select('Type', type,
      [['', 'All event types'], ...types.map(key => [key, words[key] ?? readable(key)])], input => ctx.set({ type: input }))),
    ctx.resourceError && h('p', { class: 'connection' }, ctx.resourceError),
    shown.length ? h('div', { class: 'panel event-list', 'data-key': 'events' }, shown.map((event, index) => {
      const id = `${event.ts}-${event.jobId}-${event.type}-${event.name ?? index}`;
      return h('details', { 'data-key': id }, h('summary', {}, h('span', { class: 'event-summary' }, h('code', {}, when(event.ts)),
        h('strong', {}, eventName(event)), !ctx.projectId && (event.projectId ? chip(ctx.byId.get(event.projectId)) : h('span', { class: 'muted' }, 'This computer')),
        event.jobId && h('a', { href: ctx.taskHref(event.jobId) }, text(event.jobName, event.jobId)))),
      facts(Object.entries(event).filter(([key]) => !['jobId', 'jobName', 'projectId'].includes(key)).map(([key, value]) => [readable(key.replace(/([a-z])([A-Z])/g, '$1 $2')), fieldValue(key, value)])));
    })) : empty(data ? 'No events to show' : 'Waiting for events', events.length ? 'Try changing the search or type.' : 'Run work with the crew to record events here.'),
    data?.truncated && h('div', { class: 'actions' }, h('small', {}, `${num(events.length)} of ${num(data.total)} recent events loaded.`),
      events.length < 1000 && button('Load more events', () => ctx.set({ eventLimit: Math.min(1000, events.length + 300) })))];
}
