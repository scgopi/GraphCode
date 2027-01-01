# Nod protocol, version 1

Source of truth: `GraphcodeKit/Sources/Domain/NodProtocol.swift`. Change both together.

Each event and command is one JSON object on one line. A `type` field names it, and the
payload's fields sit beside `type` rather than nested. Dates are ISO-8601 UTC. Unknown
fields are ignored. Unknown event types decode as `unknown` and are skipped by readers, so
adding an event never breaks an older app. Bump `v` only for a change an old reader would
misread.

## Launch

graphcode starts `graphcode-nod` inside the node's zmx session:

```
graphcode-nod --node <uuid> [--cwd <dir>] --engine claude|copilot|codex|opencode|antigravity --loop-type main|goal|timed|turn|composite
              [--model <id>] [--instead-of <id>] [--goal-file <path>] [--inherit <path>] [--unattended]
              [--briefing <path>] [--prompt <text>] [--resume <conversation-id>]
```

- `NOD_STATE` (`NodProtocol.stateDirectoryVariable`) is always set, to
  `<support-dir>/nod/<node-uuid>`. Use it rather than computing `~/.graphcode/...`: a
  workspace can move its support directory. Create it if missing.
- `NOD_NODE_ID` is always set, and `NOD_PROJECT_PATH` is set for a node in a project, for
  the graphcode MCP server, which asks `graphcoded`'s socket about siblings and edges.
- `--unattended` marks a loop nobody watches: timed loops, and composite children. A
  permission it would have to ask about fails the run (`permissionUnavailable`).
- `--inherit <path>` hands a fresh composite child or fork the brief it starts from. It is
  never passed on `--resume`.
- `--instead-of <id>` names the model picked for this loop when `--model` is another one,
  because the pick cannot be used any more. A fresh start says so in the chat.
- `NOD_CONTEXT` (`short` or `long`) is the context size a new chat starts with. It counts for
  the engine of `--engine` only, and never for a chat that is resumed. It is a variable, since a
  runtime that does not know a flag would not start with it. The runtime takes it out of its
  environment, so what the chat starts does not get it. `long` counts on a model whose long
  requests cost more only if `--model` names that model.
- `$NOD_STATE/engine`, when the app wrote one, is the engine the person chose for this chat
  only. It wins over `--engine`, and `--model` is then left out. `$NOD_STATE/engine-model`
  is the model chosen with it, `engine-level` the level and `engine-context` the size. Without them, a chat that was started before stays on the
  `engine` and `model` of its `conversation.json`, whatever `--engine` and `--model` say by then.
- In `settings.json`, `nod.modelsByLoopType` holds the models of `nod.engine` under plain loop
  types, and those of every other engine as `copilot/goalBased`, `copilot/compositeChild` and
  `copilot/goalEvaluator`. Releases up to 0.1.94-beta2 write such keys back untouched.
- `codex`, `opencode` and `antigravity` run a program the person installed and signed in to. Each needs its
  own switch, `<support-dir>/nod/<engine>.on`, a version that is neither older nor newer than
  the tested range or is named in `<support-dir>/nod/tested-versions.json` (the app's copy of
  `graphcode.app/nod-versions.json`), and a person present. Without one of these the chat starts, sends nothing, and
  every message answers with `engineUnavailable` (or `signInExpired`) until it is put right.
  The words of a message that was not sent go out with the next one.
- Codex runs in `<support-dir>/nod/codex`, a home of Nod's own without the person's rules,
  hooks, plugins, MCP servers and memories: a rule of theirs can let a command run without
  a question. For development only, `auth.json` and its locks there are links into the
  person's own Codex folder. Nod's own sign-in takes their place before Codex is turned on.
  Nod sends nothing unless Codex confirms that it asks about everything (`untrusted`, a
  person as reviewer, a read-only sandbox) and reports no settings but Nod's.
- Antigravity works only in a chat the person is present in: `--loop-type main`, and no `-p`. When it is the default, titles come from the engine chosen before it (`loopEngineID` in the settings).
  Its program, `agy`, runs in `<support-dir>/nod/antigravity`, a home of Nod's own without the
  person's settings, rules, plugins and chats, and with paid AI credits off. The sign-in stays
  in the keychain, where only `agy` reads it. Only its Gemini models are offered.
