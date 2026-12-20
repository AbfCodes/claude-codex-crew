import assert from 'node:assert/strict';
import { test } from 'node:test';
import { NO_MODEL, UNASSIGNED, groupRunning } from '../crew/app/running.js';
import { createFeeds, refreshAll } from '../crew/app/telemetry.js';

const projects = [{ id: 'a', name: 'Alpha' }, { id: 'b', name: 'Beta' }, { id: 'c', name: 'Gamma' }, { id: 'old', name: 'Old', archived: true }];
const jobs = [
  { id: 'j1', name: 'Fix login', status: 'running', projectId: 'a', model: 'gpt-6.2-sol', startTs: 2000 },
  { id: 'j2', name: 'Write docs', status: 'starting', projectId: 'a', model: 'qwen', startTs: 1000 },
  { id: 'j3', name: 'Trace request', status: 'running', projectId: 'b', model: 'gpt-6.2-sol', startTs: 3000 },
  { id: 'j4', name: 'Orphan', status: 'running', projectId: 'gone', model: '', startTs: null },
  { id: 'j5', name: 'No project', status: 'running', model: 'qwen', startTs: 500 },
  { id: 'j6', name: 'Waiting', status: 'queued', projectId: 'a', model: 'qwen' },
  { id: 'j7', name: 'Finished', status: 'done', projectId: 'b', model: 'qwen' }
];
const ids = group => group.tasks.map(job => job.id);

test('running tasks from several models sit under their own projects', () => {
  const { groups, total, totalActive } = groupRunning(jobs, projects);
  assert.deepEqual(groups.map(group => [group.id, ids(group)]), [
    ['a', ['j2', 'j1']], ['b', ['j3']], [UNASSIGNED, ['j5', 'j4']], ['c', []]]);
  assert.equal(total, 5);
  assert.equal(totalActive, 5);
});

test('queued and finished tasks are not shown', () => {
  const { groups } = groupRunning(jobs, projects);
  assert.ok(!groups.flatMap(ids).some(id => ['j6', 'j7'].includes(id)));
});

test('a project with no active tasks is listed empty, and archived ones are left out', () => {
  const { groups } = groupRunning(jobs, projects);
  assert.deepEqual(ids(groups.find(group => group.id === 'c')), []);
  assert.ok(!groups.some(group => group.id === 'old'));
});

test('tasks with a missing or unknown project go to the unassigned group', () => {
  const group = groupRunning(jobs, projects).groups.find(item => item.id === UNASSIGNED);
  assert.equal(group.project, null);
  assert.deepEqual(ids(group), ['j5', 'j4']);
});

test('project and model filters narrow the list and hide empty projects', () => {
  const byModel = groupRunning(jobs, projects, { model: 'gpt-6.2-sol' });
  assert.deepEqual(byModel.groups.map(group => [group.id, ids(group)]), [['a', ['j1']], ['b', ['j3']]]);
  assert.deepEqual([byModel.total, byModel.totalActive], [2, 5]);
  const both = groupRunning(jobs, projects, { project: 'a', model: 'qwen' });
  assert.deepEqual(both.groups.map(group => [group.id, ids(group)]), [['a', ['j2']]]);
  assert.deepEqual(ids(groupRunning(jobs, projects, { model: NO_MODEL }).groups[0]), ['j4']);
  assert.deepEqual(groupRunning(jobs, projects, { project: UNASSIGNED }).groups.map(ids), [['j5', 'j4']]);
});

test('a task that completes disappears when updated data arrives', () => {
  const next = jobs.map(job => job.id === 'j3' ? { ...job, status: 'done' } : job);
  const { groups, totalActive } = groupRunning(next, projects);
  assert.ok(!groups.flatMap(ids).includes('j3'));
  assert.deepEqual(ids(groups.find(group => group.id === 'b')), []);
  assert.equal(totalActive, 4);
});

test('no jobs, or jobs that are not a list, give no groups for tasks', () => {
  assert.equal(groupRunning(undefined, projects).totalActive, 0);
  assert.equal(groupRunning([], []).groups.length, 0);
});

test('one refresh updates every feed', async () => {
  const feeds = createFeeds();
  const called = [];
  const loaders = Object.fromEntries(feeds.list().map(feed => [feed.id, async () => { called.push(feed.id); return true; }]));
  const outcome = await refreshAll(feeds, loaders, () => 42);
  assert.deepEqual(called.sort(), ['analytics', 'events', 'state']);
  assert.equal(outcome.ok, true);
  assert.deepEqual(feeds.list().map(feed => [feed.at, feed.stale]), [[42, false], [42, false], [42, false]]);
});

test('a failing feed is reported stale while the others still update', async () => {
  const feeds = createFeeds();
  const store = { analytics: 'old charts' };
  feeds.succeeded('analytics', 1);
  const outcome = await refreshAll(feeds, {
    state: async () => true,
    analytics: async () => false,
    events: async () => { throw new Error('network'); }
  }, () => 99);
  assert.equal(outcome.ok, false);
  assert.deepEqual(outcome.stale.map(feed => feed.id), ['analytics', 'events']);
  assert.equal(feeds.list().find(feed => feed.id === 'state').at, 99);
  assert.equal(feeds.list().find(feed => feed.id === 'analytics').at, 1);
  assert.equal(store.analytics, 'old charts');
  await refreshAll(feeds, { analytics: async () => true, events: async () => true }, () => 120);
  assert.equal(feeds.stale().length, 0);
});

test('a superseded request changes nothing', async () => {
  const feeds = createFeeds();
  const outcome = await refreshAll(feeds, { state: async () => null }, () => 5);
  assert.deepEqual(feeds.list()[0], { ...feeds.list()[0], at: null, stale: false });
  assert.equal(outcome.ok, true);
});

test('chart names keep both ends so models that share a prefix stay distinct', async () => {
  const { shortName, readable } = await import('../crew/app/lib.js');
  assert.equal(shortName('gpt-6.2-sol'), 'gpt-6.2-sol');
  assert.notEqual(shortName('crew-qwen3.5-4b:latest'), shortName('crew-qwen3.5-9b:latest'));
  assert.ok(shortName('crew-qwen3.5-4b:latest').length <= 11);
  assert.equal(shortName(null), '');
  assert.equal(readable('ui'), 'UI');
  assert.equal(readable('local-plus'), 'Local plus');
  assert.equal(readable(''), 'Not recorded');
});
