import { block, button, chip, empty, facts, heading, layer, pill, row, search, select, table, tile } from './components.js';
import { byHealth, colors, h, list, matches, num, parentFolder, projectName, readable, text, when, words } from './lib.js';
import { miniChart } from './charts.js';

export function projectCard(project, ctx) {
  return h('article', { class: 'project-card', 'data-key': project.id }, h('h3', {}, chip(project, ctx.projectHref(project.id, 'home'))),
    ctx.duplicate(project) && h('small', { title: parentFolder(project), class: 'truncate' }, parentFolder(project)),
    h('p', { class: 'muted truncate', title: project.description }, text(project.description, 'No purpose added yet')),
    pill(project.health), h('p', {}, text(project.healthReason, 'No health reason recorded.')),
    h('div', { class: 'section-heading' }, h('small', {}, 'Last activity ', when(project.lastActivityTs)), miniChart(list(project.stats?.daily))));
}

export function projectTable(projects, ctx) {
  const columns = [['name', 'Project', projectName], ['health', 'Health', project => project.health], ['owner', 'Owner', project => project.owner],
    ['last', 'Last activity', project => project.lastActivityTs ?? 0], ['tasks', 'Tasks in 7 days', project => project.stats?.tasks ?? 0]];
  const sort = ctx.params.get('projectSort') ?? '';
  const column = columns.find(([key]) => key === sort.replace(/^-/, ''));
  const ordered = column ? [...projects].sort((left, right) => {
    const first = column[2](left);
    const second = column[2](right);
    const order = typeof first === 'number' && typeof second === 'number' ? first - second : text(first, '').localeCompare(text(second, ''));
    return order * (sort.startsWith('-') ? -1 : 1);
  }) : projects;
  return table(columns.map(([key, label]) => button(`${label}${column?.[0] === key ? sort.startsWith('-') ? ' ↓' : ' ↑' : ''}`,
    () => ctx.set({ projectSort: sort === key ? `-${key}` : key }))), ordered.map(project => row(project.id, [
    h('div', { class: 'stack' }, chip(project, ctx.projectHref(project.id, 'home')), ctx.duplicate(project) && h('small', {}, parentFolder(project))),
    pill(project.health, words[project.health], project.healthReason), text(project.owner), when(project.lastActivityTs), num(project.stats?.tasks)])), 'Projects');
}

export function projectSummary(project, ctx) {
  return h('header', { class: 'project-summary', 'data-key': 'view-heading' },
    h('div', { class: 'section-heading' }, h('div', { class: 'title-with-tile' }, tile(project, true), h('h1', {}, projectName(project))),
      h('div', { class: 'actions' }, button('Edit details', () => editProject(project, ctx), { class: 'primary' }),
        button(project.pinned ? 'Unpin' : 'Pin project', () => ctx.saveProject(project.id, { pinned: !project.pinned }).catch(error => ctx.toast(error.message))))),
    project.description ? h('p', {}, project.description) : button('Add a purpose', () => editProject(project, ctx), { class: 'quiet-button' }),
    facts([['Owner', text(project.owner)], ['Environment', words[project.environment]], ['Priority', words[project.priority]],
      ['Technology', text(list(project.stack).join(', '))], ['Last activity', when(project.lastActivityTs)]]),
    h('p', { class: 'item-meta' }, pill(project.health), text(project.healthReason, 'No health reason recorded.')));
}

export function dependencies(project, ctx) {
  return [['Depends on', project.dependsOn], ['Used by', project.usedBy]].filter(([, ids]) => list(ids).length).map(([label, ids]) =>
    block(label, h('div', { class: 'actions' }, list(ids).map(id => {
      const peer = ctx.byId.get(id);
      return h('div', { class: 'panel', 'data-key': id }, chip(peer, ctx.projectHref(id, 'home')), pill(peer?.health));
    }))));
}

