# Changelog

What changed in each BonitoAgents release. The guides are at
[agents.bonito.sh](https://agents.bonito.sh), and
[A Day with BonitoAgents](https://agents.bonito.sh/stable/story.html) shows how the
pieces fit together.

## Unreleased

### Added

- Agents can search and read what chats said and did with `bt_history`:
  full-text search over every message, tool call and compaction summary, the
  messages around a hit, verbatim, and read-only SQL over the same chats. A chat
  reads its own history, including what came before a compaction. With **Search
  other chats** in its ⋯ menu it also reads your other chats, and those marked
  **Private history** stay out.
- Rules for agents at two levels: your own for all your chats (Settings → All
  my chats), and a project folder's for every chat in a folder of that name on
  any worker (the chat's ⋯ → Rules). A server's `AGENTS.md` joins the rules of
  each of its users once. A package's own rules stay in its `AGENTS.md` or
  `CLAUDE.md`: the agent is told that the project's packages are in `dev/`, and
  reads them there. ⋯ → Rules also shows exactly what the
  chat's agent is told. When you state a rule, the agent can propose it with
  `bt_rules`; it is kept only when you accept it on the card.
- A question with explained choices shows the explanations, and each question of a
  longer form has its own field for an answer of your own right below it. Those
  fields all stood at the bottom of the card. Enter goes on to the next open
  question and sends the answers after the last.
- **Fork chat** in a chat's ⋯ menu: a new chat in the same folder with a copy of
  the whole history and the same agent settings, whose agent starts with an empty
  context and looks things up in the history when it needs them.
- The **Breaks** app plans your day: work hours, lunch, and breaks after so many
  minutes of work, on a timeline or by telling its chat. During a break every
  BonitoAgents window is blocked by a cat on your keyboard, while your agents go
  on working. Pet it five times to skip the break, or give it three fish for five
  more minutes. A screensaver can take over once the mouse rests.
- An app can put something over every window with `app_overlay`.
- The dashboard is yours to arrange. It has a card of widgets you drag into place:
  recent chats, apps, to-dos, today's breaks. The workers and **New project** are
  one strip above it; everything else about workers moved to Settings → Workers.
- **Pin** an app for good: on the dashboard, in the sidebar or next to a chat,
  from the card of a `bt_share` link or from the file view. A pinned app goes on
  after you close the browser, and starts again when its worker comes back. In the
  sidebar it is a row like a chat's, with the same ✕.
- An app can offer widgets (`app_widgets`, `app_widget`).
- Folders have a file explorer, with thumbnails, previews, search and file
  operations ([BonitoFiles](https://github.com/SimonDanisch/BonitoFiles.jl)). An
  agent shows one in the chat with `bt_show`; the ▦ button in the file tree and a
  click on a folder's path open one as a tab, and it can be pinned like an app.
  Workers install it by themselves.
- The sidebar has a search box: it finds chats by title (or folder), the open
  ones first, then every other one, the most recently used first: closed chats,
  chats never used, and the sessions the workers' scans found. A result opens
  from there, without going through the dashboard. It finds the same after a
  server restart.
- A found session opened as a chat (from the search or the dashboard's Resume)
  keeps its title, its first prompt, instead of its folder's name.
- `bt_process`, `bt_sudo` and `bt_ssh` take `worker = "<name>"` to run on another
  worker of the fleet, with the chat's Remote julia switch. The job is in the
  chat's taskbar and the user can stop it. Later calls find it by its id alone. A
  sudo there asks for the password on a card that names that worker, and the
  password goes from the chat to that worker's sudo, never to the agent.
- A file too large to open ("Can't open slides.pptx — 77.1 MB is too large to
  open as text") can be downloaded from that message: it has a Download button.
- The review tab (⋯ → Review changes) reviews a branch, not only the uncommitted
  changes: pick it in the header, from the local branches (the checked-out one
  first) or the remote ones. It shows what the branch changed since it split
  from origin's default branch, like a pull request, also after it is committed
  and pushed; another base can be typed next to it. The checked-out branch
  includes the uncommitted work. Comments tell the agent which branch they are
  about, and when it is not checked out, that the line numbers are that
  branch's. The previous base field compared against the base's latest commit,
  so whatever the base gained since showed up as the branch reverting it. Needs
  the updated worker.

### Changed

- The To-do app's list is a tree: any to-do can have to-dos below it, with a
  priority and details, and a row can be edited with a click and dragged
  somewhere else. A chat's agent adds, changes and checks off to-dos only below
  its own entry, which sits below its project's; what chats had added to the
  flat list moves there. **Triage** collects what needs a decision, and its
  **Ask the agent** has the To-do chat's agent suggest priorities, merges and
  items to drop, for you to accept. Finished to-dos move to an archive after a
  week.
- A message typed while the agent works now goes in between by default: after
  the agent's current step, without stopping the turn ("Queue in between", the
  former "Queue after current message"). "Queue when done" is the other choice.
  "Interrupt + send" is gone: Stop, then send, does the same.
- On a phone or touch screen the taskbar can be hidden: its capsule counts the
  tasks ("3 tasks"), and a tap hides every row or shows them again. The browser
  remembers it.
- The server keeps every chat's history and the agents' rules in one database,
  `<state dir>/bonitoagents.sqlite`: the transcript, the tool calls' bodies, the
  raw agent traffic and the rules. They used to be files: each chat's `chat.md`,
  `tools/` and `acp.jsonl`, and the server's `AGENTS.md`. The first start of this
  version imports those once and leaves the files in place, so an older version
  still finds them. Deleting a chat deletes its history too.
- Claude chats compact near 600k tokens of context instead of Claude Code's
  default of 400k, on models with a 1M window.

### Fixed

- A chat that fails to open shows its error in its own pane. The error covered the
  dashboard and the window's other chats.
- A worker whose Julia was updated by juliaup while it ran could not install a
  new worker build: every try failed with "could not spawn …/zstd". It now
  restarts on the new Julia first.
- Precompiling BonitoAgentsApp from source ends again, and works in an
  environment with a plugin in it. The daily trim of the history left a 24 hour
  timer behind that precompilation waited for.
- A chat whose project develops many packages in `dev/` has its `bt_*` tools
  again. Its instructions, rule files included, went to the MCP server in one
  environment variable, and past Linux's 128 KiB for one variable the server did
  not start at all. The MCP server now asks the server for them.
- A new chat no longer starts with the `AGENTS.md` of every package in `dev/` in
  its context: up to 97k tokens before the first answer. The agent is told that
  the packages are in `dev/`, and reads there what it needs.
- *Restart session* keeps the agent's session in a chat that began on the running
  server or switched its provider there. The agent started empty instead, and
  was sent the chat's last 60 messages. Where it really starts anew (another
  provider), it is told to read the chat with `bt_history`.
- No information travels in environment variables between BonitoAgents' own
  processes any more. A chat's MCP server is launched with only its grant to
  the worker's relay, and asks the server for its instructions and dev mode; the
  server ties a job to the session whose channel asked for it. An eval host gets
  its worker in its command, a restarted worker its log and parent flags, and a
  `bt_process` job on Windows its command on its input instead of one variable
  (at most 32 KiB there). The eval workers and jobs a chat starts no longer
  inherit the chat's settings.
- A chat no longer replaces its transcript with the agent's own record when it
  resumes. Whenever the two did not line up (after a compaction, a restart, a
  reload of only the last 200 messages), the old version rebuilt the chat from
  the agent's record under a "History reloaded" note. That record was often much
  shorter, and the older messages disappeared from the chat.
  A chat now keeps its own record. Work done on a session outside BonitoAgents
  comes in with **Sync with outside work** in the chat's ⋯ menu, which only
  adds messages.
- A compaction shows as one collapsed line ("Earlier conversation summarized")
  instead of the whole summary, and the user message after it is a message of
  its own again: Claude reported the summary as user text, and the next prompt
  ran into it.
- A Claude chat was busy as soon as it was opened or its session restarted, when
  Claude Code connects Remote Control at startup (`remoteControlAtStartup` in
  its settings): Stop did not end it, only Force stop did. claude-agent-acp 0.113
  announces the connection in the chat, and to BonitoAgents that looked like the
  agent starting work of its own that never ended. BonitoAgents now takes the
  adapter's notices as notices: they still show in the chat, and the chat stays
  idle. The same held for its other notices, such as an MCP server that did not
  start or a background task the user stopped.
- Stop and Force kill on a `bt_process`, `bt_sudo` or `bt_ssh` job could leave
  its taskbar row at "interrupting" or "killing" for good, and jobs that had
  ended piled up as running. A worker found out that a job ended only through
  one background check, and when that stopped (a full disk did), no job there
  ended any more: 45 dead jobs held off its update for 16 hours, and a logged-in
  `bt_ssh` never became usable for `bt_sudo`. Now every look at a job (the
  taskbar, `bt_process` status and list, Stop, the update's count) first checks
  whether its process still runs, and Stop answers once the job has ended, so
  its row goes at once. The check starts again if it fails, and a full disk no
  longer fails a Stop. A job that ended by itself just before a Stop is no
  longer called killed.
- Workers keep reporting command exits when the job state cannot be saved and
  retry the save when storage is available. The taskbar reconciles jobs on
  reload and reconnect, and unavailable entries can be dismissed.
- A new server version reached a worker only once nothing ran there, which
  with one open chat or one job could be never. A server restart ends every
  agent on its workers anyway, so a worker now installs the new version as soon
  as it reconnects, before chats start agents there again. The server tells
  workers that predate this to install then too. Jobs still running there end
  with the restart.
- "Queue after current message" waited for the turn to end, with Claude and with
  Codex, and so did messages from other chats. The current releases of both
  adapters can take a message into a running turn, but advertise it in a way
  BonitoAgents does not accept, and the worker's patches that add the rest no
  longer applied: claude-agent-acp 0.113 moved its code (which also lost the
  thinking-progress estimate), and codex-acp 2.12 rewrote its steering. The
  worker patches both again. An adapter it cannot patch is now reported in the
  worker's log, and the queued message says right away that it waits for the
  turn to end.
- Stop while Claude was still writing a tool call (its card said pending) left
  the chat busy: the call's closing frame, sent after the reply had ended, counted
  as the start of the agent's own work, and nothing ended that. Every later Stop
  reached an agent with nothing to stop, and only Force stop got out. One Stop
  ends the turn now.
- A worker that came back while a project's folder was missing (a disk being
  moved, a share not mounted yet) had the server delete that chat. Only chats
  in the worker's scratch space (its temp folder) are forgotten when their folder
  is gone now; every other chat stays. The worker names its scratch space when it
  connects, so a worker that hasn't been updated yet has nothing forgotten.
- The sidebar's file tree said "empty" for good when its folder could not be
  listed (the worker was away or slow when the tree opened), and a search said
  "no matches" when the file index could not be loaded. Both say why now, with a
  Retry, and list again by themselves when the worker reconnects.
- An ordinary command whose output quoted Claude Code's "Command running in
  background … Output is being written to: …" was put in the taskbar as a running
  background task until the session ended. Only a result that begins with that
  sentence is a background launch.
- Resuming a chat sent the agent's whole replay of its session across the
  worker's connection, though the server already has the chat's history: on a
  slow uplink (3591 messages with images from a laptop) that held up everything
  else on that connection for over ten minutes, and the chat sat busy with no
  session. The worker now receives the replay from the agent and sends only its
  last 200 messages, which is all the server needs to pick up what happened
  elsewhere; a session that went on elsewhere for longer is loaded whole, once.
  The same for every agent. Workers that haven't been updated yet send it whole.
- The progress card headlined the oldest running job, which could be a dead one
  (its process gone without a final report), and squeezed the live job into an
  unlabelled line below, with one "Dismiss" for whichever was on top. Its top line
  is now the chat's progress as a whole (the mean of all running jobs, one
  job's own numbers when only one runs), and each job is a row with its own
  count, bar, status and ✕ to remove it, live jobs first.
- A job whose reporting connection dropped (a server or worker restart) showed
  "Disconnected" until its computation reported again, like a dead job. A
  running job now repeats its state every few seconds, so it reconnects by
  itself, and "Disconnected" means its process is gone.
- A request to a worker behind a busy connection (a chat's history replay over a
  slow uplink) failed after 5 s with "worker may be offline or stuck". It waits
  longer by the connection's measured round trip now, and says whether the
  worker is not connected, its connection is slow, or it is connected and did not
  answer.
- The progress card's Copy button showed on running and finished operations,
  not only on errors.

- In a chat's Julia session, logging a value that can't be shown (`@info "x" v`
  with a `show` that throws) no longer aborts the eval. The logger reports it, as
  the REPL does.
- Less code to compile, at precompile time and on first use: `lock(...) do`
  blocks are `@lock` blocks (no closure and no `lock` copy per call site), and
  string-keyed messages are built as `Dict{String,Any}` (an untyped literal with
  mixed values compiled five times as much).
- The precompile statements are captured fresh: `capture.sh` runs the e2e items
  without the shipped statements, and `generate.jl` no longer merges the old file
  in, so statements for code that no longer runs drop out. 295 of the 3619
  statements no longer applied; there are 3131 now, 7 of them stale.
- A server update needs less memory and time. The installer no longer
  precompiles everything into the installing user's depot, which the server
  never reads, so BonitoAgents compiles once instead of twice. That compile
  peaks at about 3.2 GB instead of 4.7 GB (one thread for the native code, an
  earlier GC), for about a minute more. A small server ran out of memory there.
- An eval shows its result with the methods it loaded or defined itself.
  `using WGLMakie; scatter(1:10)` in one call failed with "method too new to be
  called from this world context" instead of showing the plot, and a type defined
  with its `show` in the same call printed as `Foo()`. The same held for an
  error's message.
- A `bt_process` wait shows its job while it waits: the command, where it runs
  and its output, which updates as the job writes. The card used to say
  "(loading…)" until the wait returned, for up to an hour.
- A background command's ending is no longer sent to the agent again when its
  own `bt_process` wait or status call already returned it. That note came
  after the turn and started a new turn just to repeat it.
- An app's chat that was continued on another worker is found by its key
  (`app_chat(server, app, key)` takes the newest), so an app's links to it
  follow the move.
- Two new chats open in two tabs no longer close each other over and over. The
  cap on live agents now counts only chats whose agent still runs, and never
  closes an empty chat that a tab shows.
- After a Force stop, the next message's turn shows as working. The page used
  to show "Waiting for your next instruction" for that whole turn, while the
  agent worked and messages queued behind it waited.
- ESC in a field other than the composer (an editor in an app's pane, the
  sidebar's search, a chat's title) leaves the field. It used to stop the
  agent's turn and pause the chat's queue too.

## v0.2.2

### Fixed

- A chat is free again once Claude's reply is over, also while a background
  agent it started runs. Claude's adapter holds the prompt open until that agent
  ends, so the chat looked busy and messages queued "for when done" waited for
  the background agent, sometimes for an hour.
- A background agent that Claude runs again with SendMessage is back in the task
  bar until it ends, also one from before a server restart.

## v0.2.1

Build your own apps without leaving the chat. An agent writes the app package,
shows you its views live in the conversation, and loads it into your running
server once you approve.

### Added

- `bt_load_app` loads an app package into the running server, from the chat
  that wrote it, without a restart. Every load waits for an admin to approve it
  on a card in the chat, and the agent can't answer that card. Its tile then
  appears on the open dashboards, and chats started from then on get its tools.
  It works from the server's own machine: in the desktop app, and on any server
  that can write its Julia environment.
- The dashboard's Apps section follows the server's apps, so a new app's tile
  shows up without a reload.

### Changed

- The README and the documentation lead with building your own apps. The Apps
  guide, now **Build Your Own Apps**, starts with a prompt to paste into a chat.
- At startup the server runs only the apps of packages marked as plugins, not
  every app some loaded package registered.

### Fixed

- An app returned into the chat failed with a `MethodError` when it showed
  changing state, an Observable holding DOM. It renders now, so an agent
  building an app can show the app's views in the chat.
- A Windows bundle unpacked by hand starts: its launcher creates the app's data
  folder, which v0.2.0 left to the installer.
- The README's links into the documentation pointed at pages that don't exist.

## v0.2.0

v0.1.0 was a good chat for Claude Code on your own machines. This release turns
BonitoAgents into a self-hosted workspace for **any** coding agent, on **every**
machine you own, for a whole team, with everything the agents make rendered
live.

### Highlights

- **Bring any agent.** Codex and Kimi Code join Claude Code, OpenCode and MiMo.
  Switch a chat's agent in its header at any time: the next turn runs under the
  new agent, which gets the conversation so far. The BonitoAgents tools render
  as the same cards whichever agent calls them.
- **Every machine, one connection each.** Workers keep one resumable,
  multiplexed link to the server that survives sleep and network switches. From
  one chat, an agent can run Julia on another machine, move Julia values between
  machines and sync folders. **Continue on** opens a chat on another worker with
  the project's files and the agent's memory.
- **Teams and the open internet.** `install_server.sh` sets up a server with a
  passkey login (Authelia), behind a tunnel or with Caddy and Let's Encrypt.
  Admins invite people, put them in groups and share workers with groups.
- **Share with a link.** Reports, files and live apps open in any browser, with
  an optional password; Settings lists every link.
- **Everything it makes, in place.** A 3D viewer with textures, notebooks,
  tables, video that behaves on phones, markdown with its pictures, and code
  highlighting for 90 languages.
- **Server apps.** Apps are Julia packages with their own chat pane and tools
  for every agent; the bundled To-do app keeps one list for the whole server.
- **Review the agent's diff** line by line, ask about a change right away, or
  bundle notes into one instruction.

### Agents and providers

- Codex through the managed `codex-acp` adapter. **Discover** finds Codex
  sessions on a worker, and Codex chats resume after a restart.
- Kimi Code provider. Kimi, OpenCode and Codex tool calls are normalised, so
  `bt_julia_eval`, `bt_show` and the other tools look the same for every agent.
- Switching providers is transactional: the choice is kept once the new agent's
  session is up, otherwise the chat goes back to the previous agent and says why.
  The new agent receives the conversation so far.
- Managed adapters: workers install Node and the Claude Code and Codex adapters
  into a private prefix, at the versions the server declares, and update them
  while no chat runs. A Node mirror can be configured.
- Provider failures reported at the end of a turn (Codex's usage limit, for
  example) show as a **Provider error** notice in the provider's own words.
- **Yolo mode** leaves only on purpose: the agent says it is done, then confirms
  it. A failed, refused or repeating turn, or several turns without a tool, stop
  the loop and switch Yolo off. Losing the agent connection pauses the loop and
  keeps Yolo on, with the connection error shown in the chat.
- **Stop** spares background subagents, and the agent is told about tasks a
  stop interrupted. Pending cancellation is visible after reload too, with a
  **Force stop** action for an agent that does not respond. The next message
  reconnects without needing the chat's Restart action.
- Message queues are explicit: queue for when the agent is done, after the
  current message, or interrupt and send.
- Passwords for `sudo` and `ssh` are typed into the chat. `bt_sudo` runs a
  command as root, on the worker or, with `ssh`, on a server through a
  connection that `bt_ssh` opened. That connection's control socket also lets
  later ssh, scp and rsync calls log in without asking. Each question sudo or ssh asks shows as
  a card naming the command, and also appears after a reload. The answer goes
  from the card through the worker to sudo or ssh, never to the agent.

### Machines and workers

- WorkerLink: one resumable, multiplexed connection per worker. MCP traffic and
  eval bridges ride it through the worker's relay, so no extra ports or paths
  are needed.
- Run Julia on another worker from the same chat (`bt_julia_eval(...; worker =
  "name")`), switched on per chat by an admin with **Remote julia**.
- `remote_session` moves Julia values between machines; `bt_sync_folder`
  streams folders between workers through the link. Use `direction="pull"`
  to retrieve results or `paths` to batch selected files and recursive folders
  in one call. Transfers automatically report progress in the chat and sidebar.
- Successful progress jobs show “Completed”, then clear from the chat and
  sidebar after five seconds and stay hidden after reload. Running jobs at
  100% remain visible until completion is confirmed; failures wait for dismissal.
- Peer coordination uses `bt_chat` and a separate **Chat messaging** switch,
  off by default in both chats. Dev mode never grants messaging. The server
  immediately enforces permission revocation, including stale dev-tool calls;
  queued peer input is paused until explicitly retried.
- **Continue on** another worker: a new chat there with the project's files and
  the agent's own record of the conversation.
- A worker that crashed mid-turn tells exactly the chats it cut off to carry on
  when it is back.
- Background Julia runs: `bt_julia_eval(...; background = true)`,
  `bt_julia_wait`, run rows in the chat and continue cards that lead back to
  their eval.
- Workers update themselves once no chat runs on them, or right away with
  **Update now**, and their cards show the progress. A reinstall keeps the
  machine's credential.
- Every process a chat starts, on every worker, is recorded and ended with the
  chat.

### Files, media and apps

- The 3D viewer reads the original files with three.js, textures included.
- Media on phones: no flicker while scrolling, no download again when enlarged,
  buttons that are visible on touch screens.
- Worker files stream as links; markdown shows its pictures; links to markdown
  files open in the workspace.
- `bt_show` takes a `title` for what the file shows. The card wears it, with
  the file's name and size beside it, the full path on hover, and a click on it
  opens the file. A picture shown bare keeps it as its caption.
- Re-showing an overwritten image requests fresh pixels even when Read or
  another preview already displayed that path. The browser can no longer reuse
  the first decoded image without contacting the worker-file route.
- Code views are static and highlighted in a background worker, with Monaco's
  grammars for 90 languages. A 10,000-line result opens without freezing the
  page and stays searchable and copyable.
- Server apps with tiles on the dashboard, and the To-do app.
- `bt_share`: links for a markdown report with its pictures and videos, any
  file in its viewer, or a Julia file's live app with one copy per visitor.
  Optional password; listed and ended in Settings.
- **Review changes**: the project's git diff as a workspace tab, compared with
  any branch, tag or commit, with **Ask** and **Feedback**.

### Login, teams and servers

- `install_server.sh` installs Caddy and Authelia, asks its questions once and
  remembers the answers, and checks DNS and ports before it asks for a
  certificate.
- Run behind a tunnel: the server asks Authelia about every request itself, so
  no certificates, DNS records or open ports are needed on the machine.
- Passkey-first sign-up; a password plus an authenticator code for whoever
  cannot use a passkey. No mail server needed.
- Accounts, invites and groups. Members see their own chats and the workers
  shared with their groups; admin-only menus stay hidden from them.
- Login sessions live in a private, persistent Valkey store, so logins survive
  restarts and one device's login no longer ends another device's.
- All tabs of a browser share one login: when it ends they wait, and one login
  in any tab brings them all back.
- Updating keeps the running server serving until its one restart near the end,
  and Authelia restarts only when something it runs changed.
- Without a login: `bonito-agents server` for this machine only, or
  `--host 0.0.0.0` for a network you trust. Uninstalling keeps the data.

### Chat and workspace

- **Delete a chat for good.** From the chat's ⋯ menu or its card in the recent
  chats overview: removes the transcript and shared links, with options to delete
  the agent's saved session and wipe shared project memory. Project files stay.
- **Faster page loads.** A worker's list of past sessions is built when you open
  it, not with every page. A page with hundreds of past sessions, on a phone
  especially, no longer waits for rows it isn't showing.
- The transcript opens at its newest messages and loads older ones as you
  scroll, keeping a bounded number of rows in the page; the reading position
  is anchored to content.
- Switching chats and workspace tabs keeps their layout and scroll positions
  instead of rebuilding them.
- A mobile composer and a phone sidebar; a resizable sidebar in recency order.
- A tab whose server session is gone reloads itself, or asks first when a draft
  would be lost.
- Readable file search hits; colour-matrix eval results as real PNGs.
- **Export as Markdown** in the chat's ⋯ menu downloads the whole chat as one
  readable `.md`, every tool call with its full output and diffs. It is also a
  BonitoBook notebook: each Julia eval is a cell you can run again (thanks
  @sbordt).
- A `bt_process` card now says what the call did and how it went, such as
  "Wait for Build docs · failed · exit 3", with a red pill when the job failed.
  Opening it shows the command, folder, worker and output.

### Developer tools

- **Debug BonitoAgents** opens an agent on a BonitoAgents checkout on the worker
  you choose. Dev mode adds tools for the running system: server and worker
  state, logs from every machine, browser tabs and their consoles, timings and
  memory.

### Fixed

- The desktop app starts on macOS and on a fresh Windows install. macOS killed
  v0.1.0's bundled Julia at launch, and a first Windows install exited before
  it served anything. CI now installs and starts every bundle, on every
  platform, before it is released.
- Queuing a message during a reply no longer leaves the chat permanently busy
  when an agent advertises a separate steering API. Overlapping prompts require
  explicit prompt-queueing support; otherwise messages wait for the current turn.
- A Codex chat in Yolo mode no longer re-prompts an account that hit its usage
  limit. One chat sent 10,294 auto-continues in 2.5 hours before this fix,
  because the failure arrived as a normal turn end and the compaction step
  counted as work.
- A Claude chat no longer stays busy after Claude compacts it on its own.
  claude-agent-acp 0.101 compacts a chat that has been idle for 54 minutes, and
  nothing marks where that compaction ends, so the chat showed as working until
  you force-stopped it. A compaction now never counts as the agent working.
- Stop stops. A background run or task that ends after you pressed Stop (or
  restarted the chat) no longer starts a new turn with its note; the note waits
  in the queue and goes to the agent with your next message.
- Logging in on one device no longer logs out another. Authelia's in-memory
  session store could overwrite one browser's session with another's.
- An error page with a long stack trace no longer stalls the server while it
  compiles a renderer for that length.
- Logging a rendering error no longer prints a whole live chat.
- A worker that loses its ID file restores its identity from its config. If both
  are gone it reports an error and doesn't register as a different worker.
- Shared pages show the BonitoAgents icon in the browser tab.
- JSON results from `bt_progress` and the dev tools show as JSON. As Markdown their
  lines ran together, and `--` and `_` turned into formatting.
- Many fixes to scrolling, streaming, reconnects, worker links and tests that
  were flaky on CI.

### Upgrading

- **Desktop app:** run the install line again.
- **Server installed with `install_server.sh`:** run it again. It adds the
  Valkey session store; each device logs in once more after this update. The
  server no longer starts without that store, and says to run the installer.
- **Workers:** they update themselves when no chat runs, or use **Update now** on
  the worker's card. A worker too old to update itself shows **reinstall**: run
  the command from **Add worker** again, without the credential.
- **Codex:** log in on each worker that should run it (`codex login`, or set
  `CODEX_API_KEY` / `OPENAI_API_KEY` for the worker).
- **From source:** BonitoAgents now uses the registered Bonito 5.3 instead of a
  git branch.

## v0.1.0

The first release: a dashboard server and workers on your machines, Claude Code
chats (with MiMo and OpenCode as alternatives) and a persistent Julia session
per project, media and live Bonito apps in the transcript, a file tree with a
Monaco editor, and desktop app bundles for Linux, macOS and Windows.