- Every tool of Antigravity waits at a hook of Nod's, which asks the one gate in
  `permissions.ts`. The hook refuses when Nod does not answer. Nod sends nothing unless its own
  agent, mode, settings and hook are in place, and looks again before each message. A step the
  hook has not seen ends the chat with the reason, and that chat does not go on. A command in
  another folder is asked about as `cd '<folder>' && …`, and a command with a field Nod does not
  know is refused. The commands it runs inherit the key of the hook's address: with it they can
  ask Nod, which then asks the person, and can say that a turn begins, but nothing more.
- Commands Antigravity keeps in the background end with the chat, also when `agy` crashes. One that
  detaches itself (`nohup`, `&`) goes on, as in a terminal.
- A call whose first word is `failed` with `invalid arguments:` does not end the chat, though the
  hook did not see it: here Nod relies on `agy` that such a call never ran.
- Antigravity starts the tool servers a project names in `.agents`, `.agent`, `_agents` or
  `_agent`, from the chat's folder up to the root of the repository, before anyone is asked. Nod
  does not start it in such a project. Servers from `.mcp.json` are not mounted either: the agent
  is told that they are not available.
- `graphcode-nod --engines` prints `{"engines":[{engine, isInstalled, isSignedIn, version?,
  fit?, problem?, models[]}]}` for these programs.
- `graphcode-nod --instructions` prints `{"instructions":[{source, path, isThere, problems[],
  others?}]}`: the person's instruction files in the order they are loaded, and what is wrong with
  one, for Settings. Which of them a chat loads is `instructions/<source>` in
  `nod.modelsByLoopType`, where `off` means not; `project` stands for the project's own. It counts from
  the next start of a chat. Claude is then told to read its prompt anew. A Codex conversation keeps
  its words, so when one of them was switched off the chat goes on in a new one, which is told
  what was said.
- `graphcode-nod --program` prints which Nod this is: a name made from its sources, the same for
  the Mac and Linux builds of one release. When a newer one has taken its
  place on the disk, a chat goes over to it between two turns, in the same process.
- `--check`, with the arguments of a chat, starts nothing. It prints the same name once the program runs and
  takes these arguments. A chat asks this of the newer one before it goes over.
- `--goal-file` is `$NOD_STATE/goal.md`, the goal's condition as plain text, rewritten on
  every launch.
- `--resume` is the `conversationID` of an earlier `sessionStarted`. graphcode banks it
  from the event log while the session is live, so a reboot or restart resumes.
- The binary is `Contents/Helpers/nod/graphcode-nod` in the app bundle for the app's own
  panes. `graphcoded` runs `<support-dir>/bin/nod/graphcode-nod`: the app copies the whole
  `Helpers/nod` directory there when it installs its helpers. `GRAPHCODE_NOD_PATH`
  overrides both for development.
- A plain line on the PTY is a queued `send`. graphcode falls back to typing when
  `control.sock` is not there yet, so read stdin from the first moment.

## Events — `events.jsonl`

Every line carries `v`, `seq` (strictly increasing from 1) and `at`.