function editProject(project, ctx) {
  const changes = {};
  const choices = { environment: ['development', 'staging', 'production', 'none'], priority: ['high', 'normal', 'low'], color: colors };
  const fields = [['name', 'Name', 60], ['description', 'Purpose', 300], ['owner', 'Owner', 60], ['environment', 'Environment'], ['priority', 'Priority'], ['color', 'Colour']];
  const body = h('form', { class: 'dialog-body' });
  for (const [key, label, max] of fields) {
    const set = event => { const value = event.currentTarget.value; changes[key] = choices[key] ? value || null : value; automatic.hidden = false; };
    const control = choices[key] ? h('select', { onchange: set }, [['', 'Not set'], ...choices[key].map(id => [id, words[id] ?? readable(id)])]
      .map(([id, name]) => h('option', { value: id, selected: id === (project[key] ?? '') }, name)))
      : h(key === 'description' ? 'textarea' : 'input', { maxlength: max, value: project[key] ?? '', oninput: set });
    const automatic = button('Use automatic value', () => { changes[key] = null; control.value = project.defaults?.[key] ?? ''; automatic.hidden = true; });
    automatic.hidden = !list(project.overridden).includes(key);
    const fallback = project.defaults?.[key];
    body.append(h('div', { class: 'stack' }, h('label', { class: 'field' }, label, control),
      h('div', { class: 'actions' }, h('small', {}, `Automatic: ${words[fallback] ?? text(fallback, 'Not set')}`), automatic)));
  }
  const dependenciesControl = h('select', { multiple: true, onchange: event => { changes.dependsOn = [...event.currentTarget.selectedOptions].map(option => option.value); } },
    ctx.projects.filter(peer => peer.id !== project.id).map(peer => h('option', { value: peer.id, selected: list(project.dependsOn).includes(peer.id) },
      projectName(peer), ctx.duplicate(peer) && ` · ${parentFolder(peer)}`)));
  const archive = h('input', { type: 'checkbox', checked: !!project.archived, onchange: event => { changes.archived = event.currentTarget.checked; } });
  const feedback = h('small');
  const save = h('button', { type: 'submit', class: 'primary' }, 'Save details');
  body.append(h('label', { class: 'field' }, 'Depends on', dependenciesControl), h('label', { class: 'check' }, archive, 'Archive project'),
    h('p', { class: 'muted' }, 'A repository can share automatic project details in its .crew.json file.'), feedback, h('div', { class: 'actions' }, save));
  const dialog = layer(ctx.layers, 'Edit project details', body);
  body.addEventListener('submit', async event => {
    event.preventDefault();
    save.disabled = true;
    try { if (Object.keys(changes).length) await ctx.saveProject(project.id, changes); dialog.close(); }
    catch (error) { feedback.textContent = error.message; }
    finally { save.disabled = false; }
  });
}

export function viewProjects(ctx) {
  if (ctx.projectId) {
    const project = ctx.project;
    if (!project) return [heading('About this project'), empty('Project not found', 'Choose another project from the project switcher.')];
    const locations = list(project.locations);
    return [projectSummary(project, ctx), block('Repository', facts([['Remote', text(project.remote, 'No remote recorded')], ['Project ID', h('code', {}, text(project.id))], ['Archive', project.archived ? 'Archived' : 'Not archived']])),
      block('Locations', locations.length ? h('ul', { class: 'panel' }, locations.map(location => h('li', { class: 'item-meta' },
        h('code', {}, text(location.path)), location.exists === false && pill('warning', 'Folder unavailable')))) : empty('No locations recorded', 'Run work in this repository to record a location.')),
      ...dependencies(project, ctx)];
  }
  const query = ctx.params.get('q') ?? '';
  const group = ctx.params.get('by') ?? 'health';
  const layout = ctx.params.get('layout') ?? (ctx.advanced ? 'table' : 'cards');
  const archived = ctx.params.get('archived') === '1';
  const projects = ctx.projects.filter(project => (archived || !project.archived) && matches(query, project.name, project.description, project.owner, parentFolder(project))).sort(byHealth);
  const buckets = new Map();
  for (const project of projects) {
    const label = group === 'none' ? 'All projects' : project.archived && group === 'health' ? 'Archived' : words[project[group]] ?? text(project[group], 'Not recorded');
    if (!buckets.has(label)) buckets.set(label, []);
    buckets.get(label).push(project);
  }
  return [heading('Projects', 'Browse repositories and the work they contain.'),
    h('div', { class: 'toolbar', 'data-key': 'filters' }, search('Search projects', query, input => ctx.set({ q: input }, true)),
      select('Group by', group, [['health', 'Health'], ['owner', 'Owner'], ['environment', 'Environment'], ['priority', 'Priority'], ['none', 'None']], input => ctx.set({ by: input })),
      select('View', layout, [['cards', 'Cards'], ['table', 'Table']], input => ctx.set({ layout: input })),
      h('label', { class: 'check' }, h('input', { type: 'checkbox', checked: archived, onchange: event => ctx.set({ archived: event.currentTarget.checked ? '1' : null }) }), 'Show archived')),
    ...[...buckets].map(([label, items]) => block(label, layout === 'table' ? projectTable(items, ctx) : h('div', { class: 'grid' }, items.map(project => projectCard(project, ctx))))),
    !projects.length && empty('No projects to show', ctx.projects.length ? 'Change the search or include archived projects.' : 'Start a task in a repository to add your first project.')];
}
