# Making crew activity visible

A review of how the Control Room shows who is doing what, and a proposal for a clearer activity view. Based on the running app with real data (74 tasks, Codex and Local AI) and the sample data set (nine projects, every task state), in Simple and Advanced mode.

## Can people tell what is happening?

| Question | Simple mode | Advanced mode |
| --- | --- | --- |
| How is work split across Codex, Local AI and Claude? | Partly. The crew cards on Tasks count tasks for the last 7 days, but nothing shows the split right now. | Same, plus a per-model table. |
| Which model handles a task? | No. The model is not shown anywhere in Simple mode. | Only as "standard / gpt-6.2-sol" squeezed into one column. |
| Which effort level? | No. | No. Effort is recorded for every job but the app never shows it; only the terminal board (`model @ effort`) does. |
| What is running, waiting or finished? | Running tasks appear on Home; waiting tasks only as a count on Tasks, with no reason. | The same, plus a status column. |
| How is the workload progressing? | No. A bar compares elapsed time with the usual time and stays full once a task is slower than usual. | No. Free slots, queue order and expected finish are not shown. |
| What changed since I last looked? | No. | No. |

The terminal board answers most of these questions in one screen. The app answers fewer, spread over three pages.

## Problems found

### Information architecture

1. **No "now" view.** Capacity (Codex 3 slots, Local AI 1), who is in which slot, and the queue exist only in `crew jobs`. Home shows running tasks as a grid of identical cards, and in the sample data nine tasks "run" at once with no hint that only three Codex slots exist.
2. **Effort is missing and the model is hidden.** These are the two facts that explain cost and speed, and the app drops one and buries the other.
3. **Numbers on one page disagree.** On Tasks the Codex card says 24 tasks (last 7 days) directly above a list that says All 74 (every recorded task). Nothing explains the difference except a small grey line.
4. **The queue has no explanation.** A waiting task does not say what it waits for (a free Codex slot, the Codex reset at 15:25, another task editing the same folder), its place in line or when it is expected to start.
5. **States are incomplete.** A task cancelled on purpose shows as Failed and raises a critical alert. "Starting" is shown as Running. "Stopped unexpectedly" and "Ran out of time" look alike.
6. **Claude is a different kind of worker.** It reviews instead of running tasks, but its card sits in the same row as if it were comparable.

### Interaction and layout

7. **The Advanced table does not fit.** Task IDs wrap over three lines, rows are three times their needed height, and "tier / model" share one column, so the list cannot be scanned or sorted by model or effort.
8. **Filtering by model or effort is impossible**, although that is the first thing a developer asks ("show me everything on astra at high effort").
9. **Progress is not progress.** "9 min elapsed" and "Usually about 6 min" with a full bar tells you a task is late, not how far it is. The current step (preparing the workspace, doing the work, checking the result) is recorded in telemetry but not shown.

### Visual feedback, transitions and animation

10. **State changes are invisible.** When a task starts, finishes or fails, its row changes in place within three seconds with no signal. A task that moves from Waiting to Running jumps to another position in the list. Counts change without any sign that they did.
11. **The only motion is a pulse on every running icon.** With nine running tasks, nine icons pulse in parallel. Motion should point to the one thing that changed, not run everywhere at once.
12. **Nothing confirms that the data is live.** Polling every three seconds is invisible; "Updated 2 min ago" sits in the sidebar footer.
13. **Nothing summarises what happened while you were away.** Returning to the window gives the new state with no account of what finished or failed meanwhile.

What works and should stay: the project scope and colour, Simple and Advanced as the same pages at two depths, plain wording, the task panel, the reduced-motion support and the Escape and focus handling.

## Proposed experience

### 1. A Crew board at the top of Home and Tasks

One lane per worker, drawn the same way in both modes:

```
Codex      ● ● ○  2 of 3 slots    week 21% used · resets Wed
           [Brand pages        gpt-6.2-sol · medium   Doing the work   6 of ~8 min]
           [Search overlay     gpt-6.2-astra · high   Checking result  12 min, 3 over]
           Waiting 2: next starts when a slot frees (about 2 min)

Local AI   ●      1 of 1 slot     qwen4-35b ready
           [Explain crew app   qwen4-35b · medium     Doing the work   40 s of ~1 min]

Claude     Reviewing           2 patches waiting for a verdict · 5-hour 39% used
```

- **Slots are dots**, filled per running task. A queue under the lane says what it waits for and when it should start.
- **Every task chip carries a model and effort badge** (`gpt-6.2-sol · medium`). In Simple mode the badge reads "Standard model · normal effort"; hover or focus shows the exact name.
- **Progress shows the current step and time against the usual time**, for example "6 of ~8 min" or "12 min, 3 over". It never shows an invented percentage.
- **Claude's lane shows its own work**: reviews waiting, verdicts given, allowance. It doesn't pretend Claude runs tasks.
- **A "Just finished" strip** lists the last five state changes with their outcome for ten minutes. "While you were away: 3 finished, 1 failed" appears once when you come back to the window.