| type | fields | notes |
|---|---|---|
| `sessionStarted` | `engine` (`claude` `copilot` `codex` `opencode` `antigravity`), `model`, `conversationID`, `resumed`, `sameRun?`, `program?`, `renews?`, `instructions?` (`path`, `problem?`, `isUnused?`) | first line of every run. `program` is what `graphcode-nod --program` prints: chats of releases up to 0.1.94-beta5 have none. With `renews` this Nod lets the installed one take over its own process between two turns; graphcoded ends and restarts an earlier one while it is idle, and the app does before a message. With `sameRun` the process goes on, with another conversation (`startFresh`, `editMessage`) or another Nod, and what was always allowed still holds. `instructions` are the person's own files that go along with this chat, from their home folder (`AGENTS.md` of GraphCode's folder, `~/.claude/CLAUDE.md` with its imports, `~/.copilot/copilot-instructions.md`, and in chats of Codex and Antigravity `~/.codex/AGENTS.md` or `~/.gemini/GEMINI.md`); the app does not show them. One with a `problem` is not all used, or not at all (`isUnused`). A chat of Claude or Codex goes on with those it began with, and a copy of one names none |
| `turnStarted` | `turn`, `origin` (`user` `queue` `steer` `handoff` `mail` `timer` `goalCheck`), `messageID?` | `messageID` is the first `userMessage` it answers; absent up to 0.1.94-beta5 and when Nod itself began the turn |
| `userMessage` | `id`, `text`, `delivery` (`queue`/`steer`), `attachments[]`, `fromNodeID?` | echoed when the runtime accepts it. One with `steer` outside a turn was sent and goes along with the next |
| `assistantText` | `turn`, `messageID`, `delta`, `final` | deltas with one `messageID` concatenate |
| `toolCall` | `turn`, `callID`, `tool`, `title`, `purpose?`, `command?` | `title` is the card's one line. `purpose`: what the agent says a command is for, one line of at most 120 characters. It is a claim: a permission always shows the command. `command`: the whole command, where `title` is not all of it |
| `toolResult` | `callID`, `status` (`running` `ok` `error`), `summary`, `output?`, `durationMs?` | |
| `hunkStaged` | `turn`, `hunkID`, `file`, `header`, `diff`, `added`, `removed`, `autoAccepted` | written to disk only on accept |
| `hunkResolved` | `hunkID`, `decision` (`accept` `reject` `comment`), `note?` | |
| `permissionAsked` | `askID`, `kind` (`shell` `network` `editOutsideWorktree` `messageLoop` `mcpTool`), `subject`, `reason`, `answerableFromCard` | the loop is in Needs you until resolved, or until the next `sessionStarted` |
| `permissionResolved` | `askID`, `decision` (`allowOnce` `alwaysAllow` `deny`), `inChat?` | `inChat`: the person picked nothing on the card and sent a message instead. Then `decision` is always `deny` |
| `permissionForgotten` | `kind`, `subject` | an `alwaysAllow` for this was taken back |
| `permissionDecided` | `kind`, `subject`, `decision` (`allow` `deny`), `reason` | auto mode answered instead of a human; nothing waits on it. For `messageLoop`, `subject` names who it was sent to |
| `goalCheck` | `turn`, `evaluatorModel`, `clauses[{text, met, evidence?}]`, `met` | run each time Nod tries to stop |
| `turnEnded` | `turn`, `filesChanged`, `added`, `removed`, `summary?`, `stopped?`, `cut?`, `goesOn?`, `mark?`, `endMark?` | `stopped` is true when a `stop` command ended the turn. `goesOn` names commands in the background that still run after it. With `cut` nobody stopped it: the runtime was ended in the middle of it. One that is killed writes no `turnEnded` at all. `mark` is where the engine can go back to just before the turn, `endMark` just after it; without a `mark` the turn's message cannot be sent again |
| `usage` | `inputTokens`, `outputTokens`, `costUSD?`, `premiumRequests?`, `contextUsed` (0…1), `contextNeeds?`, `planLeft?` | running totals for the run, so the newest one is the answer. `contextNeeds` is the smallest context, in tokens, that this chat still fits in as it is; it comes only from a provider whose person can pick a size. `planLeft` is a list of `{window: "fiveHours"\|"week", left (0…1), resetsAt?}`: what is left of the plan the person signed in with |
| `planProposed` | `planID`, `title`, `steps[{id, text, files[], size?, editedByHuman, doneCheck}]`, `version?`, `changes[]?` | the loop is in Needs you until `planResolved` or the next `turnStarted`. `version` and `changes` (what is different, one line each) are there from the second version on. `files` are repository-relative, so Run as Composite can group steps by area; `doneCheck` (absent = false) marks the step that verifies the others |
| `planResolved` | `planID`, `mode` (`here`/`composite`), `steps`, `loops?`, `nodeID?` | the answer to `runPlan`; `nodeID` is the composite that runs it |
| `thinking` | `turn`, `thinkingID`, `delta`, `final`, `durationMs?` | streamed like `assistantText`; the texts may be empty when the engine hides them. `durationMs` comes with `final` |
| `checklist` | `turn`, `listID`, `items[{id, text, status}]` (`open` `current` `done`) | the whole list on every change; the same `listID` replaces it in place. The calls behind it are not in `toolCall` |
| `helper` | `turn`, `helperID`, `title`, `line?`, `status` (`running` `done` `failed` `stopped`), `durationMs?` | one agent the turn started and waits for; repeated when its line or status changes |
| `helperText` | `helperID`, `text` | what a helper wrote |
| `questionAsked` | `turn`, `askID`, `questions[{id, text, multiple, options[{label, detail?}]}]` | Needs you until resolved |
| `questionResolved` | `askID`, `answers[{questionID, choices[]}]`, `stopped?`, `inChat?`, `turn?`, `unasked[]?` | `inChat`: a message the person sent is the answer, the same words for every question. no answers: left to Nod, unless `stopped`. `unasked` holds the questions, as in `questionAsked`, when an `--unattended` loop had nobody to ask: no `questionAsked` came before it, and the agent decided |
| `conflictAsked` | `turn`, `askID`, `file`, `other` (`main` `side` `loop`), `otherLines?`, `ownLines?` (`{first, last}`) | another chat in the same folder is changing this file in a running turn. Needs you until resolved |
| `conflictResolved` | `askID`, `decision` (`wait` `change` `cancel`), `inChat?` | `inChat`: the person sent a message instead. Then `decision` is always `cancel` |
| `queueChanged` | `items[{id, text, attachments[], held}]`, `forPerson[]?`, `waitsBecause?`, `waitsUntil?` | `items` is the queue, in order: what was put there with `send {queue}`. `forPerson` is what was sent and that no turn has got yet, in the order in which it was sent; it goes before the queue, all in one turn, and is said right before that turn's `turnStarted`. `waitsBecause` says why messages of other loops start no turn themselves: `waitsForAnswer`, `failed` or `usedUp`, with `waitsUntil` when it is known when the plan is back. Up to 0.1.94-beta7 also `stopped`. `id` is the `userMessage`'s |
| `options` | `model?` (what the chat runs on now), `pickedModel?` (what somebody picked, or `default` while the provider picks), `answeringModel?` (what answered last, as the provider names it; missing from a pick until its first answer, and never a helper's), `mode` (`work`/`plan`), `level?` (`low` `medium` `high` `xhigh` `max`: what it thinks on now), `levels[]?`, `pickedLevel?`, `contextSizes[]?`, `pickedContext?` (`short`/`long`), `longCostsMore?`, `effort?`, `efforts[]`, `commands[]` | at the start and on every change. `levels` is missing or empty when the model has none. `pickedLevel` is what somebody picked, also when this model does not offer it. `effort` and `efforts` say the same for apps up to 0.1.94-beta4, which know only the first three levels. `contextSizes` is what the model holds in tokens, when the provider says so: two are Short and Long. `pickedContext` is missing while the chat has the usual size: Long on Claude, Short on Copilot and on a model with `longCostsMore`. `commands` lists the newer commands this runtime takes: offer nothing that is not in it |
| `mailDraft` | `draftID`, `toNodeID`, `inReplyTo?`, `text` | only with `draftForMe`; sent on `sendDraft`, once |
| `mailSent` | `messageID`, `toNodeID`, `to?`, `inReplyTo?`, `text`, `isUnconfirmed?` | a message to another loop went out. With `isUnconfirmed` no answer came, so it may not have arrived; it is not sent again. `messageID` is the `draftID` when it was a draft; `to` is the loop's title |
| `compacted` | `fromTurn`, `throughTurn`, `isAsked`? | the model works from a summary of these turns. Nothing is shown of it, except a short answer when the person typed `/compact` (`isAsked`) |
| `rewound` | `fromTurn`, `throughTurn` | the conversation went back to before `fromTurn`; the message that takes its place follows as the next turn, with a new number |
| `activity` | `line` | the canvas card's live line |
| `toolServers` | `servers[{id, name?, host?, from?, state, pageHost?, isLineOnly?, isPutAway?, didHangLastTime?}]` | the whole list on every change, and empty again after a `sessionStarted`. `state`: `needsSignIn`, `pageComing` (Copilot is asked where the sign-in page is), `pageReady` (it is known, not opened), `pageOpen`, `didNotFinish`, `signedIn` (said once), `didNotStart` (it was given up in this session), `starting` (again, on a click), `started` (said once). `from`: `settings` (the person's own), `project`, `plugin`, `unknown`. `name` is missing when it is no plain word. `isLineOnly`: nobody can sign in to it, or start it again, from this chat. `isPutAway`: the person put it away in this chat, so it is only a line with a way back. `didHangLastTime`, with `didNotStart`: Nod did not start it, because the last time it had not answered after 60 seconds; `start` does. It is no failure, and nothing waits for the person. The page's address is in no event |
| `failure` | `kind` (`signInExpired` `contextFull` `spendCap` `permissionUnavailable` `engineError` `engineUnavailable`), `message`, `usedUp?` (nothing is left of the person's plan), `until?` | shown as a banner above the composer; every kind but `contextFull` puts the loop in Needs you until the next `turnStarted` |

## Commands — `control.sock`

One command per line, and one line back for each: `{"ok":true}`, or `{"ok":false,"error":…}`. What may
take longer (`checkGoal`, `editMessage`, `sendDraft`, `setModel`, `setEffort`, `stop`, `stopHelpers`,
`stopCommand`) has blanks before its answer, one a second, for 30 seconds at most and for 125 with
`checkGoal`. Who waits for an answer gives up when nothing at all comes, not when the answer does not.

A command may carry a `commandID`. One that comes again under the same id, as its answer was lost, is not
carried out again and gets the answer of the first. For what begins a turn (`send`, `runPlan`,
`editMessage`) that holds after a restart too: the id is saved with the message. A runtime that does this
names `commandID` in `options.commands`; to an earlier one nothing is sent again that it may have got.

| type | fields |
|---|---|
| `send` | `text`, `delivery`, `attachments[]`, `openCards?`. `steer` sends it: into the running turn at its next step, else as soon as a turn can begin. `queue` makes a row that gets a turn of its own. A message of another loop is always sent, and one that begins with a command, such as `/review`, always queued; a file path is no command. While a card is open, what the person sends with `steer` closes it: it answers a question, and a step that waits for a yes is not done, whatever the message says. To an open plan it says what should change; only `runPlan` begins it. `openCards` are the `askID`s that were on screen: any other card stays open, and the message is an ordinary one to it. Without it every card counts as seen. The queue, other loops and timers close nothing |
| `stop` | ends the turn at work, or the one that is about to begin. What was sent and not taken goes out at once, then the queue. The goal is not checked again before a message comes |
| `resolveHunk` | `hunkID`, `decision`, `note?` |
| `resolvePermission` | `askID`, `decision` |
| `signInServer` | `id`, `step` (`begin` `open` `putAway` `start`). `begin` opens the page of a server from the person's settings; for any other, also a plugin's, it only finds out where the page is, and `open` opens it. `open` also opens it again. `putAway` makes a line of it for this chat, until `begin`. `start` tries one again that `didNotStart` |
| `forgetPermission` | `kind`, `subject`; takes back an `alwaysAllow` that this process still remembers. The list of allowed commands is the app's to change, before it sends this |
| `runPlan` | `planID`, `steps[]`, `mode` (`here`/`composite`), `loops?`, `nodeID?`. `here` starts the work and leaves plan mode; `composite` only records that the loops were made |
| `fork` | `messageID` |
| `sendDraft` | `draftID`, `text` |
| `compact` | shortens the chat now, or after the turn at work. Answered at once; `compacted` says that it is done, a `failure` that it could not be. What is sent meanwhile begins its turn, and reaches the agent afterwards |
| `setModel` | `model` |
| `markGoalDone` | `goal?`, `by?` (`person` `loop` `predicate`); when `goal` is present, ignored if it does not match the current goal; ignored if the goal is already met |
| `setGoal` | `goal`; replaces the loop's goal and switches goal checking back on |
| `checkGoal` | judges the goal now; an error while a turn runs |
| `answerQuestion` | `askID`, `answers[]`; none leaves it to Nod |
| `resolveConflict` | `askID`, `decision` |
| `stopHelpers` | ends the helpers, not the turn |
| `setMode` | `mode`; applies from the next step |
| `setEffort` | `effort`, any level of `options.levels`; applies from the next step |
| `setContext` | `context`, `short` or `long`; applies from the next message. A chat that is too long for it has its older messages summed up first, as for `setModel` with a model that holds less. When that fails the chat goes on as it was and a `failure` says so. Only in `options.commands` when the provider offers a choice |
| `holdQueued` | `id`; the message keeps its place and does not start |
| `editQueued` | `id`, `text`, `attachments[]`; also ends the hold |
| `removeQueued` | `id` |
| `sendQueuedNow` | `id`; it joins the running turn as a `steer` |
| `editMessage` | `turn`, `text`, `attachments[]`; the conversation goes back to before that turn, then this is sent. Refused while a turn runs, and for a turn without a `mark` or before a `compacted` |
| `undoEdits` | `turn`; puts back what the newest turn wrote, once it was stopped. Nothing is written when one of its files has changed since |
| `stopCommand` | `callID`; ends that command and not the turn. Refused while other steps run beside it |
| `startFresh` | the agent writes a summary, then an empty conversation that is told it replaces this one (`sessionStarted`, `compacted`). Answered at once; a `failure` says that the chat stays as it was |
| `renew` | between two turns: look for an installed Nod to go on with, whatever the file looked like before. Answered at once. When it takes over, `sessionStarted` follows with its `program` |

`setModel`, `setEffort`, `setContext` and `setMode` are kept in `conversation.json` and used again on `--resume`.
It also keeps `beginning`, where the engine stood when it opened the conversation. Claude Code has
no conversation before its first message: when it says so, and the log shows the conversation from
its beginning and no answer in it, the runtime opens it once more the way it began and sends the
message again. Otherwise, also when the log was lost or cut, it reports a `failure`.
`isModelOpen` there means that nobody named a model: `model` is then what the provider picked, and is not
sent again.

## After a restart

`conversation.json` also keeps, under `waiting`, the queue, the steers nobody took yet and the turn
at work. It is saved before a command is answered and before a record says so, and a message leaves
the queue in the same write that names it as the turn at work. A new loop's first messages (`--prompt`,
the goal, the brief) are saved before `sessionStarted`, as a resume does not bring them again.
On `--resume`:

- What waited is in the queue as it was, held messages too. `queueChanged` says so.
- A turn that was named but never got its `turnStarted` never reached the engine. Its message is sent.
- A turn that was cut is carried on: one turn of origin `steer`, ahead of the queue, repeats all that was
  asked in it and tells the agent to look at what is done first. Permissions, the mode and the spending cap
  hold as always, and the cap counts what the run had spent before the restart.
- That happens once. When the turn that carries on is cut too, the chat waits for the person, and the
  queue waits with it. What the person sends then starts it, and goes along with what was sent before.
- With `--unattended` nobody would come, so there the queue goes on after the second cut.
- A turn that was stopped, failed or ended is left alone. So is one of a conversation that another
  engine cannot resume, and one of a side chat: the app ends side chats whenever it quits, and the
  person opens them again to ask something. Both wait for the person.
- A goal is checked when the turn that carries on ends, as after every turn. Only a goal that was
  being judged at the restart is judged again at once, and then no turn is carried on.
- On an engine that needs the person (Antigravity) nothing is carried on. A turn that was cut waits for
  the person's next message, and its mail is told again with it, attachments as well. Otherwise mail that waits starts one turn, unless
  `waitsBecause` says why not. That is kept as well, and so is a plan that waits for approval.
- Open questions and permission requests are gone. The agent asks again if it still needs an answer.

The runtime answers each command line with `{"ok":true}` or `{"ok":false,"error":"…"}`.

## Inherited briefs — `--inherit <path>`

A composite child made from a plan, and a fork, start from another loop's conversation. The
app writes a `NodBrief` to `<support-dir>/nod/briefs/<uuid>.json` before creating the loop
and records the path in `LoopNode.lineage.briefPath`. The launcher passes
`--inherit <path>` on a fresh start only, never with `--resume`. The runtime sends the
brief as turn 1 with origin `handoff`.

| field | notes |
|---|---|
| `v` | protocol version |
| `kind` | `compositeChild` or `fork` |
| `fromNodeID` | the loop it came from |
| `text` | the brief itself |
| `attachments[]` | `NodAttachment`s, usually the source's `loopTranscript` |
| `context?` | `{engine, size}`: the size (`short`/`long`) of the chat it comes from. It counts only on the same engine, and `long` never on a model whose long requests cost more |
| `fork?` | `{conversationID?, messageID, mark?, effort?, level?, history?}`: start as a copy of the source's engine conversation. `mark` is the one of the turn after `messageID`, and the copy ends before that turn; without it the whole conversation is copied. `level` is the source's, and `effort` the same for a runtime that knows three levels. `history` is what was said, sent instead of a copy when the fork runs on another engine |

### Side chats: `--side-chat <path>`

A side chat runs beside a loop's main chat, in the same folder, as a child process of the
app. It gets the loop's `--node`, but its own `$NOD_STATE`. The brief has `kind: sideChat`,
and nothing is sent from it: `fork.conversationID` is the main conversation to copy, and
`text` is what was said in it, which goes into the system prompt on an engine that cannot
copy. A copy made by Claude or Codex keeps the main chat's system prompt, so there the runtime
puts the words that make it a side chat in front of its first message, for the engine only.
The app passes the flag on every start, also with `--resume`. Standard input carries
no messages; when it closes, the runtime ends.

## Two chats, one file

A turn claims each file it changes, in `edits/` beside the state directories, until the turn
ends. A chat of the same folder that wants a claimed file stops before staging and asks
(`conflictAsked`). Nobody is asked in an `--unattended` loop, or in Auto when another loop has
the file: the chat waits up to two minutes, then the edit is refused and the agent is told to
try later, since two loops can each hold what the other wants. A claim of a process that is
gone counts for nothing.

## The graphcode MCP server

`src/mcp/` is the built-in server Nod always mounts (`serverName` = `graphcode`).
`createGraphcodeTools(ctx)` returns engine-neutral tool definitions for the runtime to
adapt. It reads and writes through graphcoded's socket (`$GRAPHCODE_SOCKET`, else
`$GRAPHCODE_SUPPORT_DIR/graphcoded.sock`), the same RPC the CLI speaks. It never reads
graph files. `ctx.projectPath` comes from `$NOD_PROJECT_PATH`.

| tool | does |
|---|---|
| `siblings` | other loops at this loop's level: type, state, brief, live line, relation (`from` `to` `beside` `none`) |
| `edges` | edges touching this loop, or all of them |
| `handoff_briefs` | upstream sources: what each was handed, its result, what the edge carries |
| `mailroom`, `mailroom_read` | the board, read-only; the read cursor never moves |
| `propose_plan` | shows the human a plan to edit and approve; not mounted with `--unattended` |
| `ask` | message a loop, optionally `inReplyTo` a message id |
| `handoff` | send `Handoff: <brief>` downstream, or to a named loop |

`ask` and `handoff` follow `NodSettings.messagesOtherLoops`, read on every call.
`send`, the default, sends `messageNode` as this loop and logs `mailSent`, in every mode. `draftForMe` emits `mailDraft` and sends nothing.
`never` refuses.
`sendDraft` sends the text as the human edited it to the loop the logged `mailDraft` names. A draft with a `mailSent` in the log is not sent again.
Without `$NOD_PROJECT_PATH` the server stays mounted and its tools say the graph is out of reach.

### Mounting

| | Claude engine | Copilot engine |
|---|---|---|
| graphcode | in-process SDK MCP server `graphcode` (`mcp__graphcode__<tool>`) | custom tools `graphcode_<tool>` |
| `.mcp.json` | `mcpServers`, with `strictMcpConfig: true` | `mcpServers` (config discovery stays off) |
| gate | PreToolUse forces every `mcp__` call to `canUseTool` | `mcp` and `custom-tool` permission requests |

`.mcp.json` is read walking up from the loop's working directory, the nearer file winning a
name, with `${VAR}` and `${VAR:-default}` expanded. Names in `NodSettings.disabledMCPServers`
are skipped, and an entry called `graphcode` is ignored. A project server's tool asks as
`mcpTool` with subject `<server>/<tool>`.

`classifyInbound(line, graph, nodeID)` maps a typed `[graphcode] <Sender>: …` line to the
sending loop, so a drafted reply goes to the right place.

## Example

```json
{"v":1,"seq":1,"at":"2026-10-01T20:00:00Z","type":"sessionStarted","engine":"claude","model":"sonnet","conversationID":"8c1…","resumed":false}
{"v":1,"seq":2,"at":"2026-10-01T20:00:01Z","type":"turnStarted","turn":1,"origin":"user"}
{"v":1,"seq":3,"at":"2026-10-01T20:00:04Z","type":"toolCall","turn":1,"callID":"c1","tool":"Grep","title":"Search \"UsageGate\""}
{"v":1,"seq":4,"at":"2026-10-01T20:00:04Z","type":"toolResult","callID":"c1","status":"ok","summary":"6 hits in 4 files","durationMs":400}
```
