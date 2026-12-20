# Control Room review

An independent walk through the whole app as a user, using the dev fixture (`node crew/app/dev/fixture.mjs 4790`, and `empty`). Covered: Home, Running now, Tasks, Alerts, Insights, Projects, System, Event log, the task panel (Overview, review and branch flow), project switcher, command palette, Simple and Advanced, light and dark, keyboard shortcuts, a 375 px width, the empty case and a stopped server.

| # | Problem | Where | Why it hurts | Severity | Status |
| --- | --- | --- | --- | --- | --- |
| 1 | The Crew board listed every waiting task, so the real task list sat several screens down | Tasks, Home | On a busy day the list you came for is out of sight | major | Fixed: three waiting tasks per worker, the rest fold away |
| 2 | Task cards on narrow screens showed values with no column names ("high", "7 min", "2") | Tasks, 375 px | The values cannot be read | major | Fixed: every cell carries its column name |
| 3 | Running now tables overflowed sideways on narrow screens | Running now, 375 px | Started and Elapsed were cut off | major | Fixed: stacked cards with labels |
| 4 | Not-connected banner was silent to screen readers, had no way to retry, and a stopped-then-restarted server took up to 60 s to be noticed | Every page | Users cannot tell it is retrying or force it | major | Fixed: status role, **Retry now** button, "keeps trying" text |
| 5 | Browser tab title never changed | Every page | Tabs, history and screen readers cannot tell pages apart | minor | Fixed: "Section · Project · Crew Control Room" |
| 6 | Chart axes repeated the same date, and two model names were cut to the same text | Insights | Misleading axes | minor | Fixed |
| 7 | Category "Ui" in the scorecard | Insights | Looks like a typo | minor | Fixed (UI, API, CI and similar) |
| 8 | "Create branch" was disabled with no reason | Task panel | Looks broken | minor | Fixed: hint, linked with `aria-describedby` |
| 9 | "4 things need you" next to "See all 6" | Home | Two counts, no explanation | minor | Fixed: link now says "See all 6 alerts" |
| 10 | Event log had no shortcut and the shortcut list omitted it | Keyboard | Inconsistent | minor | Fixed: `g e` in Advanced |
| 11 | Dev fixture had no review or branch endpoints and an alert said `crew show undefined` | Fixture | The review flow could not be exercised | minor | Fixed (mock endpoints held in memory) |
| 12 | Needs you is below the Crew board on Home | Home | Alerts are the first thing a user should see | minor | Not fixed: layout choice, proposal to put alerts first |
| 13 | Task panel resize handle works with a pointer only; the panel does not trap focus | Task panel | Keyboard users cannot resize it | minor | Not fixed: proposal |
| 14 | Empty Home gives no first step (a copyable `crew help` or `crew run` hint) | Home, empty | A new user does not know how to start | minor | Not fixed: proposal |
| 15 | Heartbeat "Not scheduled" gives no fix | System | The user is left to search the docs | minor | Not fixed: proposal (`crew doctor -Fix`) |
| 16 | Live timers keep counting on stale data while disconnected | Crew board | The banner explains it, but numbers look live | minor | Not fixed: debatable, left as is |

Checked and fine: light and dark contrast, empty states on every page, project switcher, palette, `g` shortcuts, verdict form, branch confirmation dialog, no horizontal page scroll at 375 px.

Not verified: the full `tests/run.ps1` suite was not run (usage limit reached). `node --test tests/app.test.mjs` passes (11 tests). The PowerShell checks and `$expectedChecks` are unchanged, since no JS file was added.
