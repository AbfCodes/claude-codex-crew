// Which data feeds make up the telemetry views, and whether each one is current.
// Kept free of DOM code so the refresh rules can be tested on their own.
export const feedDefinitions = [
  { id: 'state', label: 'Tasks, projects, alerts and system readings' },
  { id: 'analytics', label: 'Insights charts, slowest tasks and scorecards' },
  { id: 'events', label: 'Event log' }
];

export function createFeeds(definitions = feedDefinitions) {
  const feeds = new Map(definitions.map(definition => [definition.id, { ...definition, at: null, stale: false }]));
  return {
    succeeded: (id, at = Date.now()) => Object.assign(feeds.get(id), { at, stale: false }),
    failed: id => { feeds.get(id).stale = true; },
    list: () => [...feeds.values()].map(feed => ({ ...feed })),
    stale: () => [...feeds.values()].filter(feed => feed.stale).map(feed => ({ ...feed }))
  };
}

// Runs every loader at once. A loader resolves true when it updated its feed, false when it
// failed (its last data stays in place) and null when a newer request replaced it.
export async function refreshAll(feeds, loaders, now = Date.now) {
  await Promise.all(Object.entries(loaders).map(async ([id, load]) => {
    let result;
    try { result = await load(); } catch { result = false; }
    if (result === true) feeds.succeeded(id, now());
    else if (result === false) feeds.failed(id);
  }));
  const stale = feeds.stale();
  return { ok: stale.length === 0, stale, at: now() };
}
