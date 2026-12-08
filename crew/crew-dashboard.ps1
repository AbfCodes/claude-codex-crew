#Requires -Version 7.5
<#
.SYNOPSIS
  Serve a read-only view of the crew on this computer.

.PARAMETER Port
  Local HTTP port. Defaults to 4777.

.PARAMETER Open
  Open the Control Room in the default browser after starting it.

.PARAMETER BindAddress
  Loopback address: 127.0.0.1 (default), localhost, or ::1. localhost uses IPv4.

.EXAMPLE
  pwsh -NoProfile -File crew-dashboard.ps1 -Open
#>
[CmdletBinding()]
param(
  [ValidateRange(1, 65535)][int]$Port = 4777,
  [switch]$Open,
  [string]$BindAddress = '127.0.0.1'
)

. (Join-Path $PSScriptRoot 'crew-lib.ps1')
. (Join-Path $PSScriptRoot 'crew-analyze-lib.ps1')

$script:DashboardHeartbeat = 'unknown'
$script:DashboardHeartbeatChecked = $null

function Get-CrewDashboardHeartbeat {
  if (-not $IsWindows) { return 'unknown' }
  $now = [Environment]::TickCount64
  if ($null -eq $script:DashboardHeartbeatChecked -or $now - $script:DashboardHeartbeatChecked -ge 60000) {
    $script:DashboardHeartbeatChecked = $now
    $PSNativeCommandUseErrorActionPreference = $false
    $scheduler = Get-Command schtasks.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($scheduler) {
      & $scheduler.Source /Query /TN codex-crew-heartbeat 2>$null | Out-Null
      $script:DashboardHeartbeat = if ($LASTEXITCODE -eq 0) { 'registered' } else { 'not registered' }
    }
  }
  return $script:DashboardHeartbeat
}

function Read-CrewDashboardText([string]$Path) {
  $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
  if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  try {
    $reader = [IO.StreamReader]::new($item.FullName)
    try {
      $buffer = [char[]]::new(20000)
      $length = $reader.ReadBlock($buffer, 0, $buffer.Length)
      return [string]::new($buffer, 0, $length)
    } finally { $reader.Dispose() }
  } catch [IO.IOException] { }
}

function Get-CrewDashboardUsage($Usage, $Pace) {
  return @{
    fiveHour = $Usage.fiveHour; fiveHourResets = $Usage.fiveHourResets
    weekly = $Usage.weekly; weeklyResets = $Usage.weeklyResets; pace = $Pace
  }
}

function Get-CrewDashboardState([string]$JobId) {
  $now = Get-Date
  $cfg = Read-CrewConfig
  $claude = Get-ClaudeUsage
  $codex = Get-CodexUsage
  $mode = Get-CrewMode -Claude $claude -Codex $codex -Cfg $cfg
  $models = Test-OllamaReady -Cfg $cfg -LoopbackOnly
  $tiers = [ordered]@{ local = $cfg.tiers.local.model; 'local-plus' = $cfg.tiers.'local-plus'.model }
  $records = @(Read-CrewJobs)
  $projectJob = {
    $job = $_ | Select-Object -Property id, name, session, status, provider, tier, fallbackFrom, model, effort, mode, reason,
      routingReason, started, ended, durationSec, tokens, filesChanged, patch, worktree, gitTop, cleaned, outOfScope, bomStripped, allowedFiles
    if ($job.status -in 'starting', 'running') {
      if (Test-JobAlive -Job $_) {
        $job.status = 'running'
        if ($job.started -and $null -eq $job.durationSec) { $job.durationSec = [int]($now - [datetime]$job.started).TotalSeconds }
      } else { $job.status = 'lost' }
    }
    $needsReview = $job.mode -eq 'write' -and $job.status -eq 'done' -and -not $job.cleaned -and
      $job.patch -eq (Join-Path $_.dir 'changes.patch') -and (Test-Path -LiteralPath $job.patch -PathType Leaf)
    $job | Add-Member -NotePropertyName needsReview -NotePropertyValue $needsReview -PassThru
  }
  $jobs = @($records | Sort-Object -Property {
    if ($_.started) { $_.started } elseif ($_.queuedAt) { $_.queuedAt } elseif ($_.ended) { $_.ended } else { $_.id }
  } -Descending | Select-Object -First 50 | ForEach-Object $projectJob)
  $state = [ordered]@{
    generated = $now.ToString('o')
    mode = $mode.mode
    modeReason = $mode.advice
    usage = @{
      claude = Get-CrewDashboardUsage -Usage $claude -Pace $mode.claudePace
      codex = Get-CrewDashboardUsage -Usage $codex -Pace $mode.codexPace
    }
    local = @{ up = ($null -ne $models); models = @($models | Where-Object { $_ -like 'crew-*' -or $_ -in $tiers.Values }); tiers = $tiers }
    dispatcher = @{
      running = Test-CrewDispatcherRunning -ReadOnly
      log = @(Get-Content -LiteralPath (Join-Path $script:CrewDir 'dispatcher.log') -Tail 8 -ErrorAction SilentlyContinue)
    }
    heartbeat = Get-CrewDashboardHeartbeat
    handoffs = @(Get-ChildItem -LiteralPath (Join-Path $script:CrewDir 'handoffs') -Filter '*.md' -File -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -notlike '*.done.md' } | Sort-Object -Property Name | ForEach-Object {
        @{ name = $_.Name; lines = @(Get-Content -LiteralPath $_.FullName -TotalCount 3 -ErrorAction SilentlyContinue) }
      })
    jobs = $jobs
  }
  if ($JobId -cmatch '\A[0-9]{4}-[0-9]{6}-[0-9a-f]{4}\z') {
    $dir = Join-Path $script:RunsDir $JobId
    $record = $records | Where-Object { $_.id -ceq $JobId -and $_.dir -ceq $dir } | Select-Object -First 1
    if ($record) {
      $run = Get-Item -LiteralPath $dir -ErrorAction SilentlyContinue
      $root = Get-Item -LiteralPath $script:RunsDir -ErrorAction SilentlyContinue
      if ($run -and $root -and -not (($run.Attributes -bor $root.Attributes) -band [IO.FileAttributes]::ReparsePoint)) {
        $state.detail = @{
          id = $JobId
          job = $record | ForEach-Object $projectJob
          brief = Read-CrewDashboardText -Path (Join-Path $dir 'brief.md')
          result = Read-CrewDashboardText -Path (Join-Path $dir 'result.md')
        }
      }
    }
  }
  return $state
}

