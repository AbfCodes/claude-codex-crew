import { alertItem, block, empty, heading } from './components.js';
import { h, num } from './lib.js';

export function viewAlerts(ctx) {
  const headings = { critical: 'Critical', warning: 'Warnings', info: 'Good to know' };
  const active = ctx.alerts.filter(alert => !alert.dismissed);
  const dismissed = ctx.alerts.filter(alert => alert.dismissed);
  const shared = ctx.allAlerts.filter(alert => !alert.projectId && !alert.dismissed).length;
  return [heading('Alerts', 'What needs attention and what to do next.'),
    ctx.projectId && h('p', { class: 'muted', 'data-key': 'shared' }, h('a', { href: ctx.href(null, 'alerts', { computer: '1' }) }, `${num(shared)} ${shared === 1 ? 'alert affects' : 'alerts affect'} the whole computer`)),
    ctx.params.get('computer') === '1' && h('a', { href: ctx.href(null, 'alerts') }, 'Show all alerts'),
    ...Object.entries(headings).map(([key, label]) => {
      const items = active.filter(alert => (alert.severity ?? 'info') === key);
      return items.length > 0 && block(label, h('div', { class: 'stack' }, items.map(alert => alertItem(alert, ctx))));
    }),
    !active.length && empty('Nothing needs your attention', 'Alerts appear here when a task or the computer needs a next step.'),
    h('details', { 'data-key': 'dismissed' }, h('summary', {}, `Dismissed · ${num(dismissed.length)}`),
      dismissed.length ? h('div', { class: 'stack' }, dismissed.map(alert => alertItem(alert, ctx))) : empty('No dismissed alerts', 'Alerts you dismiss can be restored here.'))];
}
