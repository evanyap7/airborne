# Freefall protocol

`freefall-protocol.v1.json` is the client-brain wire contract as JSON Schema
(draft 2020-12). One WebSocket per session at `ws://127.0.0.1:8765/v1/session`.
Each text frame is one JSON envelope `{type, id, session, ts, data}` and
validates against the schema; binary frames carry media with a 13-byte header
(`x-media`).

## What the file holds

- `$defs/Envelope`: the envelope, the list of event types, and which `data`
  schema each type uses. Brain frames always carry `id`, `session` and `ts`.
- One `$defs` entry per payload, with `x-events` (the event names that use it),
  `x-direction` (`client-to-brain` or `brain-to-client`), `x-swift` (the
  Swift type) and `examples`.
- `x-media`, `x-modes` (`dry-run` is the default), `x-capabilities`,
  `x-client-errors` and `x-observed-via`: the enumerations clients share.
- `x-draw`: drawing on screen (shapes, ink, the answer card): the lines, options,
  limits and user controls. The macOS client implements it; Windows and Linux
  are marked TODO there and do not send the `draw` capability yet.

Unknown fields are rejected (`additionalProperties: false`), so a field added
on one side and not here fails the tests.

## Who checks it

| Implementation | Test |
|---|---|
| Python brain | `tests/test_protocol_spec.py`: the events the brain receives and emits match the spec, emitted keyword fields are known, every frame of a fake dry-run session validates, the media header and modes match |
| Swift client | `tests/test_protocol_spec.py` reads `Protocol.swift` (events, fields, JSON types, what may be null); `ProtocolSpecTests.swift` decodes every example into the Swift types |
| Rust clients | `clients/core/tests/spec.rs`: events, media header, modes, client payload keys, brain examples parse |
| Rust brain | `clients/protocol/tests/spec.rs`: every client example decodes for each of its events, every payload accepts all of its schema's properties and rejects unknown ones |

`make test-protocol` runs all four.

## Changing the protocol

1. Edit the schema first, with an example for any new payload.
2. Update the brain, the Swift client and `clients/protocol/src/` (`lib.rs`
   for the clients, `brain.rs` for what the brain receives).
3. `make test-protocol`. A new optional field keeps v1; removing or renaming a
   field, or changing what a field means, needs v2 at a new path.

## Rules every client keeps

- Dry-run is the default mode: plan every event, post nothing.
- Guide mode never acts: the client itself refuses every input-posting line
  (click, press, type, element lines) in a guide session, whatever the brain sends.
- `session.create.platform` (`macos`, `windows`, `linux`; absent: the brain
  assumes its own OS) tells the brain which keyboard to plan for: ctrl
  shortcuts on Windows and Linux, where `cmd` is the Windows or Super key.
- Full-screen capture is the default; Private mode binds to one app instance
  (pid plus start time) and fails closed (no window, no frame; a foreign frame
  or a reused pid stops capture for good).
- Accessibility reads only the bound target. Secure text fields and everything
  under them are never read or listed. Another app's name never goes to the
  brain (`client.state.frontmost_app` is the target's name or null).
- Never-touch apps (macOS client only; the Windows and Linux clients have no
  such list yet): the user lists apps by bundle id in Settings. Their windows
  are left out of every frame, Private mode refuses to share one, their
  elements are never read or sent, and every acting line aimed at one, or
  sent while one is in front, is refused with `never_touch: <reason>`. The
  brain tells the planner not to try that app again and never passes on the
  app's name.
- Esc twice stops everything (`computer.input.nack` with scope `escape`). A client
  that draws clears its drawings on one Esc and says so (`draw.event` cleared).
- Drawings never post input and are never drawn over a password field.
- A client without UI denies every `confirm.request`.
- The brain listens on loopback only unless the user opts into a remote brain.

## Talking to a running task

Push to talk and `input.text.append` stay open while a task runs. The brain
sorts what it hears with fixed rules, no model call (`src/freefall/steer.py`):

- A stop word stops, as when nothing runs.
- Exactly a short yes or no (yes, go ahead, do it; no, do not) answers the
  approval that was open when the user began: for push to talk, when its
  first audio arrived; for text, when it arrived. An approval that opened
  after that, or one shown for under 0.5 s, is never answered by it. Only
  filler ("maybe", "yes no") leaves the approval open.
- Words with a meaning of their own are never a correction. "Save that as
  <name>" saves the last task as a routine while it is offered (only when no
  task runs, as a task started since ends the offer). A saved routine ("run
  <name>", "do my <name>"), a coding agent request ("ask Claude Code to ...")
  and an instant command ("scroll down", "switch to Notes") join the task list
  and run after the task, as they would on their own: the routine replays and
  the instant command runs with no model.
- A request that starts with also, and then, after that, `next,` or when you
  are done joins the task list (`task.updated` state `queued`) and runs after
  the task, sorted like a new request (so "and then do my Monday report"
  replays the routine). A stop drops it.
- Anything else corrects the running task. Lines of the old plan that have
  not run never run (an approval one waits for closes unanswered), lines that
  ran stay done, and the planner plans again from the newest frame.

The brain says it heard with `computer.label.updated` `detail` ("Changing
course", "Will do that next", "Say yes or no"). A client keeps the user's
talk keys and typing in its own window from counting as taking over.

## Saved routines

A client that owns local routines advertises `routines` in `session.create`.
Wait for `session.created.routines == true` before sending `routines.set`.
That message replaces the named plans in this session only. An empty list
clears them. Registration never starts a task or reads another client's files.

In Private mode, the last `task.updated` for a successful, user-started
planner task can include a `routine` candidate. Offer it for review before
saving. A done status alone is insufficient. Each step names a role and
label, or explicitly returns control to the planner. A search step references
a one-based word in the original request. No element numbers, coordinates,
field values or raw typing commands belong in a routine. A single left click
can become a press on the named element under it. For other gestures the
element, when known, is only a hint for the planner.

Right after that task, the user can say or type `save that as <name>`. The
brain then sends that task's `task.updated` again with the same `routine` and
`save_as: "<name>"`, and starts no task for those words. The client saves the
plan under that name in its own file and sends `routines.set` again. Without
a candidate from the task just before (none, another task started since, or
more than five minutes passed), the words are an ordinary request. Only a
client that advertised `routines` gets `save_as`.

The user can type or say `run <name>`, `do <name>` or `do my <name>` in the
same target app. An explicit Run
button sets `input.text.append.routine_only` to reject a missing routine
instead of treating the stale name as a new request. A unique,
enabled target in the current table goes through normal safety checks,
confirmation and client acknowledgment. An unresolved step passes the
original request and progress to the configured planner. A denial, a stop
or an uncertain acknowledgment ends the run. Guide never acts. Clients
without this capability keep the ordinary task flow.

## Task cost

The `task.updated` that ends a task which called a model can carry two
optional fields. `cost` (`TaskCost`) is what the task's planner turns cost:
`usd`, `local` and the token counts by kind. `today` (`DayCost`) is today's
running total, this task included: `usd`, `tasks` and `unpriced_tokens`.
It is sent once, so a later update of the same task never turns a
client's total back.

`usd` is null for a model with no known price. Show its token counts, never
a guessed amount. A model that runs on this computer has `local: true` and
costs $0. Prices come from `src/freefall/prices.json`, the same table that
`scripts/scorecard.py` uses. The safety checker, the done check and speech
are not counted. The brain keeps the daily totals in `data_dir/spend.json`:
amounts and token counts only. Clients that ignore both fields lose nothing.