if ($MyInvocation.InvocationName -ne '.') {
  if ($BindAddress -notin '127.0.0.1', '::1', 'localhost') {
    [Console]::Error.WriteLine('Control Room only allows loopback addresses: 127.0.0.1, ::1, or localhost.')
    exit 4
  }
  $ErrorActionPreference = 'Stop'

  $page = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Crew Control Room</title>
<style>
  :root { color-scheme:light dark; --bg:#f3f5f8; --panel:#fff; --line:#d4dce6; --ink:#172334; --muted:#4d5c70;
    --accent:#1857a9; --good:#176638; --bad:#a32136; --wait:#805000; --timeout:#7440a2; }
  @media (prefers-color-scheme:dark) { :root { --bg:#111822; --panel:#1b2533; --line:#39485a; --ink:#ecf2fa; --muted:#b1bdd0;
    --accent:#91c0ff; --good:#80d6a3; --bad:#ff9bac; --wait:#ffcb79; --timeout:#d3aaff; } }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink); font:.95rem/1.5 system-ui,sans-serif; }
  header,.layout { max-width:1650px; margin:auto; padding:1rem; }
  header { border-bottom:1px solid var(--line); }
  h1,h2,h3,p { margin:0 0 .65rem; } h1 { font-size:1.65rem; } h2 { font-size:1.15rem; } h3 { font-size:.95rem; }
  a,button { color:var(--accent); } button { cursor:pointer; font:inherit; }
  .layout,.cards { display:grid; gap:1rem; }
  .cards { grid-template-columns:repeat(auto-fit,minmax(min(100%,11rem),1fr)); gap:.65rem; }
  @media (min-width:1100px) {
    .layout { grid-template-columns:9rem minmax(0,1fr) minmax(18rem,25%); }
    nav,aside { position:sticky; top:1rem; align-self:start; max-height:calc(100vh - 2rem); overflow:auto; }
  }
  nav a { display:inline-block; margin:.3rem .4rem; }
  section,article,nav,aside { min-width:0; background:var(--panel); border:1px solid var(--line); border-radius:.65rem; padding:.85rem; overflow-wrap:anywhere; }
  section { margin-bottom:1rem; } article { background:var(--bg); } main { min-width:0; }
  small,.muted { color:var(--muted); } .offline,.failed,.lost,.refused { color:var(--bad); }
  .running,.done { color:var(--good); } .queued { color:var(--wait); } .timeout { color:var(--timeout); }
  .table { overflow-x:auto; } table { border-collapse:collapse; width:100%; text-align:left; }
  th,td { padding:.45rem; border-bottom:1px solid var(--line); vertical-align:top; }
  tbody tr { cursor:pointer; } tbody tr:hover,tr.selected { background:var(--bg); }
  .job-link { border:0; padding:0; background:transparent; text-align:left; text-decoration:underline; }
  ul { margin:.25rem 0; padding-left:1.25rem; }
  pre,textarea { margin:.3rem 0 .8rem; white-space:pre-wrap; overflow-wrap:anywhere; background:var(--bg); padding:.5rem; }
  pre { max-height:20rem; overflow:auto; } textarea { width:100%; color:inherit; border:1px solid var(--line); }
  .bar { height:.65rem; position:relative; border-radius:.4rem; background:var(--line); margin:.3rem 0 .75rem; }
  .fill { display:block; height:100%; border-radius:inherit; background:var(--accent); }
  .marker { position:absolute; top:-.15rem; bottom:-.15rem; border-left:2px solid var(--wait); }
  #analytics article { margin:.7rem 0; }
  #analytics tbody tr { cursor:auto; }
  .chart-row { display:grid; grid-template-columns:minmax(0,1fr) minmax(0,2fr); align-items:center; gap:.5rem; margin:.35rem 0; }
  .chart-row svg,.timeline { display:block; width:100%; }
  .chart-row svg { height:1rem; }
  .timeline { height:8rem; }
  .chart-range,.chart-legend { display:flex; justify-content:space-between; flex-wrap:wrap; gap:.35rem .8rem; }
  .chart-legend { justify-content:flex-start; margin:.45rem 0; }
  .swatch { display:inline-block; width:.65rem; height:.65rem; margin-right:.3rem; }
  .score-reliable { color:var(--good); } .score-use-with-review { color:var(--wait); }
  .score-avoid { color:var(--bad); } .score-not-enough-data { color:var(--muted); }
</style>
</head>
<body>
<header><h1>Crew Control Room</h1><span id="connection" role="status" class="muted">Connecting to dashboard...</span></header>
<div class="layout">
<nav aria-label="Sections"><a href="#overview">Overview</a> <a href="#jobs">Jobs</a> <a href="#usage">Usage</a> <a href="#workers">Workers</a> <a id="analytics-link" href="#analytics">Analytics</a></nav>
<main>
  <section id="overview"><h2>Overview</h2><div class="cards">
    <article><h3>What is running</h3><div id="running"></div></article>
    <article><h3>Which worker</h3><div id="providers"></div></article>
    <article><h3>What is waiting and why</h3><div id="waiting"></div></article>
    <article><h3>What needs review</h3><div id="review"></div></article>
    <article><h3>Current mode</h3><p id="mode"></p><small id="mode-reason"></small></article>
  </div></section>
  <section id="jobs"><h2>Jobs</h2><p id="job-count" class="muted"></p><div class="table"><table>
    <thead><tr><th>Job</th><th>State</th><th>Provider</th><th>Tier / model</th><th>Routing / reason</th><th>Duration</th><th>Files</th></tr></thead>
    <tbody id="job-rows"></tbody>
  </table></div></section>
  <section id="usage"><h2>Usage</h2><div id="usage-bars"></div><small>The tick marks elapsed weekly time.</small></section>
  <section id="workers"><h2>Workers</h2><p id="ollama"></p><ul id="models"></ul><p id="dispatcher"></p><pre id="log"></pre><p id="heartbeat"></p></section>
  <section><h2>Open handoffs</h2><div id="handoffs"></div></section>
  <section id="analytics"><h2>Analytics</h2>
    <label for="analytics-since">Since</label>
    <select id="analytics-since"><option value="24h">24h</option><option value="7d" selected>7d</option><option value="30d">30d</option></select>
    <p id="analytics-status" role="status" class="muted"></p><div id="analytics-charts"></div>
  </section>
</main>
<aside aria-labelledby="inspector"><h2 id="inspector">Job inspector</h2><p id="selection">Select a job to inspect it.</p>
  <div id="detail" hidden>
    <h3>Brief</h3><pre id="brief"></pre><h3>Result</h3><pre id="result"></pre>
    <h3>Changed files</h3><pre id="changed"></pre><h3>Out of scope</h3><pre id="scope"></pre>
    <h3>BOM stripped</h3><pre id="bom"></pre><h3>Allowed files</h3><pre id="allowed"></pre>
    <h3>Patch path</h3><pre id="patch"></pre>
    <label for="apply">Apply command (after review)</label><textarea id="apply" rows="3" readonly></textarea>
    <button id="copy" type="button">Copy</button> <small id="copy-status" role="status"></small>
  </div>
</aside>
</div>
<script>
  const byId = id => document.getElementById(id);
  const put = (id, value) => { byId(id).textContent = value ?? ''; };
  const add = (parent, tag, text = '') => {
    const child = document.createElement(tag);
    child.textContent = text;
    parent.append(child);
    return child;
  };
  const worker = job => ({ollama:'Local', claude:'Claude', codex:'Codex'})[job.provider] || job.provider || 'Unknown';
  const entries = value => Array.isArray(value) ? value : value == null || value === '' ? [] : [value];
  const label = job => job.name || job.id;
  const list = (id, items, empty) => {
    put(id, items.length ? '' : empty);
    if (items.length) {
      const ul = add(byId(id), 'ul');
      items.forEach(text => add(ul, 'li', text));
    }
  };
  const formatTime = value => value ? new Date(value).toLocaleString() : 'unknown';
  const percent = value => Math.max(0, Math.min(100, value));
  let selected, timer, revision = 0, rowSnapshot;

  function render(state) {
    const {jobs} = state;
    const running = jobs.filter(job => job.status === 'running');
    list('running', running.map(label), 'Nothing running');
    list('providers', ['Local', 'Codex', 'Claude'].map(name => `${name}: ${running.filter(job => worker(job) === name).length} running`), '');
    list('waiting', jobs.filter(job => job.status === 'queued').map(job => `${label(job)}: ${job.reason || 'No reason recorded'}`), 'Nothing queued');
    list('review', jobs.filter(job => job.needsReview).map(label), 'No patches awaiting review');
    put('mode', state.mode);
    put('mode-reason', state.modeReason);
    put('job-count', `${jobs.length} recent jobs (up to 50)`);
    const snapshot = JSON.stringify([selected, jobs]);
    if (snapshot !== rowSnapshot) {
      rowSnapshot = snapshot;
      const focused = document.activeElement.dataset.job;
      put('job-rows', '');
      jobs.forEach(job => {
        const row = add(byId('job-rows'), 'tr');
        row.classList.toggle('selected', job.id === selected);
        const button = add(add(row, 'td'), 'button', label(job));
        button.type = 'button';
        button.className = 'job-link';
        button.dataset.job = job.id;
        button.setAttribute('aria-pressed', String(job.id === selected));
        row.onclick = () => { selected = job.id; put('copy-status', ''); refresh(); };
        const status = add(row, 'td', job.status);
        if (['running','queued','done','failed','timeout','refused','lost'].includes(job.status)) status.className = job.status;
        add(row, 'td', worker(job));
        add(row, 'td', [job.tier, job.model].filter(Boolean).join(' / '));
        add(row, 'td', [...new Set([job.routingReason, job.reason, job.fallbackFrom && `from ${job.fallbackFrom}`].filter(Boolean))].join(' / ') || '-');
        add(row, 'td', job.durationSec == null ? '-' : `${job.durationSec}s`);
        add(row, 'td', entries(job.filesChanged).length);
        if (focused === job.id) button.focus({preventScroll:true});
      });
    }

    const job = jobs.find(item => item.id === selected) || state.detail?.job;
    byId('detail').hidden = !job;
    put('selection', job ? `${label(job)} (${job.id})` : selected ? `${selected}: job record unavailable.` : 'Select a job to inspect it.');
    if (job) {
      put('brief', state.detail?.brief || 'No brief available');
      put('result', state.detail?.result || 'No result available');
      for (const [id, field] of [['changed','filesChanged'],['scope','outOfScope'],['bom','bomStripped'],['allowed','allowedFiles']]) {
        put(id, entries(job[field]).join('\n') || 'None recorded');
      }
      put('patch', job.patch || 'No patch recorded');
      put('apply', job.patch && job.gitTop ? `git -C "${job.gitTop}" apply --3way "${job.patch}"` : '');
      byId('copy').disabled = !byId('apply').value;
    }

    const bars = byId('usage-bars');
    bars.textContent = '';
    for (const [name, usage] of [['Claude',state.usage.claude],['Codex',state.usage.codex]]) {
      add(bars, 'h3', name);
      for (const [title, key] of [['5-hour','fiveHour'],['Weekly','weekly']]) {
        const used = usage[key];
        const pace = key === 'weekly' ? usage.pace : null;
        add(bars, 'small', `${title}: ${used == null ? 'unknown' : `${Math.round(used)}%`} | resets ${formatTime(usage[key + 'Resets'])}` +
          (pace ? ` | pace ${Math.round(pace.elapsedPct)}%${pace.overPace ? ' (over pace)' : ''}` : ''));
        const bar = add(bars, 'div'); bar.className = 'bar'; bar.setAttribute('aria-hidden', 'true');
        const fill = add(bar, 'span'); fill.className = 'fill'; fill.style.width = `${percent(used ?? 0)}%`;
        if (pace) {
          const marker = add(bar, 'span'); marker.className = 'marker'; marker.style.left = `${percent(pace.elapsedPct)}%`;
        }
      }
    }
    put('ollama', `Local Ollama: ${state.local.up ? 'up' : 'down'}`);
    put('models', '');
    for (const [tier, model] of Object.entries(state.local.tiers)) {
      add(byId('models'), 'li', `${tier}: ${model || 'not configured'}${model && state.local.up ? (state.local.models.includes(model) ? ' (present)' : ' (missing)') : ''}`);
    }
    add(byId('models'), 'li', `Crew models present: ${state.local.models.join(', ') || 'none detected'}`);
    put('dispatcher', `Dispatcher: ${state.dispatcher.running ? 'running' : 'not running'}`);
    put('log', state.dispatcher.log.join('\n') || 'No dispatcher log yet');
    put('heartbeat', `Heartbeat: ${state.heartbeat}`);
    put('handoffs', state.handoffs.length ? '' : 'No open handoff notes');
    state.handoffs.forEach(note => {
      add(byId('handoffs'), 'h3', note.name);
      add(byId('handoffs'), 'pre', note.lines.join('\n'));
    });
  }

  byId('copy').onclick = async () => {
    try {
      await navigator.clipboard.writeText(byId('apply').value);
      put('copy-status', 'Copied');
    } catch {
      byId('apply').select();
      put('copy-status', 'Copy the selected command manually');
    }
  };

  async function refresh() {
    clearTimeout(timer);
    const request = ++revision;
    try {
      const url = selected ? `/api/state?job=${encodeURIComponent(selected)}` : '/api/state';
      const response = await fetch(url, {cache:'no-store', signal:AbortSignal.timeout(10000)});
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const state = await response.json();
      if (request !== revision) return;
      render(state);
      put('connection', `Last updated: ${formatTime(state.generated)}`);
      byId('connection').className = 'muted';
    } catch {
      if (request !== revision) return;
      put('connection', 'Dashboard offline. Retrying...');
      byId('connection').className = 'offline';
    } finally {
      if (request === revision) timer = setTimeout(refresh, 3000);
    }
  }
  const analytics = byId('analytics');
  const since = byId('analytics-since');
  const palette = ['--accent','--good','--timeout','--wait','--bad','--muted',
    'color-mix(in srgb, var(--accent), var(--good))', 'color-mix(in srgb, var(--bad), var(--timeout))',
    'color-mix(in srgb, var(--wait), var(--good))'].map(color => color.startsWith('--') ? `var(${color})` : color);
  const providers = new Map([['codex', palette[0]], ['ollama', palette[1]], ['claude', palette[2]]]);
  const number = value => Math.round(value * 100) / 100;
  const maximum = values => values.reduce((max, value) => Math.max(max, value), 1);
  const svgNode = (parent, tag, attrs, text = '') => {
    const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
    for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
    node.textContent = text;
    parent.append(node);
    return node;
  };
  const plot = (parent, title, height, className = '') => {
    const svg = svgNode(parent, 'svg', {viewBox:`0 0 400 ${height}`, preserveAspectRatio:'none', role:'img', 'aria-label':title, class:className});
    svgNode(svg, 'title', {}, title);
    return svg;
  };
  const panel = title => {
    const article = add(byId('analytics-charts'), 'article');
    add(article, 'h3', title);
    return article;
  };
  const empty = parent => add(parent, 'small', 'No data in this period.');
  const legend = (parent, items) => {
    const line = add(parent, 'div'); line.className = 'chart-legend';
    for (const [name, color] of items) {
      const item = add(line, 'small');
      const swatch = add(item, 'span'); swatch.className = 'swatch'; swatch.style.backgroundColor = color;
      add(item, 'span', name);
    }
  };
  const barRow = (parent, label, title) => {
    const row = add(parent, 'div'); row.className = 'chart-row';
    add(row, 'small', label);
    return plot(row, title, 16);
  };
  const rectangle = (svg, x, y, width, height, fill, opacity = 1) =>
    svgNode(svg, 'rect', {x, y, width, height, fill, opacity});
  const quantile = (values, fraction) => {
    const index = (values.length - 1) * fraction;
    const lower = Math.floor(index);
    return values[lower] + (index - lower) * (values[Math.ceil(index)] - values[lower]);
  };

  function timeline(title, unit, series, range, markers = [], ceiling) {
    const article = panel(title);
    if (!series.some(({points}) => points.some(point => Number.isFinite(point.value) || point.failed)) && !markers.length) return empty(article);
    const limit = ceiling ?? maximum(series.flatMap(({points}) => points.map(point => point.value).filter(Number.isFinite)));
    const svg = plot(article, `${title}: 0 to ${number(limit)} ${unit}`, 120, 'timeline');
    const [start, end] = range;
    const position = ts => 4 + 392 * Math.max(0, Math.min(1, (ts - start) / (end - start)));
    const height = value => 114 - 108 * value / limit;
    for (const value of [0, limit / 2, limit]) {
      svgNode(svg, 'path', {d:`M4 ${height(value)} H396`, stroke:'var(--line)', 'vector-effect':'non-scaling-stroke'});
    }
    for (const marker of markers) {
      if (marker.endTs < start || marker.startTs > end) continue;
      const left = Math.min(395, position(marker.startTs));
      const span = rectangle(svg, left, 6, Math.max(1, position(marker.endTs) - left), 108, providers.get(marker.provider) || palette[5], .22);
      svgNode(span, 'title', {}, `${marker.jobId} (${marker.provider || 'Unknown'})`);
    }
    for (const {points, color, dots} of series) {
      let path = '', connected = false;
      for (const {ts, value, failed} of points) {
        const x = position(ts), valid = Number.isFinite(value), y = height(valid ? value : 0);
        if (valid && !failed && !dots) path += `${connected ? 'L' : 'M'}${x} ${y}`;
        connected = valid && !failed;
        if (valid || failed) {
          const point = svgNode(svg, 'circle', {cx:x, cy:y, r:dots || failed ? 2.6 : 1.5, fill:failed ? 'var(--bad)' : color});
          svgNode(point, 'title', {}, `${formatTime(ts)}: ${valid ? `${number(value)} ${unit}` : 'no measurement'}${failed ? ' (failed)' : ''}`);
        }
      }
      if (path) svgNode(svg, 'path', {d:path, fill:'none', stroke:color, 'stroke-width':1.5, 'vector-effect':'non-scaling-stroke'});
    }
    const axis = add(article, 'div'); axis.className = 'chart-range';
    add(axis, 'small', formatTime(start)); add(axis, 'small', `0-${number(limit)} ${unit}`); add(axis, 'small', formatTime(end));
    const items = series.filter(item => item.name).map(item => [item.name, item.color]);
    for (const provider of new Set(markers.map(marker => marker.provider))) {
      items.push([`${provider || 'Unknown'} jobs`, providers.get(provider) || palette[5]]);
    }
    if (series.some(item => item.points.some(point => point.failed))) items.push(['Failure (baseline if no TTFB)', 'var(--bad)']);
    if (items.length) legend(article, items);
  }

  function analyticsTable(title, columns, rows) {
    const article = panel(title);
    if (!rows.length) { empty(article); return; }
    const wrapper = add(article, 'div'); wrapper.className = 'table';
    const table = add(wrapper, 'table'); table.setAttribute('aria-label', title);
    const head = add(add(table, 'thead'), 'tr');
    columns.forEach(column => { add(head, 'th', column).scope = 'col'; });
    return add(table, 'tbody');
  }

  function renderAnalytics(data) {
    put('analytics-charts', '');
    const durations = panel('Duration distribution by tier');
    if (!data.durations.length) empty(durations);
    const durationMax = maximum(data.durations.map(group => maximum(group.values)));
    const durationX = value => 6 + 388 * value / durationMax;
    for (const {tier, provider, values} of data.durations) {
      const sorted = [...values].sort((left, right) => left - right);
      const stats = [sorted[0], quantile(sorted, .5), quantile(sorted, .9), sorted.at(-1)];
      const name = [tier, provider].filter(Boolean).join(' / ');
      const summary = stats.map((value, index) => `${['min', 'median', 'p90', 'max'][index]} ${number(value)} ms`).join(', ');
      const svg = barRow(durations, name, `${name}: ${summary}`);
      svgNode(svg, 'path', {d:`M${durationX(stats[0])} 8 H${durationX(stats[3])}`, stroke:'var(--muted)', 'vector-effect':'non-scaling-stroke'});
      stats.forEach((value, index) => svgNode(svg, 'path', {d:`M${durationX(value)} 3 V13`, stroke:index === 1 ? palette[0] : index === 2 ? palette[2] : 'var(--ink)', 'vector-effect':'non-scaling-stroke'}));
      add(durations, 'small', summary);
    }

    const phases = panel('Recent job phases (ms)');
    const phaseNames = [...new Set(data.phases.flatMap(job => Object.keys(job.phases)))];
    const phaseMax = maximum(data.phases.map(job => Object.values(job.phases).reduce((sum, value) => sum + value, 0)));
    if (!phaseNames.length) empty(phases);
    else {
      legend(phases, phaseNames.map((name, index) => [name, palette[index]]));
      for (const job of data.phases) {
        const summary = Object.entries(job.phases).map(([name, ms]) => `${name}: ${ms} ms`).join(', ') || 'No phase timings';
        const svg = barRow(phases, `${job.jobId} (${job.tier || 'unknown'})`, `${job.jobId}: ${summary}`);
        let offset = 0;
        phaseNames.forEach((name, index) => {
          const ms = job.phases[name];
          if (!ms) return;
          const width = 400 * ms / phaseMax;
          svgNode(rectangle(svg, offset, 2, width, 12, palette[index]), 'title', {}, `${name}: ${ms} ms`);
          offset += width;
        });
      }
    }

    const end = data.generatedTs;
    const range = [end - parseInt(data.since, 10) * (data.since.endsWith('d') ? 24 : 1) * 3600000, end];
    const line = (rows, metric, color, name, dots = false) => ({name, color, dots, points:rows.map(row => ({ts:row.ts, value:metric(row), failed:row.ok === false}))});
    timeline('Queue-wait trend', 'ms', [line(data.queueWait, row => row.ms, palette[0])], range);
    const tokens = panel('Median tokens/sec by model');
    const rateMax = maximum(data.tokensPerSec.map(row => row.median));
    if (!data.tokensPerSec.length) empty(tokens);
    for (const row of data.tokensPerSec) {
      const text = `${row.model}: ${row.median} tokens/s (n=${row.samples})`;
      rectangle(barRow(tokens, text, text), 0, 2, 400 * row.median / rateMax, 12, palette[0]);
    }
    const ratio = (used, total) => used != null && total > 0 ? percent(100 * used / total) : null;
    timeline('System utilization', '%', [line(data.system, row => row.cpuPct, palette[0], 'CPU'),
      line(data.system, row => row.gpuUtilPct, palette[1], 'GPU'),
      line(data.system, row => ratio(row.ramUsedMB, row.ramTotalMB), palette[2], 'RAM'),
      line(data.system, row => ratio(row.vramUsedMB, row.vramTotalMB), palette[3], 'VRAM')], range, data.jobMarkers, 100);
    timeline('Network latency (TTFB)', 'ms', data.network.map(({host, samples}, index) =>
      line(samples, row => row.ttfbMs, palette[index % palette.length], host)), range);
    timeline('Bandwidth', 'Mbps', [line(data.bandwidth, row => row.mbps, palette[0], null, true)], range);

    const slow = analyticsTable('Slow jobs', ['Job', 'Tier / model', 'Duration', 'Causes'], data.slowJobs);
    for (const job of data.slowJobs) {
      const row = add(slow, 'tr');
      const button = add(add(row, 'td'), 'button', job.jobId); button.type = 'button'; button.className = 'job-link';
      button.onclick = () => {
        selected = job.jobId; put('copy-status', ''); refresh(); byId('inspector').scrollIntoView();
      };
      add(row, 'td', [job.tier, job.model].filter(Boolean).join(' / '));
      add(row, 'td', `${job.totalMs} ms`);
      add(row, 'td', job.causes.map(cause => `${cause.rule}: ${cause.detail}`).join('; ') || 'No matching cause');
    }
    const categories = [...new Set(data.scorecard.map(row => row.category))].sort();
    const scorecard = analyticsTable('Model scorecard', ['Model', ...categories], data.scorecard);
    const scores = new Map();
    for (const entry of data.scorecard) {
      if (!scores.has(entry.model)) scores.set(entry.model, new Map());
      scores.get(entry.model).set(entry.category, entry);
    }
    for (const [model, cells] of scores) {
      const row = add(scorecard, 'tr'); add(row, 'th', model).scope = 'row';
      for (const category of categories) {
        const score = cells.get(category), cell = add(row, 'td', score ? '' : '-');
        if (!score) continue;
        const verdict = add(cell, 'strong', score.verdict);
        if (['reliable','use-with-review','avoid','not-enough-data'].includes(score.verdict)) verdict.className = `score-${score.verdict}`;
        add(cell, 'div', `${score.cleanRate == null ? 'Clean n/a' : `${number(score.cleanRate * 100)}% clean`} (n=${score.jobs})`);
      }
    }
  }

  let analyticsVisible = false, analyticsLast = 0, analyticsRequest = 0, analyticsTimer;
  async function refreshAnalytics(force = false) {
    if (!force && (!analyticsVisible || document.hidden || Date.now() - analyticsLast < 60000)) return;
    analyticsLast = Date.now();
    const request = ++analyticsRequest;
    clearTimeout(analyticsTimer);
    analyticsTimer = setTimeout(() => refreshAnalytics(), 60000);
    put('analytics-status', 'Loading analytics...');
    try {
      const response = await fetch(`/api/analytics?since=${encodeURIComponent(since.value)}`, {cache:'no-store', signal:AbortSignal.timeout(10000)});
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const data = await response.json();
      if (request !== analyticsRequest) return;
      renderAnalytics(data);
      put('analytics-status', `Last updated: ${formatTime(data.generatedTs)}`);
    } catch {
      if (request === analyticsRequest) put('analytics-status', 'Analytics unavailable. Retrying while visible.');
    }
  }
  new IntersectionObserver(([entry]) => {
    analyticsVisible = entry.isIntersecting;
    refreshAnalytics();
  }).observe(analytics);
  byId('analytics-link').onclick = () => { if (!analyticsLast) refreshAnalytics(true); };
  since.onchange = () => { put('analytics-charts', ''); refreshAnalytics(true); };
  document.addEventListener('visibilitychange', () => refreshAnalytics());
  refresh();
</script>
</body>
</html>
'@

  $address = if ($BindAddress -eq '::1') { '[::1]' } else { '127.0.0.1' }
  $url = "http://${address}:${Port}/"
  $allowedHosts = @("127.0.0.1:$Port", "localhost:$Port", "[::1]:$Port")
  $listener = [Net.HttpListener]::new()
  try {
    $listener.Prefixes.Add($url)
    $listener.Start()
    Write-Output "Crew Control Room: $url (Ctrl+C to stop)"
    if ($Open) {
      if ($IsWindows) { Start-Process -FilePath $url }
      elseif ($IsMacOS) { & open $url }
      else { & xdg-open $url }
    }
    while ($listener.IsListening) {
      $pending = $listener.GetContextAsync()
      while (-not $pending.IsCompleted) { Start-Sleep -Milliseconds 100 }
      $context = $pending.GetAwaiter().GetResult()
      $request = $context.Request
      $response = $context.Response
      try {
        $response.Headers['X-Content-Type-Options'] = 'nosniff'
        $response.Headers['Content-Security-Policy'] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:"
        $response.ContentType = 'text/plain; charset=utf-8'
        if ($request.Headers['Host'] -notin $allowedHosts -or -not [Net.IPAddress]::IsLoopback($request.RemoteEndPoint.Address) -or
            -not [Net.IPAddress]::IsLoopback($request.LocalEndPoint.Address)) {
          $response.StatusCode = 403
          $body = 'Forbidden'
        } elseif ($request.HttpMethod -cne 'GET') {
          $response.StatusCode = 405
          $response.Headers['Allow'] = 'GET'
          $body = 'Method not allowed'
        } elseif ($request.Url.AbsolutePath -ceq '/') {
          $response.ContentType = 'text/html; charset=utf-8'
          $body = $page
        } elseif ($request.Url.AbsolutePath -ceq '/api/analytics') {
          $response.Headers['Cache-Control'] = 'no-store'
          $since = $request.QueryString['since']
          if ($since -cnotmatch '\A([1-9][0-9]{0,3})([dh])\z' -or
              ($Matches[2] -eq 'd' -and [int]$Matches[1] -gt 90) -or [int]$Matches[1] -gt 2160) {
            $response.StatusCode = 400
            $body = 'Bad since'
          } else {
            try {
              $body = Get-CrewDashboardAnalytics $since | ConvertTo-Json -Depth 8 -Compress -ErrorAction Stop
              $response.ContentType = 'application/json; charset=utf-8'
            } catch {
              $response.StatusCode = 500
              $body = 'Crew analytics unavailable'
            }
          }
        } elseif ($request.Url.AbsolutePath -ceq '/api/state') {
          $response.Headers['Cache-Control'] = 'no-store'
          try {
            $body = Get-CrewDashboardState -JobId $request.QueryString['job'] | ConvertTo-Json -Depth 8 -Compress -ErrorAction Stop
            $response.ContentType = 'application/json; charset=utf-8'
          } catch {
            $response.StatusCode = 500
            $body = 'Crew state unavailable'
          }
        } else {
          $response.StatusCode = 404
          $body = 'Not found'
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $response.ContentLength64 = $bytes.Length
        $response.OutputStream.Write($bytes, 0, $bytes.Length)
      } catch [Net.HttpListenerException], [IO.IOException] { }
      finally { $response.Close() }
    }
  } finally { $listener.Close() }
}