### 2. A list you can scan, sort and filter

- Separate columns: Status, Task, Project, Worker, Model, Effort, Started, Duration, Files, Tokens. Simple mode shows Status, Task, Project, Worker and one Model badge.
- IDs never wrap: show the last four characters and copy the full ID on click.
- Filter chips above the list for worker, model, effort, status and project, each with a count. One click from a lane or badge sets the matching filter.
- The crew figures and the list share one time range, shown once ("Last 7 days · 32 tasks"), with "All time" as an explicit choice.
- New states: **Cancelled** (neutral, no alert), **Starting**, and **Waiting** with its reason.

### 3. An activity timeline in Advanced mode

One horizontal swimlane per worker for the last 6, 24 or 72 hours. Each task is a bar from start to end, coloured by outcome. Effort is shown with a pattern, not a second colour. Hovering or focusing a bar shows model, effort, duration and outcome. Hover dots are shown only on bars with data; the empty time between bars is drawn, not hidden. This answers "how was the work spread over the day", which no current chart does.

## Motion and transitions

Motion should say what changed, where it went and whether it worked. It is short, uses only `transform` and `opacity`, and never blocks input.

| Event | Animation | Duration and easing |
| --- | --- | --- |
| Data refresh | One faint pulse of a small "Live" dot in the top bar after each successful poll; a steady grey dot with "Not connected" when polling fails. | 600 ms fade, once |
| Loading (first load or new range) | Keep the old numbers dimmed. Show a skeleton only if loading takes over 300 ms, never a spinner for short waits. | 120 ms fade in |
| Assignment (waiting to running) | The chip slides from the queue into the worker lane (FLIP), and the slot dot fills. | 240 ms, ease-out `cubic-bezier(.2,0,0,1)` |
| Status change in a row | Pill and icon cross-fade; the row gets a soft tint in the new state's colour that fades out. | 160 ms cross-fade, 1.5 s tint fade |
| Running | Only the active step's progress line moves (slow shimmer). No pulsing icons. At most three moving elements per screen. | 2 s loop, paused when the window is hidden |
| Finished | Check mark draws once, then the chip moves to "Just finished". | 240 ms stroke draw, 240 ms move |
| Failed or ran out of time | Border and icon appear without movement. The alerts badge grows briefly once. No shaking. | 160 ms; badge 1 → 1.15 → 1 over 200 ms |
| Counts and figures | Numbers count to the new value, so you can see that a figure changed. | 300 ms |
| Filtering and sorting | Rows that leave fade out; remaining rows slide to their new places. Over 50 visible rows: change instantly. | 160 ms fade, 200 ms move |
| Expand and collapse (details, panel sections) | Height eases open via `grid-template-rows: 0fr → 1fr`, chevron turns 90°. Task panel slides in from the right and slides out faster. | 200 ms open, 150 ms close |

Rules for all of them:

- **Reduced motion**: movement becomes an opacity change; the "just changed" tint stays, because it carries meaning without moving.
- **Forced colours**: state changes use outlines, not tints.
- **Screen readers**: one polite announcement batched every 5 seconds ("Brand pages finished in Crochet; Search overlay is waiting for a Codex slot"), never one per poll.
- **Background windows**: no animation runs while the window is hidden; the "While you were away" summary replaces it.
- **Consistency**: three durations only (120, 200, 320 ms), one enter curve, one exit curve, defined once as CSS custom properties.

## What it needs underneath

| Need | Source |
| --- | --- |
| Slots per worker | `limits.maxConcurrent`, `limits.maxLocalConcurrent` and running jobs, already in `/api/state` |
| Model and effort per task | `model`, `effort`, `tier` are already in every job in `/api/state` |
| Current step | The last `phase.end` event per running job; add `phase` and `phaseStartedTs` to running jobs |
| Queue reason, position and expected start | The dispatcher's reason and the queue order; add `queuePosition` and `expectedStartTs` |
| Cancelled state | A `cancelled` status written by a `crew cancel` command (gap #79) |
| What changed | A per-job status map kept in the page, compared on every poll; no server change |

Everything except the current step, the queue fields and the cancelled state is already available.

## Plan

| Step | Scope |
| --- | --- |
| 1 | Model and effort badges and columns, ID copy, filter chips for worker, model and effort, one shared time range, Cancelled and Starting states. |
| 2 | The Crew board with slots, queue reasons and step-based progress; the "Just finished" strip and the away summary; the "Live" dot. |
| 3 | The motion system (tokens, change tint, FLIP moves, count-ups, reduced-motion variants) and batched announcements. |
| 4 | The activity timeline in Advanced mode. |

Step 1 is small and fixes the most confusing gaps.
