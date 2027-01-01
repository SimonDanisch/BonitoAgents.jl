# bonitoagents.js is an ES6 module, loaded lazily by the
# `$(ChatLib).then(lib => ...)` interpolation inside ChatModel's jsrender (same
# pattern as BonitoBook's MonacoEditor), NOT injected as a classic <script> tag.
# Loading it as a classic script would syntax-error on the `export` statements.
# `connect(node, comm)` is called by the inline init JS in `jsrender(::ChatModel)`.
# Defined first: top-level `js"""` consts further down (LIGHTBOX_OPEN_JS, ...)
# interpolate it at include time, so it must exist before them.
const ChatLib = Bonito.ES6Module(joinpath(@__DIR__, "..", "assets", "bonitoagents.js"))

# Message types. `ChatModel` is defined FIRST so each message can hold a `chat`
# back-ref — its emit/persist sink, used by `send!`/`append!`/`close` (the
# message IS the streaming target). History-loaded messages carry `chat ===
# nothing` and are never appended to. Mirrors the existing `ChatModel.parent`
# back-ref pattern, so it's idiomatic here.
abstract type ChatMsg end
abstract type SupervisedTask <: ChatMsg end

# A user's submission, pushed onto `ChatModel.user_messages` by the browser send
# handler and consumed by the `run_chat!` loop. Distinct from `ACP.UserMessage`
# (the replay-echo message kind) — this is purely the chat-side request item.
struct UserMessage
    text::String
    images::Vector{AgentClientProtocol.ImageAttachment}
end
UserMessage(text::AbstractString) = UserMessage(String(text), AgentClientProtocol.ImageAttachment[])

# Per-chat state of the Yolo auto-continue loop. One object, not a handful of
# Refs, because the loop is a small state machine and the fields only make sense
# together — see `yolo_decide` for the rules that read them.
#
#   `streak`  how many auto-continues have run since the last real user message.
#             0 means nobody has asked the agent anything yet.
#   `last`    the previous turn's reply, normalised (`yolo_norm`).
#   `repeats` consecutive turns that repeated `last` while running no tools.
#   `idle`    consecutive turns that ran no tool at all.
#   `phase`   `:work` (ordinary auto-continue) or `:confirm` (we asked "are you
#             really done?" and the next reply answers THAT).
mutable struct YoloState
    streak::Int
    last::String
    repeats::Int
    idle::Int
    phase::Symbol
end
YoloState() = YoloState(0, "", 0, 0, :work)

# Back to square one: a real user message, or a loop that just ended.
function reset!(y::YoloState)
    y.streak = 0
    y.last = ""
    y.repeats = 0
    y.idle = 0
    y.phase = :work
    return y
end

# ── ChatModel ──────────────────────────────────────────────────────────────
# Shared per project, lifetime = project's lifetime. One instance lives in
# A Julia RUN (BonitoMCP's runs.jl: one `bt_julia_eval`, id `r4`) as the chat
# knows it — what the chat's MCP, or an eval host on another worker, announced
# about it — and the eval card that started it. The behaviour is in
# eval_runs.jl; the type lives here because the chat holds its runs.
mutable struct ChatRun
    const id::String
    tool_use_id::String            # the id of the call that started it, when the agent named it ("" if not)
    worker_id::String              # "" = the chat's own worker
    route::String                  # the eval session's stream route, keyed like the stream sinks
    env_path::String               # "" = temp session
    background::Bool
    started::Float64
    status::String                 # "running" | "passed" | "failed" | "interrupted" | "lost"
    finished::Float64
    summary::String                # a failure's first line
    collected::Bool                # the agent has been handed the result
    notified::Bool                 # the agent was told that it finished
    content::Vector{Any}           # the finished run's output + result, as the card shows it
    card::Any                      # its `JuliaEvalToolMsg` (typed there); nothing until bound
    known::Bool                    # `started` is its process's own (a status frame came)
    seen::Float64                  # when its process last spoke about it
    control::Union{Nothing,WeakRef} # owning MCPChannel; completed runs must not retain dead links
end
ChatRun(id, tool_use_id, worker_id, route, env_path, background, started, status, finished,
        summary, collected, notified, content, card) =
    ChatRun(id, tool_use_id, worker_id, route, env_path, background, started, status, finished,
            summary, collected, notified, content, card, false, time(), nothing)

# The chat's runs, and the task that tells the agent when ones it has not
# collected finish (at most one at a time). `runs` holds each id's newest run.
# Ids count per MCP process and a chat outlives its MCP's restarts, so an id
# comes back: `older` keeps a run that still runs after a newer one took its id,
# by (id, start time).
mutable struct RunBook
    const runs::Dict{String,ChatRun}
    const older::Dict{Tuple{String,Float64},ChatRun}
    const lock::ReentrantLock
    notifier::Union{Task,Nothing}
end
RunBook() = RunBook(Dict{String,ChatRun}(), Dict{Tuple{String,Float64},ChatRun}(), ReentrantLock(), nothing)

# What happened to the chat's background tasks that the agent was not told: the
# lines of the next note (`note_background!`).
mutable struct BgNotes
    const lines::Vector{Any}       # each a String, or what `note_line` says when the note goes out
    const lock::ReentrantLock
    notifier::Union{Task,Nothing}
end
BgNotes() = BgNotes(Any[], ReentrantLock(), nothing)

# `state.chat_models[project_id]`; every browser tab viewing the project gets
# a per-session view via `Base.copy(::ChatModel)`. The shared bits — message
# store, ACP client, persistent chat session, the user-message queue — are
# shared across sessions; the Observable fields are per-session connected
# children so their JS bridges GC cleanly when the tab closes.
# A chat's tool bodies as the browser last rendered them: tool id => the body's
# height at each width it was measured at, newest last, `(width, height,
# extra)` with `extra` the part of the height that is not its picture
# (measured_sizes.jl).
struct BodyHeights
    heights::Dict{String,Vector{NTuple{3,Int}}}
    lock::ReentrantLock
end
BodyHeights() = BodyHeights(Dict{String,Vector{NTuple{3,Int}}}(), ReentrantLock())

# What the agent asks the user and waits on: a permission request (a tool, a
# plan) or a form question (AskUserQuestion). See "What the agent asks" below.
abstract type AgentAsk end
struct PermissionAsk <: AgentAsk
    question::String
    options::Vector{Dict{String,Any}}    # optionId, name, kind
end
struct QuestionAsk <: AgentAsk
    message::String
    fields::Vector{Any}                  # `parse_elicitation_fields`
end
# One open ask: the answer goes to `reply`; a sweep (Stop, the turn's end)
# answers `default`. `asked` orders the cards.
struct PendingAsk
    ask::AgentAsk
    reply::Channel{Any}
    default::Any
    asked::Float64
end

mutable struct ChatModel
    # Convention: lock first. Now only a guard around `msgs_store` for the
    # read-only comm handlers (msgs.request / tool.render) that read it
    # concurrently with the single `run_chat!` consumer — NOT a mutation
    # funnel. All chat-state mutation happens on the one `run_chat!` task.
    lock::ReentrantLock
    state::ServerState
    cwd::String
    project_id::String

    # The chat's other files: icon, send queue, notices (`chat_storage_dir`).
    chat_dir::String
    # The chat's transcript, tool bodies and ACP frames in the server's database.
    history::ChatHistory

    # Persistent state (loaded on construction)
    chat_session::Any                    # ChatSession from persistence.jl
    msgs_store::Vector{ChatMsg}

    # The agent IS the session: how to spawn/dial + the live ACP client once
    # started (see agents.jl). Read the live client via `client(model.agent)`.
    agent::AgentProvider
    mcp_servers::Vector{AgentClientProtocol.MCPServer}

    # Wakeups for the sole turn-completion consumer. The outbox below holds
    # pending submissions and any steering spans awaiting completion.
    user_messages::Channel{UserMessage}
    pending_sends::Vector{Any}     # PendingSend (defined after UserMsg)

    # The task rendering the agent session's MAIN THREAD (`ACP.Client.messages`)
    # into this chat, for the life of that session. One stream, one renderer:
    # the agent talks inside a prompt and also between prompts (when a detached
    # background task finishes it auto-wakes and streams a whole episode of work
    # — text, tools, plans — with no `session/prompt` wrapping it). Both are the
    # same voice, so both go through `process!` here.
    #
    # There used to be a second, lazily-built pipeline for the un-prompted case.
    # Keeping two renderers in agreement failed exactly the way it sounds: the
    # between-turn one appended every chunk to ONE never-closed bubble and
    # dropped tool calls and plans outright, so an auto-wake episode rendered as
    # a single merged blob with its tools erased (#23).
    #
    # Rebound by `start_chat_client!` (a restart is a NEW session, hence a new
    # stream); `nothing` before the first bind. Guarded by the shared lock.
    main_consumer::Ref{Any}

    # The turns the last Stop reached (`AgentClientProtocol.cancel!`). A new
    # prompt waits until they are over: the agent settles a prompt that reaches
    # it while it winds a cancel down without ever running it.
    cancelled_turns::Ref{Vector{AgentClientProtocol.Turn}}

    # The user pressed Stop and has not sent a message since. What the chat
    # would tell the agent on its own meanwhile (a background run or task that
    # ended) is held and goes out with their next message (`enqueue_message!`):
    # it must not start a turn the user just stopped.
    stopped::Ref{Bool}

    # What `main_consumer!` is rendering right now: `(kind, started_at)`, or
    # `nothing` between messages. Pure diagnostics — the render barrier reports
    # it when it times out, which turns "renderer alive but not draining" from
    # an observation into a lead. A stalled renderer parks inside ONE `process!`,
    # and this names which.
    rendering::Ref{Any}

    # One-shot history prelude prepended to the next prompt after a session
    # change that lost claude's jsonl (see `arm_history_replay!`). Empty = none.
    pending_history_replay::Ref{String}

    # Subagent activity that arrived before its parent Task tool_call was
    # committed to `msgs_store` (parent_id → held SubagentActivity). A subagent's
    # updates are ADDRESSED to it (`Connection.on_owner_update`), so they arrive
    # independently of the main thread — which is the point: the main consumer
    # parks draining the parent Task's own update channel for the whole subagent
    # run, so a feed that travelled with it would show nothing until the subagent
    # finished. The parent TaskToolMsg is committed by that parked consumer, so
    # activity can briefly precede its own parent.
    # Held here and replayed by `send!` when the matching TaskToolMsg lands; a
    # parent id that never lands is evicted harmlessly (bounded). `Vector{Any}`
    # for the same type-order reason as `pending_sends`; every element is an ACP
    # `SubagentActivity`. Guarded by the shared `lock` (the msgs_store lock).
    pending_subagent::Dict{String,Vector{Any}}

    # Single bidirectional channel between Julia and the browser BonitoChat.
    # Tagged-dict wire format; see chat_emit / chat_dispatch! below.
    comm::Observable{Dict{String,Any}}

    # Status surface for the chat header (banner + reconnect state).
    session_alive::Observable{Bool}
    last_error::Observable{String}
    session_notice::Observable{Dict{String,Any}}

    # True while a turn is in flight (set/cleared around the `run_chat!` turn).
    # The single source of truth for the busy spinner — the header binds its
    # class to this, so no separate busy_start/busy_end comm events are needed.
    busy_active::Observable{Bool}

    # "Yolo mode": while true, the app auto-continues after each turn ends —
    # nudging the agent to keep working autonomously until it answers `no`.
    # A broadcast/per-tab observable like `busy_active`; `shared(m).yolo[]` is
    # the source of truth (per-session copies bridge it via `map(identity, …)`).
    yolo::Observable{Bool}

    # User-editable "reminders" appended to the continue-prompt on every Yolo
    # auto-continue, so the agent doesn't drift over many autonomous turns.
    # Empty = none. Broadcast/per-tab like `yolo`; `shared(m).yolo_reminders[]`
    # is the source of truth.
    yolo_reminders::Observable{String}

    # State of the Yolo auto-continue loop, reset by every real user message. A
    # field, not a module registry keyed by chat: this is per-chat state and
    # must die with the chat. Mutable and SHARED with every per-tab copy — the
    # loop runs on the parent.
    yolo_state::YoloState

    # Session metadata for the chat header: a heterogeneous list of TYPED
    # items rendered by `header_pill` dispatch. Today: the agent's
    # `ACP.ConfigOption`s (model / permission mode / effort) parsed from the
    # session-setup result; future agents add their own item types + a
    # `header_pill` method — the header skeleton never changes. Reset on every
    # bring-up (`start_chat_client!`); ephemeral, never persisted.
    session_meta::Observable{Vector{Any}}
    # Serialize settings RPCs and the first prompt's permission restoration.
    # Separate from the agent's bind lock: Stop must still close a connection
    # whose settings request is unresponsive.
    config_lock::ReentrantLock

    # Live context/cost telemetry off `usage_update` (sent after every
    # assistant message): `nothing` until the first turn, then a NamedTuple
    # (used, size, cost, origin). Drives the header context meter. Ephemeral
    # like session_meta.
    usage::Observable{Any}

    # Claude's slash-command set (`available_commands_update`; complete state,
    # re-pushed on change). Shipped to JS for composer `/` autocomplete.
    available_commands::Observable{Vector{AgentClientProtocol.CommandInfo}}

    # The single `run_chat!` consumer task. Started once (guarded) by
    # `start_chat_client!`; survives `restart_chat_session!` (which only swaps
    # the ACP client, not the consumer). Shared across per-session views.
    consumer_task::Ref{Union{Task,Nothing}}

    # The per-chat background-output poller task (the taskbar's server-side
    # bookkeeping loop — walks this chat's live bg items every second). A FIELD,
    # not a global registry: its lifetime is the chat's, so a closed/dropped chat
    # takes it with it. There is no global IdDict to leak (the old design pinned
    # every chat alive and had to be hand-drained on each teardown path).
    poller_task::Ref{Union{Task,Nothing}}

    # Restart coordination, per shared chat. Fields, not `IdDict{ChatModel}`
    # globals: `restart_gen` (the old global was bumped per restart and NEVER
    # deleted → it pinned every restarted chat's model forever) and
    # `restart_inflight` (one bring-up worker at a time) live and die with the
    # chat. `restart_inflight` is the running bring-up's latch, closed when it is
    # done (`nothing`: none runs). `restart_lock` guards the brief read-test-set
    # (held only there, never across the seconds-long bring-up). See
    # `restart_chat_session!`.
    restart_inflight::Base.RefValue{Union{Channel{Nothing},Nothing}}
    restart_gen::Base.RefValue{Int}
    restart_lock::ReentrantLock

    # Backreference for per-session copies. `nothing` for the shared parent;
    # points back to it for any `copy(model, session)` view so writes to the
    # broadcast observables reach every tab via the parent→child bridges.
    parent::Union{ChatModel,Nothing}

    # Tool content cache: tool_id => raw content (JSON-parsed or text).
    # Populated on demand from persistence (the tool's body in the history) by
    # `cache_tool_content!`. Per-chat (NOT shared) — each session view has
    # its own cache so concurrent renders don't race.
    tool_content_cache::Dict{String,Vector}

    # PlotPane handle (window-scoped; set per session view, not shared).
    plotpane::Any

    # Whom this view serves (window-scoped, like `plotpane`): the window's own
    # state, which knows the person behind it. `state` above is the chat's, shared
    # by every tab, so it acts as the server itself; what one person may see or
    # do in the chat (the workers it can continue on, the admins' switches) asks
    # this instead. The shared instance's is its own `state`.
    viewer::ServerState

    # Live todo list for the taskbar (shared via parent).
    live_todo::Ref{Any}

    # Turn sequence counter — bumped at the start of each prompt turn; used to
    # detect stale stream events from a previous turn (see `finish_turn!`).
    turn_seq::Ref{Int}

    # Is the consumer inside a turn? NOT a question about the agent — that one is
    # `open_turns`, and the two differ at both ends: we hold this while bringing a
    # session up (before any turn exists) and while rendering the turn's tail
    # (after the agent answered and the turn is over).
    #
    # One consumer awaits turns serially. Steering can have a successor on the
    # wire already; `open_turns` has it.
    #
    # Set and cleared by `while_busy` ONLY — see there.
    turn_in_flight::Ref{Bool}

    # Current provider for this chat — the singleton descriptor the worker spawns
    # (a `BinAgent`, e.g. the `ClaudeCodeAgent` singleton). Observable so the UI
    # provider-switcher can react.
    provider::Observable{Any}

    # What the agent asks THIS chat's user and waits on, by card key. A FIELD,
    # not a module Dict keyed by request id — the old `PENDING_PERMISSIONS` /
    # `PENDING_QUESTIONS` globals stored the ChatModel itself, pinning every
    # chat that ever prompted past its close. This lives and dies with the
    # chat; `sweep_pending_asks!` drains it on teardown. Guarded by the shared
    # `lock` (held only for the brief dict op, never across the wait).
    pending_asks::Dict{String,PendingAsk}
    # Write-recency order for `tool_content_cache` (most-recent LAST). Drives LRU
    # eviction in `cache_tool_content!` so a very long chat's cache stays bounded
    # (old tool bodies fall back to disk) without ever dropping the live / recent
    # ones. Shared with the cache — same lifetime, same `lock`.
    tool_cache_order::Vector{String}

    # The chat's single live-task board — the ONE source of truth for what's
    # live (see taskbar.jl). Shared across session views; owns its own poll
    # loop. Replaces the old `taskbar_items`/`taskbar_clock` + background poller.
    taskbar::TaskBar

    # Per-tool render serialization: tool_id → (render lock, latest generation).
    # ToolRenderCommand handlers run async, and for a `bonito_app` body two
    # CONCURRENT renders each delegate a worker subsession — the interleaved
    # supersede bookkeeping could close the NEWER sub while the stale render's
    # html won the slot (a dead embed stuck on its spinner). Renders for one
    # tool hold the lock across render + ship; a render that is no longer the
    # latest generation at its turn skips entirely. Guarded by `model.lock`
    # for the get!/increment; entries are few (one per rendered tool).
    tool_renders::Dict{String, Tuple{ReentrantLock, Ref{Int}}}

    # The chat's Julia runs (eval_runs.jl). Shared across session views.
    runs::RunBook

    # Background-task endings the agent has not been told (`note_background!`).
    bg_notes::BgNotes

    # How tall each tool body last rendered, so the next render reserves its
    # space before the body arrives (measured_sizes.jl). Shared across views.
    body_heights::BodyHeights
end

# The provider tracked by the `provider` observable: the singleton descriptor the
# worker spawns for this chat.
agent_kind(a::WorkerAgent) = a.provider

function ChatModel(state::ServerState, cwd::AbstractString;
    project_id::AbstractString,
    mcp_servers=AgentClientProtocol.MCPServer[],
    agent::Union{AgentProvider,Nothing}=nothing)
    # A chat outlives the tab that opened it, so it holds the ROOT state: a
    # session view's Observables are one-way children that die with their tab,
    # and a model built from one notified (and later saw) only that session.
    state = root_state(state)
    chat_dir = chat_storage_dir(state, project_id, cwd)
    history = ChatHistory(state.db, String(project_id))
    chat_session = load_session(history, cwd)
    msgs_store = load_history(chat_session)
    # Every chat runs on a worker: the dashboard hands a `WorkerAgent`. There is
    # no local/in-process agent fallback anymore — a chat cannot exist without a
    # worker, so a missing agent is a programming error, not a silent default.
    agent === nothing &&
        error("ChatModel requires an agent (a WorkerAgent); none was provided")
    actual_agent = agent
    busy_active = Observable(false)
    # NB busy_active is wired to `notify_turn!` — NOT to `notify_chats!`.
    #
    # It used to be the latter, to make the sidebar's status LED flip the
    # instant a prompt went in flight. But `chat_signal` means "the set of chats
    # CHANGED" (see its field doc), and the sidebar's body re-renders on it — so
    # every turn boundary rebuilt the whole open-chats list, including each
    # chat's file tree. An open tree was swapped out mid-interaction: a click
    # landed on a row belonging to the outgoing DOM and did nothing, and the
    # replacement tree came back collapsed. `e2e:file_tree` failed 2 of 3 runs
    # on exactly that, and a user would see a tree that collapses whenever the
    # agent starts talking.
    #
    # Dropping the hook outright was the wrong correction, though: the
    # dashboard's overview cards read a chat's MESSAGES, and their whole
    # contract (overview.jl's header) is that they follow turn boundaries. With
    # no signal at all they froze at whatever the chat looked like when it was
    # created — `e2e:overview` caught exactly that ("1 message" for a chat that
    # had already answered, and no live update on the next turn).
    #
    # So the two audiences get two signals. `turn_signal` fans out to the
    # content views (overview cards, the sidebar's IN-PLACE LED update) and
    # rebuilds no lists.
    model = ChatModel(
        ReentrantLock(),
        state, String(cwd), String(project_id),
        chat_dir, history,
        chat_session, msgs_store,
        actual_agent,
        collect(AgentClientProtocol.MCPServer, mcp_servers),
        Channel{UserMessage}(64),
        Any[],                      # pending_sends (outbox)
        Ref{Any}(nothing),          # main_consumer (bound with the ACP session)
        Ref(AgentClientProtocol.Turn[]),  # cancelled_turns
        Ref(false),                 # stopped
        Ref{Any}(nothing),          # rendering
        Ref(""),                    # pending_history_replay
        Dict{String,Vector{Any}}(), # pending_subagent (activity ahead of its parent Task)
        Observable(Dict{String,Any}()),
        Observable(true),
        Observable(""),
        Observable(Dict{String,Any}()), # latest typed provider notice
        busy_active,
        Observable(false),          # yolo (auto-continue mode; off by default)
        Observable(""),             # yolo_reminders (appended to each continue-prompt)
        YoloState(),                # yolo_state (auto-continue loop state)
        Observable(Any[]),          # session_meta
        ReentrantLock(),            # config_lock
        Observable{Any}(nothing),   # usage (context/cost telemetry)
        Observable(AgentClientProtocol.CommandInfo[]),  # available_commands
        Ref{Union{Task,Nothing}}(nothing),   # consumer_task
        Ref{Union{Task,Nothing}}(nothing),   # poller_task
        Ref{Union{Channel{Nothing},Nothing}}(nothing),  # restart_inflight
        Ref(0),                     # restart_gen
        ReentrantLock(),            # restart_lock
        nothing,                    # parent: this is the shared instance itself
        Dict{String,Vector}(),      # tool_content_cache
        nothing,                    # plotpane: window-scoped, set per session view
        state,                      # viewer: the server itself, until a tab's view
        Ref{Any}(nothing),          # live_todo
        Ref(0),                     # turn_seq
        Ref(false),                 # turn_in_flight
        # Provider observable tracks the AGENT (the source of truth): the kind
        # the worker spawns for a WorkerAgent, the agent's own type locally.
        Observable{Any}(agent_kind(actual_agent)),
        Dict{String,PendingAsk}(),             # pending_asks
        String[],                              # tool_cache_order (LRU for the cache)
        TaskBar(),                             # live-task board (owns its poll loop)
        Dict{String, Tuple{ReentrantLock, Ref{Int}}}(),  # tool_renders (serialize + latest-wins)
        RunBook(),                             # runs
        BgNotes(),                             # bg_notes
        load_body_heights(chat_dir),           # body_heights
    )
    load_session_notice!(model)
    load_pending_sends!(model)
    # Re-parent history-loaded messages: load_history builds `UserMsg(text)`
    # with `chat = nothing` (the model doesn't exist yet while parsing), but
    # the wire form needs the back-ref to resolve the project's /attachment
    # URLs — without it, a chat reopened AFTER A SERVER RESTART rendered the
    # raw "[attached files …]" suffix instead of the inline image gallery
    # (a page reload didn't hit this: the live store's messages kept their ref).
    for m in msgs_store
        m isa UserMsg && m.chat === nothing && (m.chat = model)
        # Tools need it for the same reason, and the symptom is louder. A tool
        # body is rendered from the content kept in the chat's history, reached
        # through the chat's `history` — so a
        # restored tool with no back-ref has nowhere to read from and
        # `jsrender(::ToolMsg)` falls through to the "(tool)" placeholder. Four
        # of those sat in the walkthrough video where the fractal gallery's
        # `bt_show` images belong. With the ref, a reopened chat renders what it
        # rendered live: images, diffs (`edit_diff_from_input` reads the
        # persisted rawInput through the same door), terminal output.
        m isa ToolMsg && m.message.chat === nothing && (m.message.chat = model)
    end
    # Turn boundaries → `turn_signal` (see the note at `busy_active` above).
    # Deduped against the last value we ACTED on, because `publish_busy!`
    # writes `busy_active` unconditionally — that re-broadcast is deliberate
    # (it repairs a tab whose bridge missed an update) but it means the raw
    # observable fires many times per turn, and every fire here would rebuild
    # the overview grid. A transition is what "a turn started / finished"
    # actually is.
    # The bar's ⊗, once for the chat. Every tab used to add its own listener to
    # this one shared observable, so a click stopped the task once per open tab.
    on(model.taskbar.stop_request) do id
        isempty(id) || handle_command!(model, nothing, StopToolCommand(id))
    end
    on(model.yolo) do enabled
        enabled && return
        @lock model.lock begin
            drop_idle_sends!(model)
            save_pending_sends!(model)
            emit_queue!(model)
        end
    end
    busy_seen = Ref(busy_active[])
    on(busy_active) do b
        b == busy_seen[] && return
        busy_seen[] = b
        b || turn_ended!(model.state, model.project_id)
        notify_turn!(model.state)
    end
    return model
end

# Per-tab bridge for a POLYMORPHIC observable. A plain `map(identity, session,
# obs)` types the child to the INITIAL value's concrete type (Observables builds
# the result observable from the runtime value), so a later update carrying a
# DIFFERENT concrete type throws a `convert` MethodError inside the notify. For
# `provider` that update IS a backend switch (`MockAgent` → `OpenCodeAgent`, …):
# the throw propagated out of `s.provider[] = new_provider`, aborting
# `switch_provider!` before `restart_chat_session!` ever ran, which the header
# surfaced as "switch failed". Keeping the child `Observable{Any}` lets the held
# value change type across a switch. (Session-scoped `on` auto-GCs on close, same
# lifetime guarantee as the `map(session, …)` bridges.)
function any_bridge(session::Bonito.Session, src::Observable)
    dest = Observable{Any}(src[])
    on(session, src) do v
        dest[] = v
    end
    return dest
end

# Per-session view. SHARES the lock, client, msgs_store, chat_session, the
# user-message queue, etc. with the parent. Observable fields are bridged via
# `map(identity, session, obs)` so each tab gets its own connected child
# (auto-GC'd on session close).
function Base.copy(m::ChatModel, session::Bonito.Session, viewer::ServerState = m.viewer)
    @lock m.lock begin
        ChatModel(
            m.lock,
            m.state, m.cwd, m.project_id,
            m.chat_dir, m.history,
            m.chat_session, m.msgs_store,
            m.agent, m.mcp_servers,
            m.user_messages,           # shared queue → all sessions feed one consumer
            m.pending_sends,           # shared outbox across tabs
            m.main_consumer,           # shared → one main-thread renderer per chat
            m.cancelled_turns,         # shared → one Stop per chat
            m.stopped,                 # shared → one Stop per chat
            m.rendering,               # shared → one renderer per chat
            m.pending_history_replay,
            m.pending_subagent,        # shared → one activity buffer per chat
            map(identity, session, m.comm),
            map(identity, session, m.session_alive),
            map(identity, session, m.last_error),
            map(identity, session, m.session_notice),
            map(identity, session, m.busy_active),
            map(identity, session, m.yolo),
            map(identity, session, m.yolo_reminders),
            m.yolo_state,              # shared: the loop runs on the parent
            map(identity, session, m.session_meta),
            m.config_lock,
            any_bridge(session, m.usage),   # Any-typed: nothing → NamedTuple
            map(identity, session, m.available_commands),
            m.consumer_task,           # shared → only the parent runs the loop
            m.poller_task,             # shared → one poller per chat
            m.restart_inflight,        # shared → one restart coordinator per chat
            m.restart_gen,
            m.restart_lock,
            m,    # parent → the shared instance we copied from
            m.tool_content_cache,      # shared Dict; per-tab views see same RAM cache
            nothing,                   # plotpane: per WINDOW — ChatPaneRef sets it
            viewer,                    # per WINDOW too: whom this tab serves
            m.live_todo,               # shared Ref — one live list per chat
            m.turn_seq,                # shared counter
            m.turn_in_flight,          # shared → one turn at a time per chat
            any_bridge(session, m.provider),  # per-tab provider bridge (Any-typed: provider type varies across a switch)
            m.pending_asks,            # shared → asks resolve against the parent
            m.tool_cache_order,        # shared with tool_content_cache (one LRU per chat)
            m.taskbar,                 # shared → one live-task board per chat
            m.tool_renders,            # shared → renders serialize across every tab
            m.runs,                    # shared → one run book per chat
            m.bg_notes,                # shared → one note to the agent per chat
            m.body_heights,            # shared → one record per chat
        )
    end
end

# Resolve to the shared parent so writes to broadcast observables reach every
# connected tab via the parent→child bridges.
shared(m::ChatModel) = m.parent === nothing ? m : m.parent

# `chat_emit` writes the SHARED comm so every connected tab sees the event via
# its own per-session bridge. Callers may pass either the shared parent or a
# per-session view — `shared(model)` resolves the right target.
chat_emit(model::ChatModel, event::AbstractDict) =
    (shared(model).comm[] = Dict{String,Any}(event); nothing)

# To the tab that asked, and to no other: `view` is that tab's copy (see
# `copy(::ChatModel, ::Session)`), and its `comm` the tab's own child of the
# shared channel. Transcript ranges used to go out through `chat_emit`, so one
# tab loading its history pushed every byte of it into each other open tab too.
reply!(view::ChatModel, event::AbstractDict) =
    (view.comm[] = Dict{String,Any}(event); nothing)

# ── Concrete message types (carry the `chat` back-ref) ──────────────────────
mutable struct UserMsg <: ChatMsg
    text::String
    # `true` when this bubble was submitted while an earlier turn was still in
    # flight — the consumer hasn't picked it up yet, so we show it dimmed with
    # a "queued" badge. Cleared via the `user_unqueue` wire event when
    # `run_turn!` finally pops it off `user_messages`.
    queued::Bool
    # Place in the queue when it was submitted (1 = next up). "queued" alone
    # doesn't answer the only question the user has — WHEN does this run.
    queue_pos::Int
    # `true` for an app-generated bubble (Yolo auto-continue nudge) rather than
    # a real user submission — rendered dimmer (`.bt-user-msg-auto`) so it reads
    # as a system message.
    auto::Bool
    chat::Union{ChatModel,Nothing}
end
UserMsg(text::AbstractString) = UserMsg(String(text), false, 0, false, nothing)
UserMsg(chat::ChatModel, text::AbstractString) = UserMsg(String(text), false, 0, false, chat)

# A context compaction (`AgentClientProtocol.Compaction`), rendered as a
# centered separator line with the summary collapsed under it — NOT a user
# message. `status` is the compaction's (`in_progress` while it runs); `text`
# is its summary, or the error of a failed one. `html` caches the rendered
# markdown the same way `AgentMsg` does.
mutable struct SummaryMsg <: ChatMsg
    # Wire identity for the JS node cache: `summary_update` targets the line
    # by id (a DOM-only lookup missed virtually-scrolled-out summaries).
    # Reload-constructed summaries get a fresh uuid — updates only happen live.
    id::String
    text::String
    html::String
    status::String
    chat::Union{ChatModel,Nothing}
end
SummaryMsg(text::AbstractString) = SummaryMsg(string(uuid4()), String(text), "", "completed", nothing)
SummaryMsg(chat::ChatModel, c::AgentClientProtocol.Compaction) =
    SummaryMsg(string(uuid4()), compaction_text(c), "", c.status, chat)
compaction_text(c::AgentClientProtocol.Compaction) = c.status == "failed" ? c.error : c.summary

# A short note from BonitoAgents itself in the transcript ("Added 3 messages
# from work on this session outside BonitoAgents."): the same centered
# separator, always shown. `fork` marks the one a forked chat starts with
# (`fork_chat!`): the agent has nothing of what is above it.
struct NoteMsg <: ChatMsg
    id::String
    text::String
    fork::Bool
end
NoteMsg(text::AbstractString; fork::Bool = false) = NoteMsg(string(uuid4()), String(text), fork)

# Under MARKDOWN_LOCK (reentrant — markdown_html locks it again): the
# read-render-write must be atomic against an update's text change + cache
# clear, see the lock's doc near its definition.
ensure_html!(m::SummaryMsg) = @lock MARKDOWN_LOCK begin
    isempty(m.html) ? (m.html = markdown_html(m.text)) : m.html
end

mutable struct AgentMsg <: ChatMsg
    id::String
    text::String
    # Cached rendered HTML so scrolling never has to re-run `Markdown.parse`.
    # Empty = not yet built; `ensure_html!` populates it lazily. Set eagerly
    # by the 2-arg constructor (history-load / replay-adopt: text is final),
    # and at `close(::AgentMsg)` for streaming (text becomes final there).
    # `append!` clears it (defensive; streaming bubbles aren't asked for via
    # `msgs.request`, but a stale cache would silently lose the trailing chunks).
    html::String
    chat::Union{ChatModel,Nothing}
    # True between `send!` (streaming start) and `close` (turn-end finalize).
    # The orphan sweep keys on this so an ACP session that drops mid-stream
    # — and never runs the normal `close` — gets the bubble finalized + the
    # `agent_final` wire event emitted when the drain closes the bubble. Also makes
    # `close` idempotent: re-close on an already-final bubble is a no-op
    # instead of double-appending to the history.
    in_flight::Bool
    # Streamed chunks go out as one render per `stream_chunk!` interval: when the
    # last one went, and whether one is waiting for its turn.
    flushed_at::Float64
    flush_pending::Bool
end
# Cache starts empty in BOTH paths (history-load/replay-adopt AND streaming):
# `ensure_html!` populates on first request, then every subsequent fetch is free.
# Eagerly pre-building here would push the per-message parse onto chat-open;
# lazy distributes it across the scroll events that actually need it (~3 ms
# per 30-msg visible window) while keeping repeat fetches allocation-free.
# History-load / replay-adopt: `in_flight = false` (text is already final).
# Streaming construction: `in_flight = true`, flipped in `close(::AgentMsg)`.
AgentMsg(id::AbstractString, text::AbstractString) =
    AgentMsg(String(id), String(text), "", nothing, false, 0.0, false)
AgentMsg(chat::ChatModel, text::AbstractString) =
    AgentMsg(string(uuid4()), String(text), "", chat, true, 0.0, false)

# Lazy cache populate. Used by `msg_to_dict` / `wire_final`. Atomic under
# MARKDOWN_LOCK against `append!` (see the lock's doc near its definition).
ensure_html!(m::AgentMsg) = @lock MARKDOWN_LOCK begin
    isempty(m.html) ? (m.html = markdown_html(m.text)) : m.html
end

# ── Tool messages — abstract + typed variants ──────────────────────────────
# Replaces the previous "one ToolMsg struct with a `kind::String` discriminator"
# pattern: every Claude tool family with distinct UX (Bash background, MCP,
# subagent Task, generic) gets its own concrete subtype so renderers,
# persistence and the taskbar dispatch on the type instead of probing strings.
# The five header fields (id/kind/title/status/summary) plus the
# elapsed-time tracking (started_at/finished_at) are duplicated across the
# variants — small cost, big dispatch clarity. `kind` here is still the ACP
# abstraction ("read"/"execute"/…); the *actual* tool name lives in
# subtype-specific fields (e.g. `MCPToolMsg.tool_name`).
"""
    ToolMsg <: ChatMsg

Abstract supertype for one tool-call bubble in the chat. Concrete subtypes:

  • `BuiltinToolMsg`  — Claude's native tools, one type per ACP `kind`:
        `EditToolMsg` / `ReadToolMsg` / `SearchToolMsg` / `MoveToolMsg` /
        `FetchToolMsg`, and `GenericToolMsg` (fallback for other/think/… + any
        future tool). Grep and Glob share `SearchToolMsg` (same rendering; told
        apart by the `name` field, which is the filter identity).
  • `BashToolMsg`     — Claude's Bash tool; carries `is_background`
  • `TaskToolMsg`     — subagent `Task` / `Agent` tool; carries `task_name`
  • `MCPToolMsg`      — `mcp__<server>__<tool>` calls (our `bt_*` tools, others):
        `JuliaEvalToolMsg` / `JuliaContinueToolMsg` (the `JuliaEvalCall` pair) /
        `JuliaInterruptToolMsg` / `JuliaRestartToolMsg` / `JuliaListSessionsToolMsg`
        / `ShowToolMsg`, and `GenericMCPToolMsg` (any third-party server)

All variants share `id` / `kind` / `title` / `status` / `summary`, plus
`started_at` / `finished_at` epoch seconds used by the tool-pill timer.
"""
abstract type ToolMsg <: ChatMsg end

# Shared bubble state of every tool-call message, COMPOSED into each concrete
# variant as `m.message` (Julia structs don't inherit fields, and repeating the
# block per struct is noise). The per-tool DATA are real typed fields on the
# variant, parsed out of the streamed rawInput by `apply_input!` — a message
# never lugs an argument Dict around unless the tool is genuinely unknown
# (the two Generic fallbacks).
mutable struct Message
    id::String
    kind::String              # ACP kind ("read"/"edit"/…), shipped to JS (icon + gating)
    name::String              # ACP tool name ("Read"/"Grep"/…); "" if the agent sent no meta
    title::String
    status::String
    summary::String           # cached header summary; full content on disk
    started_at::Float64
    finished_at::Union{Float64,Nothing}
    chat::Union{ChatModel,Nothing}
end

Base.copy(m::Message) = Message(m.id, m.kind, m.name, m.title, m.status, m.summary,
                                m.started_at, m.finished_at, m.chat)

# The "built-in" tool family: Claude's native tools (Read/Edit/Grep/Glob/
# WebFetch/…). One CONCRETE type per ACP `kind` — the axis that decides how the
# body renders AND how the header summary reads — so all that is DISPATCH, never
# a `kind ==` string test. The tool NAME (Read vs Grep) is pure data (the filter
# identity, `tool_key`), so tools that render identically share a type: Grep and
# Glob are both `SearchToolMsg`, told apart only by `name`. `GenericToolMsg` is
# the fallback for kinds with no special rendering (think/delete/other) and for
# unknown future tools. Bash (`execute`) is NOT here — it's `BashToolMsg`, which
# carries the background lifecycle.
#
# Typed argument fields start empty ("" etc.): claude-agent-acp STREAMS tool
# input — the initial `tool_call` usually has an EMPTY rawInput and the real
# arguments ride a later `tool_call_update` (see `apply_input!`).
abstract type BuiltinToolMsg <: ToolMsg end

mutable struct GenericToolMsg <: BuiltinToolMsg   # fallback: think/delete/other/unknown
    message::Message
    raw_input::Dict{String,Any}   # unknown tool ⇒ untyped args (path-hint probing)
end
GenericToolMsg(message::Message) = GenericToolMsg(message, Dict{String,Any}())

# A context compaction (`ACP.CONTEXT_COMPACTION_TOOL`): the agent's runtime
# summarising the conversation so it fits again. Shown like any generic call,
# but it is housekeeping rather than the agent doing something (`does_work`).
mutable struct CompactionToolMsg <: BuiltinToolMsg
    message::Message
end

mutable struct EditToolMsg <: BuiltinToolMsg      # kind "edit" (Edit / Write / MultiEdit)
    message::Message
    file_path::String             # the REAL path (titles are display strings) — ✎ affordance
    # The edit's before/after from rawInput. claude-agent-acp ships the diff in a
    # mid-flight tool_call_update that the ACP layer coalesces into the terminal
    # (text) result, so the content usually has no DiffContent — we rebuild the
    # diff from these instead of rendering the "… updated successfully …" text.
    old_string::String
    new_string::String
end
EditToolMsg(message::Message) = EditToolMsg(message, "", "", "")

mutable struct ReadToolMsg <: BuiltinToolMsg      # kind "read" (Read)
    message::Message
    file_path::String             # ✎ affordance + worker-streamed image results
end
ReadToolMsg(message::Message) = ReadToolMsg(message, "")

mutable struct SearchToolMsg <: BuiltinToolMsg    # kind "search" (Grep / Glob)
    message::Message
    path::String                  # the searched root, when the call carries one
    # WHAT was searched for. Kept separate from `path` on purpose: `path` feeds
    # `tool_path_hint`, which drives the open-this-file affordance, so a glob or
    # regex must never end up there. Kimi sends ONLY this (no path at all), so
    # without it a search card has nothing to show but a hit count.
    pattern::String
end
SearchToolMsg(message::Message) = SearchToolMsg(message, "", "")

mutable struct MoveToolMsg <: BuiltinToolMsg      # kind "move"
    message::Message
end

mutable struct FetchToolMsg <: BuiltinToolMsg     # kind "fetch" (WebFetch)
    message::Message
end

# The ONE place a wire `kind` maps to a built-in type (build/replay), mirroring
# `mcp_msg_type`. Kinds with no special rendering + anything unknown → the
# generic fallback. Bash ("execute") never reaches here (it's a BashCall).
const BUILTIN_MSG_TYPES = Dict{String,DataType}(
    "edit"   => EditToolMsg,
    "read"   => ReadToolMsg,
    "search" => SearchToolMsg,
    "move"   => MoveToolMsg,
    "fetch"  => FetchToolMsg,
)
builtin_msg_type(kind::AbstractString) = get(BUILTIN_MSG_TYPES, kind, GenericToolMsg)

# …but the ACP `kind` is a coarse category and agents disagree about it: kimi
# tags BOTH `Grep` and `Glob` as kind "read" (verified on the wire), so keying
# on kind alone turns every search into a `ReadToolMsg` that then finds no file
# path and renders blank. The tool NAME is strictly more specific, so it wins
# when the agent gave one. Claude agrees on every entry here (its `Grep` already
# arrives as kind "search"), so this only ever REFINES a coarser kind.
const BUILTIN_NAME_TYPES = Dict{String,DataType}(
    "Read"         => ReadToolMsg,
    "Edit"         => EditToolMsg,
    "Write"        => EditToolMsg,
    "MultiEdit"    => EditToolMsg,
    "NotebookEdit" => EditToolMsg,
    "Grep"         => SearchToolMsg,
    "Glob"         => SearchToolMsg,
    "WebFetch"     => FetchToolMsg,
    AgentClientProtocol.CONTEXT_COMPACTION_TOOL => CompactionToolMsg,
)
builtin_msg_type(kind::AbstractString, name::AbstractString) =
    get(BUILTIN_NAME_TYPES, name, builtin_msg_type(kind))

# The tool name an ACP call carries, or "" — only the untyped fallback keeps one.
tool_call_name(::AgentClientProtocol.ToolCall) = ""
tool_call_name(tc::AgentClientProtocol.GenericTool) = tc.name

# ── Streamed-input parsing ──────────────────────────────────────────────────
# Parse the wire rawInput into the variant's TYPED fields. Called at build time
# AND per `tool_call_update` snap (the arguments stream in late), so every
# method must tolerate partial/empty dicts and only overwrite on real values.
apply_input!(::ToolMsg, ::AbstractDict) = nothing
apply_input!(m::GenericToolMsg, raw::AbstractDict) = (merge!(m.raw_input, raw); nothing)
function apply_input!(m::ReadToolMsg, raw::AbstractDict)
    # Agents name this argument differently — claude-agent-acp `file_path`, kimi
    # `path` (both verified on the wire) — and with the wrong key the card just
    # shows no file at all. `file_path` wins when an agent sends both.
    fp = get(raw, "file_path", get(raw, "path", nothing))
    fp isa AbstractString && !isempty(fp) && (m.file_path = String(fp))
    return nothing
end
# The file a Read or Edit call names. Live, `apply_input!` fills it from the
# streamed arguments. A call restored by a reload comes back without them; they
# are stored next to the chat (the tool's body in the history), read here on first use and
# kept. Without this a reopened chat's Read pictures lost their worker file:
# shown from inline base64, without "Set as chat icon", never the chat's icon.
function tool_file_path(m::Union{ReadToolMsg,EditToolMsg})
    chat = m.message.chat
    if isempty(m.file_path) && chat !== nothing
        raw = stored_raw_input(chat.history, tool_id(m))
        raw === nothing || apply_input!(m, raw)
    end
    return m.file_path
end

function apply_input!(m::EditToolMsg, raw::AbstractDict)
    # `file_path` (claude) vs `path` (kimi) — see `apply_input!(::ReadToolMsg, …)`.
    # kimi's `Edit`/`Write` otherwise diff correctly but against a nameless file.
    fp = get(raw, "file_path", get(raw, "path", nothing))
    fp isa AbstractString && !isempty(fp) && (m.file_path = String(fp))
    # Rebuild the diff from the edit's own input. Edit → old_string/new_string;
    # Write → `content` is the whole new file (empty old side); MultiEdit → the
    # first edit as a coarse but useful preview.
    os = get(raw, "old_string", nothing)
    os isa AbstractString && (m.old_string = String(os))
    ns = get(raw, "new_string", nothing)
    ns isa AbstractString && (m.new_string = String(ns))
    c = get(raw, "content", nothing)
    c isa AbstractString && (m.old_string = ""; m.new_string = String(c))
    edits = get(raw, "edits", nothing)
    if edits isa AbstractVector && !isempty(edits) && first(edits) isa AbstractDict
        e1 = first(edits)
        get(e1, "old_string", nothing) isa AbstractString && (m.old_string = String(e1["old_string"]))
        get(e1, "new_string", nothing) isa AbstractString && (m.new_string = String(e1["new_string"]))
    end
    return nothing
end
function apply_input!(m::SearchToolMsg, raw::AbstractDict)
    p = get(raw, "path", nothing)
    p isa AbstractString && !isempty(p) && (m.path = String(p))
    pat = get(raw, "pattern", nothing)
    pat isa AbstractString && !isempty(pat) && (m.pattern = String(pat))
    return nothing
end

# ── What a backgrounded task is doing, as ONE value ──────────────────────────
# A background task outlives the turn that launched it, and the user's view of
# it has three stages, not one. The pill used to vanish the instant the task
# itself finished — which is exactly when the interesting part starts, because
# the agent then auto-wakes to tell you what happened, and none of that was
# visible anywhere.
#
# One value with one transition function (`advance!`), so a pill can never be in
# two stages at once and every stage change has a single place it can happen.
# Every transition comes from a real signal:
#
#   Executing       the task is running.        → its own deterministic done
#                                                 signal (`work_done`: a bash's
#                                                 output-file fd-close, a
#                                                 subagent's transcript end_turn)
#   AwaitingReport  finished; the agent hasn't  → the agent starts a turn of its
#                   said anything about it yet.   own (`TurnStarted`)
#   Reporting       the agent is telling you    → that turn is over (ACP ends it
#                   about it.                     at its result), or the next
#                                                 user turn
#   Reported        done; leaves the bar.
abstract type BgPhase end
struct Executing      <: BgPhase end
struct AwaitingReport <: BgPhase; since::Float64; end
struct Reporting      <: BgPhase; since::Float64; end
struct Reported       <: BgPhase end

# How long a FINISHED task keeps its slot while waiting to be mentioned.
#
# This is a display bound, and it is deliberately the one timeout in this
# lifecycle. Everything about whether the WORK is done stays deterministic
# (`work_done`) — no timeout has any say in that. What needs bounding is how
# long we keep a slot for a task that finished and was never spoken about:
# waiting on an event that may simply never come is a latch, and a pill that
# sits there for an hour and a half is exactly what it looks like.
#
# Sized off the real wire: in the captured trace the agent auto-woke ~19s after
# the backgrounded work finished, so this is a bit over twice the observed
# latency. If the agent DOES start reporting inside the window the pill moves to
# `Reporting`, which this bound does not apply to: the agent's turn governs from
# there.
const REPORT_WAIT_SECONDS = 45.0

# How long `wait_rendered!` waits for the renderer to pass a stream marker before
# starting the turn regardless. The barrier drains frames already in hand, so it
# normally completes in milliseconds; this is deliberately far above that and
# still finite, because the failure it guards is a hang and an unbounded wait
# turns one stalled renderer into a permanently unusable chat.
const RENDER_BARRIER_SECONDS = 10.0


# The one-line stage description a pill shows next to its elapsed clock.
phase_note(::Executing)      = ""
phase_note(::AwaitingReport) = "finished — waiting for the agent"
phase_note(::Reporting)      = "agent reporting back"
phase_note(::Reported)       = ""

# A worker following a background task's output file for the chat (BonitoWorker
# file_watch.jl): new bytes and the end arrive when they happen, where the
# TaskBar's loop used to ask the worker every second and the worker scanned every
# process for each answer.
mutable struct BgWatch
    channel::Union{Nothing,WorkerLink.LinkChannel}
    active::Bool          # a watch runs, or is being opened
    done::Bool            # the writer closed the file / the subagent ended its turn
    ended_by::String      # the marker that ended a subagent's watch; "" otherwise
    ended_on::UInt        # objectid of the worker link a watch could not run on; 0 if none
    write_pending::Bool   # the output reaches disk within a second
end
BgWatch() = BgWatch(nothing, false, false, "", UInt(0), false)

mutable struct BashToolMsg <: ToolMsg
    message::Message
    command::String
    # Claude's human-readable summary of WHAT the command does ("Monitor
    # system load for 30 min"). Arrives late (streamed input); when present
    # it replaces the raw script as the pill/taskbar title — a multiline
    # one-liner monitor loop tells the user nothing.
    description::Union{String,Nothing}
    is_background::Bool
    # Background-task streaming (`run_in_background`): the agent's tool_call
    # "completes" the moment the command is LAUNCHED, but the shell keeps running.
    # The TaskBar's poll loop tails the agent's output file (`bg_output_path`,
    # from byte `bg_offset`), accumulates into `bg_text`, and `finished!`es the
    # task when the file's fd closes (shell exited). There is NO `bg_running`
    # flag — the task is live iff it's in the bar (`in_taskbar`/`task_bar`).
    bg_output_path::String
    bg_offset::Int
    bg_text::String
    # The chat's TaskBar while this background bash is live; `nothing` otherwise.
    # MEMBERSHIP IS LIVENESS — `push!`/`finished!` are the only mutators. Init
    # nothing (foreground bashes never enter the bar).
    task_bar::Union{TaskBar,Nothing}
    # Which of the three stages this task is in — see `BgPhase`.
    phase::BgPhase
    watch::BgWatch
end

BashToolMsg(message::Message; command = "", description = nothing,
            is_background = false) =
    BashToolMsg(message, command, description, is_background, "", 0, "",
                nothing, Executing(), BgWatch())

# A bash restored by a reload comes back without its command; the stored
# arguments (the tool's body in the history) carry it, as they do every other tool's.
function apply_input!(m::BashToolMsg, raw::AbstractDict)
    c = get(raw, "command", nothing)
    c isa AbstractString && !isempty(c) && (m.command = String(c))
    d = get(raw, "description", nothing)
    d isa AbstractString && !isempty(d) && (m.description = String(d))
    return nothing
end

# What the pill/taskbar shows for a bash: the human-readable description
# when claude sent one, else the ACP title (usually the raw command).
bash_display_title(b::BashToolMsg) =
    b.description === nothing || isempty(b.description) ? b.message.title : b.description

# One line of a subagent's live activity, kept on its parent `TaskToolMsg`.
# RAM-only: the feed is never persisted — `stamp_feed_summary!` leaves a
# one-line "N steps, finished HH:MM" trace in the persisted summary instead.
# `eid` is a per-feed sequence number the JS upserts by: consecutive text
# chunks coalesce into one entry, and a subagent tool's status update rewrites
# the entry that announced the tool (see note_activity!).
struct TaskActivityEntry
    eid::Int
    kind::Symbol        # :text | :thought | :tool
    tool_id::String     # subagent tool_call id ("" for text/thought)
    label::String       # one-line rendered summary (tool title / truncated text)
    status::String      # subagent tool status ("" for text/thought)
    at::Float64         # epoch seconds of the entry's last change
    # Raw accumulator behind `label` for coalescing text entries: `label` is
    # stripped/flattened, so appending the next chunk to IT would lose the
    # chunk-boundary whitespace. Capped a bit past the label limit — once the
    # label is full, further chunks can't change it anyway.
    raw::String
end

mutable struct TaskToolMsg <: ToolMsg
    message::Message
    description::String
    is_background::Bool
    task_name::Union{String,Nothing}      # SDK `name` — for SendMessage addressing
    # The subagent's OWN history: every step it has taken, in order. This is the
    # state the subagent owns — it is fed by its addressed updates
    # (`deliver_subagent!`) and nothing else reads or writes it.
    #
    # It used to be a 50-entry ring, which made "what has it done" unanswerable
    # for exactly the runs where the question matters: on a long subagent the
    # first hundred steps were gone by the time anyone looked, and a completion
    # update whose announcing entry had been evicted opened an empty row, which
    # evicted another titled entry, which cascaded until the feed rendered blank.
    # How much of it to SHOW is a display decision (`TASK_FEED_WIRE_LIMIT`); it
    # is not a reason to throw the data away.
    #
    # `activity_seq` numbers entries (the JS upserts by it and it feeds the
    # persisted "N steps" trace); `by_tool` maps a subagent tool_call id to its
    # row so a status flip rewrites in place instead of scanning the history.
    # `last_activity_at` records the last frame's time (bubble display). All feed
    # fields are guarded by the shared chat lock.
    activity::Vector{TaskActivityEntry}
    by_tool::Dict{String,Int}
    activity_seq::Int
    last_activity_at::Float64
    feed_summarized::Bool                 # stamp_feed_summary! ran (close is not once-only)
    # Poll target for a background subagent: the transcript `outputFile` handed
    # back by the async launch (captured in `update_from_snap!` from
    # `TaskCall.output_file`). The TaskBar's loop tails it for the fd-close that
    # marks the subagent ACTUALLY finished — the deterministic completion signal
    # the wire otherwise lacks (the tool_call is `completed` at launch, a lie).
    # "" until the launch ack; `bg_offset` is the read cursor. There is NO
    # `task_running` flag — the subagent is live iff it's in the bar (`task_bar`).
    bg_output_path::String
    bg_offset::Int
    # The chat's TaskBar while this background subagent is live; `nothing`
    # otherwise. MEMBERSHIP IS LIVENESS (`push!`/`finished!` the only mutators).
    # Init nothing.
    task_bar::Union{TaskBar,Nothing}
    # Which of the three stages this task is in — see `BgPhase`. Guarded by the
    # shared chat lock, like the rest of the message's mutable state.
    phase::BgPhase
    watch::BgWatch
    # The subagent's id from its launch ack (`TaskCall.agent_id`): what a
    # SendMessage that runs it again names (`revive_subagent!`). "" until then.
    agent_id::String
    # How many messages the chat had when this run of the subagent started (its
    # launch, or the SendMessage that revived it): the turn whose prompt holds
    # its answer for it (`holds_answer`).
    since_store::Int
end

TaskToolMsg(message::Message; description = "", is_background = false,
            task_name = nothing, agent_id = "", output_file = "") =
    TaskToolMsg(message, description, is_background, task_name,
                TaskActivityEntry[], Dict{String,Int}(), 0, time(), false, String(output_file), 0,
                nothing, Executing(), BgWatch(), String(agent_id), 0)

# MCP tool calls (`mcp__<server>__<tool>`). One TYPE per BonitoMCP tool, so all
# behavior dispatches on the type — the raw `tool_name` is consulted in exactly
# ONE place (`mcp_msg_type`, at build time), never at a call site. `MCPToolMsg`
# is abstract; shared MCP behavior (server badge, tool_key, path hint, the
# `executed`-input preview) dispatches on it. `JuliaEvalCall` groups the two
# code-running eval tools that share the code/⊗/⏱ affordances. Each concrete
# type composes `Message` and carries its OWN typed arguments, parsed from the
# streamed rawInput by `apply_input!` — the bare `tool_name` string lives only
# on the unknown-tool fallback (for the known tools the TYPE is the name, see
# `tool_key`).
abstract type MCPToolMsg <: ToolMsg end
abstract type JuliaEvalCall <: MCPToolMsg end   # bt_julia_eval / bt_julia_continue

mutable struct GenericMCPToolMsg <: MCPToolMsg  # third-party MCP tools + fallback
    message::Message
    server::String                # "bonitoagents" / "playwright" / …
    tool_name::String             # bare name (without `mcp__<server>__`)
    raw_input::Dict{String,Any}   # unknown tool ⇒ untyped args (path-hint probing)
end
GenericMCPToolMsg(message::Message, server, tool_name) =
    GenericMCPToolMsg(message, server, tool_name, Dict{String,Any}())

mutable struct ShowToolMsg <: MCPToolMsg        # bt_show
    message::Message
    server::String
    path::String                  # the shown file — feeds the ✎ affordance
    caption::String               # what the agent says it shows (`title`); "" without one
end
ShowToolMsg(message::Message, server) = ShowToolMsg(message, server, "", "")

mutable struct JuliaEvalToolMsg <: JuliaEvalCall     # bt_julia_eval
    message::Message
    server::String
    code::String                  # the code being executed (live preview + Code section)
    env_path::String              # project env; "" ⇒ ephemeral temp session
    timeout::Union{Float64,Nothing}   # soft checkpoint cadence; nothing ⇒ default
    # The OTHER worker this runs on (`bt_julia_eval(worker = …)`, remote_eval.jl);
    # "" ⇒ the chat's own. Shown prominently on the card: code running on another
    # machine is something the user must be able to see at a glance.
    worker::String
    # The Output section's text, for the card's whole life: the rolling stdout
    # window while the eval runs (`eval_stream_loop!` drains the MCP's forwarded
    # stream), then the complete output on completion. An Observable so the
    # section is MOUNTED ONCE and updated in place — see `eval_body_dom`.
    stream_text::Observable{String}
    stream_task::Union{Task,Nothing}
    # Taken by both writers of `stream_text`, the tail (`append_tail!`, on its
    # own thread) and the complete output (`eval_result!`), so that the complete
    # output is the last word.
    stream_lock::ReentrantLock
    # What the terminal result IS, `nothing` until it lands: a DESCRIPTION
    # (`(kind = :ref | :upgrade | :outdated, …)`, see `eval_result!`), never a
    # node — the message is shared by every tab and each builds its own
    # (`eval_result_node`). Its own slot so the body never re-renders to grow one.
    result::Observable{Any}
    # `bt_julia_eval(background = true)`: the call returns at once and its own
    # result is only the start notice; the run's output arrives later.
    background::Bool
    # The run this eval started (eval_runs.jl), once the chat heard of it. A run
    # keeps its card live past the tool call: `is_live`, the task bar and the
    # live output tail all follow the run, not the call.
    run::Union{ChatRun,Nothing}
    # The chat's TaskBar while the run is in it (membership IS liveness, as for
    # a background bash); `nothing` otherwise.
    task_bar::Union{TaskBar,Nothing}
    # Persisted to the history already: a run's card can be closed by its tool call
    # and again when the run ends, and history must hold it once.
    closed::Bool
end
JuliaEvalToolMsg(message::Message, server) =
    JuliaEvalToolMsg(message, server, "", "", nothing, "",
                     Observable(""), nothing, ReentrantLock(), Observable{Any}(nothing), false, nothing, nothing, false)

mutable struct JuliaContinueToolMsg <: JuliaEvalCall # bt_julia_continue
    message::Message
    server::String
    code::String                  # continue carries none — stays "" (shared render path)
    env_path::String
    timeout::Union{Float64,Nothing}
    worker::String
    stream_text::Observable{String}
    stream_task::Union{Task,Nothing}
    stream_lock::ReentrantLock
    result::Observable{Any}
    run::String                   # the run it continues (`run = "r4"`); "" ⇒ by env
end
JuliaContinueToolMsg(message::Message, server) =
    JuliaContinueToolMsg(message, server, "", "", nothing, "",
                         Observable(""), nothing, ReentrantLock(), Observable{Any}(nothing), "")

mutable struct JuliaInterruptToolMsg <: MCPToolMsg   # bt_julia_interrupt
    message::Message
    server::String
    env_path::String              # which session it SIGINTs; "" ⇒ the active one
    worker::String                # on which worker; "" ⇒ the chat's own
    run::String                   # the run it stops (`run = "r4"`); "" ⇒ by env
end
JuliaInterruptToolMsg(message::Message, server) =
    JuliaInterruptToolMsg(message, server, "", "", "")

mutable struct JuliaRestartToolMsg <: MCPToolMsg     # bt_julia_restart
    message::Message
    server::String
    env_path::String
    worker::String
end
JuliaRestartToolMsg(message::Message, server) =
    JuliaRestartToolMsg(message, server, "", "")

mutable struct JuliaListSessionsToolMsg <: MCPToolMsg # bt_julia_list_sessions
    message::Message
    server::String
end

mutable struct JuliaWaitToolMsg <: MCPToolMsg         # bt_julia_wait
    message::Message
    server::String
    runs::Vector{String}          # the runs it waits on; empty ⇒ every open run
    until::String                 # "all" | "any"
end
JuliaWaitToolMsg(message::Message, server) = JuliaWaitToolMsg(message, server, String[], "all")

# One job as a `bt_process` result reports it (BonitoAgents' `public_process_result`).
# `process_reply` is the one place that format is decoded (managed_processes.jl).
struct ProcessJob
    id::String
    label::String
    status::String
    argv::Vector{String}
    cwd::String
    worker::String
    pid::Int
    exitcode::Union{Int,Nothing}
    signal::Union{Int,Nothing}
    started::Float64
    finished::Union{Float64,Nothing}
    error::String
    control_error::String         # a stop request the worker could not carry out
    output::String                # the tail or byte range the call asked for
    output_bytes::Int             # everything the job has written so far
    wait_reason::String           # "exited" | "timeout" | "message"; "" unless a wait
end

struct ProcessJobList             # `action = "list"`, newest first
    jobs::Vector{ProcessJob}
end

mutable struct ProcessToolMsg <: MCPToolMsg           # bt_process, bt_sudo, bt_ssh
    message::Message
    server::String
    tool::String                  # which of them
    action::String                # "" until the arguments stream in; "sudo" / "ssh" for those
    job_id::String
    label::String                 # the call's own, then the job's from the result
    argv::Vector{String}
    seconds::Union{Float64,Nothing}                   # how long a wait may block
    worker::String                # the worker the call names; "" ⇒ its job's, else the chat's
    reply::Union{ProcessJob,ProcessJobList,Nothing}   # nothing until decoded
end
ProcessToolMsg(message::Message, server, tool = "bt_process") =
    ProcessToolMsg(message, server, String(tool), tool_action(tool), "", "", String[], nothing, "", nothing)
# bt_sudo and bt_ssh do one thing each, so their calls name no action.
tool_action(tool) = tool == "bt_sudo" ? "sudo" : tool == "bt_ssh" ? "ssh" : ""

mutable struct JsonToolMsg <: MCPToolMsg              # answers with one JSON blob
    message::Message
    server::String
    tool_name::String             # several tools share this card; see MCP_MSG_TYPES
end
# `bt_rules`: JSON like the dev tools, and a rule the agent proposes is drawn as a
# card on which the user accepts or dismisses it (rules.jl).
mutable struct RulesToolMsg <: MCPToolMsg
    message::Message
    server::String
    tool_name::String
end

# `bt_share`: the link it made, to open, copy, and for an app to pin (shares.jl).
mutable struct ShareToolMsg <: MCPToolMsg
    message::Message
    server::String
end

# Text that becomes a tool's title: one line without backticks, because the history
# keeps a title on one line between backticks.
one_line_title(t::AbstractString) = String(strip(replace(replace(t, '`' => ""), r"\s+" => " ")))

# Streamed-argument parsing for the typed MCP variants (see `apply_input!` above).
function apply_input!(m::GenericMCPToolMsg, raw::AbstractDict)
    merge!(m.raw_input, raw)
    return nothing
end
function apply_input!(m::ShowToolMsg, raw::AbstractDict)
    p = get(raw, "path", nothing)
    p isa AbstractString && !isempty(p) && (m.path = String(p))
    t = get(raw, "title", nothing)
    if t isa AbstractString
        caption = one_line_title(t)
        isempty(caption) || (m.caption = caption)
    end
    return nothing
end
function apply_input!(m::ProcessToolMsg, raw::AbstractDict)
    a = get(raw, "action", nothing)
    a isa AbstractString && !isempty(a) && (m.action = String(a))
    id = get(raw, "id", nothing)
    id isa AbstractString && !isempty(id) && (m.job_id = String(id))
    l = get(raw, "label", nothing)
    l isa AbstractString && !isempty(l) && (m.label = String(l))
    argv = get(raw, "argv", nothing)
    argv isa AbstractVector && (m.argv = [String(x) for x in argv if x isa AbstractString])
    d = get(raw, "destination", nothing)
    d isa AbstractString && !isempty(d) && isempty(m.label) && (m.label = "ssh " * d)
    s = get(raw, "seconds", nothing)
    s isa Real && (m.seconds = Float64(s))
    w = get(raw, "worker", nothing)
    w isa AbstractString && !isempty(strip(w)) && (m.worker = String(strip(w)))
    return nothing
end
apply_input!(m::JuliaEvalCall, raw::AbstractDict) = apply_eval_input!(m, raw)
function apply_input!(m::JuliaEvalToolMsg, raw::AbstractDict)
    apply_eval_input!(m, raw)
    get(raw, "background", false) === true && (m.background = true)
    return nothing
end
function apply_eval_input!(m::JuliaEvalCall, raw::AbstractDict)
    c = get(raw, "code", nothing)
    c isa AbstractString && !isempty(c) && (m.code = String(c))
    e = get(raw, "env_path", nothing)
    e isa AbstractString && !isempty(e) && (m.env_path = String(e))
    t = get(raw, "timeout", nothing)
    t isa Real && (m.timeout = Float64(t))
    w = get(raw, "worker", nothing)
    w isa AbstractString && !isempty(strip(w)) && (m.worker = String(strip(w)))
    return nothing
end
function apply_input!(m::JuliaContinueToolMsg, raw::AbstractDict)
    apply_eval_input!(m, raw)
    r = get(raw, "run", nothing)
    r isa AbstractString && !isempty(strip(r)) && (m.run = String(strip(r)))
    return nothing
end
function apply_input!(m::JuliaWaitToolMsg, raw::AbstractDict)
    r = get(raw, "runs", nothing)
    r isa AbstractVector && (m.runs = [String(x) for x in r if x isa AbstractString])
    u = get(raw, "until", nothing)
    u isa AbstractString && (m.until = String(u))
    return nothing
end
function apply_input!(m::Union{JuliaInterruptToolMsg,JuliaRestartToolMsg}, raw::AbstractDict)
    e = get(raw, "env_path", nothing)
    e isa AbstractString && !isempty(e) && (m.env_path = String(e))
    w = get(raw, "worker", nothing)
    w isa AbstractString && !isempty(strip(w)) && (m.worker = String(strip(w)))
    return nothing
end

# The ONE place a raw MCP tool name maps to a message type (build/replay). Unknown
# tools (any third-party MCP server) fall back to `GenericMCPToolMsg`.
const MCP_MSG_TYPES = Dict{String,DataType}(
    "bt_julia_eval"          => JuliaEvalToolMsg,
    "bt_julia_continue"      => JuliaContinueToolMsg,
    "bt_julia_interrupt"     => JuliaInterruptToolMsg,
    "bt_julia_restart"       => JuliaRestartToolMsg,
    "bt_julia_list_sessions" => JuliaListSessionsToolMsg,
    "bt_julia_wait"          => JuliaWaitToolMsg,
    "bt_show"                => ShowToolMsg,
    "bt_process"             => ProcessToolMsg,
    "bt_sudo"                => ProcessToolMsg,
    "bt_ssh"                 => ProcessToolMsg,
    # Every dev tool, `bt_progress` and `bt_history` answer through BonitoMCP's `dev_result`.
    "bt_progress"            => JsonToolMsg,
    "bt_history"             => JsonToolMsg,
    "bt_rules"               => RulesToolMsg,
    "bt_share"               => ShareToolMsg,
    "bt_dev_inspect"         => JsonToolMsg,
    "bt_dev_logs"            => JsonToolMsg,
    "bt_dev_memory"          => JsonToolMsg,
    "bt_dev_control"         => JsonToolMsg,
    "bt_dev_timings"         => JsonToolMsg,
    "bt_dev_console"         => JsonToolMsg,
)
mcp_msg_type(tool_name::AbstractString) = get(MCP_MSG_TYPES, tool_name, GenericMCPToolMsg)

"""
    resolve_mcp_tool(name) -> (server, tool) or nothing

Recover `(server, tool)` from whatever an agent calls one of OUR MCP tools, or
`nothing` when the string names no tool we know.

Every ACP agent labels MCP tools differently, and only claude-agent-acp states
the name outright (`_meta.claudeCode.toolName`), so a tool that renders as a
typed card under Claude Code fell back to a bare generic card everywhere else.
Verified against the real binaries driving the real `btworker` server:

  claude-agent-acp  `_meta.claudeCode.toolName` = "mcp__btworker__bt_julia_eval"
  kimi 0.29.2       no `_meta`; title           = "mcp__btworker__bt_julia_eval"
  opencode          no `_meta`; title           = "btworker_bt_julia_eval"

The `mcp__<server>__<tool>` form is unambiguous and already split in the ACP
layer. OpenCode's `<server>_<tool>` is NOT: with a single underscore joining two
names that both contain underscores, nothing in the string says where the split
is. It becomes decidable only HERE, against `MCP_MSG_TYPES` — the tools we can
actually render — so we anchor on a known tool name as the suffix and treat
whatever precedes the separator as the server. Anything else stays `nothing` and
renders exactly as it does today.
"""
function resolve_mcp_tool(name::AbstractString)
    s = startswith(name, "mcp__") ? chop(name; head = 5, tail = 0) : SubString(name, 1)
    isempty(s) && return nothing
    haskey(MCP_MSG_TYPES, s) && return ("", String(s))   # bare tool name, no prefix
    for tool in keys(MCP_MSG_TYPES), sep in ("__", "_")
        suffix = sep * tool
        endswith(s, suffix) || continue
        server = chop(s; tail = ncodeunits(suffix))
        isempty(server) && continue          # no server segment ⇒ not this shape
        return (String(server), tool)
    end
    return nothing
end

# What the agent called this tool: the explicit name when it gave one, else the
# ACP title (which is where the non-claude agents put it).
agent_tool_label(tc::AgentClientProtocol.GenericTool) =
    isempty(tc.name) ? tc.title : tc.name

# Uniform MCP construction: the known types don't store the tool name (the TYPE
# is the identity); only the unknown-tool fallback keeps it as data.
#
# The TITLE is overwritten with the tool's own name on the way through, because
# the agent's label for the same tool is not stable and not ours: claude writes
# a human sentence, kimi `mcp__btworker__bt_julia_eval`, opencode
# `btworker_bt_julia_eval`, codex `mcp.btworker.bt_julia_eval`. That made one
# tool read as four different things depending on the backend — with the server
# already shown as its own badge, the label was pure noise. Once we have
# resolved a call to a tool we KNOW, its identity is ours to state, so a
# `bt_julia_eval` card says `bt_julia_eval` whoever ran it. Tools we don't
# resolve keep the agent's title (see `pretty_tool_title`).
function build_mcp_msg(T::Type{<:MCPToolMsg}, message::Message, server, tool_name)
    message.title = String(tool_name)
    return T(message, String(server))
end
function build_mcp_msg(T::Type{<:Union{GenericMCPToolMsg,JsonToolMsg,RulesToolMsg,ProcessToolMsg}}, message::Message, server, tool_name)
    message.title = String(tool_name)
    return T(message, String(server), String(tool_name))
end

# What a reopened chat rebuilds from its history (`load_history`). An MCP card
# with nothing live behind it comes back typed, so its body looks as it did;
# every other MCP call stays generic. The kept title is kept, not reset to the
# tool's name.
restored_tool_msg(kind::AbstractString, name::AbstractString, message::Message) =
    restored_tool_msg(mcp_msg_type(name), kind, name, message)
# A subagent comes back as one, with what its launch result said, so a
# SendMessage after the restart can put it back in the bar (`revive_subagent!`).
function restored_tool_msg(kind::AbstractString, name::AbstractString, message::Message,
                           history::ChatHistory)
    name == "Task" || return restored_tool_msg(kind, name, message)    # a TaskToolMsg's `tool_key`
    stored = tool_body(history, message.id)
    stored === nothing && return TaskToolMsg(message)
    input = get(stored, "rawInput", Dict{String,Any}())
    resp = get(stored, "toolResponse", Dict{String,Any}())
    return TaskToolMsg(message; description = String(get(input, "description", "")),
                       is_background = get(input, "run_in_background", false) === true,
                       agent_id = String(get(resp, "agentId", "")),
                       output_file = String(get(resp, "outputFile", "")))
end
restored_tool_msg(::Type{<:MCPToolMsg}, kind, name, message) =
    builtin_msg_type(kind, name)(message)
function restored_tool_msg(T::Type{<:Union{ProcessToolMsg,JsonToolMsg,RulesToolMsg,ShareToolMsg}}, kind, name, message)
    title = message.title
    m = build_mcp_msg(T, message, "", name)
    m.message.title = title
    return m
end

"""
    snap_title(b, wire_title) -> String

The title a tool header should show after `wire_title` arrived on a snap.

Agents RENAME a call mid-flight (kimi swaps the tool name for a sentence,
codex leaves its dotted wire name), so taking the wire title at face value
would undo the identity `build_mcp_msg` just established on the very next
frame. A resolved MCP tool keeps its own name; everything else follows the
agent.
"""
snap_title(::ToolMsg, wire_title::AbstractString) = String(wire_title)
snap_title(b::MCPToolMsg, ::AbstractString)       = tool_key(b)
snap_title(b::ShowToolMsg, ::AbstractString)      = show_title(b)

# A shown file is named by what the agent said it shows, else by the file's
# name; its full path is the title's tooltip and link (bonitoagents.js).
show_title(m::ShowToolMsg) =
    !isempty(m.caption) ? m.caption : !isempty(m.path) ? basename(m.path) : tool_key(m)

# ── Shared-header accessors ─────────────────────────────────────────────────
# Every ToolMsg variant COMPOSES the shared bubble state as `m.message`; these
# are the generic read paths (writers mutate `m.message.field` directly).
tool_id(m::ToolMsg)          = m.message.id
tool_kind(m::ToolMsg)        = m.message.kind
tool_title(m::ToolMsg)       = m.message.title
tool_status(m::ToolMsg)      = m.message.status
tool_summary(m::ToolMsg)     = m.message.summary
tool_started_at(m::ToolMsg)  = m.message.started_at
tool_finished_at(m::ToolMsg) = m.message.finished_at
tool_chat(m::ToolMsg)        = m.message.chat

# Message id across ALL ChatMsg variants (tools compose it; the rest carry it
# flat) — for generic code like the orphan sweep and taskbar logging.
msg_id(m::ToolMsg) = m.message.id
msg_id(m::ChatMsg) = m.id

mutable struct ThoughtMsg <: ChatMsg
    id::String
    text::String
    chat::Union{ChatModel,Nothing}
    # Same semantics as `AgentMsg.in_flight` — orphan-sweep target + makes
    # `close` idempotent (so a session-died sweep can't double-persist).
    in_flight::Bool
end
ThoughtMsg(id::AbstractString, text::AbstractString) = ThoughtMsg(String(id), String(text), nothing, false)
ThoughtMsg(chat::ChatModel, text::AbstractString)    = ThoughtMsg(string(uuid4()), String(text), chat, true)

# TodoWrite stays a top-level ChatMsg (NOT under ToolMsg) because it arrives
# as its own `Plan` wire variant — distinct from the `tool_call` channel —
# and is the canonical LiveTracking message (each new PlanUpdate ABSORBS into
# the previous bubble; see `absorb!` further down).
mutable struct TodoListMsg <: ChatMsg
    id::String                            # synthetic UUID, used by JS for DOM keying
    entries::Vector{PlanEntry}
    started_at::Float64
    finished_at::Union{Float64,Nothing}
    chat::Union{ChatModel,Nothing}
    # The chat's TaskBar while this list is live; `nothing` once finalized.
    # MEMBERSHIP IS LIVENESS (`push!`/`finished!` the only mutators). Init nothing.
    task_bar::Union{TaskBar,Nothing}
    # Contents stripped from this list's display: finished carry-over from the
    # previously finalized list. Claude keeps ONE cumulative todo list per
    # session and re-sends every crossed-off item with each new task's plan
    # updates — without this a fresh list opens pre-filled with the whole
    # session's history. Established once at creation (`process_todo!`); an
    # item resurfacing as OPEN work un-hides (and its later completion shows).
    hidden::Set{String}
end
TodoListMsg(id, entries, started_at, finished_at, chat, task_bar) =
    TodoListMsg(id, entries, started_at, finished_at, chat, task_bar, Set{String}())
TodoListMsg(id, entries, started_at, finished_at, chat) =
    TodoListMsg(id, entries, started_at, finished_at, chat, nothing)
TodoListMsg(entries::Vector{PlanEntry}) =
    TodoListMsg(string(uuid4()), entries, time(), nothing, nothing)
TodoListMsg(chat::ChatModel, entries) =
    TodoListMsg(string(uuid4()), collect(PlanEntry, entries), time(), nothing, chat)

# ── Trait helpers ──────────────────────────────────────────────────────────
# A live tool message is one whose `status` hasn't yet hit a terminal state.
# The tool pill's pulsing glow + the taskbar slot both subscribe to this.
is_live(m::ToolMsg) =
    tool_finished_at(m) === nothing && !(tool_status(m) in ("completed", "failed"))
# A background bash's tool_call "completes" at LAUNCH but the shell runs on, so
# liveness is NOT the tool_call status. Membership IS liveness: a Bash/Task
# that's in the bar is live — the bubble keeps pulsing (taskbar slot + timer
# stay) until the bar `finished!`es it on the output file's fd-close. The `||`
# status clause covers the sub-second window before `push!` (and foreground
# tools that never enter the bar) — when done: not in the bar AND terminal.
is_live(m::Union{BashToolMsg,TaskToolMsg}) = in_taskbar(m) ||
    (tool_finished_at(m) === nothing && !(tool_status(m) in ("completed", "failed")))
# `finished_at` flips to non-nothing inside `try_absorb_todo!` once the
# absorbed entries become all-done — `is_live` checking that field is what
# lets the next TodoWrite start a fresh bubble instead of absorbing into
# the just-finished list. While entries are still in flight we trust
# claude's per-item status to drive the live decision.
is_live(t::TodoListMsg) =
    t.finished_at === nothing &&
    any(e -> e.status in ("pending", "in_progress"), t.entries)
is_live(::ChatMsg) = false

# (There is no `is_turn_orphan` / `sweep_turn_orphans!` any more. It scanned the
# whole store at end-of-turn and INFERRED, from a message's status, that its
# author had gone away. Nothing needs inferring: a message ends when its own
# stream ends, and every `process_update!` closes its bubble in a `finally` —
# which cannot be skipped, so the "an exception got past the close" case it was
# written for did not exist. The one real hole was a single statement sitting
# OUTSIDE that try (`pin_tool!`); it is inside now. When the connection dies,
# ACP's `close_turn!` force-fails every live tool and seals the plan, the drain
# loops end, and the finallys run. See `seal_live_todo!` for the todo half.)

# A background-or-streamy task that deserves a taskbar slot. Default false;
# Bash with `run_in_background`, Task/Agent with `run_in_background`, and
# TodoListMsg opt in.
is_taskbar_item(t::BashToolMsg) = t.is_background
is_taskbar_item(t::TaskToolMsg) = t.is_background
is_taskbar_item(::TodoListMsg)  = true
is_taskbar_item(::ChatMsg)      = false

# ── Pin-board maintenance (see taskbar.jl) ──────────────────────────────────
# All mutations go through these two: read-modify-write under the chat lock,
# the Observable assignment OUTSIDE it (listeners — JS bridges — must never
# run while we hold the lock).
# ── Taskbar membership: the bar is the SINGLE source of truth for "live" ─────
# `push!(taskbar, task)` and `finished!(task)` are the ONLY mutators. A task IS
# live iff it's in the bar (`in_taskbar`); `task_bar` on the message is both the
# membership marker and the handle it removes itself through. No pin/unpin, no
# `msgs_store` scan — the TaskBar owns its own poll loop (see taskbar.jl), which
# asks each task `isdone` and `finished!`es it.
in_taskbar(::ChatMsg)      = false
in_taskbar(m::BashToolMsg) = m.task_bar !== nothing
in_taskbar(m::TaskToolMsg) = m.task_bar !== nothing
in_taskbar(m::TodoListMsg) = m.task_bar !== nothing

# The chat's single shared TaskBar (source of truth for what's live).
chat_taskbar(chat::ChatModel) = shared(chat).taskbar
is_pinned(chat::ChatModel, id::AbstractString) =
    any(t -> msg_id(t) == id, shared(chat).taskbar.items[])

# Enter the bar (become live): add to the live set, mark membership, make sure
# the bar's poll loop is running.
function Base.push!(bar::TaskBar, m::Union{BashToolMsg,TaskToolMsg,TodoListMsg,JuliaEvalToolMsg,SupervisedTask})
    added = false
    @lock bar.lock let
        if !any(t -> t === m, bar.items[])
            bar.items[] = push!(copy(bar.items[]), m)
            added = true
        end
    end
    m.task_bar = bar
    added && log_task_lifecycle(m, "added", "launched")
    ensure_running!(bar)
    return m
end

# Leave the bar (become done): finalize the bubble (persist + emit, per type),
# then drop from the live set and clear membership. Idempotent.
function finished!(m::Union{BashToolMsg,TaskToolMsg,TodoListMsg,JuliaEvalToolMsg,SupervisedTask}; reason::String = "finished")
    bar = m.task_bar
    bar === nothing && return nothing
    m.task_bar = nothing
    stop_watch!(m)
    log_task_lifecycle(m, "removed", reason)
    try
        finalize!(m)
    catch e
        @warn "finalize! failed" id = msg_id(m) exception = (e, catch_backtrace())
    end
    @lock bar.lock begin
        bar.items[] = filter(t -> t !== m, bar.items[])
    end
    return nothing
end

taskbar_item_for(m::ToolMsg)     = tool_taskbar_item(tool_chat(m), m)
taskbar_item_for(m::TodoListMsg) = todo_taskbar_item(m)

# ── isdone: each message type owns "what being done means" ───────────────────
# The TaskBar's loop (taskbar.jl) calls this once a second per live task. Only
# background tasks are ever IN the bar (see `is_taskbar_item`), so these read the
# per-type DETERMINISTIC completion signal — never `is_background`, never a
# `task_running`/`bg_running` flag (membership is the one liveness truth).
# A todo list is done when every entry is terminal or no turn is open (asked of
# `open_turns`): there is no "plan ended" frame, so an abandoned list never gets
# all-terminal.
function isdone(m::TodoListMsg)
    all(e -> !(e.status in ("pending", "in_progress")), m.entries) && return true
    chat = m.chat
    chat === nothing && return false        # a replayed card: no session to ask
    c = client(chat.agent)
    # An unbound chat has no turn to have ENDED, so nothing here is over. (A
    # session that dies is covered without this: the connection's teardown seals
    # the plan in ACP.)
    c === nothing && return false
    return isempty(AgentClientProtocol.open_turns(c))
end

# For a BACKGROUND task, leaving the bar is the end of a three-stage story, not
# the moment the task itself stopped — the agent still has to come back and tell
# you what happened, and that used to be invisible because the pill vanished
# first. `work_done` is the task's own deterministic finish (below); `advance!`
# turns it into the phase change; `isdone` is only true once the whole story is
# over. See `BgPhase`.
const BackgroundMsg = Union{BashToolMsg,TaskToolMsg}
taskbar_dismiss_only(::TaskToolMsg) = true
isdone(m::BackgroundMsg) = (advance!(m); m.phase isa Reported)

function log_task_lifecycle(m, event::String, reason::String)
    chat = m isa ToolMsg ? tool_chat(m) : m.chat
    project_id = chat === nothing ? "" : chat.project_id
    worker_id = chat === nothing ? nothing : bg_worker_id(chat.state, chat)
    consumer = chat === nothing ? nothing : shared(chat).main_consumer[]
    cli = consumer === nothing ? (chat === nothing ? nothing : client(chat.agent)) : consumer.client
    session_id = cli === nothing ? "" : cli.session_id
    connection_id = cli === nothing ? "" : string(objectid(cli))
    @info "task lifecycle" project_id worker_id session_id connection_id task_id = msg_id(m) kind = nameof(typeof(m)) event reason
    return nothing
end

# Background launch requests have already completed, so ACP closing its live
# requests cannot finish these. End them when their owning session ends, after
# its buffered tool updates have drained. A detached WorkerLink keeps that
# session open and deliberately does not take this path.
function interrupt_background_tasks!(chat::ChatModel; reason::String = "agent_session_ended")
    bar = chat_taskbar(chat)
    tasks = lock(() -> copy(bar.items[]), bar.lock)
    for m in tasks
        m isa BackgroundMsg || continue
        if m.phase isa Executing
            m.message.status = "failed"
            m.message.summary = "Interrupted: agent session ended"
            note_background!(chat, "$(bg_note_name(m)) ended with the previous agent session, " *
                                   "before it finished. It is not running, and no result will come.")
        end
        m.phase = Reported()
        finished!(m; reason)
    end
    return nothing
end

"""
    revive_subagent!(chat, agent_id)

A SendMessage ran the background subagent `agent_id` again: its card goes back
into the bar until this run ends. The run writes on in the same transcript, after
the end of the runs before it, so the watch follows it from the transcript's end.
"""
revive_subagent!(::Nothing, ::AbstractString) = nothing
function revive_subagent!(chat::ChatModel, agent_id::AbstractString)
    s = shared(chat)
    t = subagent_card!(s, agent_id)
    revived = t === nothing ? :unknown : lock(s.lock) do
        # A run that still works goes on: the SendMessage reached it while it
        # worked. One that ended can still be in the bar, waiting for the
        # agent's report on it: the new run takes its slot.
        in_taskbar(t) && t.phase isa Executing && return nothing
        isempty(t.bg_output_path) && return :no_transcript
        t.message.chat === nothing && (t.message.chat = s)
        stop_watch!(t)
        t.phase = Executing()
        t.watch = BgWatch()
        t.bg_offset = -1
        t.since_store = length(s.msgs_store)
        t.feed_summarized = false
        t.message.status = "in_progress"
        t.message.finished_at = nothing
        return t
    end
    if revived isa TaskToolMsg
        chat_emit(chat, Dict{String,Any}("type" => "tool_update", "id" => tool_id(revived),
            "status" => "in_progress", "summary" => revived.message.summary,
            "background" => true, "taskbar" => true))
        push!(chat_taskbar(chat), revived)
    elseif revived !== nothing
        @warn "a SendMessage ran a background agent again that the bar cannot follow" project_id = chat.project_id agent_id why = revived
    end
    return nothing
end

"""
    subagent_card!(chat, agent_id) -> Union{TaskToolMsg,Nothing}

The card of background subagent `agent_id`: the one in the chat that names it,
else its launch rebuilt from the tool body the history kept, added to the chat.
A card becomes history only when it leaves the bar, so a chat that ended while
the subagent ran (a closed chat before 2026-12-09, a server that went down) has
no card for it, and a SendMessage after the reopen found none to revive: the
chat sat busy on the held answer until the subagent ended (2026-12-09).
"""
function subagent_card!(chat::ChatModel, agent_id::AbstractString)
    s = shared(chat)
    found = lock(s.lock) do
        i = findlast(t -> t isa TaskToolMsg && t.agent_id == agent_id, s.msgs_store)
        i === nothing ? nothing : s.msgs_store[i]::TaskToolMsg
    end
    found === nothing || return found
    id = subagent_launch(s.history, agent_id)
    id === nothing && return nothing
    card = restored_tool_msg("think", "Task",
        Message(id, "think", "Task", "", "completed", "", time(), time(), s), s.history)
    card.message.title = card.description
    return send!(s, card)
end

# ── Telling the agent what became of its background work ─────────────────────
# Claude tells the agent when a background task finishes, fails or is stopped (a
# task notification), but not when it ends any other way: a subagent an
# interrupt took down, the tasks of a session that ended. The agent then waits
# on work that is gone: it waited 17 minutes on such a subagent, then learned
# from `TaskStop` that it did not exist (2026-10-20). Those endings are said
# here, in one note per batch once the agent is idle, like finished Julia runs
# (`deliver_run_notes!`).
const BG_NOTE_BATCH_S = 3.0

bg_note_name(m::TaskToolMsg) =
    "Background agent \"$(isempty(m.description) ? tool_title(m) : m.description)\"" *
    (isempty(m.bg_output_path) ? "" : " ($(splitext(basename(m.bg_output_path))[1]))")
bg_note_name(m::BashToolMsg) =
    "Background command \"$(something(m.description, first(m.command, 80)))\""

function note_background!(chat::ChatModel, line)
    notes = shared(chat).bg_notes
    @lock notes.lock begin
        # The same ending can be announced twice before the note goes out; say it once.
        line isa AbstractString ? push!(notes.lines, String(line)) : (line in notes.lines || push!(notes.lines, line))
        notes.notifier === nothing &&
            (notes.notifier = Base.errormonitor(@async deliver_bg_notes!(shared(chat))))
    end
    return nothing
end

# What a line of a note says when the note goes out; `nothing` once it is no news.
note_line(line::String) = line

function deliver_bg_notes!(chat::ChatModel)
    notes = chat.bg_notes
    try
        sleep(BG_NOTE_BATCH_S)
        while chat_open(chat)
            if chat.busy_active[]
                wait_idle(chat)
                continue
            end
            # Taken with the notifier, so a line added from now on starts the next note.
            lines = @lock notes.lock let
                taken = copy(notes.lines)
                empty!(notes.lines)
                notes.notifier = nothing
                taken
            end
            # A line can be news no more by now (`note_line`): a note of nothing is not sent.
            said = filter!(!isnothing, Any[note_line(l) for l in lines])
            isempty(said) && return nothing
            note = UserMsg(chat, join(said, "\n"))
            note.auto = true
            send_message!(chat, note)
            return nothing
        end
    finally
        @lock notes.lock begin
            notes.notifier === current_task() && (notes.notifier = nothing)
        end
    end
    return nothing
end

# The one transition function. Only ever moves forward, so a late poll can't
# rewind a pill, and a task whose work finishes while the agent is ALREADY
# mid-report goes straight to `Reporting` rather than flashing through the
# waiting stage.
function advance!(m::BackgroundMsg)
    # A finished task that nobody ever mentioned gives its slot back. Checked
    # first, so this runs on the bar's own 1 Hz poll.
    ph = m.phase
    if ph isa AwaitingReport && time() - ph.since > REPORT_WAIT_SECONDS
        m.phase = Reported()
        return m.phase
    end
    m.phase isa Executing || return m.phase
    work_done(m) || return m.phase
    # Stopped before it finished: nobody tells the agent, so there is no report
    # to wait for.
    if interrupted(m)
        m.message.status = "failed"
        m.message.summary = "Interrupted before it finished"
        m.phase = Reported()
        chat = tool_chat(m)
        chat === nothing || note_background!(chat, "$(bg_note_name(m)) was interrupted before it " *
            "finished. It is not running, and no result will come. What it did so far is in its " *
            "transcript: $(m.bg_output_path)")
        return m.phase
    end
    chat = tool_chat(m)
    reporting = chat !== nothing && agent_turn_open(chat)
    m.phase = reporting ? Reporting(time()) : AwaitingReport(time())
    return m.phase
end

# The agent started a turn of its own: everything already waiting to be reported
# on is now being reported on. We do NOT claim WHICH task the agent is talking
# about: the wire doesn't say (its prose carries no tool id), and guessing by
# counting live tasks is exactly the heuristic this codebase removed. The stage
# describes the CHAT's relationship to its background work.
function report_started!(m::BackgroundMsg)
    m.phase isa AwaitingReport && (m.phase = Reporting(time()))
    return m.phase
end

# The agent's turn ended (or a new user turn drew a boundary): anything past its own
# work is finished for good and leaves the bar on the next poll.
function report_finished!(m::BackgroundMsg)
    (m.phase isa AwaitingReport || m.phase isa Reporting) && (m.phase = Reported())
    return m.phase
end
# A background bash's `"completed"` is HONEST — the bg signal is the output file
# ("Output is being written to: …"), so we tail it for the fd-close (shell exit).
# No file yet ⇒ still launching (stay) unless it already reached a terminal
# status (a failed/inline launch that produced no file) ⇒ done.
work_done(m::BashToolMsg) =
    isempty(m.bg_output_path) ? (tool_status(m) in ("completed", "failed")) : output_done(m)
# A background subagent is done ONLY on a signal we can trust — no timeouts, no
# staleness heuristic, no guessing. Verified against a live claude-agent-acp agent:
#   • the parent tool_call goes `completed` ~1s after launch (the launch ACK,
#     `pending → completed`) while its parentToolUseId ACTIVITY keeps flowing for
#     dozens more frames — so `status`/`finished_at` are LIES here and are IGNORED;
#   • the transcript `outputFile`'s fd is written APPEND-PER-LINE, so it reads
#     "closed" between every write — an fd-close is NOT completion (it fires in the
#     first inter-write gap while the subagent is very much alive).
# The honest signal is the transcript CONTENT: the subagent's FINAL response ends
# its turn with `"stop_reason":"end_turn"` (intermediate tool steps are "tool_use"),
# and it lands EXACTLY when the subagent finishes (verified: end_turn appeared in
# the outputFile ~2s before the main agent relayed the subagent's result). A
# subagent stopped before that ends with an interruption entry instead
# (`SUBAGENT_STOPPED_MARKER`), as final as `end_turn`. A missing /
# still-streaming file, or a feed mid-tool-loop, has neither ⇒ the pill stays
# live (until one appears or ⊗ stop). No `outputFile` at all ⇒ no wire
# done-signal ⇒ stays until ⊗ stop.
work_done(m::TaskToolMsg) = !isempty(m.bg_output_path) && output_done(m)

# ── Following the output file ────────────────────────────────────────────────
# The chat's worker follows the file and says when it changes and when the task
# ended (BgWatch), so done is a field read here.
function output_done(m::BackgroundMsg)
    m.watch.done && return true
    watch_output!(m)
    return false
end

# A subagent ends its turn with this on its final message: `end_turn` appears
# once, so its presence in the transcript is the deterministic "finished".
const SUBAGENT_DONE_MARKER = "\"stop_reason\":\"end_turn\""
# A subagent stopped before that (the user's Stop interrupts the background
# subagents with the turn) ends its transcript with this entry instead, also
# "…for tool use" mid-tool, and writes nothing after it. claude-agent-acp says
# nothing about it on the wire, and no completion reaches the agent: with only
# `end_turn` to go on, its pill ran on for good (2026-10-20, and the 45
# interrupted transcripts on the desktop all end at this line). Unescaped
# quotes, so text quoting it inside a tool result cannot match.
const SUBAGENT_STOPPED_MARKER = "\"text\":\"[Request interrupted by user"

watch_header(m::BashToolMsg) = Dict{String,Any}("kind" => "watch_file", "path" => m.bg_output_path,
                                                "offset" => m.bg_offset, "until" => "closed")
# `marker` for a worker from before `markers`, which follows `end_turn` only.
watch_header(m::TaskToolMsg) = Dict{String,Any}("kind" => "watch_file", "path" => m.bg_output_path,
                                                "offset" => m.bg_offset, "until" => "marker",
                                                "marker" => SUBAGENT_DONE_MARKER,
                                                "markers" => [SUBAGENT_DONE_MARKER, SUBAGENT_STOPPED_MARKER])

interrupted(m::TaskToolMsg) = m.watch.ended_by == SUBAGENT_STOPPED_MARKER
interrupted(::BashToolMsg) = false

"""
    watch_output!(m)

Have the chat's worker follow `m`'s output file, unless a watch runs already.
While the worker is offline the bar's next look tries again. A watch that ended
without the end, or a worker too old to watch, is tried again only on the
worker's next link (`BgWatch.ended_on`): asking the same link again would fail
the same way, every second.
"""
function watch_output!(m::BackgroundMsg)
    w = m.watch
    w.active && return nothing
    chat = tool_chat(m)
    chat === nothing && return nothing
    state = chat.state
    wid = bg_worker_id(state, chat)
    wid === nothing && return nothing
    worker = get(state.workers[], wid, nothing)
    (worker !== nothing && isopen(worker)) || return nothing
    link = lock(() -> get(state.worker_links, wid, nothing), state.lock)
    (link === nothing || objectid(link) == w.ended_on) && return nothing
    if !can(worker, "watch_file")
        w.ended_on = objectid(link)
        @warn "background task: its worker runs a build without watch_file; it stays in the bar until it is stopped or the worker updates" worker = worker.name id = tool_id(m)
        return nothing
    end
    # A revived subagent is followed from its transcript's end (`revive_subagent!`).
    # A worker from before that reads it from the start, where the end of the
    # previous run would end the watch at once.
    if m.bg_offset < 0 && !can(worker, "watch_file_end")
        w.ended_on = objectid(link)
        @warn "background task: its worker runs a build that cannot follow a revived agent; it stays in the bar until it is stopped or the worker updates" worker = worker.name id = tool_id(m)
        return nothing
    end
    w.active = true
    Base.errormonitor(@async follow_output!(m, chat, wid, objectid(link)))
    return nothing
end

function follow_output!(m::BackgroundMsg, chat::ChatModel, wid::AbstractString, link_id::UInt)
    w = m.watch
    ended = "the worker closed the watch"
    try
        ch = open_worker_channel(chat.state, wid, watch_header(m); priority = 2)
        w.channel = ch
        # A task that left the bar while the channel opened.
        m.task_bar === nothing && return close(ch)
        for frame in ch
            msg = decode_control(frame)
            # Where a watch from the end began: a watch opened again goes on there.
            haskey(msg, "start") && (m.bg_offset = Int(msg["start"]))
            haskey(msg, "chunk") && output_arrived!(m, chat, String(msg["chunk"]), Int(msg["offset"]))
            if get(msg, "done", false) === true
                m.bg_offset = Int(get(msg, "offset", m.bg_offset))
                w.ended_by = String(get(msg, "marker", ""))
                w.done = true
            end
        end
    catch e
        # The link died, or the worker could not open the watch.
        (e isa WebSockets.WebSocketError || e isa WorkerUnreachableError ||
         e isa WorkerLink.LinkDead || e isa ErrorException) || rethrow()
        ended = sprint(showerror, e)
    finally
        w.channel = nothing
        w.active = false
    end
    if !w.done && m.task_bar !== nothing
        w.ended_on = link_id
        @warn "background task: the worker stopped following its output; following it again on the worker's next link" id = tool_id(m) path = m.bg_output_path reason = ended
    end
    return nothing
end

function output_arrived!(m::BashToolMsg, chat::ChatModel, chunk::String, offset::Int)
    m.bg_text *= chunk
    m.bg_offset = offset
    stream_bg_update!(chat, m)
    return nothing
end
output_arrived!(::TaskToolMsg, ::ChatModel, ::String, ::Int) = nothing

# The task left the bar: the worker can stop following it.
function stop_watch!(m::BackgroundMsg)
    ch = m.watch.channel
    ch === nothing || close(ch)
    return nothing
end
stop_watch!(::Any) = nothing

# ── finalize!: persist + emit the final bubble state as a task leaves the bar ─
# Persist and emit the terminal state, preserving interruption failures and
# explicit dismissal summaries. The launch acknowledgement alone says nothing
# about whether the background work finished.
function finalize!(m::TaskToolMsg)
    h = m.message
    h.status in ("completed", "failed") || (h.status = "completed")
    close(m)
    h.chat === nothing || chat_emit(h.chat, Dict{String,Any}(
        "type" => "tool_update", "id" => h.id, "status" => h.status,
        "summary" => h.summary,
        "finished_at" => h.finished_at === nothing ? time() : h.finished_at))
    return nothing
end
function finalize!(m::BashToolMsg)
    h = m.message
    model = h.chat
    model === nothing && return nothing
    h.status == "failed" || (h.status = "completed")
    h.finished_at === nothing && (h.finished_at = time())
    n = bg_line_count(m)
    h.status == "failed" || (h.summary = "done · $n line$(n == 1 ? "" : "s")")
    write_bg_content!(model.history, m)
    try
        append_block(model.chat_session, m)
    catch e
        @warn "append_tool for finished bg task failed" id = h.id exception = e
    end
    chat_emit(model, Dict{String,Any}("type" => "tool_update", "id" => h.id,
        "status" => h.status, "summary" => h.summary,
        "finished_at" => h.finished_at))
    return nothing
end
function finalize!(m::TodoListMsg)
    chat = m.chat
    chat === nothing && return nothing
    s = shared(chat)
    s.live_todo[] === m && (s.live_todo[] = nothing)
    m.finished_at === nothing && (m.finished_at = time())
    send!(chat, m)                        # render the finalized list as history
    append_block(chat.chat_session, m)
    return nothing
end

# (There is NO "pin policy" to decide. Membership is `is_taskbar_item`, and it
# is a FACT about the tool — `run_in_background` on a bash or a Task, or a todo
# list. Nothing is admitted because it happens to be slow.
#
# The old `pin_immediately` was the other thing: every tool joined the bar if it
# was still running after 3 seconds. That is a guess, and it guessed wrong in
# both directions — a slow foreground `Read` took a slot it had no business in
# (seen live, sitting there for an hour and a half), while the bar stopped
# meaning "background work". It had already lost its caller; the methods and
# their 3-second story are now gone with it. A long-running `bt_julia_eval` is
# deliberately NOT here either: it blocks the agent, it is not detached work.)

taskbar_label(b::ToolMsg)     = first(pretty_tool_title(tool_title(b)))
taskbar_icon(b::ToolMsg)      = tool_icon(tool_kind(b))
taskbar_label(b::BashToolMsg) = first(pretty_tool_title(bash_display_title(b)))

# Live slot label (taskbar.jl calls this per clock tick): re-derive from the
# message under the shared lock, so a bash's human description — which streams in
# AFTER the pill is pinned — replaces the raw command without a re-pin. The bar's
# 1 Hz clock is the tick; this is why `refresh_pin!` (a re-emit that KeyedList
# ignored for same-key slots anyway) is gone.
taskbar_slot_label(m::ToolMsg, _fallback) =
    tool_chat(m) === nothing ? taskbar_label(m) :
        lock(() -> taskbar_label(m), shared(tool_chat(m)).lock)

# `taskbar_dyn_key(msg)` — a cheap fingerprint of the slot's CHANGING content
# (see taskbar.jl); folded into the KeyedList key so a change re-renders the slot
# (clean remove+insert), while the elapsed timer (not here) stays JS-driven.
# The PHASE rides in the key too: a pill that moves from running to "waiting for
# the agent" to "agent reporting back" must re-render, and nothing else about it
# changes at that moment.
taskbar_dyn_key(m::BashToolMsg) =
    string(taskbar_slot_label(m, ""), "|", phase_note(m.phase))
# Subagent: the activity feed (count + latest label) — both facts off the wire.
# Folding them into the key means the bar's 1 Hz `items` re-emit re-renders the
# pill's activity one-liner whenever a new frame lands. The elapsed timer is NOT
# here (it's the JS ticker; a key change every second would churn).
taskbar_dyn_key(m::TaskToolMsg) =
    tool_chat(m) === nothing ? string(length(m.activity), "|", phase_note(m.phase)) :
    @lock shared(tool_chat(m)).lock begin
        string(length(m.activity), ":", isempty(m.activity) ? "" : last(m.activity).label,
               "|", phase_note(m.phase))
    end
taskbar_dyn_key(m::TodoListMsg) =
    m.chat === nothing ? "" :
    lock(() -> join(("$(e.content)=$(e.status)" for e in m.entries), "|"), shared(m.chat).lock)

function tool_taskbar_item(chat::ChatModel, b::ToolMsg)
    s = shared(chat)
    # 0-based store index → deterministic click-to-scroll anchor. Stable:
    # the store is append-only.
    idx = @lock s.lock let
        i = findfirst(m -> m === b, s.msgs_store)
        i === nothing ? -1 : i - 1
    end
    TaskbarItem(tool_id(b), :tool, taskbar_icon(b), taskbar_label(b);
                started = tool_started_at(b), stoppable = true, msg_index = idx,
                source = b)
end

# Taskbar current-activity hook (declared in taskbar.jl, which is included before
# this file): a pinned subagent Task pill shows the feed's latest one-liner next
# to its elapsed clock — a FACT off the wire. Returns the label, or `nothing` when
# the pill has no feed line to show. No staleness/"is it dead?" guess: with no
# deterministic done-signal the pill just stays until fd-close or ⊗ stop.
has_activity_feed(::TaskToolMsg) = true
function taskbar_activity(m::TaskToolMsg, ::Float64)
    is_live(m) || return nothing
    # Past its own work, the feed's last line is stale — what matters is where
    # the handover has got to, so the phase speaks instead.
    note = phase_note(m.phase)
    isempty(note) || return note
    chat = tool_chat(m)
    label = chat === nothing ?
        (isempty(m.activity) ? "" : last(m.activity).label) :
        lock(() -> isempty(m.activity) ? "" : last(m.activity).label, shared(chat).lock)
    isempty(label) ? nothing : label
end

# A background bash has no activity feed, but it has the same three stages, so
# it gets the same one-liner once its command is done.
has_activity_feed(::BashToolMsg) = true
function taskbar_activity(m::BashToolMsg, ::Float64)
    is_live(m) || return nothing
    note = phase_note(m.phase)
    isempty(note) ? nothing : note
end

# A background task enters the bar the moment it's recognized as one
# (`is_taskbar_item` — background bash / subagent). `push!` is the only way in;
# the bar's own loop takes it out. Foreground tools don't get a slot.
function pin_tool!(chat::ChatModel, b::ToolMsg)
    is_taskbar_item(b) && push!(chat_taskbar(chat), b)
    return nothing
end

# (No `refresh_pin!`: a late label change — a bash's human description — is
# picked up by the slot's reactive label (`taskbar_slot_label`) on the next
# clock tick. Re-emitting `items` did nothing anyway, since KeyedList keeps the
# same slot instance for a survivor key.)

# Tool kind → icon
const TOOL_ICONS = Dict(
    "read" => "📄",
    "edit" => "✏️",
    "delete" => "🗑️",
    "move" => "📦",
    "search" => "🔍",
    "execute" => "⌨️",
    "think" => "💭",
    "fetch" => "🌐",
    "other" => "⚙",
)

tool_icon(kind) = get(TOOL_ICONS, kind, "⚙")

# claude-agent-acp labels MCP tool calls with their raw wire name,
# `mcp__<server>__<tool>` (e.g. `mcp__bonitoagents__bt_julia_eval`). That's
# noise in the chat header — strip the `mcp__<server>__` prefix so the
# header reads `bt_julia_eval`. Returns `(pretty_title, server)`; `server`
# is "" for non-MCP tools. The non-greedy server capture stops at the
# first `__`, so tool names keeping single underscores survive intact.
function pretty_tool_title(title::AbstractString)
    m = match(r"^mcp__(.+?)__(.+)$", title)
    m === nothing && return (String(title), "")
    return (String(m.captures[2]), String(m.captures[1]))
end

# Short summary shown on the collapsed tool header (before expand). The heuristic
# keys on the ACP `kind` (a Bash call is kind "move"/"execute"/…, an MCP call is
# "other", …), so it ALWAYS dispatches on `builtin_msg_type(kind)` — NOT the
# message's own type (a Bash `mv` is a `BashToolMsg` but wants the move summary).
# That type doubles as the "summary kind" tag; each kind that wants a tailored,
# at-a-glance summary opts in, everything else falls to `content_summary_default`.
# `content` may be empty (opening tool_call before any result streamed in).
#   edit:   one file → "name · +A −R";  many → "K files · +A −R" (lines added, removed)
#   search: count of result rows that look like grep hits
#   move:   "src → dst" extracted from the content text
#   fetch:  domain of the URL extracted from the content
#   else:   first ```julia line (eval calls), otherwise line / byte count
function content_summary_default(content::AbstractVector)
    isempty(content) && return ""
    # MCP eval tools whose first text block is a fenced ```julia code block —
    # show the first code line (bt_julia_eval → "x = 1 + 2", not "5 lines · …").
    if content[1] isa TextContent
        m = match(r"^\s*```julia\r?\n(.*?)\r?\n```"s, content[1].text)
        if m !== nothing
            first_line = strip(split(String(m.captures[1]), '\n')[1])
            if !isempty(first_line)
                return length(first_line) > 50 ?
                       SubString(first_line, 1, prevind(first_line, 50)) * "…" :
                       first_line
            end
        end
    end
    for c in content
        if c isa TextContent
            n = count('\n', c.text) + 1
            b = sizeof(c.text)
            return n <= 1 ? "$(b) bytes" : "$(n) lines · $(b) bytes"
        elseif c isa DiffContent
            return basename(c.path)
        elseif c isa AgentClientProtocol.ResourceLink
            # Same as a diff's: name the file. Without it a codex image view
            # summarises to nothing at all, since a link carries no text.
            path = AgentClientProtocol.resource_link_path(c)
            return basename(path === nothing ? c.name : path)
        end
    end
    return ""
end

content_summary(::Type{<:ToolMsg}, content::AbstractVector) = content_summary_default(content)

# The lines an edit adds and removes, from the line diff its body shows (a net
# count said "0 lines" for a 25-line rewrite).
function content_summary(::Type{EditToolMsg}, content::AbstractVector)
    diffs = [c for c in content if c isa DiffContent]
    isempty(diffs) && return content_summary_default(content)
    removed = added = 0
    for d in diffs
        r, a = diff_counts(diff_ops(something(d.old_text, ""), d.new_text))
        removed += r
        added += a
    end
    counts = "+$(added) −$(removed)"
    return length(diffs) == 1 ? "$(basename(diffs[1].path)) · $(counts)" :
                                "$(length(diffs)) files · $(counts)"
end

function content_summary(::Type{SearchToolMsg}, content::AbstractVector)
    text = join((c.text for c in content if c isa TextContent), "\n")
    hits = isempty(text) ? 0 :
           count(line -> match(r"^[^\s:]+:\d+[:\-]", line) !== nothing, split(text, '\n'))
    hits == 0 && return content_summary_default(content)
    return "$hits $(hits == 1 ? "match" : "matches")"
end

function content_summary(::Type{MoveToolMsg}, content::AbstractVector)
    text = join((c.text for c in content if c isa TextContent), "\n")
    m = match(r"([\S]+)\s*(?:->|→|to)\s*([\S]+)", text)
    m === nothing && return content_summary_default(content)
    return "$(basename(m.captures[1])) → $(basename(m.captures[2]))"
end

function content_summary(::Type{FetchToolMsg}, content::AbstractVector)
    text = join((c.text for c in content if c isa TextContent), "\n")
    m = match(r"https?://([^/\s]+)", text)
    m === nothing && return content_summary_default(content)
    return String(m.captures[1])
end

# Header info shipped to JS at message-create time. Full content is NOT
# included — JS asks via requestToolRender(id), Julia loads the persisted
# ACP params from disk and ships the rendered DOM via Bonito.dom_in_js.
#
# Exception: edit tools embed a small "preview" HTML snippet in the header
# itself so the user can skim what changed without expanding the body.
# `history` is needed so we can read the kept DiffContent; pass `nothing` when
# there is none (preview is then omitted).
#
# Dispatches on the abstract `ToolMsg` — the four header fields plus
# `started_at` / `finished_at` are shared across every concrete variant.
# Subtype-specific augmentations (e.g. the `server` badge for `MCPToolMsg`)
# patch the dict in their own dispatch arm below.
# Stable per-tool filter key, the identity the message-type filter toolbar
# groups by. The ACP tool NAME, not the title (a Bash title is the literal
# command line). Reloads land as `GenericToolMsg` with the persisted key in
# `name` (see `append_tool`); pre-name chats fall back to the ACP kind.
tool_key(m::BuiltinToolMsg) =
    isempty(m.message.name) ? m.message.kind : m.message.name
tool_key(::BashToolMsg)     = "Bash"
tool_key(::TaskToolMsg)     = "Task"
# Known MCP tools: the TYPE is the name — no string field needed. Only the
# unknown-tool fallback carries the wire name as data.
tool_key(m::Union{GenericMCPToolMsg,JsonToolMsg,RulesToolMsg}) = m.tool_name
tool_key(m::ProcessToolMsg)          = m.tool
tool_key(::ShowToolMsg)              = "bt_show"
tool_key(::ShareToolMsg)             = "bt_share"
tool_key(::JuliaEvalToolMsg)         = "bt_julia_eval"
tool_key(::JuliaContinueToolMsg)     = "bt_julia_continue"
tool_key(::JuliaInterruptToolMsg)    = "bt_julia_interrupt"
tool_key(::JuliaRestartToolMsg)      = "bt_julia_restart"
tool_key(::JuliaListSessionsToolMsg) = "bt_julia_list_sessions"
tool_key(::JuliaWaitToolMsg)         = "bt_julia_wait"

# A card whose header depends on its call or result gets them back from the
# history when a reload rebuilt it. Default: nothing to restore.
restore_call!(::ToolMsg, ::Union{ChatHistory,Nothing}) = nothing

function tool_header_dict(m::ToolMsg, history::Union{ChatHistory,Nothing} = nothing)
    restore_call!(m, history)
    pretty_title, server = pretty_tool_title(tool_title(m))
    d = Dict{String,Any}(
        "type" => "tool",
        "id" => tool_id(m),
        "kind" => tool_kind(m),
        # Filter identity for the per-tool show/hide toolbar (see filterKey
        # in bonitoagents.js).
        "tool" => tool_key(m),
        "icon" => tool_icon(tool_kind(m)),
        "title" => pretty_title,
        # "" for non-MCP tools; the MCP server name otherwise so the JS
        # header can show it as a dim prefix badge.
        "server" => server,
        "status" => tool_status(m),
        "summary" => tool_summary(m),
        "started_at" => tool_started_at(m),
        # Only background-y tools deserve a taskbar slot. A regular Read in
        # `in_progress` pulses briefly but doesn't crowd the taskbar.
        "taskbar" => is_taskbar_item(m),
    )
    tool_finished_at(m) === nothing || (d["finished_at"] = tool_finished_at(m))
    augment_header!(d, m, history)
    return d
end

# Per-variant tweaks. The typed variants opt in to their extras here.
function augment_header!(d::Dict, m::BuiltinToolMsg, history::Union{ChatHistory,Nothing})
    # The real file path for claude's native tools (Read/Edit/Write title
    # display strings; the path is in raw_input.file_path) — feeds the ✎
    # editable derivation in augment_generic_header!.
    hint = tool_path_hint(m)
    hint === nothing || (d["path_hint"] = hint)
    augment_generic_header!(d, history)
end
function augment_header!(d::Dict, m::BashToolMsg, history::Union{ChatHistory,Nothing})
    m.is_background && (d["background"] = true)
    # Live bash always shows a stop (CSS hides it once the pill finishes).
    d["stoppable"] = true
    # History reload drops the in-RAM description — recover it from the
    # kept rawInput so old bash pills keep their readable title.
    if (m.description === nothing || isempty(m.description)) && history !== nothing
        ri = stored_raw_input(history, tool_id(m))
        if ri isa AbstractDict
            v = get(ri, "description", nothing)
            v isa AbstractString && !isempty(v) && (m.description = String(v))
        end
    end
    if m.description !== nothing && !isempty(m.description)
        d["title"] = m.description
        # The raw command stays inspectable without expanding: ship it for
        # the header tooltip.
        isempty(m.command) || (d["command"] = m.command)
    end
    augment_generic_header!(d, history)
end
function augment_header!(d::Dict, m::TaskToolMsg, history::Union{ChatHistory,Nothing})
    m.is_background && (d["background"] = true)
    d["stoppable"] = true
    d["dismiss_only"] = true
    m.task_name === nothing || (d["task_name"] = m.task_name)
    # Subagent-feed snapshot: a remounted / scrolled-back bubble rebuilds its
    # activity section from the header alone (live growth rides the
    # `task_activity` events). Copied under the shared lock — the feed is
    # mutated on the ACP dispatcher task as the subagent's updates arrive.
    # Only the tail ships (`TASK_FEED_WIRE_LIMIT`); the history itself is whole.
    tail(v) = length(v) <= TASK_FEED_WIRE_LIMIT ? copy(v) :
        v[(end - TASK_FEED_WIRE_LIMIT + 1):end]
    entries = tool_chat(m) === nothing ? tail(m.activity) :
        lock(() -> tail(m.activity), shared(tool_chat(m)).lock)
    if !isempty(entries)
        d["task_feed"] = [entry_wire(e) for e in entries]
        d["task_feed_total"] = m.activity_seq
    end
    augment_generic_header!(d, history)
end
# Mirrors BonitoMCP's DEFAULT_TIMEOUT / Pkg auto-disable (session.jl) so the
# badge shows what the server will actually do when no explicit timeout rides
# on the call.
# A background eval returns at once: there is no checkpoint to show.
eval_timeout_label(m::JuliaEvalToolMsg) = m.background ? nothing : checkpoint_label(m)
eval_timeout_label(m::JuliaContinueToolMsg) = checkpoint_label(m)
function checkpoint_label(m::JuliaEvalCall)
    m.timeout === nothing ||
        return m.timeout > 0 ? "$(round(Int, m.timeout))s" : "no timeout"
    return occursin(r"\bPkg\.", m.code) ? "no timeout" : "30s"
end

# Per-type input affordances shipped to the client — dispatched on the TYPE.
# claude-agent-acp STREAMS tool input, so `raw_input` is usually EMPTY on the
# initial `tool_call` and the real arguments ride a later `tool_call_update`;
# hence `mcp_input_extras!` is also called per-snap (`snap_header_extras!`), not
# only at header build time.
#
# (1) The eval code/timeout/⊗ affordances — only `JuliaEvalCall` (eval + continue).
eval_extras!(d::Dict, ::MCPToolMsg) = d
function eval_extras!(d::Dict, m::JuliaEvalCall)
    # Args not streamed in yet (both fields empty) ⇒ nothing to show.
    isempty(m.code) && isempty(m.env_path) && m.timeout === nothing && return d
    # Ship the code being executed so the client paints a compact preview while
    # the eval runs (the post-completion body renders the same code in Monaco).
    isempty(m.code) || (d["code"] = m.code)       # `continue` has none — that's fine
    lbl = eval_timeout_label(m)
    lbl === nothing || (d["timeout_s"] = lbl)
    d["stoppable"] = true                         # a JuliaEvalCall holds an eval in flight
    # Running on ANOTHER worker: the card wears its name as a badge.
    isempty(m.worker) || (d["worker"] = m.worker)
    # The client builds the eval card's Collapsable in compact-body mode (the
    # edit-tool mechanism): the body stays mounted, collapse is a HEIGHT cap
    # (~4 code lines) — so the "preview" is the real Monaco Code editor.
    d["compact_body"] = true
    # A run going on past its call keeps the card live (eval_runs.jl).
    run_header_extras!(d, m)
    return d
end

# (2) "What this tool is DOING", shown as the always-visible command preview
# (same block as the bash command) — the control tools have no output to show
# their action otherwise. Default: none. `env_path` streams in like every arg.
executed_preview(::MCPToolMsg) = nothing
mcp_env(m::Union{JuliaInterruptToolMsg,JuliaRestartToolMsg}) =
    (isempty(m.env_path) ? "the active session" : m.env_path) *
    (isempty(m.worker) ? "" : " on " * m.worker)
executed_preview(m::JuliaInterruptToolMsg)   =
    isempty(m.run) ? "interrupt (SIGINT) " * mcp_env(m) : "interrupt run " * m.run
executed_preview(m::JuliaRestartToolMsg)     = "restart (fresh process) " * mcp_env(m)
executed_preview(::JuliaListSessionsToolMsg) = "list active Julia sessions"
executed_preview(m::JuliaWaitToolMsg) =
    "wait for " * (isempty(m.runs) ? "every open run" : join(m.runs, ", ")) *
    (m.until == "any" ? " (the first to finish)" : "")

# A command on ANOTHER worker wears that worker's name as a badge, as an eval there does.
worker_badge!(d::Dict, ::MCPToolMsg) = d
function worker_badge!(d::Dict, m::ProcessToolMsg)
    isempty(m.worker) && return d
    chat = tool_chat(m)
    state = chat === nothing ? nothing : root_state(chat.state)
    p = state === nothing ? nothing : get(state.projects[], chat.project_id, nothing)
    p !== nothing && any(w -> w.worker_id == p.worker_id, workers_named(state, m.worker)) && return d
    d["worker"] = m.worker
    return d
end

# Both (1) and (2), for the header build AND every later snap.
function mcp_input_extras!(d::Dict, m::MCPToolMsg)
    eval_extras!(d, m)
    worker_badge!(d, m)
    jump_extras!(d, m)
    ex = executed_preview(m)
    ex === nothing || (d["command"] = ex)
    return d
end

function augment_header!(d::Dict, m::MCPToolMsg, history::Union{ChatHistory,Nothing})
    # Server already lives in `d` from `pretty_tool_title`, but the stored one
    # is more authoritative — prefer it. The title is the bare tool name (the
    # TYPE, via tool_key).
    isempty(m.server) || (d["server"] = m.server)
    d["title"] = snap_title(m, "")
    mcp_input_extras!(d, m)
    # Same typed auto-expand contract as the live tool_update path: a header
    # rebuilt for a FRESH page (reload, late scroll-in) must render the way
    # the live update did — an eval eager-mounts its body while running and
    # fully uncollapses once completed with a result descriptor. Without
    # this, a completed eval's live result embed only re-mounted after a
    # manual click post-reload (dead transcript where the live run showed
    # the result). Content via the render cache (disk fallback) — the
    # composed ToolMsg holds it on the inner Message, not as a field here.
    let content = tool_content_for_render(m, history)
        auto_expand_body(m, content) && (d["expand"] = true)
        auto_expand_full(m, content) && (d["expand_full"] = true)
        live_result_embed(m, content) && (d["live_embed"] = true)
    end
    # A path argument on the call (bt_show's `path`, …) feeds the ✎
    # editable derivation in augment_generic_header! below.
    hint = tool_path_hint(m)
    hint === nothing || (d["path_hint"] = hint)
    augment_generic_header!(d, history)
end

# `bt_show` auto-expand is shared across the generic tool variants and depends
# on the kept content, so it lives here once. Edit-tool previews used
# to be HTML strings emitted here too, but that "all `-` then all `+`" view
# was misleading and divergent from the body's diff. Edit tools now auto-mount
# their diffs as their body (see `auto_expand_body` for the eager-mount, and
# `diff_section` for the capped height); no separate HTML preview.
augment_generic_header!(d::Dict, ::Nothing) = d
function augment_generic_header!(d::Dict, history::ChatHistory)
    content = load_tool_content(history, d["id"])
    # bt_show references auto-expand the pill; inline image content
    # (Read on a PNG, …) only ships its mime — the client's Native
    # Images mode decides the depiction.
    has_show_reference(content) && (d["expand"] = true)
    mime = tool_media_mime(content)
    mime === nothing || (d["show_mime"] = mime)
    # A picture whose bytes are in the content: its size, for the body's
    # placeholder before the body arrives (measured_sizes.jl).
    size = tool_media_size(content)
    size === nothing || (d["media"] = [size...])
    # Path-link affordance: a file the plotpane Monaco editor can open
    # (the tool title renders as a clickable link). The in-RAM path
    # hint (live ToolMsg raw_input) takes precedence; the kept one
    # covers headers rebuilt after a history reload.
    if !haskey(d, "path_hint")
        hint = stored_path_hint(history, String(d["id"]))
        hint === nothing || (d["path_hint"] = hint)
    end
    ep = editable_path_from(d, content)
    if ep !== nothing
        d["editable"]  = true
        d["edit_path"] = ep
    end
    return d
end

# Extensions Monaco would just garble: archives, executables, model weights,
# fonts. Everything else — including extensionless files like Makefile/LICENSE
# and unknown extensions — is offered as text; a content-level NUL sniff catches
# what the extension check can't. `file_kind` (file_view.jl) consults this LAST,
# after the kinds that have a real viewer, so a `.pdf` or `.png` never reaches
# it. See `editor_openable` there for the predicate built on top.
const EDITOR_BINARY_EXTS = (".pdf", ".zip", ".tar", ".gz", ".tgz", ".bz2",
    ".xz", ".7z", ".exe", ".dll", ".so", ".dylib", ".bin", ".wasm", ".o",
    ".a", ".class", ".jar", ".ttf", ".otf", ".woff", ".woff2",
    ".eot", ".jld2", ".arrow", ".parquet", ".sqlite", ".db", ".h5",
    ".hdf5", ".npy", ".npz", ".pkl", ".gguf", ".onnx", ".pt", ".safetensors")

# Does a tool title look like a file path (vs a label like "bash", a
# sentence, or a URL)? Tools that operate on a file conventionally title
# themselves with that path.
function path_like_title(t::AbstractString)
    isempty(t) && return false
    occursin(r"^[a-z][a-z0-9+.-]*://"i, t) && return false   # URLs → fetch, not files
    occursin(' ', t) && return false                          # human sentences
    occursin('/', t) && return true
    return !isempty(splitext(t)[2])                           # bare "foo.jl"
end

# A path argument riding on an MCP tool call (bt_show's `path`, custom
# tools' `file`/`file_path`/…).
function mcp_path_hint(raw::AbstractDict)
    for k in ("path", "file_path", "file", "filename", "notebook_path")
        v = get(raw, k, nothing)
        v isa AbstractString && !isempty(v) && return String(v)
    end
    return nothing
end

tool_path_hint(::ToolMsg)          = nothing
tool_path_hint(m::GenericMCPToolMsg) = mcp_path_hint(m.raw_input)
tool_path_hint(m::GenericToolMsg)    = mcp_path_hint(m.raw_input)
tool_path_hint(m::Union{EditToolMsg,ReadToolMsg}) =
    isempty(m.file_path) ? nothing : m.file_path
tool_path_hint(m::SearchToolMsg)   = isempty(m.path) ? nothing : m.path
tool_path_hint(m::ShowToolMsg)     = isempty(m.path) ? nothing : m.path

# The worker-side file path a tool's ✎ "open this file" button targets.
# Sources, in priority order: a `bt_show` reference in the output, an edit
# tool's diff target, a path argument from the call's rawInput
# (`d["path_hint"]` — claude's Read/Edit/Write carry `file_path` there),
# or a title that IS a path. The title check is strict (`path_like_title`)
# because real agents title display strings — claude's Read is titled
# "Read CONVENTIONS.md", which is NOT a path; its real path arrives via
# rawInput. `nothing` ⇒ no button (no path found). There is deliberately NO
# kind filter: the viewer opens every file kind, so a bt_show of a PNG gets the
# button too, and clicking it opens the image in its own tab.
function editable_path_from(d::AbstractDict, content)
    ref = find_show_reference(content)
    p = ref === nothing ? nothing : parse_show_path(ref)
    if p === nothing && content isa AbstractVector
        for c in content
            if c isa AgentClientProtocol.DiffContent && !isempty(c.path)
                p = c.path
                break
            end
        end
    end
    if p === nothing
        hint = String(get(d, "path_hint", ""))
        isempty(hint) || (p = hint)
    end
    if p === nothing
        t = String(get(d, "title", ""))
        path_like_title(t) && (p = t)
    end
    p === nothing && return nothing
    return String(p)
end

# Split a UserMsg's text into (display_text, attachment_rel_paths) around the
# "[attached files in this message]" suffix `process_attachments!` appends.
# Deriving the list from the TEXT (rather than a struct field) means replayed
# history from the database — where the suffix is the persisted form — renders
# inline images exactly like a live send, with no migration.
function split_attachment_suffix(text::AbstractString)
    marker = "[attached files in this message]"
    r = findlast(marker, text)
    r === nothing && return (String(text), String[])
    rels = String[]
    for line in split(text[last(r)+1:end], '\n')
        l = strip(line)
        startswith(l, "- ") || continue
        rel = strip(l[3:end])
        # Claude Code appends "[Request interrupted by user]" (and other trailing
        # notes) onto the LAST attachment line with no newline. Attachment rels
        # never contain a space or '[', so keep only up to the first one — without
        # this the junked rel's extension is unrecognised and the all-or-nothing
        # gallery render (`msg_to_dict(::UserMsg)`) drops EVERY image in the
        # message to raw text on reload.
        rel = first(split(rel, r"[\s\[]"; limit = 2))
        isempty(rel) || push!(rels, String(rel))
    end
    isempty(rels) && return (String(text), String[])
    # prevind, not first(r)-1: the byte before '[' may be the tail of a
    # multi-byte character when user prose ends right at the marker.
    head = first(r) == 1 ? "" : text[1:prevind(text, first(r))]
    return (String(rstrip(head)), rels)
end

# Same shape used by msg_to_dict so the JS virtual-scroll renderer treats
# all messages uniformly. The `cwd` argument is only consulted for ToolMsg
# (to render the edit preview); other variants ignore it.
function msg_to_dict(m::UserMsg, ::Union{ChatHistory,Nothing} = nothing)
    d = Dict{String,Any}("type" => "user", "text" => m.text,
                         "queued" => m.queued, "queue_pos" => m.queue_pos,
                         "auto" => m.auto)
    # Attachments render in the bubble, images inline and other files as chips:
    # swap the raw suffix block for an `attachments` list the JS gallery
    # understands. The full text (with the suffix) still goes to the agent
    # prompt and the history untouched; only the wire/display form is split. A
    # message naming something that is not an attachment stays in text form.
    m.chat === nothing && return d
    pid = m.chat.project_id
    isempty(pid) && return d
    display, rels = split_attachment_suffix(m.text)
    atts = Any[]
    for rel in rels
        bn = basename(rel)
        is_attachment_name(bn) || continue
        mime = get(ATTACHMENT_MIME_BY_EXT, lowercase(lstrip(splitext(bn)[2], '.')), nothing)
        # An image shows inline; any other file is a chip that opens it.
        push!(atts, Dict{String,Any}(
            "url"  => "/attachment/$(pid)?file=$(HTTP.escapeuri(bn))",
            "name" => bn, "mime" => something(mime, ""), "kind" => mime === nothing ? "file" : "image"))
    end
    if !isempty(atts) && length(atts) == length(rels)
        d["text"] = display
        d["attachments"] = atts
    end
    return d
end

function msg_to_dict(m::AgentMsg, ::Union{ChatHistory,Nothing} = nothing)
    Dict{String,Any}("type" => "agent", "id" => m.id, "html" => ensure_html!(m))
end

# `empty`: no summary to open. Codex reports a compaction without one, and a
# running one has none yet.
msg_to_dict(m::SummaryMsg, ::Union{ChatHistory,Nothing} = nothing) =
    Dict{String,Any}("type" => "summary", "id" => m.id, "html" => ensure_html!(m),
                     "status" => m.status, "empty" => isempty(strip(m.text)))
msg_to_dict(m::NoteMsg, ::Union{ChatHistory,Nothing} = nothing) =
    Dict{String,Any}("type" => "note", "id" => m.id, "html" => markdown_html(m.text))

msg_to_dict(m::ToolMsg, history::Union{ChatHistory,Nothing} = nothing) = tool_header_dict(m, history)

# Thoughts are lazy-loaded: header carries only id + a size hint. JS asks for
# the body via requestThoughtRender(id) when the user expands the <details>.
# Avoids shipping potentially huge thinking transcripts on every range fetch.
function msg_to_dict(m::ThoughtMsg, ::Union{ChatHistory,Nothing} = nothing)
    n = count('\n', m.text) + 1
    Dict{String,Any}("type" => "thought", "id" => m.id,
        "summary" => "$n $(n == 1 ? "line" : "lines")")
end

function msg_to_dict(m::TodoListMsg, ::Union{ChatHistory,Nothing} = nothing)
    rows = join(["""<div class="bt-plan-entry">
        <span class="bt-plan-status">$(e.status == "completed" ? "✓" : e.status == "in_progress" ? "▶" : "○")</span>
        <span>$(e.content)</span></div>""" for e in m.entries])
    d = Dict{String,Any}("type" => "plan", "id" => m.id, "html" => rows,
        "started_at" => m.started_at, "live" => is_live(m),
        # Cheap label for the taskbar slot — "3/5 done" reads at a glance.
        "summary" => todolist_summary(m.entries))
    m.finished_at === nothing || (d["finished_at"] = m.finished_at)
    return d
end

function todolist_summary(entries)
    isempty(entries) && return "todos"
    done = count(e -> e.status == "completed", entries)
    return "$done/$(length(entries)) done"
end

# ── Header context meter ─────────────────────────────────────────────────────
# "21.8k/200k · 11% · \$0.42" off the shared `usage` observable (usage_update
# telemetry). Empty string until the first turn reports — the pill hides via
# CSS `:empty`.
fmt_tokens(n::Integer) =
    n >= 1_000_000 ? short_num(n / 1_000_000) * "M" :
    n >= 1_000     ? short_num(n / 1_000) * "k"     : string(n)
# "21.8" but "200", never "200.0".
short_num(x) = (r = round(x; digits = 1); isinteger(r) ? string(Int(r)) : string(r))

function usage_label(u)
    u === nothing && return ""
    parts = [string(fmt_tokens(u.used), "/", fmt_tokens(u.size))]
    u.size > 0 && push!(parts, string(round(Int, 100 * u.used / u.size), "%"))
    u.cost === nothing || push!(parts, string("\$", round(u.cost; digits = 2)))
    return join(parts, " · ")
end

# The meter's class follows how full the context window is, so "nearly out of
# context" shows as colour before anyone reads the number.
function usage_class(u)
    u === nothing && return "bt-header-usage bt-header-usage-empty"   # `usage_label` is ""
    u.size <= 0 && return "bt-header-usage"
    r = u.used / u.size
    r >= 0.9  && return "bt-header-usage bt-header-usage-high"
    r >= 0.75 && return "bt-header-usage bt-header-usage-warn"
    return "bt-header-usage"
end

# ── Edit-tool body sizing ────────────────────────────────────────────────────
# Each diff of an edit is a section (`diff_section`) EDIT_SUMMARY_LINES tall
# while the card is collapsed and EDIT_FULL_LINES once it is expanded (240 and
# 2000 px when they were Monaco editors), scrolling past that: a multi-edit call
# doesn't flood the chat, and a long diff is all there to scroll through.
const EDIT_SUMMARY_LINES = 13
const EDIT_FULL_LINES    = 111

# Tool-body rendering (Bonito DOM tree, includes BonitoBook MonacoEditor /
# DiffEditor instances). Called only when the user clicks expand; output is
# shipped to JS via Bonito.dom_in_js, which mounts the sub-DOM (Monaco etc.)
# inside the placeholder. Collapse on the JS side empties the placeholder; the
# sub-session ends with it, and BonitoBook disposes its editors then.

function detect_language(path::AbstractString)
    ext = lowercase(splitext(path)[2])
    ext == ".jl" && return "julia"
    ext in (".py", ".pyw") && return "python"
    ext in (".js", ".mjs", ".cjs") && return "javascript"
    ext in (".ts", ".tsx") && return "typescript"
    ext in (".md", ".markdown") && return "markdown"
    ext in (".html", ".htm") && return "html"
    ext == ".css" && return "css"
    ext == ".json" && return "json"
    ext in (".yml", ".yaml") && return "yaml"
    ext == ".toml" && return "toml"
    ext in (".sh", ".bash", ".zsh") && return "shell"
    ext in (".rs",) && return "rust"
    ext in (".go",) && return "go"
    return "plaintext"
end

# Console output (captured stdout / stderr / error backtraces) → a
# `Bonito.RichText` terminal block: ANSI escape codes become styled spans
# instead of literal `\e[31m` garbage, and the `terminal-output` class gives
# monospace `pre-wrap`. Wrapped in `.bt-console` so the chat can size it.
console_block(body::AbstractString) = DOM.div(Bonito.RichText(body); class="bt-console")
# Live variant: the text is an Observable, so the console is mounted once and
# updated in place for the eval's whole life. `map(identity, session, obs)` is
# the session-scoped bridge — the parent→child callback rides
# `session.deregister_callbacks`, so a closed tab doesn't leave one behind.
console_block(session::Session, body::Observable{String}) =
    DOM.div(map(Bonito.RichText, map(identity, session, body)); class="bt-console")

# A text that is exactly one fenced code block, as `(language, body)`; `nothing`
# for anything else.
function fenced_code(text::AbstractString)
    m = match(r"^\s*```(\w*)\r?\n(.*?)\r?\n```\s*$"s, text)
    return m === nothing ? nothing : (String(m.captures[1]), String(m.captures[2]))
end

# Render a single GENERIC tool-content text block (third-party tools whose
# text has no typed contract). This is text PRESENTATION, not protocol
# decoding: fenced code is standard markdown → Monaco; ANSI-bearing text →
# terminal pane; everything else → markdown. Our own eval wire carries no
# in-band shapes to recognize (contract v3: output text + descriptor).
function render_text_block(text::AbstractString)
    f = fenced_code(text)
    if f !== nothing
        lang, body = f
        return CodeView(body; language = isempty(lang) ? "plaintext" : lang)
    end
    Bonito.has_ansi_codes(text) && return console_block(text)
    return DOM.div(Markdown.parse(text), class="bt-tool-md")
end

# A section inside an already-expanded tool card, such as an eval's Code or
# Output: a `BonitoWidgets.Collapsible`. `label` is the always-visible heading;
# `preview` (optional) is dim text next to it.
#
# Clicking the header cycles [summary → full → collapsed → summary]. `summary_lines` is the height of the
# SUMMARY state (the restricted preview) in text lines — the body is capped
# to that height and SCROLLS (the scrollbar belongs to the section, not
# to its content), so nothing is ever clipped away: the summary is a window
# onto the full content, not a truncation. `pin_end` keeps that window
# pinned to the END (console panes — the newest output is what matters,
# streaming or done). The cap lives on the SECTION, never on the tool card —
# every section (and the result embed below them) stays reachable. `full_lines`
# caps the FULL state the same way. `label` is a heading string, or a node (an
# edit's file link).
function tool_subsection(label, body; preview::AbstractString = "",
                         summary_lines::Integer = 4, full_lines::Integer = 26,
                         state::Symbol = :summary, pin_end::Bool = false, console::Bool = false)
    state in (:full, :summary, :collapsed) ||
        throw(ArgumentError("a section's state must be :full, :summary or :collapsed, got $(state)"))
    header = Any[subsection_label(label)]
    isempty(preview) || push!(header, DOM.span(preview; class="bt-subsection-preview"))
    content = DOM.div(body; class = console ? "bt-subsection-body bt-subsection-console" : "bt-subsection-body")
    # Pin to the end once the subtree is parsed (inline JSCode children run right
    # after their surrounding DOM, the Bonito idiom for init steps), and KEEP it
    # pinned as the content grows: a running eval's stdout streams into this body
    # in place, and nothing else re-pins it (the JS `stream_tail` poke that used
    # to is gone). Only while the user is at the bottom, so scrolling up to read
    # stays put. Entering summary/full re-pins too.
    pin = pin_end ? js"""(() => {
        const b = $(content);
        if (!b) return;
        b.scrollTop = b.scrollHeight;
        let pinned = true;
        const atEnd = () => b.scrollTop + b.clientHeight >= b.scrollHeight - 8;
        b.addEventListener('scroll', () => { pinned = atEnd(); }, { passive: true });
        new MutationObserver(() => { if (pinned) b.scrollTop = b.scrollHeight; })
            .observe(b, { childList: true, subtree: true, characterData: true });
        b.parentElement.addEventListener('bw-collapsible-state', () => { b.scrollTop = b.scrollHeight; });
    })()""" : nothing
    return BonitoWidgets.Collapsible(header, isnothing(pin) ? content : Any[content, pin];
        expanded = state !== :collapsed,
        states = ["summary", "full"], state = state === :full ? "full" : "summary",
        class = "bt-subsection", header_class = "bt-subsection-summary",
        dataPinEnd = pin_end ? "1" : nothing,
        style = Styles("--bt-summary-lines" => string(summary_lines),
                       "--bt-full-lines" => string(full_lines)))
end

subsection_label(label::AbstractString) = DOM.span(label; class="bt-subsection-label")
subsection_label(label) = label

# Generic tool-body bridge: every tool type renders through `jsrender` so the
# `ToolRenderCommand` handler can hand the MESSAGE (not a pre-rendered Node) to
# `dom_in_js`. Most variants keep their existing `render_tool_body`; the eval
# pair (`JuliaEvalCall`) overrides this with its own `jsrender` below. With no
# live chat (replay/tests) there's nothing to render against, so emit a tiny
# placeholder.
Bonito.jsrender(session::Bonito.Session, m::ToolMsg) =
    tool_chat(m) === nothing ?
        Bonito.jsrender(session, Bonito.DOM.div("(tool)")) :
        Bonito.jsrender(session, render_tool_body(tool_chat(m).state, m, tool_chat(m).cwd,
            tool_chat(m).history; project_id = tool_chat(m).project_id))

# A pre-v3 BonitoMCP worker echoed the code back in a ```julia fence and labelled
# blocks ("result:" / "stdout:"); the current worker does neither (code is the
# typed field, output is one clean terminal block + a descriptor). Detect that
# deprecated shape — a code-fenced output with no v3 descriptor — so the card can
# tell the user to update the worker instead of rendering the mangled echo. This
# is a deliberate, narrow deprecation guard, NOT the general content sniffing the
# typed path avoids.
const OUTDATED_WORKER_ECHO = r"^\s*```julia\r?\n"

# True when `content` is an outdated (pre-v3) worker's eval output: some text
# block is a ```julia code echo AND there's no v3 descriptor as the final block.
# Shared by the banner (jsrender) and the auto-expand decision, so a stale card
# opens itself and the warning is seen without a click.
function outdated_worker_content(content)
    isempty(content) && return false
    last = content[end]
    last isa AgentClientProtocol.TextContent && result_descriptor(last.text) !== nothing &&
        return false
    for c in content
        c isa AgentClientProtocol.TextContent && occursin(OUTDATED_WORKER_ECHO, c.text) &&
            return true
    end
    return false
end

outdated_worker_banner() = DOM.div(
    DOM.div("This worker is running an outdated BonitoMCP";
            class = "bt-worker-stale-title"),
    DOM.div("Its eval results still use the pre-v3 format (echoed code + " *
            "\"result:\" labels), so the card below is mangled. Update the worker " *
            "by re-running its installer — the one-liner is on the dashboard under " *
            "\"Add another worker\".";
            class = "bt-worker-stale-body");
    class = "bt-worker-stale")

# The project env's Bonito is too old for the live-render bridge. BonitoMCP emits
# a `{"bonito_upgrade": …}` marker block instead of degrading a plot/app to text;
# the card below turns it into a one-click fix. `chat` is captured so the button
# can submit the Pkg.add as a real user message (the agent applies it in the SAME
# env bt_julia_eval uses — no side channel).
struct BonitoUpgradeCard
    chat::ChatModel
    current::String
    need::String
    env::String
    add::String        # the `Pkg.add(…)` call that installs a compatible Bonito
end

# Decoded `{"bonito_upgrade": …}` marker if `content` carries one, else nothing.
function bonito_upgrade_content(content)
    for c in content
        c isa AgentClientProtocol.TextContent || continue
        u = bonito_upgrade_descriptor(c.text)
        u === nothing || return u
    end
    return nothing
end

function Bonito.jsrender(session::Bonito.Session, c::BonitoUpgradeCard)
    # Clicking [Update env] submits the fix as a user message; the agent runs it
    # via bt_julia_eval against this project's env, then can re-run the display.
    do_fix = Observable(false)
    on(session, do_fix) do go
        go || return
        prompt = "The live-display bridge needs a newer Bonito in this project's env" *
                 (isempty(c.env) ? "" : " ($(c.env))") * ". Run this via bt_julia_eval " *
                 "(env_path = this project) and then re-run the previous display:\n\n" *
                 "```julia\nimport Pkg; $(c.add)\n```"
        try
            send_message!(c.chat, UserMsg(c.chat, prompt))
        catch e
            @warn "BonitoUpgradeCard: failed to submit fix prompt" exception = (e,)
        end
    end
    btn = DOM.button("Update env";
        class = "bw-btn bt-worker-upgrade-btn",
        onclick = js"e => { e.preventDefault(); e.stopPropagation(); $(do_fix).notify(true); }")
    Bonito.jsrender(session, DOM.div(
        DOM.div("Live display needs a newer Bonito"; class = "bt-worker-stale-title"),
        DOM.div("This project's env resolved Bonito v$(c.current); the live-render " *
                "bridge needs v$(c.need). Interactive apps and plots can't display " *
                "until it's updated. Click to add a compatible Bonito to this env.";
                class = "bt-worker-stale-body"),
        DOM.div(btn; style = Styles("margin-top" => "8px"));
        class = "bt-worker-stale"))
end

# The typed eval body: Code / Output / live Result. The code comes from the
# typed `m.code` field (the tool input), never from the content. The worker
# PARKS the result value in a holder session (`RemoteProxy.remote_ref`); the
# FINAL content block is its descriptor, and `RemoteRef`'s jsrender mounts it
# serialize-on-mount over the eval bridge (assets/observables proxy to the
# worker; interaction round-trips). Every content block before the descriptor
# is console output. No content sniffing: position + the TYPE carry it all.
# The pill summary carries the env; the code lives in the Code section.
function Bonito.jsrender(session::Bonito.Session, m::JuliaEvalCall)
    chat = tool_chat(m)
    chat === nothing && return Bonito.jsrender(session,
        DOM.div(DOM.div("(no live session)"; class = "bt-tool-empty"); class = "bt-eval-body"))

    content   = tool_content_for_render(m, chat.history)
    # bt_julia_continue carries NO code (it reattaches to the original eval,
    # whose card sits above with the source) — an empty Monaco box under a
    # "Code" heading helps nobody, so the section only renders when `m.code`
    # is non-empty.
    sections  = Any[]
    # Code preview: the summary state shows ~4 lines (the code is as tall as
    # it is; the Collapsable body caps + scrolls). Header click cycles
    # summary → full → collapsed.
    isempty(m.code) || push!(sections,
        tool_subsection("Code", CodeView(m.code; language = "julia")))
    # Wire contract v3: content is `[output_text?, descriptor?]` — the
    # descriptor (exact decode of our own json, see `result_descriptor`) is
    # the LAST block of a completed call whenever a result ref exists (values
    # AND errors — the worker parks a thrown `CapturedException` like any
    # value, `errored: true` marks it). Every other text block IS the
    # terminal output, verbatim. Zero content sniffing. A checkpoint /
    # `nothing` result simply has no descriptor.
    # Everything that CHANGES over the eval's life is an Observable, so the body
    # is built exactly once and updated in place. It used to be rebuilt at
    # terminal status to swap the live tail for the complete text and grow the
    # result embed — and that second render detached the Code section's Monaco
    # container while its async `create` was still resolving, which surfaced as
    # an unhandled "Cannot read properties of null (reading 'parentNode')".
    # `eval_result!` fills both observables when the call completes — or, for
    # a run that outlived its call, when the RUN ends (`result_content`).
    eval_result!(m, result_content(m, content))
    # The Output section: a `pin_end` Collapsable whose body owns the scrollbar
    # and stays pinned to the newest line, streaming AND done — same widget,
    # same chrome, no styling jump on completion.
    #
    # It appears only once there IS output: an eval that prints nothing and
    # returns a displayed value (an App, a plot) must show the embed and NOTHING
    # else — no empty box, no result repr leaking into an Output label. So the
    # slot holds an empty span until the first text arrives and then swaps the
    # section in, ONCE (`shown`): the console inside is bound to `stream_text`
    # and grows in place, so this never re-renders a mounted body.
    out_slot = Observable{Any}(DOM.span())
    shown = Ref(false)
    show_output!() = shown[] || (shown[] = true;
        out_slot[] = tool_subsection("Output",
            console_block(session, m.stream_text); pin_end = true, console = true))
    isempty(strip(m.stream_text[])) || show_output!()
    on(session, m.stream_text) do t
        isempty(strip(t)) || show_output!()
    end
    push!(sections, DOM.div(out_slot; class = "bt-eval-output"))
    # The result embed's slot, empty until the result lands. `m.result` holds a
    # DESCRIPTION (see `eval_result!`), not a node: the message is shared by
    # every tab, and one node cannot be mounted in two of them — the second tab
    # to render would steal it and the first tab's embed went dead (two_tab).
    # Each session builds its own node here, once, from that description.
    # `Observable{Any}` + a session-scoped `on` for the same reason `any_bridge`
    # exists: the slot's value changes type (span → embed), which a
    # `map(identity, session, …)` child would refuse to convert.
    result_slot = Observable{Any}(DOM.span())
    fill_result!(v) = v === nothing || (result_slot[] = eval_result_node(m, v))
    fill_result!(m.result[])
    on(session, m.result) do v
        fill_result!(v)
    end
    push!(sections, DOM.div(result_slot; class = "bt-eval-result"))
    return Bonito.jsrender(session, DOM.div(sections; class = "bt-eval-body"))
end

"""
    eval_result!(m, content) -> nothing

Fill the eval's Output text and result slot from a COMPLETED call's content.
No-op while the eval is still running (the live stdout tail owns `stream_text`
until then) and for content that carries nothing terminal.

Wire contract v3: content is `[output_text?, descriptor?]` — the descriptor
(exact decode of our own json, see `result_descriptor`) is the LAST block of a
completed call whenever a result ref exists (values AND errors — the worker
parks a thrown `CapturedException` like any value, `errored: true` marks it).
Every other text block IS the terminal output, verbatim. Zero content sniffing.
A checkpoint / `nothing` result simply has no descriptor.
"""
function eval_result!(m::JuliaEvalCall, content)
    content === nothing && return nothing       # a run still going: nothing final yet
    chat = tool_chat(m)
    chat === nothing && return nothing
    tool_status(m) in ("completed", "failed") || return nothing
    isempty(content) && return nothing
    last = content[end]
    desc = last isa AgentClientProtocol.TextContent ? result_descriptor(last.text) : nothing
    stop = desc === nothing ? lastindex(content) : lastindex(content) - 1
    # Bonito-version-mismatch marker (if any): the env is too old to display the
    # value live. The upgrade card replaces the value, and the marker's raw json
    # must NOT be printed as output.
    upgrade = bonito_upgrade_content(content)
    output = join(String[c.text for c in content[begin:stop]
                         if c isa AgentClientProtocol.TextContent &&
                            bonito_upgrade_descriptor(c.text) === nothing], "\n")
    isempty(strip(output)) || lock(() -> set_once!(m.stream_text, output), m.stream_lock)
    # Deprecation guard: an outdated worker's output is a ```julia code echo with
    # no v3 descriptor. Surface the hint instead of a silently-mangled card (the
    # raw output above is kept, so nothing is hidden).
    if upgrade !== nothing
        set_once!(m.result, (kind = :upgrade, upgrade = upgrade))
    elseif outdated_worker_content(content)
        set_once!(m.result, (kind = :outdated,))
    elseif desc !== nothing
        set_once!(m.result, (kind = :ref, payload = last.text))
    end
    return nothing
end

# Write only a value that isn't already there. `eval_result!` runs from EVERY
# tab's `jsrender` as well as from the consumer, and an Observable notifies on
# every `setindex!` regardless of equality — so an unconditional write meant a
# second tab opening the chat rebuilt the FIRST tab's result embed from scratch,
# resetting a live app's state (a counter clicked to 11 went back to 0).
set_once!(obs::Observable, v) = obs[] == v ? nothing : (obs[] = v; nothing)

# The node for one session's copy of an eval result description (`m.result`).
# Built per session, never stored on the shared message: a mounted node belongs
# to the tab that mounted it.
function eval_result_node(m::JuliaEvalCall, v)
    chat = tool_chat(m)
    chat === nothing && return DOM.span()
    v.kind === :outdated && return outdated_worker_banner()
    if v.kind === :upgrade
        u = v.upgrade
        return BonitoUpgradeCard(chat, u.current, u.need, u.env, u.add)
    end
    desc = result_descriptor(v.payload)
    controls = desc === nothing || desc.errored ? () :
        (ShareControl(; hint = "Share this live result with anyone who has the link. " *
                          "It lasts until the result is closed or its Julia session ends. " *
                          "Manage passwords and end links in Settings.",
                      progress = ChatProgress(chat.state, chat.project_id)) do
            share_result!(chat.state, chat.project_id, v.payload)
        end,)
    return wrap_for_detach(tool_id(m), DOM.div(FileToolbar("Julia result";actions=controls),
        remote_result(chat.state, v.payload, chat.project_id);class="bt-output-card"))
end

# The kept body of `tool_id` with its content array parsed back into
# TextContent / DiffContent / ImageContent. Empty when the history has no body
# for it, or there is no history (a message outside any chat).
function load_tool_content(history::ChatHistory, tool_id::AbstractString)
    params = tool_body(history, tool_id)
    params === nothing && return Any[]
    raw = get(params, "content", nothing)
    raw === nothing && return Any[]
    return Any[parse_tool_content_item(c) for c in raw if c isa AbstractDict]
end
load_tool_content(::Nothing, ::AbstractString) = Any[]

# Two-tier content lookup for `render_tool_body`. RAM first: the chat's
# `tool_content_cache` carries the most recent snap content for every live
# tool, populated by `process_update!` for each snap (including empty initial
# ones). The history covers a reload after a server restart, where the cache
# is empty but the tool's body was kept.
#
# The cache is authoritative for live tools — if a tool is in the cache with
# empty content, that genuinely means "the agent has not yet delivered any
# content for this tool", NOT "look in the history for a stale copy". The
# history read only fires when the tool was never seen live by this server
# process. Critically: this removes the "(no body — tool details not
# persisted)" race where an early expand read the history before
# `persist_tool_content!` had stored the first snap.
function tool_content_for_render(m::ToolMsg, history::Union{ChatHistory,Nothing})
    # `tool_content_cache` is a plain Dict shared across per-session views and
    # written by the consumer task; a concurrent read during a rehash is a data
    # race (T8). Guard the lookup under the chat's lock; the history read runs
    # off-lock (the key was absent under the lock).
    chat = tool_chat(m)
    if chat !== nothing
        id = tool_id(m)
        hit = @lock chat.lock begin
            haskey(chat.tool_content_cache, id) ?
                chat.tool_content_cache[id] : nothing
        end
        hit === nothing || return hit
    end
    return load_tool_content(history, tool_id(m))
end

# Cap on how many tool bodies the in-RAM cache keeps. Every entry is also on
# disk (`persist_tool_content!` runs paired with each cache write), so once a
# chat blows past this the OLDEST non-empty bodies are evicted and re-read from
# disk on demand — bounding RAM on a marathon session without dropping the live
# or recently-touched tools. Generous so a normal chat never trips it.
const TOOL_CONTENT_CACHE_CAP = 256

# Record the latest snap's content into the in-RAM cache. Empty content is
# stored verbatim so the cache reflects the live snap state. Write under the
# chat's lock so readers (`tool_content_for_render`) never see a half-rehashed
# Dict (T8).
function cache_tool_content!(chat::Union{ChatModel,Nothing}, tool_id::AbstractString,
                              content::AbstractVector)
    chat === nothing && return nothing
    key = String(tool_id)
    @lock chat.lock let
        cache = chat.tool_content_cache
        order = chat.tool_cache_order
        cache[key] = Vector{Any}(content)
        # Move `key` to most-recent in the LRU order.
        i = findlast(==(key), order)
        i === nothing || deleteat!(order, i)
        push!(order, key)
        # Evict oldest NON-EMPTY bodies until back under the cap. Skip empties:
        # an empty cache entry is the authoritative "no content yet" marker for a
        # live tool (see tool_content_for_render) — dropping it would let a render
        # fall through to a stale/absent disk copy. Skip the just-written key too.
        n = 1
        while length(cache) > TOOL_CONTENT_CACHE_CAP && n <= length(order)
            k = order[n]
            v = get(cache, k, nothing)
            if v === nothing
                deleteat!(order, n)            # stale order entry — prune, no shift
            elseif k == key || isempty(v)
                n += 1                          # keep; advance
            else
                delete!(cache, k)
                deleteat!(order, n)
            end
        end
    end
    return nothing
end

# One diff of an edit: a section headed by its file (a link that opens it) and
# how many lines it removes and adds, sized like an eval's code (the card arrow
# switches it between EDIT_SUMMARY_LINES and EDIT_FULL_LINES, styles.jl).
function diff_section(d::DiffContent)
    view = DiffView(d)
    removed, added = diff_counts(view)
    return tool_subsection(DOM.span(d.path; class = "bt-subsection-path bt-path-link", dataPath = d.path, dataBwControl = "1"),
        view; preview = "+$(added) −$(removed)",
        summary_lines = EDIT_SUMMARY_LINES, full_lines = EDIT_FULL_LINES)
end

# Render search-tool output as one row per match. Recognises both `path:line:`
# (grep / rg default) and `path-line-` (grep -A/-B context). Lines that don't
# match either format are rendered as muted raw lines so we don't lose them.
function render_search_results(text::AbstractString)
    rows = []
    for line in split(text, '\n')
        isempty(strip(line)) && continue
        m = match(r"^([^:]+):(\d+):(.*)$", line)
        if m === nothing
            m = match(r"^([^-]+)-(\d+)-(.*)$", line)
        end
        if m !== nothing
            path = String(m.captures[1])
            push!(rows, DOM.div(
                # Every hit's path is a clickable link (delegated chat listener
                # → workspace file tab). No kind filter: the file viewer opens
                # anything, so a search that turns up a .png must still be one
                # click from seeing it.
                DOM.span(path; class="bt-search-path bt-path-link", dataPath=path),
                DOM.span(":" * String(m.captures[2]); class="bt-search-line"),
                DOM.code(strip(String(m.captures[3])); class="bt-search-snippet");
                class="bt-search-row"))
        else
            push!(rows, DOM.div(line; class="bt-search-raw"))
        end
    end
    DOM.div(rows; class="bt-search-results")
end

function find_show_reference(content)
    for c in content
        c isa TextContent || continue
        startswith(c.text, "shown: ") && return c.text
    end
    return nothing
end

has_show_reference(content) = find_show_reference(content) !== nothing

# ── bt_show: render a worker file inline (ShowTool) ─────────────────────────
# A `shown: <path> …` text block (emitted by the `bt_show` MCP tool) becomes a
# `ShowTool`. Its `jsrender` fetches the file to the server (blocking the
# per-render task — the Collapsable's "loading…" placeholder shows meanwhile)
# and renders the right element. Video plays because Bonito's asset server
# honours HTTP Range requests, and we point `<video src>` at a served
# `Bonito.Asset` URL (not a multi-MB `data:` blob). No bytes pass through
# claude; the path is the only thing on the wire.

# Pull the path out of a `shown: <path>` header (tolerates a trailing
# ` (<mime>, <size>)` from older tool output). `nothing` if not a show ref.
function parse_show_path(text::AbstractString)
    nl = findfirst('\n', text)
    header = nl === nothing ? text : text[1:prevind(text, nl)]
    m = match(r"^shown:\s+(.+?)(?:\s+\([^)]*\))?\s*$", header)
    m === nothing ? nothing : String(m.captures[1])
end

# The size out of the `shown: <path> (<mime>, <size>)` reference, e.g. "48.2KB";
# `nothing` for refs without the parenthesized tail.
function parse_show_size(text::AbstractString)
    nl = findfirst('\n', text)
    header = nl === nothing ? text : text[1:prevind(text, nl)]
    m = match(r"\([a-z0-9.+-]+/[a-z0-9.+-]+\s*,\s*([^)]+?)\s*\)\s*$", header)
    m === nothing ? nothing : String(m.captures[1])
end

# Pull the mime out of the `shown: <path> (<mime>, <size>)` reference. The
# wire ships it as `show_mime` so the client can decide how to depict the
# show (e.g. the "Native Images" toggle keys on image/*). `nothing` for
# refs without the parenthesized tail or a mime-shaped token.
function parse_show_mime(text::AbstractString)
    nl = findfirst('\n', text)
    header = nl === nothing ? text : text[1:prevind(text, nl)]
    m = match(r"\(([a-z0-9.+-]+/[a-z0-9.+-]+)\s*,", header)
    m === nothing ? nothing : String(m.captures[1])
end

# The displayable-media mime of a tool's content, if any: a bt_show
# reference's mime, or the mime of inline image content (e.g. the Read tool
# on a PNG ships an ACP ImageContent block). This is what the wire's
# `show_mime` field carries — the client's "Native Images" mode keys on it.
function tool_media_mime(content)
    ref = find_show_reference(content)
    ref === nothing || return parse_show_mime(ref)
    for c in content
        c isa ImageContent && return c.mime_type
        if c isa AgentClientProtocol.ResourceLink
            path = AgentClientProtocol.resource_link_path(c)
            path === nothing && continue
            mime = resource_media_mime(path)
            mime === nothing || return mime
        end
    end
    return nothing
end

# A bt_show reference, rendered inline. Pure data — the fetch starts at render
# time (when the tool body is expanded), not at construction.
struct ShowTool
    state::ServerState
    project_id::String
    cwd::String
    path::String        # path as the WORKER sees it (absolute, or relative to its cwd)
end

# Always render synchronously: the fetch (minutes for a multi-GB video)
# blocks only the per-render @async task in `handle_command!(::ToolRender-
# Command)`, and the finished element ships through that handler's
# `dom_in_js` → `ChatLib.toolSlot` mount, which finds nodes the virtual
# scroll holds DETACHED. The earlier `@async` + `jsrender(::Task)` spinner path
# swapped the result in via Bonito's Observable machinery, whose
# document-scoped uuid lookup polls for 30s and then gives up — a video
# whose fetch outlived that window (or whose node was off-window at swap
# time) kept its spinner forever; only a manual re-render, by then on the
# isfile fast path, showed it.
# A file that can't be fetched/rendered (missing on the worker, transfer
# failed, unreadable) must degrade to a visible, self-contained error node —
# NOT throw out of `jsrender`, where Bonito's generic `handle_render_error`
# would swap in its own opaque placeholder (and the bt_show body would never
# carry the `.bt-tool-error` the UI/tests key on).
function Bonito.jsrender(session::Bonito.Session, st::ShowTool)
    controls = isempty(st.project_id) ? () :
        (ShareControl(; hint="Share this file with anyone who has the link while its worker is online.",
                       progress=ChatProgress(st.state, st.project_id)) do
            share_project_file!(st.state,st.project_id,st.path)
        end,)
    body = try
        kind=file_kind(st.path)
        if kind isa Union{ImageFile,VideoFile}
            render_file(kind,InlineView(),FileView(st,InlineView()),session;controls)
        else
            DOM.div(FileToolbar(basename(st.path);actions=controls,caption=true),render_show_file(st,session);
                class="bt-output-card")
        end
    catch e
        @warn "bt_show: could not render file" path = st.path exception = (e, catch_backtrace())
        DOM.div("could not show $(basename(st.path)): $(sprint(showerror, e))";
            class = "bt-tool-error")
    end
    return Bonito.jsrender(session,body)
end

# The server-side path a ShowTool's file resolves to — no IO. Files under the
# project tree map straight onto the server mirror (cwd ⟷ worker_path); an
# absolute path outside the project lands in a server-side cache.
function show_server_path(st::ShowTool)
    proj = get(st.state.projects[], st.project_id, nothing)
    if !isabspath(st.path)
        return joinpath(st.cwd, st.path)
    elseif proj !== nothing && startswith(st.path, proj.worker_path)
        return joinpath(st.cwd, relpath(st.path, proj.worker_path))
    else
        return joinpath(st.cwd, ".bt-show-cache", basename(st.path))
    end
end

# Single-flight per destination: concurrent `tool.render` calls for the same
# file (native-toggle spam, several tabs) would otherwise both stream into the
# same `<dst>.partial` and corrupt it. The loser blocks until the winner's
# fetch lands, re-checks isfile, and returns without a second transfer.
# The per-destination lock registry lives on the SERVER (`state.show_fetch_inflight`,
# server_dst => lock), not a module global — server-scoped, dies with the server.
# Entries are NEVER pruned: `refresh=true` callers (the editor) re-fetch a file
# that already exists on disk, so any two callers can race into the same
# `<dst>.partial` at any time — an earlier prune-on-success optimization would
# hand them two different locks. One ReentrantLock per distinct file ever
# fetched is a trivial, bounded cost.
#
# `state.show_mirror_stamps` is keyed the SAME way and has the same lifetime —
# both grow with the number of distinct files ever mirrored, and neither is
# pruned. Don't prune one without the other: dropping a stamp only costs an
# extra re-fetch, but dropping a LOCK reintroduces the race above (a task that
# already took the old lock races a task that gets a fresh one). Both counts are
# reported by `bt_dev_memory`, so growth is visible rather than guessed at.

# The worker-side absolute path a ShowTool refers to. Relative paths are
# resolved against the project's worker root (NOT the server mirror's cwd —
# those two only coincide because the mirror shadows the tree).
function show_worker_path(st::ShowTool)
    isabspath(st.path) && return normpath(st.path)
    proj = get(st.state.projects[], st.project_id, nothing)
    proj === nothing && return normpath(st.path)
    # Markdown's ./ spelling and file-tree paths must identify the same tab,
    # mirror and progress operation rather than opening duplicate views.
    return normpath(joinpath(proj.worker_path, st.path))
end

# Is our mirror copy the CURRENT version, given the worker's stamp right now?
#
# The whole point of #34: paths are reused (a re-rendered plot, a re-recorded
# video, an edited source file all keep their name), so "the file exists on the
# server" says nothing about whether it's the file the user just asked to see.
# The worker's `(size, mtime)` is the version stamp; we remember the stamp each
# transfer landed and compare against a fresh stat.
#
# Returns `true` (reuse the mirror) only on a POSITIVE match. Anything else — no
# recorded stamp, a stamp that moved, `current === nothing` because the worker is
# unreachable — returns `false` and we re-fetch, because serving the wrong bytes
# silently is the failure mode we're fixing. (The caller falls back to a stale
# mirror only when the re-fetch itself is impossible; see `fetch_show_file`.)
#
# Takes the stat as an ARGUMENT rather than making one: a single
# `fetch_show_file` needs the worker's stamp for both the cache decision and the
# post-transfer sanity check, and each stat is a round-trip to another machine.
function mirror_is_current(st::ShowTool, server_dst::AbstractString, current)
    (current === nothing || !isfile(server_dst)) && return false
    stamp = @lock st.state.lock begin
        get(st.state.show_mirror_stamps, String(server_dst), nothing)
    end
    return stamp !== nothing && current.size == stamp.size && current.mtime == stamp.mtime
end

# The worker's current `(size, mtime)` for `worker_src`, or `nothing` when we
# can't ask (no project, worker down, stat error, not a file).
function worker_file_stamp(st::ShowTool, worker_src::AbstractString)
    proj = get(st.state.projects[], st.project_id, nothing)
    proj === nothing && return nothing
    info = try
        stat_worker_path(st.state, proj.worker_id, worker_src)
    catch e
        e isa WorkerUnreachableError && return nothing
        @warn "show: stat failed" path = worker_src exception = e
        return nothing
    end
    return info.isfile ? (size = info.size, mtime = info.mtime) : nothing
end

# Record the version stamp a completed transfer corresponds to — but ONLY when
# the file didn't move under us mid-transfer. `before` is the stamp we saw when
# we decided to fetch; if the worker's stamp differs now, the bytes we just
# pulled are of indeterminate vintage, so we record NOTHING and the next read
# re-fetches. Erring toward an extra transfer is the whole point: the bug being
# fixed is showing the wrong bytes confidently.
function record_mirror_stamp!(st::ShowTool, server_dst::AbstractString,
                              worker_src::AbstractString, before)
    after = worker_file_stamp(st, worker_src)
    (before === nothing || after === nothing || before != after) && return nothing
    @lock st.state.lock let
        st.state.show_mirror_stamps[String(server_dst)] = (size = after.size, mtime = after.mtime)
    end
    return nothing
end

# Resolve `st.path` to a file on the SERVER's disk, fetching it from the worker
# if our copy isn't the worker's CURRENT version. Blocks for the transfer
# (multi-GB videos take a while — receive_file streams into `<dst>.partial` and
# renames, so isfile never sees a torso). Throws if it can't be obtained.
#
# Freshness (#34): the agent edits/regenerates files ON THE WORKER and paths get
# reused, so "we already have a file at this destination" is not a cache hit.
# `mirror_is_current` compares the worker's `(size, mtime)` against the stamp we
# recorded for this mirror copy; only a match skips the transfer. That single
# rule covers the file editor, bt_show previews, and the file viewer alike — the
# old design had the editor pass `refresh = true` and everything else silently
# serve whatever landed first.
#
# `refresh = true` skips even the stamp check (an unconditional re-transfer).
# With no worker attached, both paths fall back to the existing mirror copy
# rather than failing — stale beats nothing when offline.
#
# `stamp` lets a caller that ALREADY stat'd the file (the file panel, which needs
# the size for its header) hand that stat in instead of paying for a second
# round-trip to another machine.
function fetch_show_file(st::ShowTool; refresh::Bool = false, stamp = missing)
    server_dst = show_server_path(st)
    worker_src = show_worker_path(st)
    # ONE stat for the whole call: it decides the cache question AND is the
    # `before` half of the post-transfer sanity check below.
    current = refresh ? nothing :
              (stamp === missing ? worker_file_stamp(st, worker_src) : stamp)
    !refresh && mirror_is_current(st, server_dst, current) && return server_dst
    dst_lock = @lock st.state.lock begin
        get!(ReentrantLock, st.state.show_fetch_inflight, server_dst)
    end
    return @lock dst_lock let
        # A racer may have fetched it while we waited. Re-check against the stamp
        # we already have rather than stat'ing again: the racer's copy is at
        # least as new as `current`, and if the file has moved on since, the next
        # read re-stats and catches it.
        !refresh && mirror_is_current(st, server_dst, current) && return server_dst
        proj = get(st.state.projects[], st.project_id, nothing)
        if proj === nothing
            isfile(server_dst) && return server_dst
            error("bt_show: file not on server and no worker to fetch from: $(st.path)")
        end
        mkpath(dirname(server_dst))
        before = refresh ? worker_file_stamp(st, worker_src) : current
        try
            fetch_file_from_worker(st.state, proj.worker_id, worker_src, server_dst; handoff_timeout=60.0)
        catch e
            # Offline / transfer failure with a copy already on disk: showing the
            # last known version beats showing an error card. Loudly, though —
            # what's on screen is NOT what's on the worker.
            isfile(server_dst) || rethrow()
            @warn "show: transfer failed; showing the last mirrored copy" path = worker_src exception = e
            return server_dst
        end
        record_mirror_stamp!(st, server_dst, worker_src, before)
        return server_dst
    end
end

# The media extension tables `file_kind` (file_view.jl) dispatches on. Media
# points `src` at a range-capable url so `<video>` scrubs without a full copy;
# `<video>`/`<img>` get an explicit `type`/element so webp/bmp/mov emit correct
# MIME types. `.ogg` is AUDIO here (`.ogv` is the video container) — the old
# mapping put an .ogg music file into a `<video>` element, which renders a black
# rectangle with a play button.
const SHOW_VIDEO_MIME = Dict{String,String}(".mp4" => "video/mp4", ".webm" => "video/webm",
    ".ogv" => "video/ogg", ".mov" => "video/quicktime", ".m4v" => "video/mp4")
const SHOW_IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg",
    ".avif", ".ico")

# Images use the shared viewer without copying thumbnail sizing or handlers.
# Videos enter fullscreen in the click handler to retain user activation;
# cloning a video would download it again and restart playback.
const LIGHTBOX_OPEN_JS = js"""
event => {
    event.stopPropagation();
    const wrap = event.currentTarget.closest('.bt-media-wrap') || event.currentTarget.closest('.bt-file-view, .bt-share-page')?.querySelector('.bt-media-wrap');
    const media = wrap && wrap.querySelector('.bt-media');
    if (!media) return;
    if (media.tagName === 'VIDEO') {
        // iPhones only have the webkit call
        if (media.requestFullscreen) media.requestFullscreen().catch(e => console.warn('fullscreen refused', e));
        else if (media.webkitEnterFullscreen) media.webkitEnterFullscreen();
        return;
    }
    $(ChatLib).then(lib => lib.openLightbox(media));
}
"""

# Copy the image to the clipboard (Signal-style) as PNG, the one image type every
# clipboard takes, drawn from the <img> already on screen. The item is made during
# the click with a promised blob: Safari refuses a clipboard write after an await.
const COPY_MEDIA_JS = js"""
event => {
    event.stopPropagation();
    const btn = event.currentTarget;
    const wrap = btn.closest('.bt-media-wrap') || btn.closest('.bt-file-view, .bt-share-page')?.querySelector('.bt-media-wrap');
    const img = wrap?.querySelector('img.bt-media');
    const label=btn.textContent;
    const say = t => { btn.textContent = t; setTimeout(() => { btn.textContent = label; }, 1200); };
    if (!img || !img.complete || !navigator.clipboard?.write || !window.ClipboardItem) return say('✕');
    const png = new Promise((resolve, reject) => {
        const cv = document.createElement('canvas');
        cv.width = img.naturalWidth; cv.height = img.naturalHeight;
        cv.getContext('2d').drawImage(img, 0, 0);
        cv.toBlob(b => b ? resolve(b) : reject(new Error('could not encode the image')), 'image/png');
    });
    navigator.clipboard.write([new ClipboardItem({'image/png': png})]).then(() => say('✓'), () => say('✕'));
}
"""

# Download the media file. Uses the wrap's `data-filename` (the source path's
# basename) when present, else a generic name.
# A picture or clip that does not load because the worker did not deliver it.
# The card only links to the file (`show_media_src`) and nothing asks the worker
# first, so this is where a deleted file (or a worker that is offline) shows:
# said in its place, not left as a broken-image icon. A file the browser cannot
# DECODE raises the same event; asking for its first byte tells the two apart,
# and one that is there is left as it is.
const MEDIA_MISSING_JS = js"""
event => {
    const el = event.currentTarget;
    const wrap = el.closest('.bt-media-wrap');
    if (!wrap || wrap.dataset.missing) return;
    const src = el.src || el.getAttribute('src');
    const missing = () => {
        if (wrap.dataset.missing) return;
        wrap.dataset.missing = '1';
        const note = document.createElement('div');
        note.className = 'bt-tool-error bt-media-missing';
        note.textContent = "Can't show " + (wrap.dataset.filename || 'this file') +
            ': the worker did not deliver it (the file is gone, or the worker is offline).';
        wrap.replaceChildren(note);
    };
    if (!src) return missing();
    fetch(src, {headers: {Range: 'bytes=0-0'}}).then(r => { r.ok || missing(); }, missing);
}
"""

const DOWNLOAD_MEDIA_JS = js"""
event => {
    event.stopPropagation();
    const wrap = event.currentTarget.closest('.bt-media-wrap') || event.currentTarget.closest('.bt-file-view, .bt-share-page')?.querySelector('.bt-media-wrap');
    const media = wrap && wrap.querySelector('.bt-media');
    const srcEl = media && (media.tagName === 'VIDEO' ? media.querySelector('source') : media);
    const src = srcEl && (srcEl.currentSrc || srcEl.src || srcEl.getAttribute('src'));
    if (!src) return;
    const a = document.createElement('a');
    a.href = src;
    a.download = (wrap.getAttribute('data-filename') || 'download');
    document.body.appendChild(a); a.click(); a.remove();
}
"""

# The same menu items run in chat, workspace and public-viewer toolbars.
function media_menu_items(is_video::Bool; worker_path="",download=true)
    items=Any[DOM.button("Enlarge";class="bw-menu-item bt-media-enlarge",type="button",
        title="Enlarge",onclick=LIGHTBOX_OPEN_JS)]
    is_video || push!(items,DOM.button("Copy image";class="bw-menu-item bt-media-copy",type="button",
        title="Copy image",onclick=COPY_MEDIA_JS))
    download && push!(items,DOM.button("Download";class="bw-menu-item bt-media-download",type="button",
        title="Download",onclick=DOWNLOAD_MEDIA_JS))
    if !is_video && !isempty(worker_path)
        push!(items,DOM.button("Set as chat icon";class="bw-menu-item bt-media-chat-icon",type="button",
            title="Set as chat icon",var"aria-label"="Set as chat icon"))
    end
    return items
end

# A media element (image / video) with click-to-enlarge. `src` can be a streamed
# proxied-asset url (string), a `Bonito.Asset`, or a data url — anything valid as
# an <img>/<video> src. `mime` only matters for the <video><source> type. Images
# enlarge on click; videos keep native controls for clicks and go fullscreen via
# the ⤢ button (so a frame click still plays/pauses). `worker_path` names the file on
# the worker; a picture that has one can be made the chat's icon (chat_icons.jl).
# `size` is the file's natural `(width, height)` when the browser measured it
# before (measured_sizes.jl): as the element's `width`/`height` it lays out at
# its size before the bytes arrive, so nothing below it moves when they do.
function media_element(src, mime::AbstractString, is_video::Bool;
                       filename::AbstractString = "", worker_path::AbstractString = "",
                       size::Union{NTuple{2,Int},Nothing} = nothing, controls=(), toolbar=true)
    dims = size === nothing ? (;) : (; width = size[1], height = size[2])
    inner = is_video ?
        # `playsinline` is not cosmetic: without it iOS Safari force-enters its
        # own fullscreen the moment you press play, so every tap on a video went
        # through the fullscreen path whether the user asked for it or not — and
        # straight into the bug where the render window detached the node under
        # it. Inline is the right default anyway; fullscreen stays available from
        # the native controls, as a choice.
        DOM.video(DOM.source(; src, type = mime, onerror = MEDIA_MISSING_JS); controls = true,
            class = "bt-media", playsinline = true, dims...,
            style = Styles("max-width" => "100%", "height" => "auto", "display" => "block")) :
        DOM.img(; src, class = "bt-media", onclick = LIGHTBOX_OPEN_JS, onerror = MEDIA_MISSING_JS, dims...,
            style = Styles("max-width" => "100%", "height" => "auto", "display" => "block", "cursor" => "zoom-in"))
    heading = toolbar ? FileToolbar(isempty(filename) ? (is_video ? "Video" : "Image") : filename;
        actions=(controls,DOM.div(Menu(media_menu_items(is_video;worker_path);title="File actions");
            class="bt-media-actions")),caption=true) : ()
    # The error can come before its handler is attached: the session that
    # attaches it starts once its payload is fetched, and a missing file's 404
    # can be back sooner, leaving a broken image where the note belongs. So a
    # media element that already failed gets the event again, after the
    # handler (rendered before this). The handler checks the file before it
    # says anything, so an image without intrinsic size costs one byte request.
    replay_error = js"""(el => {
        const failed = el.tagName === 'IMG' ? el.complete && el.naturalWidth === 0
                                            : el.networkState === HTMLMediaElement.NETWORK_NO_SOURCE;
        if (failed) (el.tagName === 'IMG' ? el : el.querySelector('source')).dispatchEvent(new Event('error'));
    })($(inner))"""
    # Its own styles, so it renders the same outside the dashboard (a shared
    # link's page, an app of your own).
    return DOM.div(MediaStyles, heading, inner, replay_error;
        class = "bt-media-wrap" * (toolbar ? " bt-output-card" : ""),
        (isempty(filename) ? (;) : (; dataFilename = String(filename)))...,
        (isempty(worker_path) ? (;) : (; dataWorkerPath = String(worker_path)))...)
end

# Disk media is a LINK to the worker's file, never a copy. The signed URL stays
# valid after the chat closes or reloads, and its route streams the current
# bytes from the worker whenever the browser asks (`serve_worker_file`). Nothing
# is fetched or even stat'd to show it: a video costs nothing until it plays,
# and a file that is gone answers 404 then. It used to stat first and, when the
# worker was slow to answer, copy the whole file to the server instead.
function show_media_src(st::ShowTool, session::Union{Bonito.Session,Nothing} = nothing)
    proj = get(st.state.projects[], st.project_id, nothing)
    proj === nothing && return mirror_src(st, session)
    return worker_file_url(st.state, proj.worker_id, show_worker_path(st); fresh = session !== nothing)
end

# A chat with no project has no worker to link to: the server's copy, fetched
# if it can be, else the last one mirrored. The `?v=` busts the browser's cache
# when a later fetch replaces it.
function mirror_src(st::ShowTool, session::Union{Bonito.Session,Nothing})
    local_path = fetch_show_file(st)
    asset = Bonito.Asset(local_path)
    session === nothing && return asset
    mt = round(Int, mtime(local_path))
    return Bonito.url(session, asset) * "?v=$(mt)"
end

# Inline image from a tool result (e.g. Read on a PNG ships an ACP ImageContent).
# Stream it from the worker when we can resolve a file path (so big
# images don't ride as base64 through chat history); else fall back to the ACP
# base64 the agent sent. Either way it gets the lightbox via `media_element`.
"""
    resource_media_mime(path) -> String or nothing

The displayable-media mime for `path`'s extension, or `nothing` when it names
no media we render inline. Same extension tables `file_kind` dispatches on.
"""
function resource_media_mime(path::AbstractString)
    ext = lowercase(splitext(String(path))[2])
    haskey(SHOW_VIDEO_MIME, ext) && return SHOW_VIDEO_MIME[ext]
    ext in SHOW_IMAGE_EXTS || return nothing
    ext == ".svg" && return "image/svg+xml"
    ext == ".ico" && return "image/x-icon"
    return "image/" * lstrip(ext == ".jpg" ? ".jpeg" : ext, '.')
end

function read_image_element(state::ServerState, project_id::AbstractString,
                            m::ToolMsg, c::ImageContent)
    named = m isa Union{EditToolMsg,ReadToolMsg} ? tool_file_path(m) : ""
    fp = isempty(named) ? nothing : named
    fname = fp === nothing ? "" : basename(String(fp))
    # kimi's ReadMediaFile also ships VIDEO as an ImageContent-shaped block
    # (recovered from its rawOutput parts); a video mime in an <img> renders
    # nothing, so pick the element from the mime rather than assuming image.
    is_video = startswith(c.mime_type, "video/")
    proj = get(state.projects[], project_id, nothing)
    if fp !== nothing && proj !== nothing
        try
            st = ShowTool(state, String(project_id), proj.server_path, String(fp))
            info = stat_worker_path(state, proj.worker_id, show_worker_path(st))
            if info.isfile
                # Measured by the browser, or else read from the bytes the
                # content holds: the element has its size before it loads.
                size = something(media_size(state, proj.worker_id, info.path),
                                 image_size(c), Some(nothing))
                return media_element(worker_file_url(state, proj.worker_id, info.path; fresh = true),
                    c.mime_type, is_video; filename = fname, worker_path = info.path, size)
            end
        catch e
            e isa InterruptException && rethrow()
            @warn "read image: worker file unavailable; inlining base64" exception = (e, catch_backtrace())
        end
    end
    return media_element("data:$(c.mime_type);base64,$(c.data)", c.mime_type, is_video;
                         filename = fname, size = image_size(c))
end

# The inline (chat-bubble) body of a `bt_show`. Delegates to the SAME per-kind
# renderers the workspace file tab uses (`file_view.jl`) — the only thing bt_show
# adds is that it's read-only and lives in a collapsible bubble. Kept as its own
# name because `jsrender(::ShowTool)` and the tests both call it.
render_show_file(st::ShowTool, session::Union{Bonito.Session,Nothing} = nothing) =
    render_file(file_kind(st.path), InlineView(), FileView(st, InlineView()), session)

# ── File editor (the workspace tab's editable Monaco) ───────────────────────
# The editing half of the file viewer (`file_view.jl`): a Monaco bound to a file
# that lives ON THE WORKER. The server-side mirror is an implementation detail of
# getting the bytes here and back — the file the user is editing, and the path
# the header shows, is the worker's.
#
# Save is therefore only "saved" when the WORKER file is written. Writing just
# the mirror and reporting success is the failure this design rules out: the
# agent reads the worker, so a mirror-only save is an edit that silently never
# happened. `save_editor!` writes the mirror, pushes, and THROWS if the push
# can't happen — the status line and the buffer's dirty flag both follow that.
#
# Rendered as the panel's BODY only: the path, status line, Save button and
# Ctrl+S live in the shared `FilePanel` header so every file kind gets the same
# chrome.

# Refuse to open monsters — Monaco on a multi-MB file freezes the tab.
const FILE_EDITOR_MAX_BYTES = 2 * 1024 * 1024

struct FileEditor
    state::ServerState
    project_id::String
    server_path::String    # absolute file path on the server (mirror/cache)
    worker_path::String    # absolute file path on the worker — the real target
    # Julia → JS: replace the buffer with fresh worker content — but ONLY if
    # the buffer is clean (getValue() === __btOriginal); unsaved edits win.
    # Fired by `open_project_file!` when activating an already-open panel (#34).
    reload::Observable{String}
    # Julia → JS: a save reached the worker — the current buffer IS the new
    # baseline. Kept separate from `reload` (no setValue) and only fired on
    # save SUCCESS: a failed save must leave the buffer "dirty" so a later
    # refresh can't clobber edits that never landed.
    mark_clean::Observable{String}
    # JS → Julia: the Save button / Ctrl+S ships the buffer's current text.
    # Lives on the struct (not inside `jsrender`) so the FilePanel header can
    # drive it — the button is up there, the editor is down here.
    save_content::Observable{Union{Nothing,String}}
    # Julia → JS: the header's status line ("saved 14:03:22 · pushed to worker").
    status::Observable{String}
    # JS → Julia: does the buffer differ from what was last saved/loaded? Drives
    # the tab's unsaved-changes marker. Closing a tab discards the buffer without
    # asking, so the marker is the ONLY warning you get that work is about to go —
    # which makes it worth a round-trip per edit-burst (the JS side only notifies
    # on TRANSITIONS, so typing does not chatter).
    dirty::Observable{Bool}
end
FileEditor(state::ServerState, project_id::AbstractString, server_path::AbstractString,
           worker_path::AbstractString) =
    FileEditor(state, String(project_id), String(server_path), String(worker_path),
               Observable(""), Observable(""),
               Observable{Union{Nothing,String}}(nothing), Observable(""),
               Observable(false))

function Bonito.jsrender(session::Session, fe::FileEditor)
    isfile(fe.server_path) ||
        return Bonito.jsrender(session, DOM.div("file not found: $(fe.server_path)";
            class = "bt-tool-error"))
    filesize(fe.server_path) <= FILE_EDITOR_MAX_BYTES ||
        return Bonito.jsrender(session, DOM.div(
            "file too large for the editor ($(format_bytes(filesize(fe.server_path))))";
            class = "bt-tool-error"))
    bytes = read(fe.server_path)
    # The extension check (`editor_openable`) is a heuristic — verify on
    # content: a NUL byte in the first 8KB means binary, and Monaco + Save
    # would silently corrupt it.
    if 0x00 in view(bytes, 1:min(length(bytes), 8192))
        return Bonito.jsrender(session, DOM.div(
            "binary file — not opening in the editor: $(basename(fe.server_path))";
            class = "bt-tool-error"))
    end
    editor = BonitoBook.MonacoEditor(
        String(bytes);
        # Language from the WORKER path: the mirror can land in a cache dir with
        # a mangled name, and syntax highlighting must follow the real file.
        language = detect_language(isempty(fe.worker_path) ? fe.server_path : fe.worker_path),
        readOnly = false,
        lineNumbers = "on",
        # OFF, and replaced by a deferred observer in js_init_func below. Monaco
        # implements `automaticLayout` with a ResizeObserver whose callback calls
        # `layout()` — work done inside the delivery cycle on the very element
        # being observed. `e2e:file_view` failed on it deterministically ("
        # ResizeObserver loop completed with undelivered notifications", twice)
        # once a workspace split resized a file panel.
        automaticLayout = false,
        minimap = Dict(:enabled => false),
        scrollbar = Dict(:vertical => "auto", :horizontal => "auto"),
        mouseWheelScrollSensitivity = 1,
        fastScrollSensitivity = 5,
        wordWrap = "off",
        theme = Observable("vs"),   # light, matching the app
        # Expose the live editor instance for the Save button + Ctrl-S, and
        # remember the on-disk baseline so refreshes can tell a clean buffer
        # from unsaved edits (see the `reload` observable).
        js_init_func = js"""(me) => {
            const dirty = $(fe.dirty);
            me.editor.then(ed => {
                me.editor_div.__btEditor = ed;
                ed.__btOriginal = ed.getValue();
                // What `automaticLayout` was doing, minus the loop: lay out on
                // the NEXT frame so the work happens outside the observer's
                // delivery cycle. The editor fills its panel (the height chain
                // in styles.jl), so a bare `layout()` — which measures the
                // container — is the right call. Dropping the observer entirely was
                // not an option: the editor would stop following its panel
                // across a split drag or a window resize.
                const host = me.editor_div;
                let lw = -1, lh = -1, pending = false;
                const relayout = () => {
                    const w = host.clientWidth, h = host.clientHeight;
                    if (w === lw && h === lh) return;
                    lw = w; lh = h;
                    ed.layout();
                };
                const ro = new ResizeObserver(() => {
                    if (pending) return;
                    pending = true;
                    requestAnimationFrame(() => { pending = false; relayout(); });
                });
                ro.observe(host);
                // Tear down when the editor leaves the DOM, scoped to the
                // PARENT's direct children rather than a document-wide subtree
                // observer, which would run on every change anywhere in the page.
                const parent = host.parentElement;
                if (parent) {
                    const mo = new MutationObserver(() => {
                        if (!host.isConnected) { ro.disconnect(); mo.disconnect(); }
                    });
                    mo.observe(parent, { childList: true });
                }
                // Report only when the clean/dirty state FLIPS, not per keystroke:
                // the tab marker is the only warning before a close discards the
                // buffer, and it costs one round-trip per burst rather than per
                // character. Hung on the editor rather than kept in a closure so
                // the reload / mark-clean handlers below can re-sync after they
                // move `__btOriginal` — a save changes the BASELINE, not the
                // content, so no change event fires and the marker would stick.
                ed.__btDirty = false;
                ed.__btSyncDirty = () => {
                    const now = ed.getValue() !== ed.__btOriginal;
                    if (now !== ed.__btDirty) { ed.__btDirty = now; dirty.notify(now); }
                };
                ed.onDidChangeModelContent(() => ed.__btSyncDirty());
            });
        }""")
    on(session, fe.save_content) do content
        content === nothing && return
        try
            save_editor!(fe, content)
            # Only a save that reached the WORKER moves the clean baseline; a
            # failed save leaves the buffer dirty so a refresh can't clobber
            # edits that never landed.
            safe_set!(fe.mark_clean, content)
            safe_set!(fe.status, "saved to the worker · $(Dates.format(now(), "HH:MM:SS"))")
        catch e
            @warn "file editor save failed" worker_path = fe.worker_path exception = e
            safe_set!(fe.status, "save failed: $(first(split(sprint(showerror, e), '\n')))")
        end
    end
    body_div = DOM.div(editor; class = "bt-fv-editor")
    # Refresh from the worker (panel re-activation, #34): replace ONLY a clean
    # buffer — unsaved edits always win over whatever changed on the worker.
    onjs(session, fe.reload, js"""(txt) => {
        const ed = $(body_div).querySelector('.monaco-editor-div')?.__btEditor;
        if (!ed || ed.getValue() !== ed.__btOriginal) return;   // dirty → keep edits
        if (txt !== ed.getValue()) {
            ed.setValue(txt);
            ed.__btOriginal = txt;
            ed.__btSyncDirty?.();
        }
    }""")
    onjs(session, fe.mark_clean, js"""(txt) => {
        const ed = $(body_div).querySelector('.monaco-editor-div')?.__btEditor;
        if (ed) { ed.__btOriginal = txt; ed.__btSyncDirty?.(); }
    }""")
    return Bonito.jsrender(session, body_div)
end

"""
    save_editor!(fe::FileEditor, content)

Write `content` to the file the editor is bound to — the one ON THE WORKER.

The server mirror is written first (it's what a later reload compares against),
then pushed. THROWS when the push can't happen: a project with no reachable
worker means the user's edit did not land where the agent will read it, and
saying "saved" then would be a lie. The one case that legitimately stops at the
mirror is a view with no worker path at all (an ad-hoc local render), which has
no worker to disagree with.
"""
function save_editor!(fe::FileEditor, content::AbstractString)
    write(fe.server_path, content)
    isempty(fe.worker_path) && return false
    proj = get(fe.state.projects[], fe.project_id, nothing)
    proj === nothing &&
        error("no project bound to this view — can't push $(basename(fe.worker_path)) to a worker")
    reachable(fe.state, proj.worker_id) &&
        return (send_file_to_worker!(fe.state, proj.worker_id, fe.server_path, fe.worker_path;
                                     handoff_timeout = 15.0); true)
    error("worker '$(proj.worker_id)' is not connected — $(basename(fe.worker_path)) was NOT saved")
end

# The worker file a tool's content shows instead of carrying it, or `nothing`.
#
# bt_show output: a "shown: <path>" reference block (scanned across all text
# blocks, since captured stdout can precede it). The rendered file lives on the
# worker; the chat fetches it lazily and renders a collapsible preview without
# putting the bytes through claude.
#
# codex's image view ships a `resource_link` to a file ON THE WORKER instead of
# the image bytes (see `ResourceLink`). That is the same job bt_show does, so it
# goes to the same widget: `ShowTool` mirrors the file over the control WS,
# dispatches on `file_kind`, and degrades to a visible error node if the fetch
# fails. Media only: a link to a .txt belongs in the text body, not a preview
# pane.
function shown_file(state::ServerState, project_id::AbstractString,
                    cwd::AbstractString, content)
    show_text = find_show_reference(content)
    if show_text !== nothing
        path = parse_show_path(show_text)
        path === nothing || parse_show_mime(show_text) != "inode/directory" ||
            return ShownFolder(state, String(project_id), path)
        path === nothing || return ShowTool(state, String(project_id), String(cwd), path)
    end
    for c in content
        c isa AgentClientProtocol.ResourceLink || continue
        path = AgentClientProtocol.resource_link_path(c)
        path === nothing && continue
        resource_media_mime(path) === nothing && continue
        return ShowTool(state, String(project_id), String(cwd), path)
    end
    return nothing
end

function render_tool_body(state::ServerState, m::ToolMsg, cwd::AbstractString,
    history::Union{ChatHistory,Nothing} = nothing;
    project_id::AbstractString="")
    content = tool_content_for_render(m, history)
    # Live tool whose content hasn't arrived yet (user expanded mid-stream
    # before any snap with content reached us). Render a quiet placeholder
    # instead of the alarming "details not persisted" message — the client asks
    # again on the next tool_update while the placeholder is showing
    # (`onToolUpdate`), which renders the real content.
    #
    # …unless the message can already draw itself from its own INPUT. That is
    # the Edit card's normal case, not a rare one: `auto_expand_body` opens an
    # edit as soon as old/new land, which is BEFORE its terminal text block
    # arrives, so the first render happens with no content. A placeholder that
    # reaches the user is sticky (the client keeps a non-empty body across
    # collapse/expand, so only a reload clears it), and an edit never needs one
    # — its diff is in the call's input the whole time.
    isempty(content) && !renders_from_input(m) &&
        return DOM.div("(loading…)"; class = "bt-tool-empty bt-tool-loading")

    st = shown_file(state, project_id, cwd, content)
    st === nothing || return st

    # Per-type body. Dispatched on the message TYPE (EditToolMsg / SearchToolMsg
    # / ReadToolMsg / BashToolMsg / …), never a `kind ==` string test.
    return render_tool_content(state, m, content, project_id)
end

# Can this tool render a body with no content blocks at all? Only an edit can:
# its diff is rebuilt from the call's own `old_string`/`new_string` (see
# `edit_diff_from_input`), which are known before the result comes back.
renders_from_input(::ToolMsg) = false
renders_from_input(m::EditToolMsg) = edit_diff_from_input(m) !== nothing

# Static edit bodies need a new render when streamed input or diff content
# changes. Status/title updates alone keep the existing body; reactive eval
# bodies manage their own updates and must never be remounted here.
tool_body_snapshot(::ToolMsg, content) = nothing
tool_body_snapshot(m::EditToolMsg, content) =
    (m.file_path, m.old_string, m.new_string,
     Tuple((c.path, c.old_text, c.new_text) for c in content if c isa DiffContent))

# Default body: text blocks that ARE a fenced code block become Monaco; prose
# stays markdown; diff blocks (uncommon outside edit) and images render inline.
# The typed variants below fall back to this when their shape isn't present.
function render_tool_parts(state::ServerState, m::ToolMsg, content, project_id::AbstractString)
    parts = []
    for c in content
        if c isa TextContent
            push!(parts, render_text_block(c.text))
        elseif c isa DiffContent
            push!(parts, diff_section(c))
        elseif c isa ImageContent
            push!(parts, read_image_element(state, project_id, m, c))
        elseif c isa AgentClientProtocol.ResourceLink
            # A link the body-level `ShowTool` hook didn't claim (a remote uri,
            # or one block among several): its target IS the information, so
            # name it rather than drop it.
            push!(parts, render_text_block(isempty(c.name) ? c.uri : c.name))
        end
    end
    isempty(parts) && return DOM.div("(empty)", class="bt-tool-empty")
    return DOM.div(parts)
end

# Default / GenericToolMsg / "think" / "other" / "fetch" / "move" / "delete".
render_tool_content(state::ServerState, m::ToolMsg, content, project_id::AbstractString) =
    render_tool_parts(state, m, content, project_id)

# Edit: render EVERY diff (multi-edit calls used to silently drop all but the
# first), one `diff_section` each. The body also auto-expands on the first snap
# carrying a `DiffContent` (see `auto_expand_body`) so the diff shows under the
# header without a click.
function render_tool_content(state::ServerState, m::EditToolMsg, content, project_id::AbstractString)
    diffs = [c for c in content if c isa DiffContent]
    if isempty(diffs)
        # claude-agent-acp ships the diff in a mid-flight tool_call_update the ACP
        # layer coalesces into the terminal (text) result, so the content usually
        # has no DiffContent. Rebuild the diff from the edit's own input instead of
        # rendering the "The file … updated successfully …" rawOutput.
        d = edit_diff_from_input(m)
        d === nothing && return render_tool_parts(state, m, content, project_id)
        diffs = [d]
    end
    return DOM.div((diff_section(d) for d in diffs); class = "bt-edit-tool-body", dataEditTool = "1")
end

# A DiffContent from an edit's own input — live from the message fields, or on a
# history reload from the persisted rawInput. `nothing` when there's nothing to
# diff (no captured old/new).
function edit_diff_from_input(m::EditToolMsg)
    fp, old, new = m.file_path, m.old_string, m.new_string
    if isempty(old) && isempty(new)
        chat = tool_chat(m)
        ri = chat === nothing ? nothing : stored_raw_input(chat.history, tool_id(m))
        ri === nothing && return nothing
        isempty(fp) && (fp = String(get(ri, "file_path", "")))
        old = String(get(ri, "old_string", ""))
        new = String(get(ri, "new_string", ""))
        c = get(ri, "content", nothing)
        c isa AbstractString && (old = ""; new = String(c))
        edits = get(ri, "edits", nothing)
        if edits isa AbstractVector && !isempty(edits) && first(edits) isa AbstractDict
            e1 = first(edits)
            old = String(get(e1, "old_string", old)); new = String(get(e1, "new_string", new))
        end
    end
    (isempty(old) && isempty(new)) && return nothing
    return DiffContent(fp, old, new)
end

function render_tool_content(state::ServerState, m::SearchToolMsg, content, project_id::AbstractString)
    text = join((c.text for c in content if c isa TextContent), "\n")
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    return render_search_results(text)
end

# Read → code in the language of the file read (its path, or the display title
# that names it); Bash ("execute") → code as shell. Both fall back to the
# default when text-empty.
function render_tool_content(state::ServerState, m::ReadToolMsg, content, project_id::AbstractString)
    text = join((c.text for c in content if c isa TextContent), "\n")
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    return CodeView(text; path = isempty(m.file_path) ? tool_title(m) : m.file_path)
end
function render_tool_content(state::ServerState, m::BashToolMsg, content, project_id::AbstractString)
    text = join((c.text for c in content if c isa TextContent), "\n")
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    return CodeView(text; language = "shell")
end
# JSON stays literal. As markdown its lines ran together and `_` and `--` became
# formatting. A failed call answers with an error message, not JSON.
function render_tool_content(state::ServerState, m::JsonToolMsg, content, project_id::AbstractString)
    text = reply_text(content)
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    return CodeView(text; language = tool_status(m) == "failed" ? "plaintext" : "json")
end

# A tool's text, whatever an adapter wrapped it in: claude-agent-acp puts an
# error's text in a code fence.
function reply_text(content)
    text = join((c.text for c in content if c isa TextContent), "\n")
    fenced = fenced_code(text)
    return fenced === nothing ? text : last(fenced)
end

# ── The message is the streaming target ─────────────────────────────────────
# Each `ChatMsg` carries a `chat` back-ref (set when it goes live). The three
# sinks — in-memory store, browser (comm), the history — are each expressed
# ONCE here, as common verbs:
#
#   send!(chat, m)     store + emit the "new" wire event       (render a bubble)
#   append!(m, chunk)  grow the bubble's text + emit "chunk"   (stream into it)
#   close(m)           persist to the history + emit the "*_final"  (finalize)
#
# These are the ONLY things that touch `msgs_store` / `comm` / the history, and
# they all run on the single `run_chat!` consumer task — so the lock degenerates
# to a brief Vector guard around the `msgs_store` push (the read-only comm
# handlers read it concurrently), not a mutation funnel.

# Add a fresh message to the chat: push to the store, emit its "new" event.
function send!(model::ChatModel, m::ChatMsg)
    n = @lock model.lock begin
        push!(model.msgs_store, m)
        length(model.msgs_store)
    end
    d = wire_new(model, m)
    d["n"] = n            # JS bumps totalCount from `n`; no separate broadcast
    chat_emit(model, d)
    # A just-committed Task may have subagent activity that arrived ahead of it
    # (out-of-band feed vs async parent commit) — replay it into the feed now.
    m isa TaskToolMsg && replay_pending_subagent!(model, m)
    return m
end

# Grow a streaming text bubble in place and emit the delta. `m.chat` is the
# sink captured when the bubble was created. AgentMsg clears its cached html
# so a finalize-then-rerequest never serves the pre-streaming snapshot.
# Stream a text delta into the bubble. We still ACCUMULATE `m.text` (cheap), but
# once cancel is requested we stop shipping each chunk over the wire — under a
# heavy token stream that per-chunk `chat_emit` to a (possibly slow) browser is
# the one thing that keeps the turn "busy" after the user hit stop. The seal
# (`close` → `wire_final`) still ships the final partial, so the bubble is
# correct; we just don't stream the now-discarded tail.
function Base.append!(m::AgentMsg, t::AbstractString)
    # Grow + clear-cache atomically w.r.t. a concurrent `ensure_html!` on the
    # comm task (msgs.request) — see MARKDOWN_LOCK.
    @lock MARKDOWN_LOCK begin
        m.text *= t
        m.html = ""
    end
    stream_chunk!(m)
    return m
end

# Each chunk on the wire is the bubble's WHOLE text rendered (see `wire_chunk`),
# and the browser swaps the bubble's html for it. Per chunk, that was a parse of
# everything so far, here and as DOM there: quadratic in the reply, and current
# agents stream chunks of a few characters (a median of 4, up to 62 per bubble).
# So chunks go out at most once per `every` seconds: the first of a burst at
# once, what follows it with the next due one. `close` sends the final render
# right away, and a pending flush then has nothing left to say.
function stream_chunk!(m::AgentMsg; every::Real = 0.05)
    wait_s = lock(MARKDOWN_LOCK) do
        m.flush_pending && return nothing
        wait_s = m.flushed_at + every - time()
        wait_s > 0 && (m.flush_pending = true)
        wait_s
    end
    wait_s === nothing && return nothing
    if wait_s > 0
        Timer(_ -> flush_chunk!(m), wait_s)
    else
        flush_chunk!(m)
    end
    return nothing
end

function flush_chunk!(m::AgentMsg)
    @lock MARKDOWN_LOCK begin
        m.flush_pending = false
        m.flushed_at = time()
    end
    m.in_flight && chat_emit(m.chat, wire_chunk(m, ""))
    return nothing
end
Base.append!(m::UserMsg, t::AbstractString) = (m.text *= t; chat_emit(m.chat, wire_chunk(m, t)); m)

# Finalize a message: persist to the history (per-type writer) + emit its closing
# event. UserMsg / TodoListMsg have no `*_final` event; a ToolMsg only persists once
# it reaches a terminal status. AgentMsg builds its rendered html ONCE here so
# later `msgs.request` round-trips (scroll-back, re-mount) reuse the cache.
function Base.close(m::AgentMsg)
    # Idempotent: the orphan sweep can race with `process_update!`'s own
    # close-in-finally. Without this guard a second close would re-append to
    # the history (not idempotent) and re-emit `agent_final` to JS.
    m.in_flight || return nothing
    m.in_flight = false
    ensure_html!(m)
    append_block(m.chat.chat_session, m)
    chat_emit(m.chat, wire_final(m))
    return nothing
end
function Base.close(m::ThoughtMsg)
    m.in_flight || return nothing
    m.in_flight = false
    append_block(m.chat.chat_session, m)
    chat_emit(m.chat, wire_final(m))
    return nothing
end
Base.close(m::UserMsg) = (append_block(m.chat.chat_session, m); nothing)
# Persist only. The previous version also stamped `finished_at = time()`,
# which made every just-created TodoListMsg immediately stop being "live"
# and broke cross-turn absorption (the next TodoWrite found the prior
# bubble as not-live and spawned a fresh one — visible in the chat
# history as a parallel stack of duplicate todo bubbles, each with its
# own timer ticking). Normal lifecycle: persist initial snapshot only —
# `try_absorb_todo!` is the path that flips `finished_at` once entries
# go all-done; mid-life updates keep landing through there. This close
# runs at INITIAL emit (a fresh `TodoListMsg` that couldn't absorb into
# a prior bubble), so it must NOT touch `finished_at` — otherwise a
# brand-new plan with pending entries lands non-live and the JS taskbar
# misses it. Ending a list is `seal_live_todo!`, NOT this close.
Base.close(m::TodoListMsg) =
    (append_block(m.chat.chat_session, m); nothing)

# Close is TOTAL: every reachable status finalizes. If the status isn't already
# terminal (cancel mid-tool, EOF, an upstream backstop that closed `updates`
# without a final snap), treat that as failure — flip to "failed", emit one
# trailing `tool_update` so the browser freezes the timer + stops the pulse,
# then persist. The old guarded form silently no-op'd on non-terminal status,
# which left the bubble pulsing forever AND skipped the history append (so a
# reload couldn't show the tool either). Callers should not need to satisfy a
# precondition on `status` — that's exactly the "wrong-by-construction" shape
# we're trying to avoid here.
# Close-time hook: the subagent feed is RAM-only, but history keeps a
# one-line trace — fold "N steps, finished HH:MM" into the summary BEFORE the
# terminal emit/persist below. Guarded by `feed_summarized`: close is not
# once-only for a Task pill (per-tool drain finally + user stop / orphan
# sweep can each reach it), and the history append must not double the note.
stamp_feed_summary!(::ToolMsg) = nothing
function stamp_feed_summary!(m::TaskToolMsg)
    (m.feed_summarized || m.activity_seq == 0) && return nothing
    m.feed_summarized = true
    h = m.message
    n = m.activity_seq
    note = "$(n) step$(n == 1 ? "" : "s"), finished $(Dates.format(Dates.now(), "HH:MM"))"
    h.summary = isempty(h.summary) ? note : "$(h.summary) · $note"
    # The last snap's tool_update already shipped the pre-note summary;
    # re-ship so the live header shows the trace without a reload. (The
    # non-terminal branch of `close` below emits too, but a Task that
    # completed normally never takes that branch.)
    h.chat === nothing || chat_emit(h.chat, Dict{String,Any}(
        "type" => "tool_update", "id" => h.id,
        "status" => h.status, "summary" => h.summary))
    return nothing
end

function Base.close(m::ToolMsg)
    stamp_feed_summary!(m)
    h = m.message
    if !(h.status in ("completed", "failed"))
        h.status = "failed"
        pretty_title, _ = pretty_tool_title(h.title)
        h.finished_at === nothing && (h.finished_at = time())
        chat_emit(h.chat, Dict{String,Any}("type" => "tool_update", "id" => h.id,
            "status" => "failed", "title" => pretty_title,
            "summary" => h.summary, "finished_at" => h.finished_at))
    end
    h.finished_at === nothing && (h.finished_at = time())
    append_block(h.chat.chat_session, m)
    nothing
end
Base.close(m::SummaryMsg) = (ensure_html!(m); append_block(m.chat.chat_session, m); chat_emit(m.chat, wire_final(m)); nothing)

# A live compaction: the line follows the compaction's status and summary until
# it ends; `close` stores a completed one.
to_message(chat::ChatModel, m::AgentClientProtocol.Compaction) = SummaryMsg(chat, m)
function process_update!(b::SummaryMsg, m::AgentClientProtocol.Compaction; from::Int = 0)
    try
        AgentClientProtocol.each_update(m) do c
            @lock MARKDOWN_LOCK begin
                b.status = c.status
                b.text = compaction_text(c)
                b.html = ""
            end
            chat_emit(b.chat, wire_final(b))
        end
    finally
        close(b)
    end
    return nothing
end

# ── Wire-dict builders (the browser protocol; byte-identical to before) ─────
# CommonMark for rendering — `Bonito.bonito_parser()` already turns on the
# extensions we want (TableRule, FootnoteRule, DollarMath, Admonition,
# Strikethrough, RawContent, AttributeRule), so we share its config instead
# of maintaining a parallel `enable!` list here. The bare stdlib `Markdown`
# / `CM.Parser()` paths were both wrong: stdlib `Markdown` italicizes
# intraword `_` (`foo_bar_baz` → `foo<em>bar</em>baz`); a bare `CM.Parser()`
# fixes that but drops tables on the floor (they came out as literal `|`).
# The parser is reused across calls; CommonMark.Parser is mutating but the
# parse + write_html cycle leaves it in the same state each time.
const MARKDOWN_PARSER = Bonito.bonito_parser()
# Serializes everything that touches MARKDOWN_PARSER and the per-message
# html caches. Two tasks render concurrently — the `run_chat!` consumer
# (append!/close → wire_chunk/wire_final) and the comm/session task
# (msgs.request → msg_to_dict → ensure_html!):
#   • MARKDOWN_PARSER is a MUTATING CommonMark parser; interleaved use from
#     two tasks can corrupt a parse.
#   • `ensure_html!`'s read-text → render → write-cache must not interleave
#     with `append!`'s text-grow + cache-clear, or a stale render computed
#     before the append lands in `m.html` AFTER the clear — `close` then
#     ships a final missing the trailing chunks.
const MARKDOWN_LOCK = ReentrantLock()
# Wrap the rendered html in `.markdown-body` so `Bonito.MarkdownCSS` (which
# is GitHub-style and already loaded into the shell) handles tables, code
# blocks, lists, etc. — we don't have to duplicate the styling.
markdown_html(text::AbstractString) = @lock MARKDOWN_LOCK let
    inner = sprint(io -> CM.html(io, MARKDOWN_PARSER(defuse_table_rule(String(text)))))
    "<div class=\"markdown-body\">" * inner * "</div>"
end

# The same for a markdown FILE, whose pictures and clips are relative to it:
# every relative source (an image's destination, the `src` of a raw
# `<img>`/`<video>`/`<source>`/`<audio>`) becomes `link(path)`, `path` being it
# unescaped and without query or fragment; `nothing` leaves one as written.
# `![clip](clip.mp4)` becomes a video, as in a shared page. `raw_html = false`
# leaves out the HTML written into the text, and links to a `javascript:` url.
function markdown_html(text::AbstractString, link::Function; raw_html::Bool = true)
    inner = @lock MARKDOWN_LOCK let
        ast = MARKDOWN_PARSER(defuse_table_rule(String(text)))
        for (node, entering) in ast
            entering || continue
            # `{onclick=…}` attributes survive `safe`: without raw HTML, none at all.
            raw_html || (node.meta = nothing)
            if node.t isa CM.Image
                url = linked_source(node.t.destination, link)
                url === nothing || (node.t.destination = url)
            elseif node.t isa CM.HtmlInline || node.t isa CM.HtmlBlock
                node.literal = replace(node.literal, RAW_MEDIA_TAG => tag -> relink_tag(tag, link))
            end
        end
        sprint(io -> CM.html(io, ast; safe = !raw_html))
    end
    inner = replace(inner, VIDEO_IMAGE_RE => s"<video controls preload=\"metadata\" src=\"\1\" title=\"\2\"></video>")
    return "<div class=\"markdown-body\">" * inner * "</div>"
end

const RAW_MEDIA_TAG = r"<(?:img|video|source|audio)\b[^>]*\bsrc=\"[^\"]*\""i
const VIDEO_IMAGE_RE = r"<img src=\"([^\"]+\.(?:mp4|webm|m4v|mov|ogv))\" alt=\"([^\"]*)\"\s*/?>"i

function relink_tag(tag::AbstractString, link::Function)
    m = match(r"\bsrc=\"([^\"]*)\""i, tag)
    url = linked_source(m.captures[1], link)
    url === nothing && return tag
    return replace(tag, m.match => "src=\"$(url)\""; count = 1)
end

"""
    relative_reference(url) -> Union{String,Nothing}

The local path a link in a markdown file names, unescaped and without its query
or fragment; `nothing` for one that is not relative (a scheme, a leading `/`)
or empty.
"""
function relative_reference(url::AbstractString)
    u = String(first(split(first(split(url, '#'; limit = 2)), '?'; limit = 2)))
    (isempty(u) || startswith(u, '/') || occursin(r"^[A-Za-z][A-Za-z0-9+.-]*:", u)) && return nothing
    return HTTP.unescapeuri(u)
end

linked_source(url::AbstractString, link::Function) =
    (path = relative_reference(url); path === nothing ? nothing : link(path))

# ── Working around CommonMark's GFM table rule ───────────────────────────────
# `CommonMark.TableRule` DELETES TEXT. `gfm_table` runs
#
#     finalize_literal!(container)          # empties the paragraph
#     header = container.literal            # takes its text
#     spec_str = rest_from_nonspace(parser)
#     if valid_table_spec(spec_str) … if !isempty(spec) … build the table
#
# — the paragraph is gutted BEFORE anything is validated, and no path puts it
# back. So every line of a paragraph before the last line that starts with `|`
# is silently dropped:
#
#     "x\n| a |\n| b |"  →  <p>| b |</p>          (verified, CommonMark 1.0.4)
#
# It is not an exotic case. Prose quoting piped shell output hits it, and so
# does every table being typed, because the message is re-rendered per streamed
# chunk and passes through `header | row` + `|-` on its way to `|---|`.
#
# We defuse it at the SOURCE instead: escape the leading `|` of any line that
# isn't part of a valid table, so the rule never fires and `\|` renders as a
# literal pipe. What this replaces was a check that re-scanned the OUTPUT html
# for every word of the input and swapped in escaped plain text if one was
# missing — 20× the cost of the render it guarded, on every chunk, and wrong in
# both directions (`href` "survived" as prose; an ordered list's `1.` did not,
# so any numbered list turned the whole message into plain text).
#
# The real fix is upstream: move `finalize_literal!`/`header` inside the
# `isempty(spec)` branch. Drop this the release after that lands.

# A spec line CommonMark will actually build columns from — its own regex.
const TABLE_SPEC_COLUMNS = r"\|([ ]*[: ]?[-]+[ :]?[ ]*)\|"
# Cheap gate: no line starts with a pipe ⇒ the rule cannot fire ⇒ nothing to do.
const LINE_LEADING_PIPE  = r"(?m)^[ \t]*\|"

table_spec_line(s::AbstractString) =
    !isempty(collect(eachmatch(TABLE_SPEC_COLUMNS, String(s); overlap = true)))

function defuse_table_rule(text::AbstractString)
    occursin(LINE_LEADING_PIPE, text) || return text
    lines = split(text, '\n'; keepempty = true)
    n = length(lines)
    intable = falses(n)      # belongs to a table CommonMark renders correctly
    infence = falses(n)
    open_fence = false
    for (k, l) in enumerate(lines)
        if startswith(lstrip(l), "```") || startswith(lstrip(l), "~~~")
            infence[k] = true; open_fence = !open_fence; continue
        end
        infence[k] = open_fence
    end
    # Mirrors the rule's own `!parser.indented`: an indented line is code, the
    # rule never fires on it, so it must never be escaped either.
    indented(l) = startswith(l, "    ") || startswith(l, "\t")
    i = 1
    while i <= n
        if !infence[i] && !indented(lines[i]) && i < n && table_spec_line(strip(lines[i + 1]))
            intable[i] = intable[i + 1] = true                 # header + spec
            j = i + 2
            while j <= n && !infence[j] && occursin('|', lines[j]) && !isempty(strip(lines[j]))
                intable[j] = true; j += 1                      # body rows
            end
            i = j
        else
            i += 1
        end
    end
    return join((intable[k] || infence[k] || indented(l) ? l :
                 replace(l, r"^([ \t]*)\|" => s"\1\\|"; count = 1)
                 for (k, l) in enumerate(lines)), '\n')
end

# "new message" event. Streaming-open shape for agent/thought (seeded with the
# first chunk); plain shape for user/tool/plan. `send!` adds the `n` count.
wire_new(::ChatModel, m::AgentMsg) =
    Dict{String,Any}("type" => "agent", "id" => m.id, "html" => "", "streaming" => true, "text" => m.text)
# A thought is committed whole (see `process!(::Thought)`): render it collapsed
# like a reloaded one (summary only, lazy body); `close` then ships the html.
wire_new(::ChatModel, m::ThoughtMsg) = msg_to_dict(m)
# Delegates to msg_to_dict so a live send gets the same inline-attachment
# split as a history reload.
wire_new(::ChatModel, m::UserMsg) = msg_to_dict(m)
wire_new(model::ChatModel, m::ToolMsg) = tool_header_dict(m, model.history)
wire_new(model::ChatModel, m::TodoListMsg) = msg_to_dict(m, model.history)
# A compaction's line opens with its status; `summary_update` follows it to the
# end (targeted by id — see `onSummaryUpdate` in bonitoagents.js).
wire_new(::ChatModel, m::SummaryMsg) = msg_to_dict(m)
wire_new(::ChatModel, m::NoteMsg) = msg_to_dict(m)

# Stream the FULL rendered html of the message-so-far rather than the text
# delta — so a live agent message reads as proper markdown (lists, headings,
# code blocks, bold, links) instead of running together as one wall of text
# whose newlines also get lost. CommonMark is cheap per parse (~µs) and
# claude-agent-acp chunks are paragraph-sized, not per-character, so the
# O(N²) cumulative cost over a single message stays well under a millisecond
# for typical lengths. `append!` already invalidated the cache; `ensure_html!`
# rebuilds it from the new accumulated text.
wire_chunk(m::AgentMsg, _t) = Dict{String,Any}(
    "type" => "chunk", "id" => m.id, "html" => ensure_html!(m))
wire_chunk(m::UserMsg, t) = Dict{String,Any}("type" => "user_chunk", "text" => t)

wire_final(m::AgentMsg) = Dict{String,Any}("type" => "agent_final", "id" => m.id, "html" => ensure_html!(m))
wire_final(m::ThoughtMsg) = Dict{String,Any}("type" => "thought_final", "id" => m.id, "html" => markdown_html(m.text))
wire_final(m::SummaryMsg) = Dict{String,Any}("type" => "summary_update", "id" => m.id,
                                              "html" => ensure_html!(m), "status" => m.status,
                                              "empty" => isempty(strip(m.text)))

# ── Rendering one ACP message into a bubble ─────────────────────────────────
# `process!` is the per-message renderer used by the `run_chat!` loop: turn the
# clean ACP message into a chat bubble, `send!` it, then stream its `updates`
# into that bubble via `process_update!`, from the cursor the commit stopped at.
# Only tools/plan override `process_update!`; text messages use the default.
function process!(chat::ChatModel, m::AgentClientProtocol.Message)
    # New reply/tool activity proves a transient retry recovered. History replay
    # has no open turn; compaction or reply text alone cannot clear a quota error.
    if m isa Union{AgentClientProtocol.AgentMessage,AgentClientProtocol.ToolCall} &&
       !isempty(AgentClientProtocol.open_turns(chat))
        resolve_session_notice!(chat; warnings_only = true)
    end
    # Commit what the message says RIGHT NOW, then stream from exactly that
    # point. The cursor is not decoration: a text message keeps its chunks, so a
    # bubble built from the first `n` and then fed the stream from 0 would print
    # those `n` twice (it did — "First paragraph. First paragraph. Still…").
    rendered = length(m.stream.items[])
    b = send!(chat, to_message(chat, m, rendered))
    return process_update!(b, m; from = rendered)
end

# Thoughts get special handling. This agent redacts the plaintext reasoning
# (the model returns thinking blocks with an empty `thinking` field and only an
# encrypted `signature`), so a thought is almost always EMPTY. We show a
# transient "reasoning…" indicator for the lifetime of the thought and only
# commit a real (collapsed, persisted) thought bubble if non-empty text
# actually arrives — empty redacted thoughts leave no trace in the store, while
# an agent that DOES expose plaintext still renders one.
function process!(chat::ChatModel, m::AgentClientProtocol.Thought)
    chat_emit(chat, Dict{String,Any}("type" => "thinking", "active" => true, "count" => 0))
    text = AgentClientProtocol.text(m)
    # Liveness counter for long thinks. The reasoning plaintext is redacted, so
    # we have nothing to render — but each streamed (empty) chunk still ticks the
    # channel, so the running chunk count is the only real-time proof that the
    # model is still churning. Shipped next to the "reasoning…" indicator.
    n = 0
    last_emit = 0.0
    try
        AgentClientProtocol.each_update(m) do delta
            text *= delta
            n += 1
            # Throttled to ~6/s — the count is a liveness ticker, and a wire
            # event per redacted token chunk (broadcast to every tab) was pure
            # overhead at high token rates. A ≤150 ms-stale count is invisible;
            # the finally's active=false handles teardown.
            #
            # No cancel gate: a cancelled turn's chunks are still the agent's
            # output, and the spinner is driven by the session's activity now,
            # not by whether wire events happen to stop arriving.
            if time() - last_emit > 0.15
                last_emit = time()
                chat_emit(chat, Dict{String,Any}("type" => "thinking", "active" => true, "count" => n))
            end
        end
    finally
        # MUST fire even if the update iteration threw (session died mid-
        # thought / channel closed with InvalidStateException). Without
        # this, the JS `bt-thinking-active` class stays on forever — the
        # whole "reasoning…" indicator is stuck until another full thought
        # turn completes successfully. `run_turn!`'s finally has a second
        # defensive emit as a belt-and-suspenders backstop.
        chat_emit(chat, Dict{String,Any}("type" => "thinking", "active" => false))
    end
    isempty(strip(text)) || close(send!(chat, ThoughtMsg(chat, text)))
    return nothing
end

# Remember the last non-empty `ConfigOption` set each agent's sessions reported, so
# the home "Session defaults" have its real choice lists before a chat is open.
# Server-wide cache (one observable per server); the model's `state` here is the
# parent, so all bridged home views update.
function cache_config_options!(model::ChatModel, opts)
    cfgs = Any[x for x in opts if x isa AgentClientProtocol.ConfigOption]
    isempty(cfgs) && return nothing
    st = model.state
    name = provider_name(shared(model).agent.provider)
    @lock st.lock let
        d = copy(st.last_config_options[])
        d[name] = cfgs
        st.last_config_options[] = d
    end
    return nothing
end

# Session-config changes mid-turn: pure header metadata — update the shared
# observable, no chat bubble, no persistence (config is ephemeral per
# connection; the next bring-up resets it from the session-setup result).
function process!(chat::ChatModel, m::AgentClientProtocol.ConfigUpdate)
    s = shared(chat)
    # The spec payload is the COMPLETE config state: replace the ConfigOption
    # items, preserve any other meta kinds a future parser may have added.
    rest = [x for x in s.session_meta[] if !(x isa AgentClientProtocol.ConfigOption)]
    s.session_meta[] = Any[m.options..., rest...]
    cache_config_options!(chat, m.options)
    return nothing
end

function process!(chat::ChatModel, m::AgentClientProtocol.ModeUpdate)
    s = shared(chat)
    s.session_meta[] = Any[map(s.session_meta[]) do x
        x isa AgentClientProtocol.ConfigOption && x.id == "mode" ?
            AgentClientProtocol.ConfigOption(x.id, x.name, x.description,
                x.category, m.mode_id, x.choices) : x
    end...]
    return nothing
end

# Context/cost telemetry (after every assistant message): pure header
# metadata, no bubble, no persistence — the next turn refreshes it.
#
# While the model thinks, recent models stream no thinking text: the updates
# that come instead carry Claude Code's estimate of the tokens thought so far,
# and the chat shows it under the last message, so a long think reads as
# progress and not as a stalled agent.
function process!(chat::ChatModel, m::AgentClientProtocol.UsageUpdate)
    shared(chat).usage[] = (used = m.used, size = m.size,
                            cost = m.cost_amount, origin = m.origin_kind)
    m.thinking_tokens === nothing ||
        chat_emit(chat, Dict{String,Any}("type" => "thinking_tokens", "tokens" => m.thinking_tokens))
    return nothing
end

# The agent's slash-command set (complete state): store + ship to JS for the
# composer's `/` autocomplete (see `commands` in bonitoagents.js dispatch).
function process!(chat::ChatModel, m::AgentClientProtocol.CommandsUpdate)
    s = shared(chat)
    s.available_commands[] = m.commands
    chat_emit(chat, commands_event(m.commands))
    return nothing
end

commands_event(cmds) = Dict{String,Any}("type" => "commands",
    "items" => [Dict{String,Any}("name" => c.name, "description" => c.description,
                                 "hint" => something(c.hint, ""))
                for c in cmds])

# Adopt the AUTHORITATIVE config state the agent returns in a session/new,
# session/load, or session/set_config_option result. The `set_config_option`
# RESPONSE carries the complete updated `configOptions` (verified on the wire,
# claude-agent-acp 0.42.0 — it is NOT an empty object, and no separate
# `config_option_update` notification arrives for model/effort), so reading it
# back is the correct source of truth — it even reflects a value the agent
# clamped or rejected. Replaces the ConfigOption items on `session_meta`,
# preserving any other meta kinds. No-op (returns false) when the result has no
# configOptions (e.g. the test mock returns `{}`), so callers fall back to the
# optimistic single-field patch.
function adopt_config_options!(model::ChatModel, result)
    opts = AgentClientProtocol.parse_config_options(result)
    isempty(opts) && return false
    s = shared(model)
    rest = [x for x in s.session_meta[] if !(x isa AgentClientProtocol.ConfigOption)]
    s.session_meta[] = Any[opts..., rest...]
    cache_config_options!(model, opts)
    return true
end

# Swap `current_value` when a successful legacy setter returns no option list.
function patch_config_value!(s, cfg_id::AbstractString, value::AbstractString)
    s.session_meta[] = Any[map(s.session_meta[]) do x
        x isa AgentClientProtocol.ConfigOption && x.id == cfg_id ?
            AgentClientProtocol.ConfigOption(x.id, x.name, x.description,
                x.category, String(value), x.choices) : x
    end...]
    return nothing
end

# The name the agent gives a permission mode ("Full access" for Codex's
# `agent-full-access`), as the header lists it.
function mode_choice_name(model::ChatModel, value::AbstractString)
    for o in shared(model).session_meta[]
        o isa AgentClientProtocol.ConfigOption && o.id == "mode" || continue
        i = findfirst(c -> c.value == value, o.choices)
        i === nothing || return AgentClientProtocol.choice_label(o, o.choices[i])
    end
    return String(value)
end

# User clicked a config option (model / mode / effort) in the header pill.
# Apply off-task, serially with bring-up and other picks. Only a confirmed
# response from the current connection may update the header.
function apply_config_pick!(model::ChatModel, cfg_id::AbstractString,
                            value::AbstractString)
    cli = client(model.agent)
    cli === nothing && return false

    s = shared(model)
    any(o -> o isa AgentClientProtocol.ConfigOption && o.id == cfg_id &&
        any(c -> c.value == value, o.choices), s.session_meta[]) || return false
    @async try
        lock(s.config_lock) do
            client(s.agent) === cli || return
            result = AgentClientProtocol.set_config_option!(cli, cfg_id, value)
            client(s.agent) === cli || return
            adopt_config_options!(s, result) || patch_config_value!(s, cfg_id, value)
        end
    catch e
        @warn "set_config_option failed" cfg_id value exception = e
        client(s.agent) === cli || return
        s.last_error[] = "Could not apply $cfg_id: $(sprint(showerror, e))"
    end
    return true
end

# ── Desired session config (permission mode / effort / model) ─────────────────
# claude reports these as ACP config options, but we can neither trust nor rely
# on them: on `session/load` (resume) claude-agent-acp reports mode/model/effort
# ALL as "default" regardless of the session's real settings, and permission mode
# + effort are per-invocation in claude (they reset to "default" on resume; the
# `CLAUDE_PERMISSION_MODE` env is a no-op — claude ignores it). So we DRIVE them:
# assert the desired config via `set_config_option` on every bring-up (fresh AND
# resume), and persist per-thread picks so a resumed thread returns exactly as the
# user left it. Verified against claude 2.1.195 / claude-agent-acp 0.42.0.
const DEFAULT_PERMISSION_MODE = "default"
const DEFAULT_EFFORT          = "xhigh"

project_of(model::ChatModel) =
    isempty(model.project_id) ? nothing :
        get(model.state.projects[], model.project_id, nothing)

# The config to assert at bring-up: for each option id, the candidate values in
# order, this chat's own pick, then this agent's default from the home "Session
# defaults", then the built-in mode and effort. The first one the agent may get
# is applied. Model has no built-in value: a chat nobody chose one for keeps the
# agent's own default.
#
# `listed`: the value goes only where the agent lists it verbatim. A chat's pick
# may be another agent's (a chat keeps them across a switch, so a permission
# mode carries over where the new agent has it too), and the built-in values are
# nobody's: Codex has no "xhigh". An agent's own default goes as it is, because
# it is keyed by that agent: it resolves a preference itself (`opus[1m]` to a
# model it lists) or refuses it, said in the chat. Only sending what was listed
# verbatim skipped the dashboard's `opus[1m]` once the adapter stopped listing
# `[1m]` forms, and every chat without a model pick ran on fable from
# ~/.claude/settings.json instead (2026-12-14).
const ConfigValue = @NamedTuple{value::String, listed::Bool}

function effective_session_config(model::ChatModel)
    cfg = Dict{String,Vector{ConfigValue}}()
    add!(id, value, listed) = push!(get!(Vector{ConfigValue}, cfg, id), (value = value, listed = listed))
    p = project_of(model)
    if p !== nothing
        for (id, v) in p.desired_config
            add!(id, v, true)
        end
    end
    defaults = get(model.state.default_session_config[], provider_name(shared(model).agent.provider),
                   Dict{String,String}())
    for (id, v) in defaults
        add!(id, v, false)
    end
    add!("mode", DEFAULT_PERMISSION_MODE, true)
    add!("effort", DEFAULT_EFFORT, true)
    return cfg
end

# Bring-up schedules this off-task so opening a chat stays responsive. The
# prompt path waits for it before sending: an optimistic permission label must
# never stand in for the agent actually accepting that permission mode.
function apply_session_config!(model::ChatModel; wait::Bool = false, submission = nothing)
    cli = client(model.agent); cli === nothing && return nothing
    s = shared(model)
    apply = function ()
        @lock s.config_lock let
            client(s.agent) === cli || return
            # What this chat saved that the agent does not offer or refused:
            # (option id, value, why). Said in the transcript once the rest is
            # applied, with what the chat uses instead.
            missed = Tuple{String,String,String}[]
            p = project_of(s)
            for (id, candidates) in effective_session_config(s)
                current = findfirst(o -> o isa AgentClientProtocol.ConfigOption && o.id == id,
                                    s.session_meta[])
                current === nothing && continue
                option = s.session_meta[][current]
                # The chat's own pick may be another agent's (it keeps them
                # across a switch) or one the agent stopped listing. It is
                # forgotten, so this agent's Session default or its own applies
                # from now on, and the chat says so once rather than on every
                # bring-up.
                own = p === nothing ? nothing : get(p.desired_config, id, nothing)
                if own !== nothing && !any(ch -> ch.value == own, option.choices)
                    forget_desired_config!(s, id)
                    push!(missed, (id, own, "is not one $(label(s.agent.provider)) offers"))
                end
                i = findfirst(c -> !c.listed || any(ch -> ch.value == c.value, option.choices), candidates)
                i === nothing && continue
                val = candidates[i].value
                option.current_value == val && continue
                result = try
                    AgentClientProtocol.set_config_option!(cli, id, val)
                catch e
                    # The agent refused the value (an RPC error). The session
                    # goes on with its own, and the chat says which. A refused
                    # permission mode stops the prompt instead (below).
                    (e isa ErrorException && id != "mode") || rethrow()
                    @warn "the agent refused a saved session setting" project_id = s.project_id id val exception = e
                    val == own && forget_desired_config!(s, id)
                    push!(missed, (id, val, "was refused by $(label(s.agent.provider)) ($(e.msg))"))
                    continue
                end
                client(s.agent) === cli || return
                adopt_config_options!(s, result) || patch_config_value!(s, id, val)
                if id == "mode"
                    confirmed = only(o.current_value for o in s.session_meta[]
                        if o isa AgentClientProtocol.ConfigOption && o.id == id)
                    confirmed == val || error("The agent did not accept the saved permission mode '$val' (reported '$confirmed').")
                end
            end
            isempty(missed) || post_note!(s, settings_note(s, missed))
        end
    end
    task = @async try
        apply()
        nothing
    catch e
        @warn "apply_session_config failed" exception = e
        client(s.agent) === cli &&
            (s.last_error[] = "Could not restore agent settings: $(sprint(showerror, e))")
        e
    end
    wait || return nothing
    if submission !== nothing
        # Stop pauses the outbox entry even before a prompt exists. Release the
        # consumer immediately; the bounded settings RPC may finish on its own.
        timedwait(() -> istaskdone(task) || submission.status != :sending, Inf; pollint = 0.01)
        submission.status == :sending || return false
    end
    result = fetch(task)
    result === nothing || throw(result)
    return true
end

# Remember a user's header-pill pick on the thread so resume restores it.
function persist_desired_config!(model::ChatModel, cfg_id::AbstractString, value::AbstractString)
    p = project_of(model); p === nothing && return nothing
    p.desired_config[String(cfg_id)] = String(value)
    save_projects!(model.state)
    return nothing
end

function forget_desired_config!(model::ChatModel, cfg_id::AbstractString)
    p = project_of(model); p === nothing && return nothing
    delete!(p.desired_config, String(cfg_id))
    save_projects!(model.state)
    return nothing
end

# "This chat's saved mode “bypassPermissions” is not one Codex offers, so it
# uses “Auto review”." One sentence per setting, with what the session runs on
# after `apply_session_config!`.
function settings_note(model::ChatModel, missed)
    sentences = map(missed) do (id, value, why)
        option = only(o for o in shared(model).session_meta[]
                      if o isa AgentClientProtocol.ConfigOption && o.id == id)
        choice = AgentClientProtocol.current_choice(option)
        now = choice === nothing ? option.current_value : AgentClientProtocol.choice_label(option, choice)
        "This chat's saved $(lowercase(option.name)) “$(value)” $(why), so it uses “$(now)”."
    end
    return join(sentences, " ") * " Pick another in the chat header, or set one for " *
        "$(label(shared(model).agent.provider)) under Session defaults."
end

# A note from BonitoAgents in the transcript, kept with the chat's history.
function post_note!(model::ChatModel, text::AbstractString)
    s = shared(model)
    note = send!(s, NoteMsg(text))
    append_block(s.chat_session, note)
    return note
end

# `upto` is how many chunks the caller is committing (see `process!`); anything
# that is complete the moment it is built ignores it.
to_message(chat::ChatModel, m::AgentClientProtocol.Message, upto::Integer) = to_message(chat, m)
to_message(chat::ChatModel, m::AgentClientProtocol.AgentMessage, upto::Integer) =
    AgentMsg(chat, AgentClientProtocol.text(m, upto))
to_message(chat::ChatModel, m::AgentClientProtocol.AgentMessage) =
    AgentMsg(chat, AgentClientProtocol.text(m))
to_message(chat::ChatModel, m::AgentClientProtocol.UserMessage, upto::Integer = typemax(Int)) =
    UserMsg(chat, AgentClientProtocol.text(m, upto))
# Typed dispatch on the ACP variant — one method per concrete `ToolCall`.
to_message(chat::ChatModel, tc::AgentClientProtocol.GenericTool)   = build_tool_msg(chat, tc)
to_message(chat::ChatModel, tc::AgentClientProtocol.BashCall)      = build_tool_msg(chat, tc)
to_message(chat::ChatModel, tc::AgentClientProtocol.TaskCall)      = build_tool_msg(chat, tc)
to_message(chat::ChatModel, tc::AgentClientProtocol.MCPCall)       = build_tool_msg(chat, tc)
to_message(chat::ChatModel, tc::AgentClientProtocol.TodoWriteCall) = TodoListMsg(chat, tc.entries)
to_message(chat::ChatModel, m::AgentClientProtocol.Plan)           = TodoListMsg(chat, m.entries)

# Concrete-typed builders for the ToolMsg variants: shared bubble state into
# `Message`, tool-specific arguments parsed into TYPED fields (`apply_input!`).
# The summary heuristic keys on the ACP KIND (a Bash `mv` wants the move
# summary), so it always routes through `builtin_msg_type(kind)` — see
# `content_summary`. `finished` stamps replayed history (never ticks a timer).
tool_message(tc, chat::Union{ChatModel,Nothing}; finished::Bool = false) =
    Message(tc.id, tc.kind, tool_call_name(tc),
            tc.title, tc.status,
            content_summary(builtin_msg_type(tc.kind, tool_call_name(tc)), tc.content),
            time(), finished ? time() : nothing, chat)

function build_tool_msg(chat::ChatModel, tc::AgentClientProtocol.GenericTool)
    # An agent that named the tool in a form the ACP layer couldn't split still
    # gets the typed card — see `resolve_mcp_tool`.
    r = resolve_mcp_tool(agent_tool_label(tc))
    if r !== nothing
        server, tool = r
        m = build_mcp_msg(mcp_msg_type(tool), tool_message(tc, chat), server, tool)
        apply_input!(m, tc.raw_input)
        return m
    end
    m = builtin_msg_type(tc.kind, tc.name)(tool_message(tc, chat))
    apply_input!(m, tc.raw_input)
    return m
end

build_tool_msg(chat::ChatModel, tc::AgentClientProtocol.BashCall) =
    BashToolMsg(tool_message(tc, chat);
                command = tc.command, description = tc.description,
                is_background = tc.run_in_background)

function build_tool_msg(chat::ChatModel, tc::AgentClientProtocol.TaskCall)
    m = TaskToolMsg(tool_message(tc, chat);
                    description = tc.description, is_background = tc.run_in_background,
                    task_name = tc.task_name)
    m.since_store = lock(() -> length(shared(chat).msgs_store), shared(chat).lock)
    return m
end

function build_tool_msg(chat::ChatModel, tc::AgentClientProtocol.MCPCall)
    T = mcp_msg_type(tc.tool_name)
    m = build_mcp_msg(T, tool_message(tc, chat), tc.server, tc.tool_name)
    apply_input!(m, tc.raw_input)
    return m
end

# The pill SUMMARY for an eval is the ENV it ran in — NOT the code (redundant
# with the body's Code section and the `bt_julia_eval` title). Set per-SNAP
# (`snap_summary`, dispatch on type): `env_path` rides the STREAMED rawInput, so
# it isn't known at construction — once `update_from_snap!` merged the args, the
# next summary derivation shows the env.
eval_env_label(m::JuliaEvalCall) =
    "env " * (isempty(m.env_path) ? "<temp>" : m.env_path) *
    (isempty(m.worker) ? "" : " · on " * m.worker)
eval_env_summary(m::JuliaEvalCall) = eval_env_label(m)

snap_summary(::ToolMsg, snap)         = content_summary(builtin_msg_type(snap.kind, tool_call_name(snap)), snap.content)
# A search's most useful line is the query, not just how many hits it got — and
# for agents that send no path (kimi) the hit count is otherwise all there is.
function snap_summary(b::SearchToolMsg, snap)
    hits = content_summary(SearchToolMsg, snap.content)
    isempty(b.pattern) && return hits
    return isempty(hits) ? "\"$(b.pattern)\"" : "\"$(b.pattern)\" · $hits"
end
snap_summary(b::JuliaEvalCall, snap)  = eval_env_summary(b)
# The shown file's size from its reference; under the agent's caption, its name too.
function snap_summary(b::ShowToolMsg, snap)
    ref = find_show_reference(snap.content)
    size = ref === nothing ? nothing : parse_show_size(ref)
    parts = String[]
    isempty(b.caption) || isempty(b.path) || push!(parts, basename(b.path))
    size === nothing || push!(parts, size)
    return join(parts, " · ")
end
# The wait says what it waits on, then how that went: its result's first line
# ("waited 12.3s (until all): 2 of 3 runs finished; still running: r6 …"),
# from the colon on.
function snap_summary(b::JuliaWaitToolMsg, snap)
    for c in snap.content
        c isa AgentClientProtocol.TextContent || continue
        first_line = first(split(c.text, '\n'))
        i = findfirst(": ", first_line)
        return String(strip(i === nothing ? first_line : first_line[last(i)+1:end]))
    end
    return "waiting for " * (isempty(b.runs) ? "every open run" : join(b.runs, ", "))
end

# Default: stream the message's text deltas into the bubble, then finalize.
function process_update!(b::ChatMsg, m::AgentClientProtocol.Message; from::Int = 0)
    try
        AgentClientProtocol.each_update(m; from) do delta
            append!(b, delta)
        end
    finally
        # The `close(b)` MUST fire even when the update iteration threw
        # (session died mid-stream). `Base.close(::AgentMsg/::ThoughtMsg)`
        # is now idempotent + emits `agent_final`/`thought_final`, so the
        # browser sees a finalized bubble instead of one stuck in
        # `bt-stream-active`. If we somehow miss this path the orphan
        # (This is the ONLY thing that closes it — a `finally` cannot be skipped,
        # which is why the end-of-turn orphan sweep that used to back this up was
        # covering a case that could not happen.)
        close(b)
    end
    return nothing
end

# Tools: persist the content snapshot to disk (so the lazily-loaded body stays
# current), re-render the header on each change, finalize on terminal status.
# A tool's `updates` channel yields the (mutated) ToolCall after each change.
# `b::ToolMsg` covers every concrete variant — they all carry the same five
# header fields the update path touches.
function process_update!(b::ToolMsg, m::AgentClientProtocol.ToolCall; from::Int = 0)
    h = b.message
    try
        # INSIDE the try. `send!` already put this bubble in the store, so a
        # throw out here left it there streaming with nothing to close it — the
        # single window that the end-of-turn orphan sweep existed to cover, for
        # one line. Under the try it closes itself, where the failure happens.
        pin_tool!(h.chat, b)
        persist_tool_content!(h.chat.history, m)
        cache_tool_content!(h.chat, m.id, m.content)
        # The "new" wire event (send!, inside process!) fired BEFORE this
        # initial persist, so content-derived header extras — ✎ editable,
        # bt_show auto-expand, media mime — were missing for a tool that
        # arrived already-terminal (e.g. a completed Read: no later snap ever
        # comes to carry them). Re-emit just those extras when the initial
        # content warrants any.
        if !isempty(m.content)
            pt0, _ = pretty_tool_title(tool_title(b))
            d0 = Dict{String,Any}("type" => "tool_update", "id" => tool_id(b),
                "status" => tool_status(b), "title" => pt0, "summary" => tool_summary(b))
            (auto_expand_body(b, m.content) || has_show_reference(m.content)) &&
                (d0["expand"] = true)
            auto_expand_full(b, m.content) && (d0["expand_full"] = true)
            live_result_embed(b, m.content) && (d0["live_embed"] = true)
            mime0 = tool_media_mime(m.content)
            mime0 === nothing || (d0["show_mime"] = mime0)
            hd0 = Dict{String,Any}("kind" => tool_kind(b), "title" => pt0)
            hint0 = tool_path_hint(b)
            hint0 === nothing || (hd0["path_hint"] = hint0)
            ep0 = editable_path_from(hd0, m.content)
            if ep0 !== nothing
                d0["editable"]  = true
                d0["edit_path"] = ep0
            end
            (haskey(d0, "expand") || haskey(d0, "show_mime") ||
             haskey(d0, "editable") || haskey(d0, "live_embed")) &&
                chat_emit(h.chat, d0)
        end
        shown_running = Ref(false)
        body_snapshot = Ref{Any}(tool_body_snapshot(b, m.content))
        AgentClientProtocol.each_update(m) do snap
            prev_status = h.status
            h.status = snap.status
            # Stamp `finished_at` on terminal-transition so the live timer freezes.
            prev_status in ("completed", "failed") || !(h.status in ("completed", "failed")) ||
                (h.finished_at = time())
            persist_tool_content!(h.chat.history, snap)
            cache_tool_content!(h.chat, snap.id, snap.content)
            # Per-type extraction from THIS snap (e.g. an eval call pulls the
            # streamed arguments off the snap for the code/env extras;
            # TaskToolMsg flips `is_background` off a late run_in_background /
            # outputFile). Re-`pin_tool!` after: a Task that JUST became a
            # background subagent enters the bar now (the top-of-loop pin ran
            # while `is_background` was still false). `pin_tool!`/`push!` are
            # idempotent, so this is a no-op for everything already in/out.
            update_from_snap!(b, snap)
            # After the merge: a title can come from the call's arguments (bt_show's).
            h.title = snap_title(b, snap.title)
            pin_tool!(h.chat, b)
            # Summary AFTER the snap merge (dispatch on type): an eval shows its
            # env — which only lands once the streamed arguments merged just
            # above — everything else the content summary.
            h.summary = snap_summary(b, snap)
            pretty_title, _ = pretty_tool_title(h.title)
            d = Dict{String,Any}("type" => "tool_update", "id" => h.id,
                "status" => h.status, "title" => pretty_title, "summary" => h.summary)
            next_body = tool_body_snapshot(b, snap.content)
            if next_body != body_snapshot[]
                d["refresh_body"] = true
                body_snapshot[] = next_body
            end
            # A background subagent: mark the bubble so the browser renders its
            # background/taskbar affordance (the pill itself comes from the shared
            # TaskBar observable via the `push!` above).
            if is_taskbar_item(b)
                d["background"] = true
                d["taskbar"]   = true
                # The launch-ack `completed` (and the `finished_at` it stamps) is a
                # LIE while this is a LIVE background subagent/bash — it's still
                # running in the bar. Show the bubble as in-progress, not completed;
                # `finalize!` emits the REAL terminal state when it actually ends.
                d["status"] = "in_progress"
            end
            (!is_taskbar_item(b) && h.finished_at !== nothing) &&
                (d["finished_at"] = h.finished_at)
            # Auto-expand the body: `bt_show` tool once content carries a
            # `shown:` ref, or an edit tool once its first DiffContent has landed
            # (so the compact Monaco preview shows up under the header without a
            # click). `auto_expand_body` dispatches on the type + content
            # presence — no content sniffing inline here.
            (auto_expand_body(b, snap.content) || has_show_reference(snap.content) ||
             opens_as_finished_run(b, shown_running[])) &&
                (d["expand"] = true)
            shown_running[] |= h.status in ("pending", "in_progress")
            auto_expand_full(b, snap.content) && (d["expand_full"] = true)
            live_result_embed(b, snap.content) && (d["live_embed"] = true)
            # A running eval starts its live stdout tail (idempotent). The real
            # claude wire keeps the status at "pending" for the whole MCP call
            # (no in_progress transition while the tool runs — observed live;
            # the old in_progress gate meant the tail never appeared outside
            # the mock), so any non-terminal status with code counts as running.
            b isa JuliaEvalCall && h.status in ("pending", "in_progress") &&
                !isempty(b.code) && start_eval_stream!(b)
            # Displayable media (bt_show mime, or inline image content from
            # e.g. Read on a PNG) — the client's Native Images mode keys on
            # this; ship it with the update that carries the result.
            mime = tool_media_mime(snap.content)
            mime === nothing || (d["show_mime"] = mime)
            # Path-link affordance — content/arguments usually land with an
            # update, not the initial header, so re-derive it per snap.
            hd = Dict{String,Any}("kind" => tool_kind(b), "title" => pretty_title)
            hint = tool_path_hint(b)
            hint === nothing || (hd["path_hint"] = hint)
            ep = editable_path_from(hd, snap.content)
            if ep !== nothing
                d["editable"]  = true
                d["edit_path"] = ep
            end
            # Eval extras (code preview / timeout / ⊗): the arguments stream
            # in AFTER the initial header (see update_from_snap!(::MCPToolMsg)),
            # so each snap re-ships them once available — the client adds the
            # missing affordances on the fly.
            snap_header_extras!(d, b)
            chat_emit(h.chat, d)
        end
    finally
        # Foreground tools finalize here; a background task (in the bar) is
        # finalized by the TaskBar's OWN loop (`isdone` → `finished!` →
        # `finalize!`) off its output-file fd-close, so we leave it live/pinned.
        in_taskbar(b) || close(b)
    end
    return nothing
end

# Does this tool's body auto-open on render? Two signals:
#   • Edit tool whose snap content has a `DiffContent` — the body IS the
#     diff preview now (compact Monaco editor under the header); the user
#     should see it without an extra click. The auxiliary `snap_content`
#     parameter lets the generic loop pass the SAME snap content it's
#     about to ship, so we don't re-load from cache/disk.
#   • Everything else stays click-to-expand.
auto_expand_body(::ToolMsg, snap_content) = false
auto_expand_body(::ShareToolMsg, snap_content) = !isempty(snap_content)
auto_expand_body(m::EditToolMsg, snap_content) =
    any(c -> c isa DiffContent, snap_content) ||
    !isempty(m.new_string) || !isempty(m.old_string)
# Eval: eager-mount the compact body while the code RUNS (the body's first
# section is the full Monaco Code editor, height-capped by the client's
# compact mode — "the preview IS the editor, collapsed to ~4 lines"), and
# again once completed with a result (paired with `auto_expand_full`).
auto_expand_body(m::JuliaEvalCall, snap_content) =
    tool_status(m) in ("pending", "in_progress") ? !isempty(m.code) :
    auto_expand_full(m, snap_content) ||
    (tool_status(m) == "completed" &&
     (outdated_worker_content(snap_content) ||
      bonito_upgrade_content(snap_content) !== nothing))

# An eval opens while it runs (above). One whose first state to come through is
# already its end opens the same way: a tool is one object updated in place, so
# a quick call can be over before the chat first sees it, already "completed"
# (e2e:codex_wire on CI). Not one shown running: it opened then, and may have
# been closed since. History never comes through here (`adopt_replay!`).
opens_as_finished_run(::ToolMsg, shown_running::Bool) = false
opens_as_finished_run(m::JuliaEvalCall, shown_running::Bool) =
    !shown_running && !isempty(m.code)

# The tool holds a LIVE result embed: a worker-parked value the body mounts
# via `RemoteRef` (values AND errors — both are parked refs rendered live).
# The client gives such cards `bt_show_app`'s output handling: the ⤢ detach
# button (embed adopted into its own workspace panel, same live DOM node)
# and keep-alive parking on scroll-off (the btApp LRU — plain virtualization
# would drop the DOM, closing the sub-session and killing e.g. a WGLMakie
# canvas). Typed, default off; eval: completed + a result descriptor as the
# final content block (exact decode of our own json — no sniffing).
live_result_embed(::ToolMsg, snap_content) = false
function live_result_embed(m::JuliaEvalCall, snap_content)
    tool_status(m) == "completed" || return false
    isempty(snap_content) && return false
    c = snap_content[end]
    return c isa AgentClientProtocol.TextContent &&
        result_descriptor(c.text) !== nothing
end

# FULL uncollapse (not just the compact eager-mount) — typed, default off.
# Eval: exactly when a live result embed exists (the eval returned
# != nothing, value or error); the result should be visible without a click.
auto_expand_full(::ToolMsg, snap_content) = false
# FULL uncollapse is tied to a LIVE result embed (which mounts extra JS): keep it
# embed-only. An outdated-worker card instead opens just its BODY (below) so the
# banner shows without triggering embed-mount logic against a non-existent embed.
auto_expand_full(m::JuliaEvalCall, snap_content) =
    live_result_embed(m, snap_content)
# Two-arg fallback for tests / call sites that don't have the snap yet.
auto_expand_body(b::ToolMsg) = auto_expand_body(b, Any[])

# Per-snap state mutation, run inside the generic loop BEFORE the expand/emit
# decisions so freshly-captured state (e.g. MCPToolMsg's streamed arguments)
# participates in this snap's tool_update — the browser receives the affordances
# on the SAME update that carried the result, no second round-trip.
snap_header_extras!(::Dict, ::ToolMsg) = nothing
snap_header_extras!(d::Dict, b::MCPToolMsg) = (mcp_input_extras!(d, b); nothing)

update_from_snap!(::ToolMsg, _snap) = nothing
# Background-subagent detection + the async `outputFile`, BOTH of which arrive on
# a LATER `tool_call_update`, never the initial `tool_call`: claude-agent-acp
# STREAMS rawInput (so `run_in_background` shows up late — see `merge_late_input!`)
# and the `async_launched` ack carries the transcript `outputFile` in
# `_meta.claudeCode.toolResponse`. The generic tool loop — unlike the bash path
# (`process_update!(::BashToolMsg)`) — doesn't propagate either to the message, so
# we do it here: a `run_in_background` flag OR an `outputFile` means this IS a
# background subagent. Flipping `is_background` is what lets `process_update!`
# re-`pin_tool!` it (the top-of-loop pin ran while the flag was still false).
#
# The `outputFile` is the DETERMINISTIC completion handle: the TaskBar's loop
# reads it (`isdone(::TaskToolMsg)`) for the subagent's final `end_turn` marker.
# We do NOTHING with the tool_call's own `completed` status — that fires at
# LAUNCH, not at real completion. So a launched subagent stays in the bar until
# its transcript says done (or the user ⊗-stops it), never because the wire lies.
function update_from_snap!(b::TaskToolMsg, snap)
    snap isa AgentClientProtocol.TaskCall || return nothing
    (snap.run_in_background || !isempty(snap.output_file)) && (b.is_background = true)
    if isempty(b.bg_output_path) && !isempty(snap.output_file)
        b.bg_output_path = snap.output_file
        b.bg_offset      = 0
    end
    isempty(b.agent_id) && (b.agent_id = snap.agent_id)
    return nothing
end
# Streamed tool input: the typed argument fields were parsed at build time,
# when claude-agent-acp typically hasn't sent the arguments yet (rawInput
# arrives on a later tool_call_update; ACP merges it into the live call).
# Re-parse the merged arguments off each snap so the eval extras (code preview,
# timeout, ⊗) and the ✎ path hint see them.
function update_from_snap!(b::MCPToolMsg, snap)
    snap isa AgentClientProtocol.MCPCall && apply_input!(b, snap.raw_input)
    return nothing
end
# …and for an eval, the completed content fills the Output text + result slot.
# The body is mounted during the run, so this is what makes the terminal state
# appear — there is no second render to carry it (see `eval_body_dom`).
function update_from_snap!(b::JuliaEvalCall, snap)
    snap isa AgentClientProtocol.MCPCall && apply_input!(b, snap.raw_input)
    # The run may have been announced before this card existed: the run's
    # frames and the call's travel separate roads (eval_runs.jl).
    adopt_run!(b)
    eval_result!(b, result_content(b, snap.content))
    return nothing
end
function update_from_snap!(b::BuiltinToolMsg, snap)
    snap isa AgentClientProtocol.GenericTool || return nothing
    apply_input!(b, snap.raw_input)
    # A SendMessage that ran a finished or stopped background subagent again.
    isempty(snap.resumed_agent) || revive_subagent!(tool_chat(b), snap.resumed_agent)
    return nothing
end

# Background bash (`run_in_background`): the agent "completes" the tool_call the
# instant the command is LAUNCHED and hands back an output-file path; the shell
# keeps running. We do the normal persist + header updates but, instead of
# finalizing on "completed", capture the output path and `push!` it into the
# TaskBar (membership IS liveness) — the bar's own loop then streams the file and
# `finished!`es it when the shell exits. Non-background bashes fall through to
# the generic ToolMsg handling.
function process_update!(b::BashToolMsg, m::AgentClientProtocol.ToolCall; from::Int = 0)
    h = b.message
    try
        pin_tool!(h.chat, b)          # inside the try — see the ToolMsg method
        persist_tool_content!(h.chat.history, m)
        AgentClientProtocol.each_update(m) do snap
            h.status  = snap.status
            h.title   = snap.title
            h.summary = content_summary(builtin_msg_type(snap.kind), snap.content)
            # Streamed tool input: command/description/run_in_background are
            # usually EMPTY on the initial tool_call and arrive on a later
            # update (ACP merges them into the live BashCall) — refresh.
            if snap isa AgentClientProtocol.BashCall
                isempty(snap.command) || (b.command = snap.command)
                snap.description === nothing || (b.description = snap.description)
                snap.run_in_background && (b.is_background = true)
                # The pill's label re-derives from the message on the bar's clock
                # tick (`taskbar_slot_label`), so the human description shows up
                # once it streams in — no explicit re-pin needed.
            end
            persist_tool_content!(h.chat.history, snap)
            # Detect a background launch from the RESULT ("…running in background…
            # Output is being written to: <path>"), NOT from rawInput's
            # `run_in_background` — some agent builds don't forward it, so
            # `is_background` reads false even for a real background bash. The result
            # text is the reliable signal; flip `is_background` on so the taskbar +
            # `is_live` treat it as the live task it is.
            if isempty(b.bg_output_path)
                path = parse_bg_output_path(snap.content)
                if path !== nothing
                    @debug "background task detected from result" id = h.id path = basename(path)
                    b.is_background  = true
                    b.bg_output_path = path
                    b.bg_offset      = 0
                    push!(chat_taskbar(h.chat), b)   # enters the bar → the bar's loop owns it (membership IS liveness)
                end
            end
            # Foreground bash (or a failed launch): stamp finished_at on terminal.
            # A live background task (in the bar) is left unstamped — the bar's
            # loop finalizes it on the output file's fd-close.
            if !in_taskbar(b) && h.status in ("completed", "failed")
                h.finished_at === nothing && (h.finished_at = time())
            end
            # Claude's human-readable description beats the raw script as
            # the visible title ("Monitor system load" vs a 5-line loop).
            # The command itself stays available in the body + tooltip.
            pretty_title, _ = pretty_tool_title(bash_display_title(b))
            d = Dict{String,Any}("type" => "tool_update", "id" => h.id,
                "status" => in_taskbar(b) ? "in_progress" : h.status,
                "title" => pretty_title, "summary" => h.summary)
            # Description took over the title → the raw command rides as a
            # header tooltip.
            b.description === nothing || isempty(b.command) ||
                (d["command"] = b.command)
            if in_taskbar(b) || b.is_background
                d["background"] = true
                # `wire_new` shipped `taskbar=false` (is_background was still
                # false — the streamed rawInput hadn't arrived); now that we
                # know it IS a background task, flip the taskbar slot on.
                d["taskbar"] = true
            end
            if !in_taskbar(b) && h.finished_at !== nothing
                d["finished_at"] = h.finished_at
            end
            chat_emit(h.chat, d)
        end
    finally
        # A foreground bash finalizes here; a background one (in the bar) is
        # finalized by the TaskBar's own loop off its output-file fd-close, so we
        # leave it live/pinned. The guard is inside `finally` so a thrown loop
        # body can't close (= "failed") a still-running background shell.
        in_taskbar(b) || close(b)
    end
    return nothing
end

# Pull the output-file path from a background-launch result. That result is
# Claude Code's whole answer for a command it put in the background, in a
# console fence:
#   Command running in background with ID: b1fzuzp65. Output is being written
#   to: /tmp/claude-1000/…/tasks/b1fzuzp65.output. You will be notified …
# Anchored at the start: a foreground command's OUTPUT can contain the same
# words (one that printed old chat logs was filed as a live background task,
# 11-27), but only a launch's result begins with them.
function parse_bg_output_path(content)
    for c in content
        txt = try
            hasproperty(c, :text) ? String(getproperty(c, :text)) :
                (c isa AbstractDict ? String(get(c, "text", "")) : "")
        catch e
            # A `.text` field that isn't string-convertible (unexpected content
            # shape) — treat as "no text" but don't swallow other errors (T20).
            e isa Union{MethodError, ArgumentError, InexactError} || rethrow()
            ""
        end
        mm = match(r"\A\s*(?:```\w*\s*)?Command running in background with ID: \S+? Output is being written to:\s*(\S+)", txt)
        # The sentence ends "…/<id>.output. You will be notified" — `\S+`
        # greedily eats the trailing period, yielding a path that doesn't
        # exist. Strip trailing sentence punctuation. (Bug: the dotted path
        # made every tail report exists=false, so the pill never finalized.)
        mm === nothing || return String(rstrip(mm.captures[1], ['.', ',', ')']))
    end
    return nothing
end

# ── Background-task output ──────────────────────────────────────────────────
# The agent backgrounds a shell and only returns the path of its output file;
# the chat's worker follows that file (`watch_output!`), and these keep the
# bubble and its persisted content in step.

bg_worker_id(state::ServerState, model::ChatModel) =
    let pid = model.project_id
        (isempty(pid) || !haskey(state.projects[], pid)) ? nothing :
            state.projects[][pid].worker_id
    end

function write_bg_content!(history::ChatHistory, m::BashToolMsg)
    body = isempty(strip(m.command)) ? m.bg_text : "\$ $(m.command)\n\n$(m.bg_text)"
    store_tool!(history, tool_id(m),
        Dict{String,Any}("content" => [Dict{String,Any}("type" => "text", "text" => body)]))
    return nothing
end

bg_line_count(m::BashToolMsg) = count(==('\n'), m.bg_text)

# The whole output is rewritten on each write, so a chatty task writes at most
# once a second while it runs; `finalize!` writes the last of it.
function write_bg_content_soon!(model::ChatModel, m::BashToolMsg)
    m.watch.write_pending && return nothing
    m.watch.write_pending = true
    Timer(1.0) do _
        m.watch.write_pending = false
        write_bg_content!(model.history, m)
    end
    return nothing
end

# ── Live stdout tail for a RUNNING bt_julia_eval ─────────────────────────────
# The MCP forwards the eval worker's stdout/stderr live over its channel (no on-disk
# log, no polling — see BonitoMCP.stream_forward_loop!). Each chunk lands in a
# per-eval sink channel (registered here, drained below) and we write it into the
# card's `stream_text` Observable, which the Output section is bound to. A fresh
# JuliaEvalCall starts with an empty one, so it only ever shows output that
# arrives while THIS eval runs.
const EVAL_STREAM_KEEP_CHARS = 8_000
const EVAL_STREAM_IDLE_S     = 0.1   # sink-drain cadence when no chunk is waiting

strip_ansi_codes(s::AbstractString) = replace(s, r"\e\[[0-9;?]*[A-Za-z]" => "")

# Route key for a running eval's stream sink — matched against BonitoMCP.stream_route
# on the MCP side. Temp sessions (no env_path) collapse onto TEMP_KEY; project
# sessions use the abspath (the MCP abspaths its env_dir the same way). The
# documented workflow always passes an absolute env_path, so abspath is a stable,
# cwd-independent match across the two processes.
eval_route_key(m::JuliaEvalCall) =
    isempty(m.env_path) ? BonitoMCP.TEMP_KEY : abspath(m.env_path)

# An eval on ANOTHER worker streams through that worker's eval host, whose
# chunks the server keys under the worker id (`accept_worker_channel`), so a local
# session on the same env_path can't be confused with it. The tool names the
# worker as the user does (display name, or id); resolve it the same way the
# server does.
function eval_route_key(state::ServerState, m::JuliaEvalCall)
    base = eval_route_key(m)
    isempty(m.worker) && return base
    wid = m.worker
    for w in values(state.workers[])
        if w.worker_id == m.worker || w.name == m.worker || lowercase(w.name) == lowercase(m.worker)
            wid = w.worker_id
            break
        end
    end
    return wid * "\0" * base
end

function start_eval_stream!(m::JuliaEvalCall)
    chat = tool_chat(m)
    chat === nothing && return nothing
    m.stream_task === nothing || return nothing
    m.stream_task = Base.errormonitor(Threads.@spawn eval_stream_loop!(chat, m))
    return nothing
end

function eval_stream_loop!(chat::ChatModel, m::JuliaEvalCall)
    state = chat.state
    key = eval_sink_key(chat.project_id, eval_route_key(state, m))
    ch = Channel{String}(Inf)
    held = @lock state.lock begin
        # A stale sink from a prior eval on the same route can only linger if its
        # loop died without cleanup; overwrite it (the MCP routes to the newest).
        state.eval_stream_sinks[key] = ch
        # What its run printed before this tail listened.
        pop!(state.eval_stream_pending, key, "")
    end
    isempty(held) || append_tail!(m, held)
    deadline = time() + 4 * 3600      # hard stop for a wedged status
    try
        while eval_streaming(m) && time() < deadline
            if isready(ch)
                # Drain everything queued this tick, then emit ONCE — the MCP
                # already coalesced + capped each chunk, so this just merges a
                # burst into a single tail update.
                buf = IOBuffer()
                while isready(ch)
                    write(buf, take!(ch))
                end
                append_tail!(m, String(take!(buf)))
            else
                sleep(EVAL_STREAM_IDLE_S)
            end
        end
    finally
        # Identity-guarded: a re-run on the same route may have replaced us.
        @lock state.lock begin
            get(state.eval_stream_sinks, key, nothing) === ch &&
                delete!(state.eval_stream_sinks, key)
        end
        close(ch)
        # A run that goes on after its call may restart the tail (eval_runs.jl).
        m.stream_task = nothing
    end
    return nothing
end

# Whether an eval's live tail should keep listening: while its call is open, and
# for as long as a run it started is still going.
eval_streaming(m::JuliaEvalCall) = tool_status(m) in ("pending", "in_progress")

# A burst of the live tail, straight into the Observable the Output section is
# bound to (no `stream_tail` wire message, no DOM poke from JS). Only while the
# eval still runs, checked under the lock `eval_result!` writes the complete
# output under: the call can end between the loop's check and this write, and a
# tail appended after that replaced the colored complete output with the
# stripped tail (`Pkg.status()` came out without color now and then).
function append_tail!(m::JuliaEvalCall, chunk::AbstractString)
    lock(m.stream_lock) do
        eval_streaming(m) || return
        m.stream_text[] = last(m.stream_text[] * strip_ansi_codes(chunk), EVAL_STREAM_KEEP_CHARS)
    end
    return nothing
end

function stream_bg_update!(model::ChatModel, m::BashToolMsg)
    write_bg_content_soon!(model, m)
    n = bg_line_count(m)
    m.message.summary = "running… $n line$(n == 1 ? "" : "s")"
    chat_emit(model, Dict{String,Any}("type" => "tool_update", "id" => tool_id(m),
        "status" => "in_progress", "summary" => m.message.summary,
        "background" => true, "taskbar" => true))
    return nothing
end

# Todos are one-shot snapshots — nothing to stream, just finalize (persist).
process_update!(b::TodoListMsg, ::AgentClientProtocol.Plan; from::Int = 0) = (close(b); nothing)
process_update!(b::TodoListMsg, ::AgentClientProtocol.TodoWriteCall; from::Int = 0) = (close(b); nothing)

# ── TodoList lifecycle ───────────────────────────────────────────────────────
# A LIVE todo list is NOT a chat message: it lives on `shared(chat).live_todo`
# and renders ONLY in the taskbar (a pinned panel — full item list, finished
# entries crossed out). Each update mutates that one list. Only when it
# finishes (all entries done) or zombies (turn ends/cancelled with items
# still open) does it become a chat-history bubble (`finalize_todo!` →
# `send!`), persisted to the history exactly once.
#
# SINGLE CHANNEL: real claude-agent-acp reports todos exclusively as `plan`
# SessionUpdates (verified on a live session's ACP log — 26 plan updates,
# 0 TodoWrite tool_calls). The TodoWrite tool_call path is therefore inert:
# its entries also suffer the streamed-rawInput emptiness at announcement.
# Ignoring it is now literally nothing to do — the message folds its own stream,
# so there is no channel left for an uninterested consumer to drain.
process!(::ChatModel, ::AgentClientProtocol.TodoWriteCall) = nothing

# A SEALED plan (`live = false`) is ACP telling us this list's stream is over and
# will never update again: the turn was cancelled, the agent died, the worker went
# away, the connection was torn down. There is nothing to update and nothing to
# decide here; the list leaves the bar with the statuses it had.
#
# A list whose turn simply ends needs no message: `isdone` asks the open turns.
function process!(chat::ChatModel, m::AgentClientProtocol.Plan)
    m.live || return seal_live_todo!(chat)
    return process_todo!(chat, m.entries)
end

# The live list stops being live, keeping its entries exactly as they are. The
# ONE verb for that, with the sealed `Plan` above as its only caller — so it is
# driven by ACP stating the stream ended, never by anyone inferring it from a
# status. (This is what used to be `finalize_orphan!(::TodoListMsg)`, reached
# from the turn-end/restart sweep. The sweep guessed; this is told.)
#
# A card that is IN the bar leaves it the one way out — `finished!` — because
# membership is the single truth about liveness (see TaskBar). Stamping
# `finished_at` here and walking away broke that: `is_live` went false while the
# card stayed pinned, so the next todo update took the FRESH-list branch and
# reassigned `live_todo`. The old card was then owned by nobody — this path only
# finalizes `live_todo`, and `isdone` can never fire on entries that were never
# completed — so it sat in the bar forever, counting up at whatever it had
# reached (observed live: `Todos 0/2`, long after the agent had moved on).
function seal_live_todo!(chat::ChatModel)
    m = shared(chat).live_todo[]
    m isa TodoListMsg || return nothing
    m.finished_at === nothing || return nothing
    in_taskbar(m) && return finished!(m)
    m.finished_at = time()
    append_block(m.chat.chat_session, m)
    chat_emit(m.chat, plan_update_dict(m))
    return nothing
end

# `source = t` lets the slot re-derive its rows from the LIVE message on each
# clock tick (`taskbar_todo_rows` below) — entries update in-place, so a static
# snapshot would freeze the list; a KeyedList slot is never rebuilt by key.
todo_taskbar_item(t::TodoListMsg) =
    TaskbarItem(t.id, :todo, "📋", "Todos"; started = t.started_at, source = t,
                entries = Tuple{String,String}[(e.content, e.status)
                                                for e in t.entries])

# Live todo rows for the taskbar slot (the `::Any` fallback lives in taskbar.jl;
# called from its :todo render on each `bar.clock` tick). Reads the current
# entries under the shared lock so a newly-completed item shows within a tick —
# same cadence as the elapsed labels.
taskbar_todo_rows(t::TodoListMsg) =
    t.chat === nothing ? [(e.content, e.status) for e in t.entries] :
    @lock shared(t.chat).lock begin
        [(e.content, e.status) for e in t.entries]
    end

function process_todo!(chat::ChatModel, entries)
    s = shared(chat)
    t = s.live_todo[]
    if t isa TodoListMsg && is_live(t)
        incoming = collect(PlanEntry, entries)
        # Keep stripping the carry-over this list was created without (claude
        # re-sends its full cumulative session list on EVERY update) — but an
        # item resurfacing as OPEN work un-hides, so if it is genuinely
        # reopened (and later completed again) it shows.
        for e in incoming
            e.status == "completed" || delete!(t.hidden, e.content)
        end
        t.entries = [e for e in incoming
                     if !(e.status == "completed" && e.content in t.hidden)]
    else
        # A FRESH list. Claude keeps ONE cumulative todo list per session, so
        # this update re-sends every item of every previously finalized list
        # too — crossed-off work from finished tasks would pre-fill the new
        # card forever. Strip entries that are completed NOW and were already
        # completed in an earlier finalized bubble: they are history, not
        # this task's progress. (An item that was PENDING at finalize and
        # arrives completed is this task's progress — kept.) This also
        # subsumes the old "claude re-sends the final all-done list" dedup:
        # such a resend strips to nothing and is skipped entirely, even when
        # the LLM dropped a leftover item so exact equality wouldn't fire.
        #
        # The scope is ALL finalized bubbles, not just the most recent one:
        # bubbles are themselves stripped, so bubble N only tells task N's
        # story — a one-bubble-back lookup would let items from task N-1 leak
        # back into task N+1's card. Each bubble's own `hidden` set is folded
        # in as belt-and-suspenders for the in-memory case; after a history
        # reload (hidden not persisted) the union over entries alone already
        # covers everything, since a stripped item is by construction
        # completed in some earlier bubble.
        new = collect(PlanEntry, entries)
        prev_done = @lock s.lock let
            done = Set{String}()
            for m in s.msgs_store
                m isa TodoListMsg || continue
                for e in m.entries
                    e.status == "completed" && push!(done, e.content)
                end
                union!(done, m.hidden)
            end
            done
        end
        hidden = Set(e.content for e in new
                     if e.status == "completed" && e.content in prev_done)
        keep = [e for e in new
                if !(e.status == "completed" && e.content in hidden)]
        isempty(keep) && return nothing
        t = TodoListMsg(chat, keep)
        t.hidden = hidden
        s.live_todo[] = t
    end
    # Always enter the bar — membership IS liveness. The bar's own loop finalizes
    # it (`isdone(::TodoListMsg)` → all entries done) into a history bubble, on the
    # same 1 Hz cadence as every other task; an already-in-bar todo whose entries
    # were just updated in-place is a `push!` no-op (its slot re-derives its rows
    # from the live message on the clock tick). A fresh all-done list (the dedup
    # above let through) rides one tick and finalizes — no lost bubble.
    push!(chat_taskbar(chat), t)
    return nothing
end
# (`finalize_todo!` is gone — the bar's loop calls `finished!(t)` →
# `finalize!(::TodoListMsg)` below, which does the send!+append_plan+clear-live_todo.)

plan_update_dict(m::TodoListMsg) = merge(msg_to_dict(m),
    Dict{String,Any}("type" => "plan_update"))

# ── The chat consumer loop ──────────────────────────────────────────────────
# One consumer owns turn completion. Steering can open another prompt at an
# assistant boundary; its already-open span is completed before any queued turn.
function run_chat!(chat::ChatModel)
    for _ in chat.user_messages
        while true
            entry = next_submission(chat)
            entry === nothing && break
            run_submission!(chat, entry) || break   # agent unreachable: wait for a wakeup
        end
    end
    return nothing
end

# One whole turn: claim the chat, prompt, wait it out, clean up. Never throws —
# `run_chat!` is the only consumer, and a turn that takes it down leaves the chat
# accepting messages that nobody will ever answer.
#
# The two failure modes are reported differently because they ARE different. A
# turn that could not start has told the user NOTHING, so it has to (the session
# died as we sent the prompt — a worker crash, or a restart we didn't catch in
# `begin_turn`'s wait — and otherwise the user's already-rendered message just
# sits there with no reply). Once the prompt is out, `finish_turn!` owns the
# reporting; what escapes it is a broken CHORE, and a second error bubble for
# that would mean calling `send!` on a chat that is quite possibly tearing down.
function run_turn!(chat::ChatModel, user_msg::UserMessage)
    try
        begin_turn(chat, user_msg) do turn
            try
                finish_turn!(chat, turn)
            catch e
                @error "chat turn failed" exception = (e, catch_backtrace())
            end
        end
    catch e
        @error "starting chat turn failed" exception = (e, catch_backtrace())
        report_turn_error!(chat, e)
    end
    return nothing
end

# Show a failed turn to the user: an offline state when the session itself is
# gone, an error bubble otherwise. Both paths that can break a turn — the start
# and the wait — end here, so there is one answer to "what does the user see".
function report_turn_error!(chat::ChatModel, err)
    e = innermost_cause(err)
    if is_session_dead_error(e)
        chat.session_alive[] = false
        chat.last_error[] = sprint(showerror, e)
    else
        close(send!(chat, AgentMsg(chat, "[error: $(sprint(showerror, e))]")))
    end
    return nothing
end

# Tear a ChatModel's long-lived tasks down (T4). Closing `user_messages` ends
# the `run_chat!` consumer (its `for … in chat.user_messages` loop exits on a
# closed channel); `close(s.taskbar)` stops the TaskBar's OWN 1 Hz poll loop
# (which otherwise spins forever, holding the model via its live tasks). We
# resolve to the shared parent so a per-session view never half-closes the real
# model.
#
# Idempotent: closing an already-closed channel is a no-op (we guard `isopen`),
# and `stop_session!` may run more than once for the same project.
function Base.close(model::ChatModel)
    s = shared(model)
    # Close `user_messages` FIRST — that's the "chat is dead" signal, so a turn
    # buffered past this point can't start a new prompt (`begin_turn` bails on
    # a closed queue). THEN end the main-thread renderer: closing the ACP
    # session's update channel winds its coalescer down, which closes `messages`
    # and lets `main_consumer!` finish on its own. Non-blocking.
    #
    # The renderer is NOT torn down here. Its stream belongs to the ACP session,
    # which this model does not own -- `stop_session!` closes the model and then
    # `stop!(agent; permanent=true)`, and THAT closes the client, which ends the
    # coalescer and the consumer. Reaching into the agent's client from here was
    # redundant with that and actively wrong: a model teardown racing a fresh
    # bring-up for the same project could close the stream the NEW session had
    # just started rendering into, leaving replies in the store and off the
    # screen (`e2e:auto_prompt`, which resumes a stopped session).
    #
    # A re-bind reaps any previous consumer itself (`start_main_consumer!`), so
    # nothing leaks by leaving it alone.
    isopen(s.user_messages) && close(s.user_messages)
    # Stop the TaskBar's own poll loop, which otherwise spins forever, pinning the
    # model past teardown. Its tasks are ended by the session's end, after this.
    close(s.taskbar)
    detach_process_tasks!(s)
    return nothing
end

# ── A subagent owns its own updates ──────────────────────────────────────────
# Installed as `Connection.on_owner_update` (see `start_chat_client!`): every
# update a subagent streams is tagged `_meta.claudeCode.parentToolUseId` by
# claude-agent-acp, which NAMES its owner, and the dispatcher hands it here
# addressed rather than routing it through whatever turn happens to be open.
#
# That address is the whole difference. A background subagent outlives the turn
# that launched it, so "which turn does this belong to" has no answer — and the
# answers we used to infer were wrong in both directions: its updates went
# silent when the user stopped an unrelated turn, and they had nowhere to go at
# all once the turn resolved. Addressed, a subagent's stream is its own from the
# first frame to the last, and its owner (the parent `TaskToolMsg`) keeps its
# whole history and renders itself.
#
# `owner_id` with no `TaskToolMsg` in the store is not an error: the parent tool
# call is committed by the main consumer, which parks inside the very Task tool
# it just announced, so activity can arrive first. Hold it (bounded) and replay
# on commit. A nested subagent's sub-tool id never becomes a top-level Task, so
# the buffer is capped in both directions.
const PENDING_SUBAGENT_MAX_PARENTS    = 32
const PENDING_SUBAGENT_MAX_PER_PARENT = 512

function deliver_subagent!(chat::ChatModel, owner_id::AbstractString,
                           update::AgentClientProtocol.SessionUpdate)
    # Distil the wire update into one line of activity. Plans, config and user
    # echoes carry no feed signal and yield `nothing`.
    act = AgentClientProtocol.subagent_activity(String(owner_id), update)
    act === nothing && return nothing
    note_subagent_activity!(chat, act)
end

function note_subagent_activity!(chat::ChatModel,
                                 act::AgentClientProtocol.SubagentActivity)
    s = shared(chat)
    noted = lock(s.lock) do
        idx = findlast(m -> m isa TaskToolMsg && tool_id(m) == act.parent_id, s.msgs_store)
        if idx === nothing
            buf = get!(() -> Any[], s.pending_subagent, act.parent_id)
            push!(buf, act)
            length(buf) > PENDING_SUBAGENT_MAX_PER_PARENT && popfirst!(buf)
            if length(s.pending_subagent) > PENDING_SUBAGENT_MAX_PARENTS
                delete!(s.pending_subagent, first(keys(s.pending_subagent)))
            end
            return nothing
        end
        owner = s.msgs_store[idx]::TaskToolMsg
        entry = note_activity!(owner, act)
        entry === nothing ? nothing : (; entry, total = owner.activity_seq)
    end
    noted === nothing && return nothing   # held until its parent lands, or no-op
    # Observable write OUTSIDE the lock (listener/JS-bridge rule, see pin_task!).
    # `total` is the subagent's whole step count, not how many rows the browser
    # is holding — the two differ once the display window is full.
    chat_emit(chat, Dict{String,Any}("type" => "task_activity",
        "id" => act.parent_id, "entry" => entry_wire(noted.entry),
        "total" => noted.total, "last_at" => noted.entry.at))
    return nothing
end

# Replay any subagent activity that arrived before `m` (a just-committed Task)
# existed in msgs_store — see the buffer note above. Called from `send!` on
# every TaskToolMsg commit.
function replay_pending_subagent!(chat::ChatModel, m::TaskToolMsg)
    s = shared(chat)
    held = @lock s.lock begin
        pop!(s.pending_subagent, tool_id(m), nothing)
    end
    held === nothing && return nothing
    # Re-deliver OUTSIDE the lock (the fold takes it + emits): the parent now
    # exists, so each entry feeds + ships its task_activity event.
    for act in held
        note_subagent_activity!(chat, act::AgentClientProtocol.SubagentActivity)
    end
    return nothing
end

# ── The session's main thread ────────────────────────────────────────────────
# One renderer for everything the agent says on the main thread, running for as
# long as the ACP session lives. The agent talks inside a prompt, and it also
# talks BETWEEN prompts: when it detaches a background task it resolves the ACP
# prompt with `end_turn` (claude-agent-acp deliberately does not hold a turn open
# for detached work), and when that task finishes it AUTO-WAKES and streams text
# + tools + plans on the same session with no new `session/prompt` wrapping it.
#
# Both are the same voice, so both come down `client.messages` and both land
# here. They used to be two pipelines, and the second was a degenerate copy of
# the first: it appended every chunk to ONE never-closed bubble and dropped every
# tool_call and plan, so an auto-wake episode rendered as a single merged blob
# with its tools erased (#23). A duplicate renderer will drift; the fix is to not
# have one.
#
# `StreamFlush` markers travel this stream as turn boundaries — see `flush_main!`.
# May this message's rendering hold the consumer?
#
# A tool call may not. It stays open for as long as the tool runs — an eval, a
# build, a background shell, minutes at a time — and the single renderer sat
# INSIDE it, so every message the agent sent afterwards waited for that tool to
# finish and then arrived in one burst. (Seen on the live server as "render
# barrier timed out — renderer alive but not draining; rendering = :MCPCall,
# stuck_for = 57.1".) Its bubble is still committed in arrival order; only the
# following of its stream moves off the consumer's task.
#
# Text and thoughts stay inline: they stream token chunks and end with the
# message, so they cost milliseconds, and keeping them here keeps their bubbles
# strictly ordered.
renders_async(::AgentClientProtocol.Message)  = false
renders_async(::AgentClientProtocol.ToolCall) = true
# The odd one out: it commits no bubble at all (see its `process!`).
renders_async(::AgentClientProtocol.TodoWriteCall) = false

function main_consumer!(chat::ChatModel, messages)
    s = shared(chat)
    # Tool renders still in flight, with the message each one follows.
    inflight = Tuple{Task,AgentClientProtocol.Message}[]
    # Everything whose stream has ENDED must be on screen before a marker says
    # so. A tool that is still OPEN is not waited for: it cannot be "rendered"
    # in any complete sense, and blocking here for it would put the freeze back
    # exactly where it was, one step later.
    settle_finished!() = filter!(inflight) do (t, msg)
        (istaskdone(t) || AgentClientProtocol.isdone(msg)) || return true
        wait(t)
        return false
    end
    for m in messages
        if m isa AgentClientProtocol.StreamFlush
            # Everything before this point is rendered. A latch, so however many
            # waiters there are (a turn's cleanup waits on its own marker more
            # than once on the error path), all of them are released.
            settle_finished!()
            AgentClientProtocol.signal_rendered!(m)
            continue
        end
        # The renderer never decides whether the agent is working: turns do
        # (`busy`), and a turn of the agent's own arrives here as `TurnStarted`.
        # One bad message must not end the chat's rendering for good. A live turn
        # used to abort on a throw (`finish_turn!` caught it, showed an error
        # bubble and gave up on the rest), which was survivable when the consumer
        # died with the turn. This one outlives every turn, so it reports and
        # keeps going.
        s.rendering[] = (nameof(typeof(m)), time())
        try
            if renders_async(m)
                # Commit here, in arrival order; follow the stream over there.
                b = send!(chat, to_message(chat, m))
                push!(inflight, (Base.errormonitor(@async begin
                    try
                        process_update!(b, m)
                        deliver_boundary_message!(chat)
                    catch e
                        @error "rendering a tool update failed" project_id = chat.project_id exception = (e, catch_backtrace())
                    end
                end), m))
            else
                process!(chat, m)
                m isa AgentClientProtocol.AgentMessage && deliver_boundary_message!(chat)
            end
        catch e
            @error "rendering an agent message failed" project_id = chat.project_id exception = (e, catch_backtrace())
            close(send!(chat, AgentMsg(chat, "[error: $(sprint(showerror, e))]")))
        finally
            s.rendering[] = nothing
        end
        filter!(((t, _),) -> !istaskdone(t), inflight)   # reap, so this can't grow
    end
    # The stream ended: let every tool render finish before the consumer does.
    try
        foreach(((t, _),) -> wait(t), inflight)
    finally
        interrupt_background_tasks!(chat)
    end
    return nothing
end

# Start the main-thread renderer for the chat's CURRENT ACP session, and stop
# the previous one. A restart binds a NEW session — new `Client`, new stream —
# and two renderers on one chat would interleave the old session's last messages
# into the new session's first.
#
# The pair `(task, client)` is kept together on purpose: the task is only
# stoppable through the client whose stream it drains, so closing that stream is
# how this terminates by construction rather than by hoping the old one is done.
function start_main_consumer!(chat::ChatModel, cli)
    s = shared(chat)
    old = lock(() -> s.main_consumer[], s.lock)
    # Already draining THIS session's stream? Then there is nothing to do, and
    # falling through would be actively destructive: the teardown below closes
    # `old.client.updates`, which for the same client IS `cli.updates` — the
    # very stream we are about to consume. The coalescer ends, `messages`
    # closes, and the fresh consumer exits on its first iteration, leaving the
    # chat with a DEAD renderer on a LIVE connection. Replies then land in
    # `msgs_store` and on disk and never reach the screen.
    #
    # `start_chat_client!` really does run more than once for one client:
    # `start!` is idempotent and hands the existing one back (a bring-up
    # followed by a lazy bind, `ensure_project_session!` then the first turn).
    old !== nothing && old.client === cli && !istaskdone(old.task) && return nothing
    if old !== nothing && !istaskdone(old.task)
        # Closing `updates` winds the old coalescer down, which closes `messages`
        # and lets the consumer finish its buffered tail. `stop!(agent)` has
        # normally done this already.
        isopen(old.client.updates) && close(old.client.updates)
        try
            wait(old.task)
        catch e
            @warn "previous main-thread renderer ended badly" project_id = chat.project_id exception = (e, catch_backtrace())
        end
    end
    s.available_commands[] = AgentClientProtocol.CommandInfo[]
    chat_emit(s, commands_event(s.available_commands[]))
    task = Base.errormonitor(@async main_consumer!(chat, cli.messages))
    @lock s.lock let
        s.main_consumer[] = (; task, client = cli)
    end
    return nothing
end

"""
    open_turns(chat) -> Vector{Turn}

The turns of the chat's agent open right now: our prompts it has not answered,
and its own turn if one runs. Empty when no session is bound.
"""
function AgentClientProtocol.open_turns(chat::ChatModel)
    c = client(chat.agent)
    c === nothing && return AgentClientProtocol.Turn[]
    return AgentClientProtocol.open_turns(c)
end

# Busy: the consumer holds a turn of ours (`turn_in_flight`, which also covers
# bring-up and the render tail) or the agent has a turn open. Background work
# outlives turns; it lives in the taskbar.
busy(chat::ChatModel) =
    lock(() -> shared(chat).turn_in_flight[], shared(chat).lock) ||
    !isempty(AgentClientProtocol.open_turns(chat))

# At every turn edge. Unconditional: the re-broadcast repairs a tab that missed
# an update.
function publish_busy!(chat::ChatModel)
    shared(chat).busy_active[] = busy(chat)
    chat_emit(chat, cancel_state(chat))
    return nothing
end

# The cancel notification has no response of its own. Keep the pending state
# visible until its turns settle, including in another tab or after a reload.
function cancel_state(chat::ChatModel)
    s = shared(chat)
    c = client(s.agent)
    requested = c !== nothing && (@atomic c.conn.cancel_at) > 0
    return Dict{String,Any}("type" => "cancel.state", "seq" => s.turn_seq[],
        "stopping" => requested && !isempty(AgentClientProtocol.all_turns(c)))
end

# Block until the chat is not busy, or `timeout` passes; whether it is idle.
function wait_idle(chat::ChatModel; timeout::Real = Inf)
    s = shared(chat)
    idle = Channel{Nothing}(0)            # a latch: closed once idle is seen
    listener = on(b -> b || close(idle), s.busy_active)
    s.busy_active[] || close(idle)
    try
        AgentClientProtocol.wait_closed(idle; timeout)
    finally
        Bonito.Observables.off(listener)
        close(idle)                       # ends wait_closed's helper on a timeout
    end
    return !s.busy_active[]
end

# Run `f` with the chat marked as working, publishing the spinner on both edges.
#
# One lexical scope owns the flag, so no way out of `f` (a return, a throw, a
# cancel) can leave it set. A function of its own so unit tests can watch both
# edges without an agent.
function while_busy(f, chat::ChatModel)
    s = shared(chat)
    lock(() -> (s.turn_in_flight[] = true), s.lock)
    publish_busy!(chat)
    try
        return f()
    finally
        lock(() -> (s.turn_in_flight[] = false), s.lock)
        publish_busy!(chat)
    end
end

# Whether the agent is running a turn of its own (reporting back on background
# work it finished).
agent_turn_open(chat::ChatModel) =
    any(t -> t isa AgentClientProtocol.AgentTurn, AgentClientProtocol.open_turns(chat))

# The agent started a turn of its own: waiting pills move to Reporting until it
# is over (`report_started!`).
function process!(chat::ChatModel, m::AgentClientProtocol.TurnStarted)
    for t in chat_taskbar(chat).items[]
        t isa BashToolMsg || t isa TaskToolMsg || continue
        report_started!(t)
    end
    publish_busy!(chat)
    Base.errormonitor(@async begin
        wait(m.turn)
        retire_reporting!(chat)
        publish_busy!(chat)
    end)
    return nothing
end

# Every pill waiting on a report is finished. Runs when the agent's own turn
# ends and at every turn of ours, since a finished task may get no report.
# Executing tasks are untouched; idempotent.
function retire_reporting!(chat::ChatModel)
    for t in chat_taskbar(chat).items[]
        t isa BashToolMsg || t isa TaskToolMsg || continue
        report_finished!(t)
    end
    return nothing
end

# Mark a boundary on the main stream and WAIT until everything before it has been
# rendered. Two callers, both needing the same thing:
#
#   * end of turn: the agent's `stopReason` says the turn is over, but the
#     messages are still in flight down the stream. Cleanup that inspects the
#     store (empty-turn detection, Yolo's "what did it reply", the orphan sweep)
#     has to run after they land, not before.
#   * start of turn: anything the agent said on its own since the last turn
#     gets its trailing bubble sealed and its messages persisted here, BEFORE
#     the new turn's first message (store order).
#
# `close(TurnState)` happens on the coalescer as the marker passes, which is what
# seals a trailing text bubble and force-fails a tool the agent never resolved.
#
# Returns as a no-op if there is no session yet, or if the stream is being torn
# down: `bind` makes a dead consumer close the marker instead of hanging us.

function flush_main!(chat::ChatModel)
    s = shared(chat)
    # The stream the CONSUMER is draining, not whatever client is current — a
    # marker put on a stream nobody is reading would never come back.
    mc = lock(() -> s.main_consumer[], s.lock)
    mc === nothing && return nothing
    marker = AgentClientProtocol.flush_main!(mc.client)
    marker === nothing && return nothing
    return wait_rendered!(chat, marker)
end

# Wait until the renderer has passed `marker`. Used with a marker we injected
# (`flush_main!`) and with a turn's OWN end marker, which the ACP dispatcher put
# on the stream at the response frame — that one is the better barrier for
# end-of-turn cleanup, because it sits exactly where the turn ended rather than
# wherever this task happened to get scheduled. Under steering that difference is
# visible: a marker injected here could land after the NEXT prompt's opening
# text, sealing it into the finished turn's bubble.
function wait_rendered!(chat::ChatModel, marker::AgentClientProtocol.StreamFlush)
    mc = lock(() -> shared(chat).main_consumer[], shared(chat).lock)
    mc === nothing && return nothing
    bind(marker.done, mc.task)   # renderer gone → we're woken, not stranded
    # `signal_rendered!` CLOSES the latch, so "rendered" is exactly a closed
    # `done`, and `bind` closes it too if the renderer dies.
    #
    # BOUNDED, because `bind` only covers a renderer that DIED. One that is alive
    # but not draining strands this wait forever — and `begin_turn` waits here
    # before it does anything else, so the chat's single `run_chat!` consumer
    # stops: every message the user sends queues behind a turn that will never
    # start, the spinner never clears, and stop can't reach an agent that isn't
    # running. Observed live as a 53-minute wedge.
    #
    # The barrier is an ORDERING nicety (the agent's own turn's messages persist
    # before the turn's), so giving up on it costs store order in a case that is
    # already broken. Blocking the chat forever costs the chat. It is normally
    # sub-second — the wait is draining frames already in hand — so tripping this
    # means a genuinely stuck renderer, and the warning is how we find out which.
    if !AgentClientProtocol.wait_closed(marker.done; timeout = RENDER_BARRIER_SECONDS)
        # Name what it is stuck ON. A stalled renderer is parked inside a single
        # `process!`, so the message kind plus how long it has been there points
        # straight at the blocking call instead of leaving "not draining" as the
        # whole story.
        stuck     = lock(() -> shared(chat).rendering[], shared(chat).lock)
        rendering = stuck === nothing ? :between_messages : first(stuck)
        stuck_for = stuck === nothing ? 0.0 : round(time() - last(stuck), digits = 1)
        @warn "render barrier timed out — renderer alive but not draining; starting the turn anyway" project_id = chat.project_id rendering stuck_for
    end
    return nothing
end

# Longest we hold a new prompt while a cancel winds down. Sized off the agent's
# own floor: claude-agent-acp waits `DEFAULT_FORCE_CANCEL_GRACE_MS` (30 s) for
# the SDK to yield to `query.interrupt()` before forcing `cancelled`, so this
# has to outlast that or we would hand the prompt over at the worst moment.
const CANCEL_SETTLE_SECONDS = 35.0

"""
    await_cancel_settled!(chat)

Hold a new prompt until a cancel in flight has finished winding down.

Sending into that window LOSES THE MESSAGE. claude-agent-acp's `cancel` settles
queued turns that have not started yet — "they have no in-flight SDK work to
interrupt" — so a prompt that arrives while it is interrupting is resolved on
the spot without ever running. Observed exactly that: a Write was stopped, the
user immediately typed a correction, and it came back as an empty turn with the
instruction silently dropped. The agent never saw it.

It waits on the turns the Stop reached, which end when the agent settles them.
Bounded anyway: if the agent never honors, starting the turn is still better
than swallowing it, and the re-cancel escalation owns the wedged-agent case.
"""
function await_cancel_settled!(chat::ChatModel)
    cancelled = lock(() -> shared(chat).cancelled_turns[], shared(chat).lock)
    AgentClientProtocol.wait_over(cancelled; timeout = CANCEL_SETTLE_SECONDS) ||
        @warn "cancel did not settle before the next prompt; delivery remains paused" project_id = chat.project_id
    return nothing
end

# Whether a Stop is still winding down: a turn it reached is not over yet.
cancelling(chat::ChatModel) =
    any(t -> !AgentClientProtocol.isover(t),
        lock(() -> shared(chat).cancelled_turns[], shared(chat).lock))

# One-line, length-capped feed label: subagent text chunks carry newlines and
# stream long; the feed rows / taskbar line are single-line.
function feed_label(s::AbstractString)
    flat = replace(strip(s), r"\s+" => " ")
    return length(flat) <= 140 ? String(flat) : first(flat, 139) * "…"
end

# Fold one SubagentActivity into the subagent's own history. Returns the
# created/updated `TaskActivityEntry`, or `nothing` when there is nothing to
# show. Caller holds the shared chat lock.
function note_activity!(m::TaskToolMsg, act::AgentClientProtocol.SubagentActivity)
    now_t = time()
    m.last_activity_at = now_t
    feed = m.activity
    if act.kind === :tool && !isempty(act.tool_id)
        # A tool_call_update rewrites the entry that announced the tool
        # (status flip / late title) instead of spamming a new row.
        i = get(m.by_tool, act.tool_id, nothing)
        if i !== nothing
            e = feed[i]
            raw = isempty(act.label) ? e.raw : act.label
            feed[i] = TaskActivityEntry(e.eid, :tool, e.tool_id,
                feed_label(raw),
                isempty(act.status) ? e.status : act.status, now_t, raw)
            return feed[i]
        elseif isempty(act.label)
            # A title-less tool update (ACP `tool_call_update` carries status but
            # no title) for a tool we never saw announced. It has nothing to
            # display, so don't open an empty row for it; `last_activity_at` is
            # already bumped, and a titled frame still opens a row below.
            return nothing
        end
    elseif act.kind in (:text, :thought) && !isempty(feed) &&
           last(feed).kind === act.kind
        # Consecutive prose chunks coalesce into the tail entry — a feed line
        # per streamed token fragment would be noise, not activity. Append to
        # the RAW accumulator (capped: past the label limit more text can't
        # change the rendering) and re-render the one-line label.
        e = last(feed)
        raw = length(e.raw) >= 160 ? e.raw : first(e.raw * act.label, 160)
        feed[end] = TaskActivityEntry(e.eid, e.kind, "",
            feed_label(raw), "", now_t, raw)
        return feed[end]
    end
    m.activity_seq += 1
    raw = first(act.label, 160)
    entry = TaskActivityEntry(m.activity_seq, act.kind, act.tool_id,
        feed_label(raw), act.kind === :tool ? act.status : "", now_t, raw)
    push!(feed, entry)
    isempty(entry.tool_id) || (m.by_tool[entry.tool_id] = length(feed))
    return entry
end

entry_wire(e::TaskActivityEntry) = Dict{String,Any}(
    "eid" => e.eid, "kind" => String(e.kind), "tool_id" => e.tool_id,
    "label" => e.label, "status" => e.status, "at" => e.at)

# How much of a subagent's history ships in ONE bubble payload (a remount, or a
# scrollback item coming into view). A DISPLAY bound, not a data one: the history
# is complete in RAM and live entries stream in one at a time, so a long-running
# subagent renders its recent work immediately instead of pushing thousands of
# rows through the wire on every remount.
const TASK_FEED_WIRE_LIMIT = 300

# Open one turn for `user_msg` and hand its span to `f`.
#
# Bind/restart/cancel barriers precede the handoff. A pending submission is
# appended to history only after prompt! writes it, while holding the store
# lock so the reply cannot overtake its user message.
function begin_turn(f, chat::ChatModel, user_msg::UserMessage; submission=nothing)
    s = shared(chat)
    return while_busy(chat) do
        await_cancel_settled!(chat)
        # A new prompt is a boundary for whatever the agent said on its own
        # since the last turn: seal it and wait, so its messages persist +
        # finalize before the turn's own messages (store order).
        flush_main!(chat)
        # A boundary the agent cannot omit: a task can finish with the agent
        # having nothing to say about it, or with its report folded into this
        # turn, and its pill still has to go.
        retire_reporting!(chat)
        # A turn can still be popped off the channel AFTER the chat is closed:
        # `close(::ChatModel)` shuts `user_messages`, but the consumer keeps
        # draining whatever was already buffered (a `for … in channel` finishes
        # the buffer before exiting). Lazily binding here would spawn an agent +
        # an LRU entry for a session that's already gone — an orphaned MockACP
        # subprocess (the leak_cycle CI flake) and a stale `bound_lru` entry that
        # never clears. The bind_lock can't catch this: the turn fires entirely
        # AFTER stop_session!.
        isopen(s.user_messages) || return nothing
        # Don't start a turn into a session that's mid-restart/switch. While
        # `restart_chat_session!` tears the old connection down and brings a new
        # one up, `client(chat.agent)` hands back the dying connection and
        # `prompt!` throws "connection torn down" — which `run_turn!` would
        # report as a failed turn, losing the user's (already-rendered) message
        # with no reply. Wait, bounded, for the bring-up to settle so we prompt on
        # the LIVE client. Mirrors the non-worker wait in `restart_chat_session!`.
        restarting = lock(() -> s.restart_inflight[], s.restart_lock)
        if restarting !== nothing
            AgentClientProtocol.wait_closed(restarting; timeout = 25.0)
            isopen(s.user_messages) || return nothing
        end
        turn = nothing
        # Two attempts: the connection can still close between the liveness
        # check and the write. A throwing prompt! never reached the agent, so
        # sending again on a fresh session cannot duplicate it.
        for attempt in 1:2
            cli = live_client!(chat, submission)
            cli === nothing && return nothing
            apply_session_config!(chat; wait = true, submission) === false && return nothing
            client(chat.agent) === cli || error("The agent changed while restoring its settings; message has not been sent.")
            # Ship the turn's sequence number — a stop-click echoes it back so the
            # cancel can be scoped to THIS turn (see CancelCommand).
            seq = (s.turn_seq[] += 1)
            chat_emit(chat, Dict{String,Any}("type" => "turn_begin", "seq" => seq))
            # The turn's CONTENT does not come back from here — it is the main thread
            # talking, and `main_consumer!` is already rendering it. What we get is
            # the span: a one-shot response channel that settles with the stopReason.
            try
                turn = lock(s.lock) do
                    pause_disallowed_peer_sends!(s)
                    submission !== nothing && submission.status != :sending && return nothing
                    if submission !== nothing && submission.mode === :idle &&
                       (!s.yolo[] || s.stopped[] || !isempty(AgentClientProtocol.open_turns(s)))
                        drop_idle_sends!(s)
                        save_pending_sends!(s)
                        emit_queue!(s)
                        return nothing
                    end
                    cancelling(chat) &&
                        error("The agent is still stopping; message has not been sent.")
                    payload = submission === nothing ? (message = user_msg, text = "") : submission_payload(submission)
                    receipts = submission !== nothing && get(cli.session_result, "bonitoPromptReceipts", false)
                    receipt_id = receipts ? string(uuid4()) : nothing
                    span = AgentClientProtocol.prompt!(cli, with_prelude(chat, payload.message.text);
                        images=payload.message.images, receipt_id)
                    if submission !== nothing
                        receipts ? submission_submitted!(s, submission, span; text=payload.text, receipt_id) :
                            submission_sent!(s, submission, span; text=payload.text)
                    end
                    span
                end
                break
            catch e
                (attempt == 1 && !isopen(cli) && is_session_dead_error(innermost_cause(e))) || rethrow()
                @warn "agent connection closed while sending; starting a new session" project_id = chat.project_id
            end
        end
        turn === nothing && return nothing
        return f(turn)
    end
end

"""
    live_client!(chat, submission = nothing) -> Union{ACP.Client,Nothing}

The client a prompt goes out on. Every send runs through here, so a send to a
chat whose session is gone brings it up first: the lazy first bind when there
never was a client, a restart when its connection closed (the agent exited,
the worker link dropped). `nothing` only when the agent cannot be brought up;
`last_error` says why.
"""
function live_client!(chat::ChatModel, submission = nothing)
    isopen(chat.agent) && return client(chat.agent)
    s = shared(chat)
    starting_session!(s, submission)
    if client(chat.agent) === nothing
        try
            start_chat_client!(chat)
        catch e
            s.session_alive[] = false
            s.last_error[] = sprint(showerror, innermost_cause(e))
            @error "starting the agent session failed" project_id = chat.project_id exception = (e, catch_backtrace())
        end
    else
        @info "agent session ended; restarting it for the next message" project_id = chat.project_id
        restart_chat_session!(chat)
    end
    return isopen(chat.agent) ? client(chat.agent) : nothing
end

# ── Yolo mode (autonomous auto-continue) ────────────────────────────────────
# The nudge sent after each turn while Yolo is on. Anything but the sentinel is
# treated as "still working" and re-continues — and the sentinel itself only
# ASKS to stop: it is answered with `YOLO_CONFIRM_PROMPT`, and the loop ends on
# the answer to THAT (see `yolo_decide`).
# Ask for a SENTINEL, not a word. Inferring intent from prose cannot work here:
# "No, everything is done." must stop the loop and "no, here's more" must not,
# and both begin with `no` — so any leading-word rule gets one of them wrong
# (that contradiction is what `yolo_mode_test.jl` and the implementation
# disagreed about). A token the agent has to opt into emitting has exactly one
# meaning, and an agent that simply keeps working never emits it by accident.
const YOLO_DONE_SENTINEL = "YOLO-COMPLETE"

const YOLO_CONTINUE_PROMPT = """
You are being continued automatically — nobody reads in between, so a question \
here goes unanswered.

Is there more you could usefully do on your own?

  - Yes → do it. Don't write up what to do next; there is no reader.
  - No → reply with exactly this line and nothing else:

$(YOLO_DONE_SENTINEL)

"No" means finished, or blocked on something only I can give, or going in \
circles. Any other reply keeps the loop running."""

# Asked when the agent answers the continue-prompt with the sentinel. The loop
# does NOT end there: the sentinel ends the loop only as the answer to THIS
# question, so "done" always costs the agent a second, explicit assertion.
#
# Why a second round at all: agents reach for the sentinel as a way to end a
# turn, not as a claim to be finished — observed in a live chat, where one wrote
# it mid-investigation of a bug it was actively debugging and, when asked,
# explained it as "the literal exit token", not a judgement about the work. One
# question can be answered on autopilot at the bottom of a long turn; being
# asked again, with nothing else in the turn, is a question the agent has to
# actually answer.
const YOLO_CONFIRM_PROMPT = """
Are you really done?

You just answered $(YOLO_DONE_SENTINEL), which means exactly one thing: there is \
nothing left that you could do on your own. It is not a way to end a turn, and \
nobody reads an explanation here.

Check before you answer. Anything you started and did not finish, anything you \
changed and did not test, anything you called "next" or "future work", any \
error you worked around instead of fixing — that is work you could do right \
now.

  - Anything left → do it. Don't answer this question; just carry on.
  - Nothing left → reply with exactly this line and nothing else:

$(YOLO_DONE_SENTINEL)

Doing work in this turn counts as "anything left", whatever you write at the \
end of it: run a tool here and the loop keeps going."""

# How many times the agent may repeat its previous reply WITHOUT running a tool
# before the loop gives up. 2 = the same answer three turns running.
#
# This is the runaway guard. A provider that answers every prompt identically —
# "You've hit your weekly limit · resets Sep 13, 1pm" was the live one — is not
# working, and the loop re-sent that forever. Tool calls reset the count: an
# agent that repeats a closing line between real turns of work has a writing
# habit, not a spin.
const YOLO_REPEAT_LIMIT = 2

# How many turns in a row the agent may run NO tool at all before the loop gives
# up. The repeat guard above only catches a provider that says the same thing
# every time; Codex's rate-limit message carries a countdown, so every copy of it
# is "new" text. Four consecutive tool-free turns is the same situation seen from
# the other side: the nudge asks for the next concrete thing, and nothing is
# being done.
const YOLO_IDLE_LIMIT = 4

# Appended to the next nudge when the agent just repeated itself. A correction
# first: an agent that restates its last answer is usually finished and reaching
# for a way to say so in prose. It is also the only warning the agent gets before
# `YOLO_REPEAT_LIMIT` ends the loop, which is why the nudge names the sentinel.
const YOLO_REPEAT_NUDGE = """
That was the same answer as last time. Repeating it does not end the loop — \
nothing here reads prose. If you are finished, reply with exactly \
$(YOLO_DONE_SENTINEL) and nothing else. Otherwise pick the next concrete thing \
and do it."""

# Composer placeholder while Yolo is armed — the message input doubles as the
# reminders editor then (see `chat_composer`).
const YOLO_INPUT_PLACEHOLDER = "Reminders attached to every auto-continue · Press ✓ to save"

# The sentinel on a line of its own (leading/trailing markdown punctuation and
# whitespace tolerated, since agents like to bold or bullet a final line). A
# bare mention mid-sentence does NOT count: it has to be the line's whole
# content, which is what makes "No, everything is done." and "no, here's more"
# distinguishable at all — neither bails unless the agent also says so.
# The sentinel must be the WHOLE reply — note the absence of the `m` flag, so
# `^`/`$` anchor to the string rather than to any line within it. Markdown
# decoration and surrounding whitespace are tolerated; a single word of prose is
# not.
#
# With `m` this matched the sentinel on ANY line, so an agent could end a report
# of next steps with it and stop the loop — observed in practice, and exactly
# backwards: a reply that describes remaining work is the clearest possible
# evidence there IS more to do. Stopping is now an answer on its own, which a
# work message cannot smuggle out.
const YOLO_BAIL_RX = Regex("^[\\s>*_`#-]*" * YOLO_DONE_SENTINEL * "[\\s*_`.!]*\$", "i")

yolo_bail(text::AbstractString) = occursin(YOLO_BAIL_RX, strip(text))


# Reply reduced for comparing one turn against the next: case and whitespace
# carry no meaning here, and near-identical prose is what a spinning agent
# emits ("I'll continue." / "I'll continue!").
yolo_norm(text::AbstractString) =
    lowercase(strip(replace(String(text), r"\s+" => " ")))

# What a finished turn looked like, reduced to the facts the loop decides on.
# `reply` is the turn's LAST agent message ("" when it ended on a tool call),
# `worked` whether it did any work (`does_work`), `stop_reason` the agent's own
# word for how it ended (ACP: end_turn / max_tokens / refusal / …), `failure`
# what went wrong ("" when nothing failed). `connection_lost` distinguishes a
# typed transport error from a provider failure; it must not disarm the mode.
struct YoloTurn
    reply::String
    produced::Bool
    worked::Bool
    errored::Bool
    stop_reason::String
    failure::String
    connection_lost::Bool
end

YoloTurn(reply, produced, worked, errored, stop_reason, failure) =
    YoloTurn(reply, produced, worked, errored, stop_reason, failure, false)

# What to do next. `reason` is shown to the user on `:stop` — empty means stop
# silently (the agent's own answer already said it). `disarm` additionally
# switches Yolo OFF, for the stops that must not resume unattended.
# `repeated`/`repeats`/`idle` are carried out of the decision so the caller
# stores the same numbers the rules were applied to.
struct YoloDecision
    action::Symbol      # :continue | :confirm | :stop
    reason::String
    disarm::Bool
    repeated::Bool
    repeats::Int
    idle::Int
end

"""
    yolo_decide(state, turn) -> YoloDecision

What the Yolo loop does after this turn: continue, ask the agent to confirm it
is really done, or stop.

Pure on purpose — state in, decision out — so the whole protocol is testable
without standing up a chat. Every branch is a FACT about the turn rather than a
reading of the agent's prose. That ambiguity is what the sentinel replaced, and
the two-step confirm is what keeps the sentinel from becoming an exit hatch.
"""
function yolo_decide(y::YoloState, t::YoloTurn)
    # Repeating counts toward the runaway guard only when the turn ran NO tools:
    # that combination is an agent that cannot work, not one with a habit.
    #
    # The sentinel is never a repeat. Asking to stop and then confirming it is
    # the SAME answer twice by design — that is the protocol working, and
    # counting it would end the loop with "it said the same thing three times"
    # exactly when the agent did the right thing.
    repeated = !yolo_bail(t.reply) && yolo_repeating(t.reply, y.last)
    repeats = (repeated && !t.worked) ? y.repeats + 1 : 0
    idle = t.worked ? 0 : y.idle + 1
    dec(action, reason = "", disarm = false) =
        YoloDecision(action, reason, disarm, repeated, repeats, idle)

    # A dead connection interrupts the turn; it says nothing about whether the
    # provider can work. Pause without another nudge or changing the user's mode.
    # A worker's crash recovery or the next user message can resume the loop.
    # Disarming here switched both live Bosgame chats off on every worker loss.
    t.connection_lost && return dec(:stop,
        isempty(t.failure) ? "the agent connection was lost; Yolo remains on" :
                            "the agent connection was lost ($(t.failure)); Yolo remains on")
    # Provider/turn failures still disarm: repeatedly prompting a locked account
    # caused the runaway this guard prevents.
    t.errored && return dec(:stop,
        isempty(t.failure) ? "the turn failed" : "the turn failed ($(t.failure))", true)
    # The agent's own "I will not do this". Re-asking is not going to change it.
    t.stop_reason == "refusal" && return dec(:stop, "the agent refused the turn", true)
    t.produced || return dec(:stop, "the turn ended without any output")

    # The sentinel is the PROTOCOL, in either phase, and it outranks the health
    # guards below — those exist to end a loop the agent cannot end itself, and
    # this is the agent ending it. Letting a guard preempt the sentinel would
    # report "it gave up" for a turn where the agent did exactly the right thing.
    if yolo_bail(t.reply)
        # The ONLY place the sentinel ends anything, and only as a clean answer:
        # a confirm turn that ran tools answered "no" by doing more work,
        # whatever its closing line says, so it falls through and continues.
        y.phase === :confirm && !t.worked && return dec(:stop)
        # Work phase: the sentinel REQUESTS the stop, it does not perform it —
        # including after a turn full of work, which is the shape that made this
        # whole round-trip necessary.
        #
        # `streak` is how many times we have asked: 0 on the turn that started
        # the loop, incremented once per auto-continue. So `streak > 0` is
        # exactly "this reply answers a question we asked". Incoming work,
        # including peer messages and completed-job notifications, resets the
        # protocol rather than answering a superseded confirmation question.
        y.phase === :work && y.streak > 0 && return dec(:confirm)
    end

    repeats >= YOLO_REPEAT_LIMIT && return dec(:stop,
        "the agent gave the same answer $(repeats + 1) times without doing anything", true)
    idle >= YOLO_IDLE_LIMIT && return dec(:stop,
        "the agent went $(idle) turns without running a single tool", true)
    return dec(:continue)
end

# Fold the decision back into the state. Stopping resets everything — the next
# thing to happen is either a user message or nothing at all.
function yolo_apply!(y::YoloState, d::YoloDecision, t::YoloTurn)
    if d.action === :stop
        reset!(y)
    else
        y.streak += 1
        y.last = yolo_norm(t.reply)
        y.repeats = d.repeats
        y.idle = d.idle
        y.phase = d.action === :confirm ? :confirm : :work
    end
    return y
end

"""
    yolo_repeating(reply, last) -> Bool

Whether this reply is the previous one again — restating rather than
progressing.

Not a stop on its own. Going in circles is something to TELL the agent about
first: the loop exists to run unattended, and an agent repeating itself is
usually one that has finished and does not realise the sentinel is how it says
so. The next nudge points that out (see `yolo_user_msg`). Only when it keeps
repeating with no tool calls in between does `yolo_decide` end the loop —
`YOLO_REPEAT_LIMIT`.

Only meaningful for a non-empty reply — a turn ending on a tool call has none,
and two of those in a row is ordinary work.
"""
function yolo_repeating(reply::AbstractString, last::AbstractString)
    norm = yolo_norm(reply)
    return !isempty(norm) && norm == last
end

# The visible (dim/system-styled) auto-continue bubble the Yolo loop enqueues:
# the ordinary nudge (`:continue`) or the "are you really done?" question
# (`:confirm`). Appends the chat's user-editable reminders (if any) so the agent
# doesn't drift over many autonomous turns — and so that "done" is measured
# against the same reminders every time, including in the confirm round.
function yolo_user_msg(chat::ChatModel, action::Symbol; repeated::Bool = false)
    text = action === :confirm ? YOLO_CONFIRM_PROMPT : YOLO_CONTINUE_PROMPT
    # Said the same thing twice. There is no limit on PRODUCTIVE turns — the loop
    # runs until the agent says it is done — so the useful response to going in
    # circles is to point out that repeating is not how you leave, and that the
    # sentinel is. (The runaway guards in `yolo_decide` only bound turns that
    # achieve nothing.)
    repeated && (text *= "\n\n" * YOLO_REPEAT_NUDGE)
    reminders = strip(shared(chat).yolo_reminders[])
    isempty(reminders) ||
        (text *= "\n\nKeep these in mind as you continue:\n" * reminders)
    return UserMsg(String(text), false, 0, true, nothing)
end

# How a turn ended, for the chores that run afterwards.
#
# `nstore0` is where the message store stood when the turn began, so "did this
# turn say anything" is a length comparison. It matters because a turn can
# resolve having emitted nothing at all (a freshly-switched provider that isn't
# authenticated returns an empty `end_turn`), and the user should not be left
# staring at silence.
#
# `failure` is the provider/exception detail, "" when nothing failed.
# `connection_lost` is classified from the exception type, never its text.
struct TurnOutcome
    stop_reason::String
    errored::Bool
    failure::String
    nstore0::Int
    connection_lost::Bool
end

TurnOutcome(stop_reason, errored, failure, nstore0) =
    TurnOutcome(stop_reason, errored, failure, nstore0, false)

was_cancelled(o::TurnOutcome) = o.stop_reason == "cancelled"

# Everything a turn says goes through the store, so this is where it stood at the
# start versus now.
said_something(chat::ChatModel, o::TurnOutcome) =
    lock(() -> length(shared(chat).msgs_store), shared(chat).lock) > o.nstore0

# Whether claude-agent-acp holds the answer to the turn that began with the
# store at `nstore0`: it does while a background subagent the turn started or
# revived runs (acp-agent.js `turnAwaitingSubagents`), and answers once it ends
# or the next prompt arrives.
holds_answer(chat::ChatModel, nstore0::Int) =
    any(t -> t isa TaskToolMsg && t.phase isa Executing && t.since_store >= nstore0,
        chat_taskbar(chat).items[])

# Wait a turn out and then run the end-of-turn chores.
#
# Nothing is drained here — the main consumer renders the agent's messages. This
# waits for the agent to stop talking (its own stopReason, or the end of its
# reply when the answer is held), then for the renderer to catch up to that
# point, then tidies up after both.
#
# The chores are in a `finally` because they have to run for a turn that broke as
# much as for one that ended: a chat whose spinner never stops and whose
# permission cards never resolve is worse than the error that caused it.
function finish_turn!(chat::ChatModel, turn;
                      nstore0::Int=lock(() -> length(shared(chat).msgs_store), shared(chat).lock))
    s = shared(chat)
    errored = false
    # The agent's own word for how the turn ended. Read it off the response
    # rather than inferring it from `conn.cancelling`: that latch is dropped the
    # moment the cancelled prompt settles (so the dispatcher stops skipping a
    # backlog that no longer exists), which is strictly before we get here — so
    # asking it afterwards always said "not cancelled".
    stop_reason = ""
    failure = ""
    connection_lost = false
    recovered = false
    # The agent's reply is over and its answer held (`holds_answer`): the turn
    # ends at the reply, and its stop reason comes with the answer, later.
    held = false
    try
        # The reply ends first, and everything up to its end is rendered before
        # we ask whether the answer is held: the subagent it waits on is in the
        # bar by then.
        AgentClientProtocol.wait_replied(turn)
        wait_rendered!(chat, turn.reply)
        held = !AgentClientProtocol.isover(turn) && holds_answer(chat, nstore0)
        # The span settling (end_turn / cancelled) says the agent is done
        # talking. It does NOT say we are done showing it — that is the barrier
        # in the `finally`, and both are needed, in that order.
        result = held ? nothing : AgentClientProtocol.wait_turn!(turn)
        if result isa AbstractDict
            stop_reason = String(get(result, "stopReason", ""))
            # Codex ends a FAILED turn (out of credits, …) as a plain `end_turn`
            # and reports the failure only here. Read as a normal ending, a Yolo
            # loop re-prompted a locked account every second for hours. The
            # record is the one the chat shows as a notice mid-turn, so it is
            # shown the same way, and an error ends the turn as failed.
            record = AgentClientProtocol.session_notice_record(result)
            recovered = stop_reason == "end_turn" && record === nothing
            if record !== nothing
                process!(chat, AgentClientProtocol.SessionNotice(record))
                if record["severity"] == "error"
                    errored = true
                    failure = record["title"]
                end
            end
        end
    catch e
        errored = true
        cause = innermost_cause(e)
        connection_lost = is_session_dead_error(cause)
        failure = sprint(showerror, cause)
        # Show whatever the agent DID say before it failed, then the error —
        # otherwise the error bubble jumps ahead of messages still in the stream.
        # The span's marker still arrives: teardown emits it for every span it
        # strands, so this is a wait that ends.
        wait_rendered!(chat, turn.flush)
        report_turn_error!(chat, e)
    finally
        # The barrier: every chore below reads the store, so everything this turn
        # said has to be IN it. We wait on the turn's OWN end marker rather than
        # injecting one, so nothing that arrives after it is swept into this
        # turn's last bubble. A held turn ends where its reply did.
        wait_rendered!(chat, held ? turn.reply : turn.flush)
        # A successful response without a remaining failure is positive recovery,
        # including after a quota reset. Stop and failed turns prove no recovery.
        # A newer turn may already be running after a steering handoff.
        if recovered && isempty(AgentClientProtocol.open_turns(chat))
            resolve_session_notice!(s)
        end
        outcome = TurnOutcome(stop_reason, errored, failure, nstore0, connection_lost)
        # Published on the SHARED model: the per-tab `busy_active` is a
        # session-scoped child (parent→child only), so writing that one left the
        # parent stuck true and every other tab/reload rendering "working"
        # forever.
        publish_busy!(chat)
        # The turn added messages (agent reply, tools, …) → refresh the lens
        # autocomplete vocabulary so new tool/type keys are suggestable. (Emitted
        # on mount too, but that's before any messages exist.)
        emit_lens_vocab(chat)
        # Defensive thinking=off. `process!(::Thought)` already emits this in its
        # own finally, but in the multi-thought turn case the LAST thought may not
        # be reached if an exception unwinds through the renderer; this one-line
        # backstop guarantees the JS indicator is cleared regardless. Idempotent
        # in the JS handler.
        chat_emit(chat, Dict{String,Any}("type" => "thinking", "active" => false))
        # A cancelled turn can abandon a pending permission/question card — the
        # agent's request died with the turn, but the blocked handler would
        # otherwise wait out its full timeout and the card would linger on
        # screen. Resolve this chat's pending asks now (the reply lands on a dead
        # request id, which the agent ignores).
        # A steering handoff can have its successor already on the wire.
        # The older span must not dismiss the successor's questions or nudge it.
        if isempty(AgentClientProtocol.open_turns(chat))
            # A held answer's subagent can still ask through it.
            held || sweep_pending_asks!(chat)
            report_silent_turn!(chat, outcome)
            continue_yolo!(chat, outcome)
        end
    end
    return nothing
end

# The agent resolved without emitting anything — no text, no tool, no thought.
# Say so rather than leave the user staring at silence, but only ASSERT a cause
# we actually know.
#
# Do NOT diagnose. This used to assert one — "the model may be unavailable on
# your plan, or the provider may need authentication" — and it was wrong both
# times a user reported it, sending them off checking logins over a turn that had
# simply been stopped.
#
# `cancel_at` is not enough to tell either: it is stamped when stop is pressed
# and CLEARED by `reset_turn_state!` at the next request, so the turn that comes
# back empty is usually the one AFTER the cancelled one — the agent is still
# unwinding, and the stamp is already gone. Rather than chase that, say what is
# observable (no reply) and offer the possibilities without picking one.
function report_silent_turn!(chat::ChatModel, o::TurnOutcome)
    (o.errored || was_cancelled(o) || said_something(chat, o)) && return nothing
    c = client(chat.agent)
    stopped = c !== nothing && (@atomic c.conn.cancel_at) > 0
    close(send!(chat, AgentMsg(chat, stopped ?
        "_Stopped — the turn ended with no reply._" :
        "_The agent ended the turn without a reply. This often " *
        "follows a stop, and can also mean the selected model is " *
        "unavailable or the provider needs authentication._")))
    return nothing
end

# Whether a message is the agent DOING something, which is what Yolo's idle and
# repeat guards count. Every tool call is, except a context compaction: the
# runtime runs one before a turn whenever the context is nearly full, so it
# happens with or without progress. Counted as work, a Codex chat whose every
# turn failed at the compaction step reset both guards each time (10,294
# auto-continues against a locked account, 2026-10-22).
does_work(::ChatMsg) = false
does_work(::ToolMsg) = true
does_work(::CompactionToolMsg) = false

# Yolo mode: keep the agent going autonomously until it confirms it is done.
#
# A cancelled turn is the user taking over by hand, so it neither continues the
# loop nor counts against it. Everything else — including a turn that FAILED —
# goes through `yolo_decide`: the loop ending on a broken provider is a decision
# with a visible reason, not a silent return.
function continue_yolo!(chat::ChatModel, o::TurnOutcome)
    s = shared(chat)
    lock(s.lock) do
        (s.yolo[] && !was_cancelled(o)) || return nothing
        # Real queued work already continues the chat. Do not add a second nudge,
        # advance the confirmation protocol, or count that turn as an idle retry.
        # Provider failures still go through the stop/disarm protection below.
        (!o.errored && o.stop_reason != "refusal" && !yolo_ready(s)) && return nothing
        y = s.yolo_state
        # This turn's messages are msgs_store[nstore0+1:end]: the LAST AgentMsg among
        # them is the agent's final reply, and any message that `does_work` means it
        # did real work rather than just answering.
        #
        # A missing reply is NOT a bail: a turn ending on a tool call has no closing
        # text, which used to stop Yolo silently.
        reply, worked = @lock s.lock let
            turn = @view s.msgs_store[(o.nstore0+1):end]
            i = findlast(m -> m isa AgentMsg, turn)
            (i === nothing ? "" : turn[i].text), any(does_work, turn)
        end
        t = YoloTurn(reply, said_something(chat, o), worked, o.errored, o.stop_reason,
                     o.failure, o.connection_lost)
        d = yolo_decide(y, t)
        yolo_apply!(y, d, t)
        if d.action === :stop
            # Off means off: a disarming stop must not be undone by the next
            # message, so the toggle itself flips (every tab sees it).
            d.disarm && (s.yolo[] = false)
            # Every stop is VISIBLE. A loop that just goes quiet reads as a hang;
            # saying why is the difference between "it finished" and "it gave up".
            # Confirming the sentinel is the one silent case — the agent's own last
            # message already says it.
            label = o.connection_lost ? "paused" : "stopped"
            isempty(d.reason) || close(send!(chat, AgentMsg(chat,
                "_Yolo $label: $(d.reason)$(d.disarm ? " — Yolo switched off" : "")._")))
            # Logged too: the loop runs unattended for hours, and "why did it stop"
            # is asked long after the bubble has scrolled away.
            @info "yolo loop stopped" project_id = chat.project_id disarmed = d.disarm reason =
                isempty(d.reason) ? "the agent confirmed it was finished" : d.reason
            return nothing
        end
        # Enqueue within the same lock as the decision: a deferred task used to race
        # background completion notes and pile up a new nudge behind each one.
        send_message!(s, yolo_user_msg(s, d.action; repeated = d.repeated); mode = :idle)
    end
    return nothing
end

# Resolve every pending permission ("") / question (:skip) for `chat` by sending
# each one its registered teardown default. The asks live on the shared model
# (`pending_asks`), so this is just "drain my own dict" — no global scan, no
# cross-chat identity filter. The blocked handlers then run their own cleanup
# (the *_done teardown broadcast); the dict entry is already gone.
function sweep_pending_asks!(chat::ChatModel)
    s = shared(chat)
    asks = @lock s.lock let
        v = collect(values(s.pending_asks)); empty!(s.pending_asks); v
    end
    foreach(answer!, asks)
    return nothing
end

# Hand `pending` its answer (`default` when none is given). Its asker may be
# gone already: the timeout closes the channel (`take_within`).
function answer!(pending::PendingAsk, value = pending.default)
    try
        put!(pending.reply, value)
    catch e
        e isa InvalidStateException || rethrow()
    end
    return nothing
end

# Unwrap nested task/composite wrappers to the innermost cause. A dead session
# surfaced through `prompt!`'s bound producer arrives as a (sometimes MULTIPLY)
# wrapped `TaskFailedException`; classifying the wrapper instead of the cause
# mislabels a torn-down transport as a transient one-bad-turn error (cryptic
# inline `[error: TaskFailedException(...)]`, no offline banner, stuck session).
function innermost_cause(@nospecialize(e))
    while true
        if e isa TaskFailedException
            e = e.task.result
        elseif e isa CompositeException && !isempty(e.exceptions)
            e = e.exceptions[1]
        else
            return e
        end
    end
end

# Classify a turn exception. "Session dead" ⇒ the transport is torn down and the
# only path forward is a reconnect (banner shown, user clicks Restart).
# "Transient" ⇒ one bad turn, the session is still live (inline error bubble).
# We dispatch on the exception TYPE, never `showerror` text. ACP raises a typed
# `ConnectionClosed` for transport teardown; subprocess EOF / TCP errors surface
# as `EOFError` / `Base.IOError`; the WS transport as `WebSocketError`.
is_session_dead_error(::AgentClientProtocol.ConnectionClosed) = true
is_session_dead_error(::EOFError) = true
is_session_dead_error(::Base.IOError) = true
is_session_dead_error(::HTTP.WebSockets.WebSocketError) = true
is_session_dead_error(::Exception) = false

# ── What the agent asks the user ─────────────────────────────────────────────
# claude surfaces user-decision points as `session/request_permission` RPCs
# carrying a list of options, and AskUserQuestion as a form elicitation. The
# stock `FSRequestHandler` auto-allows permissions (bypassPermissions makes them
# rare); the chat wraps it so such a request renders as an interactive card —
# the user's click answers the RPC.
#
# Every open question of a chat, whatever asked it, is a card in EVERY view of
# the chat: the agent's asks (`pending_asks`, each keyed by a fresh uuid), and
# the password prompts and app loads that come from their own records
# (`prompt_cards`, managed_processes.jl). A change sends the whole open set
# (`show_asks!`), and so does a view's init, so a reload, another tab or the
# phone shows exactly the open questions. The agent's asks used to go out once,
# as they were asked: a view opened later had only the tool row.
#
# Each ask lives on the asking chat's `pending_asks`, so a cancelled turn's
# `sweep_pending_asks!` drains only that chat's requests and the model is
# never pinned by a global.
# Generous: a question the user never answers should not wedge the agent
# forever — after this we fall back to the old auto-allow default.
const PERMISSION_TIMEOUT = 600.0

ask_card(a::PermissionAsk, key::AbstractString) = Dict{String,Any}("key" => String(key),
    "kind" => "permission", "question" => a.question, "options" => a.options)
ask_card(a::QuestionAsk, key::AbstractString) = Dict{String,Any}("key" => String(key),
    "kind" => "question", "message" => a.message, "fields" => a.fields)

# A chat's open questions, as cards: the agent's in the order it asked them,
# then the password prompts and app loads.
function ask_cards(chat::ChatModel)
    s = shared(chat)
    asks = @lock s.lock sort!(collect(s.pending_asks); by = kv -> kv[2].asked)
    return vcat([ask_card(p.ask, key) for (key, p) in asks], prompt_cards(s))
end

asks_event(chat::ChatModel) = Dict{String,Any}("type" => "asks", "asks" => ask_cards(chat))

"Send a chat's open questions to all its views."
show_asks!(chat::ChatModel) = chat_emit(chat, asks_event(chat))

# Ask the chat's user `ask` and wait for the answer: `default` when nobody
# answers within the timeout, or a sweep answers it. Runs on the task of the
# agent's request, which the agent is blocked on anyway.
function ask_user!(chat::ChatModel, ask::AgentAsk, default)
    s = shared(chat)
    key = string(uuid4())
    pending = PendingAsk(ask, Channel{Any}(1), default, time())
    @lock s.lock s.pending_asks[key] = pending
    show_asks!(s)
    try
        return take_within(pending.reply, PERMISSION_TIMEOUT, default)
    finally
        @lock s.lock delete!(s.pending_asks, key)
        show_asks!(s)
    end
end

# The answer put on `ch`, or `default` once `timeout` seconds pass without one.
# The timeout closes `ch`, which wakes the wait; an answer that is already there
# is still taken, and a late one meets a closed channel (`answer!`).
function take_within(ch::Channel, timeout::Real, default)
    timer = Timer(_ -> close(ch), timeout)
    try
        return take!(ch)
    catch e
        e isa InvalidStateException || rethrow()
        return default
    finally
        close(timer)
    end
end

struct ChatPermissionHandler <: AgentClientProtocol.Handler
    fs::AgentClientProtocol.FSRequestHandler
    chat::ChatModel                      # the SHARED parent model
end

function AgentClientProtocol.on_notification(h::ChatPermissionHandler, method::AbstractString, params)
    method == "_bonito/prompt_received" || return nothing
    params isa AbstractDict || return nothing
    c = client(h.chat.agent)
    c === nothing && return nothing
    get(params, "sessionId", nothing) == c.session_id || return nothing
    confirm_submission!(h.chat, get(params, "messageId", nothing))
    return nothing
end

function AgentClientProtocol.on_request(h::ChatPermissionHandler,
                                        method::AbstractString, params)
    method == "session/request_permission" &&
        return handle_permission_request(h.chat, params)
    # AskUserQuestion (and MCP elicitations) arrive as form elicitations —
    # enabled by the `elicitation.form` capability the transports advertise.
    method == "elicitation/create" &&
        return handle_elicitation_request(h.chat, params)
    return AgentClientProtocol.on_request(h.fs, method, params)
end

# Pull a human question out of the request. AskUserQuestion carries its
# question(s) in the tool call's rawInput; other permission requests only
# have the tool title ("Bash", "Edit file …"). Best-effort, never throws.
function permission_question_text(tc::AbstractDict)
    raw = get(tc, "rawInput", nothing)
    if raw isa AbstractDict
        qs = get(raw, "questions", nothing)
        if qs isa AbstractVector && !isempty(qs) && qs[1] isa AbstractDict
            q = String(get(qs[1], "question", ""))
            isempty(q) || return q
        end
        q = get(raw, "question", nothing)
        q isa AbstractString && !isempty(q) && return String(q)
    end
    t = String(get(tc, "title", ""))
    return isempty(t) ? "The agent is asking for permission" : t
end

# Runs on its own task (the connection spawns one per agent→client request),
# so blocking here until the user clicks is safe — claude itself is blocked
# on this RPC anyway.
function handle_permission_request(chat::ChatModel, params)
    options = get(params, "options", Any[])
    opts = Dict{String,Any}[Dict{String,Any}(
                   "optionId" => String(get(o, "optionId", "")),
                   "name"     => String(get(o, "name", get(o, "optionId", "?"))),
                   "kind"     => String(get(o, "kind", "")))
               for o in options if o isa AbstractDict]
    isempty(opts) && return Dict{String,Any}("outcome" => Dict{String,Any}("outcome" => "cancelled"))
    tc = get(params, "toolCall", Dict{String,Any}())
    tc isa AbstractDict || (tc = Dict{String,Any}())
    picked = ask_user!(chat, PermissionAsk(permission_question_text(tc), opts), "")
    if isempty(picked)
        # Timeout: fall back to the pre-card behavior (auto-allow when an
        # allow option exists) so an unattended chat doesn't wedge forever.
        idx = findfirst(o -> o["kind"] in ("allow_once", "allow_always"), opts)
        idx === nothing && return Dict{String,Any}("outcome" => Dict{String,Any}("outcome" => "cancelled"))
        picked = opts[idx]["optionId"]
    end
    return Dict{String,Any}("outcome" => Dict{String,Any}("outcome" => "selected", "optionId" => String(picked)))
end

# ── Form elicitations (AskUserQuestion, MCP elicitations) ───────────────────
# claude-agent-acp renders the built-in AskUserQuestion tool as an ACP
# `elicitation/create` request: `requestedSchema` is a flat JSON-Schema
# object whose `question_<n>` fields carry a titled `oneOf` (single-select)
# or array-of-`anyOf` (multi-select) enum over the option labels, each with an
# optional free-text field `question_<n>_custom` (its "Other" box). We render
# that as an interactive question card; the user's picks come back as
# `{action: "accept", content: {question_0: label, …, question_0_custom?:
# text}}`. Decline = "the user skipped" (the agent continues and decides
# itself), the same fallback the server applies when nobody answers within the
# timeout.

elicitation_options(raw) = Any[Dict{String,Any}(
        "value" => String(get(o, "const", get(o, "title", ""))),
        "label" => String(get(o, "title", get(o, "const", ""))),
        "description" => String(get(o, "description", "")))
    for o in raw if o isa AbstractDict]

function elicitation_field(key::AbstractString, v::AbstractDict)
    f = Dict{String,Any}(
        "key"         => String(key),
        "title"       => String(get(v, "title", "")),
        "description" => String(get(v, "description", "")),
        "kind"        => "text")
    one_of = get(v, "oneOf", nothing)
    items  = get(v, "items", nothing)
    any_of = items isa AbstractDict ? get(items, "anyOf", nothing) : nothing
    if one_of isa AbstractVector
        f["kind"] = "select"
        f["options"] = elicitation_options(one_of)
    elseif any_of isa AbstractVector
        f["kind"] = "multiselect"
        f["options"] = elicitation_options(any_of)
    end
    return f
end

# Flatten the requestedSchema into renderable field descriptors, ordered
# `question_0 … question_N` first, then the other fields. A question's own
# free-text field is part of the question (`other`, its key), so the card shows
# it there: as fields of their own they all stood below the last question.
function parse_elicitation_fields(schema)
    props = get(schema, "properties", nothing)
    props isa AbstractDict || return Any[]
    fields = Dict(String(k) => elicitation_field(String(k), v) for (k, v) in props if v isa AbstractDict)
    for (key, f) in collect(fields)
        question = get(fields, String(chopsuffix(key, "_custom")), f)
        (f["kind"] == "text" && question["kind"] != "text") || continue
        question["other"] = key
        delete!(fields, key)
    end
    rank(f) = let m = match(r"^question_(\d+)$", f["key"])
        m === nothing ? (1, 0, f["key"]) : (0, parse(Int, m.captures[1]), "")
    end
    return sort!(collect(Any, values(fields)); by = rank)
end

function handle_elicitation_request(chat::ChatModel, params)
    # URL-mode elicitations can't be rendered in the chat — cancel cleanly.
    String(get(params, "mode", "form")) == "form" ||
        return Dict{String,Any}("action" => "cancel")
    fields = parse_elicitation_fields(get(params, "requestedSchema", Dict{String,Any}()))
    isempty(fields) && return Dict{String,Any}("action" => "decline")
    message = String(get(params, "message", "The agent has a question"))
    answer = ask_user!(chat, QuestionAsk(message, fields), :skip)
    answer isa AbstractDict ||
        return Dict{String,Any}("action" => "decline")     # skipped / timed out
    return Dict{String,Any}("action" => "accept", "content" => Dict{String,Any}(answer))
end

# ── Client lifecycle ───────────────────────────────────────────────────────

# At most this many chats keep a live agent (ACP subprocess) at once. Lazy ACP
# already means only chats you've MESSAGED bind; this caps even that so a server
# can't accumulate unbounded agent processes. Generous — the rest still open
# instantly and show history from disk.
const BIND_CAP = 8

# The chats some tab shows. A tab whose socket dropped still counts while the
# server serves it: its view opens a closed chat again just the same.
function shown_chats(state::ServerState)
    tabs = root_state(state).tabs
    return @lock tabs.lock begin
        Set{String}(r.view[] for r in values(tabs.open) if r.view !== nothing)
    end
end

# Record that `pid`'s agent just bound (MRU) and keep at most BIND_CAP agents
# alive: when we exceed it, fully CLOSE the oldest IDLE session (`stop_session!`
# reaps its agent + drops the model). With lazy ACP a re-open rebuilds the chat
# from its on-disk history and re-binds on the next turn — and the fresh
# ChatModel/agent avoids reusing one agent's `ws` Ref across generations.
function note_bound!(state::ServerState, pid::AbstractString)
    isempty(pid) && return nothing
    shown = shown_chats(state)
    victim_pid = lock(state.lock) do
        # If the chat was closed (removed from chat_models) before this bind's
        # note_bound! landed — a turn buffered past close that still lazily
        # bound — don't (re)enter it into the LRU. stop_session! already pruned
        # the pid under THIS lock; re-adding it here leaks a dead entry that
        # nothing ever filters out again (the leak_cycle bound_lru leak).
        haskey(state.chat_models, pid) || return ""
        lru = state.bound_lru
        # Only live agents count. A chat whose agent ended (its worker went
        # away, its session failed) keeps its model but runs no process; such
        # entries filled the cap on a long-running server, and the cap then
        # closed the live chats (11-15).
        filter!(id -> id != pid && haskey(state.chat_models, id) &&
                      isopen(state.chat_models[id].agent), lru)
        push!(lru, pid)                       # most-recently-bound last
        length(lru) <= BIND_CAP && return ""
        # Prefer a chat with NO conversation in it. Since 58a88d2 a brand-new
        # chat binds on OPEN, so simply opening tabs fills the cap and plain
        # oldest-first eviction closes whichever chat you opened earliest —
        # typically the one you are actually working in. An unmessaged chat has
        # nothing to lose: it rebinds on its next turn and the user sees nothing.
        # Falls through to oldest-first when every candidate has history.
        for pass in (:unmessaged, :any), cand in lru
            cand == pid && continue           # never evict the one we just bound
            sm = shared(state.chat_models[cand])
            empty = lock(() -> !any(x -> x isa UserMsg, sm.msgs_store), sm.lock)
            pass === :unmessaged && !empty && continue
            # An empty chat on screen opens again at once and binds on open, so
            # closing it frees nothing: it closes the next one instead. Two empty
            # chats in two tabs closed each other every 1.6 s (11-15).
            empty && cand in shown && continue
            sm.busy_active[] && continue      # don't cut a chat off mid-turn
            # Nor off its background work: its agent ends with the chat, and
            # with it the subagents, commands and runs in its bar. It closed a
            # chat with a refactor subagent half done (2026-12-09).
            isempty(chat_taskbar(sm).items[]) || continue
            return cand
        end
        return ""                             # everyone's busy — let it ride once
    end
    if !isempty(victim_pid)
        p = get(state.projects[], victim_pid, nothing)
        if p !== nothing
            @info "LRU: closing idle chat to cap live agents" pid = victim_pid cap = BIND_CAP
            stop_session!(state, p)           # reaps the agent + prunes bound_lru
        end
    end
    return nothing
end

# A resumed session replays the agent's own record of it (`session/load`). The
# chat keeps its own record and never takes the agent's in its place: doing that
# whenever the two did not line up replaced transcripts with much shorter ones
# and lost thousands of messages. So the replay is used only by a chat without
# history (a session brought in from outside starts from it) and by `sync`
# ("Sync with outside work", `sync_outside_work!`), which adds what the agent
# has after our newest messages. Every other start asks the worker to cut the
# replay to one message (agents.jl `start!`): nothing of it is used.
#
# Returns what the sync did (`adopt_replay!`), or `nothing` when it took no
# replay.
function start_chat_client!(model::ChatModel; sync::Bool = false)
    # fs/* RPCs delegate to the stock FSRequestHandler; permission requests
    # render as interactive cards (see ChatPermissionHandler above).
    # `agent_cwd(agent)` is the path the agent sees (cwd locally, worker_path
    # remotely) so fs reads resolve against the right root. Install the handler
    # on the agent so `start!` wires it into the Connection.
    handler = ChatPermissionHandler(
        AgentClientProtocol.FSRequestHandler(agent_cwd(model.agent)),
        shared(model))
    model.agent.handler = handler

    # Capture the recorded session id BEFORE start! so we can detect
    # "fresh session, not a resume". A mismatch means claude has no memory of
    # `msgs_store` (e.g. project synced to a different worker), so we arm a
    # one-shot history prelude that the next prompt consumes (`with_prelude`).
    prev_session_id = model.chat_session.session_id
    # `on_frame` keeps every raw ACP frame (both directions) in the chat's
    # history — inspectable via GET /acp-log/<project_id>.
    on_frame = acp_frame_logger(model.history)
    has_history = lock(() -> !isempty(model.msgs_store), model.lock)
    use_replay = sync || !has_history
    start!(model.agent; on_frame, replay_tail = use_replay ? 0 : 1)
    cli = client(model.agent)
    if cli !== nothing
        # A subagent's updates are ADDRESSED to it (`parentToolUseId`), so they
        # arrive here directly — not through whatever turn happens to be open,
        # and not silenced when an unrelated turn is cancelled.
        cli.conn.on_owner_update = (owner, u) -> deliver_subagent!(model, owner, u)
        # ... and everything the MAIN thread says — inside a prompt and between
        # prompts alike — renders through one consumer for this session's life.
        # The Client installed its own coalescer; this is the far end of it.
        start_main_consumer!(model, cli)
    end
    replay_msgs = replay(model.agent)
    # Header metadata: typed views over the raw session-setup result. A future
    # agent kind extends this line with additional parsers over the same dict.
    # (What the header SHOWS is a separate, display-side decision — see
    # `show_in_header`.)
    shared(model).session_meta[] =
        Any[AgentClientProtocol.parse_config_options(cli.session_result)...]
    # The home "Session defaults" offer this agent's choices from here on, not
    # only once a session changed one of its settings.
    cache_config_options!(model, shared(model).session_meta[])
    # Assert this thread's permission mode / effort / model on the live session —
    # fresh OR resume — since claude doesn't remember them across resume. The
    # first prompt waits for restoration before reaching the agent.
    apply_session_config!(model)
    new_session_id = cli.session_id
    synced = nothing
    if isempty(replay_msgs)
        # No replay (fresh session/new, or an agent without resume). If WE
        # have history but the agent doesn't (the session changed under us),
        # the next prompt says where the agent can read it. A fork's session has
        # none of it until its first message, also when it was restarted before.
        if unstarted_fork(model)
            arm_history_replay!(model, FORK_PRELUDE)
        elseif !isempty(model.msgs_store) && prev_session_id != new_session_id
            arm_history_replay!(model)
        end
    elseif use_replay
        synced = adopt_replay!(model, replay_msgs; note = has_history)
    end
    update_session_id!(model.chat_session, new_session_id)
    # Bind the agent's session id onto the project. A fresh `session/new` chat
    # gets its real session id only HERE (the agent assigned it); without writing
    # it back, `ProjectInfo.resume_session_id` stayed `nothing` forever, so:
    #   * the SAME open chat appeared in BOTH the homebar (under its title) AND
    #     the folder→threads browser (under its first message) — the dedup there
    #     keys on resume_session_id and couldn't recognise it, and
    #   * reopening it from that browser ran `find_thread` with the real id,
    #     matched nothing, and spawned a DUPLICATE untitled project — "the name
    #     reverted to the first message".
    # Recording it makes the thread dedup/resume machinery (thread_dedup_key,
    # find_thread, the browser's imported-session hide) all agree on one chat.
    record_bound_session!(model, new_session_id)
    shared(model).session_alive[] = true
    note_bound!(model.state, model.project_id)
    # Messages held while no session could be brought up go out now.
    wake_outbox!(model)
    return synced
end

# Make a chat LIVE for VIEWING — cache it, start its consumer + poller — WITHOUT
# binding an agent (the ACP subprocess is spawned lazily on the first turn).
function register_chat_model!(model::ChatModel)
    s = shared(model)
    if s.consumer_task[] === nothing
        s.consumer_task[] = Base.errormonitor(@async run_chat!(s))
    end
    # (No background poller to start — the chat's TaskBar owns its own poll loop,
    # spun up lazily by the first `push!`.)
    if !isempty(model.project_id)
        @info "registering chat model" project_id = model.project_id
        @lock model.state.lock begin
            model.state.chat_models[model.project_id] = model
        end
        attach_process_tasks!(s)
        notify_chats!(model.state)
    end
    return nothing
end

# Restart coordination lives on the shared ChatModel (`restart_inflight`,
# `restart_gen`, `restart_lock` fields), so per-session views funnel to one gate
# and the state dies with the chat. Two concurrent restart calls would otherwise
# both close(old_client), both wait, both call start_chat_client! — at best one
# losing its newly-spawned client, at worst deadlocking because each blocks the
# consumer task from acquiring `model.lock`. `restart_lock`
# guards the brief read-test-set; `restart_inflight` elects the single worker; and
# `restart_gen` is the monotonic "restart requested" counter — every call bumps it
# and the in-flight worker re-runs the bring-up until it has satisfied the LATEST
# request, so a rapid provider switch can't be coalesced away (which used to bring
# the session up on the *previous* provider while the header showed the new one).

# One bring-up cycle: tear the old client down and spin a fresh one from the
# CURRENT `model.agent` (so it reflects the latest provider). Errors are
# caught + recorded on `last_error` (the session is left dead, not crashed) so
# the worker loop in `restart_chat_session!` can keep going.
function bring_up_once!(model::ChatModel; sync::Bool = false)
    s = shared(model)
    synced = nothing
    try
        old = client(model.agent)
        # stop! is idempotent + total: stdin EOF / WS peer close makes the
        # agent exit cleanly and cascades through the Connection teardown, so
        # any in-flight `prompt!` errors out (its turn loop ends) without stale
        # updates leaking into the new session. The agent owns its own
        # subprocess/ws, so a fresh `start!` can't clobber the old session.
        if old !== nothing
            stop!(model.agent)
            # Wait for the in-flight turn (if any) to actually exit so its
            # try/catch/finally in `run_turn!` runs to completion BEFORE we
            # boot a fresh client (it emits the trailing `thinking=false`, runs
            # clears `busy_active`). Racing past it lets
            # the new client emit chunks against the same comm while the old
            # finally is still running — undefined wire ordering. Bounded so a
            # wedged consumer can't block us forever.
            wait_idle(s; timeout = 2.0)
            # Everything the old session ran ends with it, on every worker, and
            # its task bar empties: nothing of it outlives the restart.
            end_chat_session!(s, "the chat was restarted")
        end
        # The old session is gone, and its turns with it.
        lock(() -> (s.cancelled_turns[] = AgentClientProtocol.Turn[]), s.lock)
        publish_busy!(s)
        chat_emit(s, Dict{String,Any}("type" => "thinking", "active" => false))
        # (No orphan sweep. Closing the old client ends its stream, and ACP's
        # teardown force-fails every live tool + seals the plan on the way out;
        # the drain loops then run their own finallys. Nothing here has to walk
        # the store deciding who was left behind.)
        # JS-side reset: drop any UI state attached to the dead session before
        # the new client can emit against it.
        chat_emit(s, Dict{String,Any}("type" => "session_reset"))

        synced = start_chat_client!(model; sync)   # a fresh client[]; the consumer keeps running
        s.session_alive[] = true
        s.last_error[] = ""
        chat_emit(s, Dict{String,Any}(
            "type" => "msgs.count", "n" => length(s.msgs_store)))
    catch e
        s.session_alive[] = false
        s.last_error[] = "restart failed: $(sprint(showerror, e))"
        @error "restart_chat_session! failed" exception=(e, catch_backtrace())
    end
    return synced
end

# `sync`: take the agent's whole history and add what it has after our newest
# messages (`sync_outside_work!`). Returns what that did, `nothing` without it.
function restart_chat_session!(model::ChatModel; sync::Bool = false)
    s = shared(model)
    # Register this request (bump the generation) and decide who runs the work.
    # If a worker is already in flight we just leave our bumped generation for it
    # — it will loop and bring up the LATEST `transport.provider` before
    # finishing — and wait (bounded) for it to settle. Otherwise WE are the
    # worker. Concurrent restarts must never both `close(old)`/`start_chat_client!`
    # (lost client / consumer-lock deadlock), so exactly one worker runs at a time.
    running = @lock s.restart_lock let
        s.restart_gen[] += 1
        r = s.restart_inflight[]
        r === nothing && (s.restart_inflight[] = Channel{Nothing}(0))
        r
    end
    if running !== nothing
        AgentClientProtocol.wait_closed(running; timeout = 20.0)
        return nothing
    end
    synced = nothing
    try
        # Loop until we've satisfied the newest request: if another restart was
        # requested (generation bumped) while we were bringing one up, go again
        # so the FINAL session reflects the last switch's provider.
        while true
            target = lock(() -> s.restart_gen[], s.restart_lock)
            r = bring_up_once!(model; sync)
            r === nothing || (synced = r)
            done = lock(s.restart_lock) do
                s.restart_gen[] == target || return false   # a newer request arrived mid-restart: run again
                restart_done!(s)
                true
            end
            done && break
        end
    catch
        # Defensive: never leave the in-flight latch open (would wedge all future
        # restarts). bring_up_once! already swallows bring-up errors, so this only
        # fires on something truly unexpected.
        lock(() -> restart_done!(s), s.restart_lock)
        rethrow()
    end
    return synced
end

# The running bring-up is done: release whoever waits on it. Under `restart_lock`.
function restart_done!(s::ChatModel)
    r = s.restart_inflight[]
    s.restart_inflight[] = nothing
    r === nothing || close(r)
    return nothing
end

# Pending submissions live outside history; see chat_queue.jl.
function send_message!(model::ChatModel, msg::UserMsg;
    images=AgentClientProtocol.ImageAttachment[], mode::Symbol=:done, origin = nothing)
    enqueue_message!(model, msg; images, mode, origin)
end

"""
    send_message!(view, text; mode = :done)

Send `text` to the chat as the user's message, as the composer does: queued
until the agent is done with its turn by default.
"""
send_message!(model::ChatModel, text::AbstractString; kw...) =
    send_message!(shared(model), UserMsg(String(text)); kw...)

const TITLE_MAX_CHARS = 80

"""
    meaningful_title(provider, raw) -> Union{String,Nothing}

A sidebar/card title from a user prompt, or `nothing` if the prompt is wholly
the agent's injected bookkeeping. The stripping itself is
`AgentProviders.meaningful_prompt` (shared with the worker, dispatched per
provider); what belongs here is only the presentation: collapse whitespace runs
and truncate.
"""
function meaningful_title(provider::AgentProvider, raw::AbstractString)
    s = AgentProviders.meaningful_prompt(provider, raw)
    s === nothing && return nothing
    s = strip(replace(s, r"\s+" => " "))
    isempty(s) && return nothing
    return length(s) > TITLE_MAX_CHARS ?
        String(first(s, TITLE_MAX_CHARS - 1)) * "…" : String(s)
end

# Persist the agent-assigned session id onto the project so the thread becomes
# resumable + dedupable (see the call site in `start_chat_client!`). Which agent
# issued it is persisted alongside, by `record_project_provider!`.
# Idempotent: a no-op when the id is unchanged (a restart/resume re-binds the
# same id) or empty, and when the project entry is gone. Notifies `projects` on
# a real change so the folder→threads browser hides the now-tracked session.
function record_bound_session!(model::ChatModel, session_id::AbstractString)
    pid = model.project_id
    (isempty(pid) || isempty(session_id)) && return
    # Only persist an id the agent can actually load back, per its own handshake.
    loads_sessions(model.agent) || return
    haskey(model.state.projects[], pid) || return
    p = model.state.projects[][pid]
    p.resume_session_id == session_id && return
    p.resume_session_id = String(session_id)
    try
        @lock model.state.lock begin; save_projects!(model.state); end
    catch e
        @warn "record_bound_session!: persist failed" exception=e
    end
    notify_projects!(model.state)
    return nothing
end

# Auto-prompt: if the project carries an `auto_prompt` (set by the "From
# GitHub" template) and the chat is otherwise empty, fire it once as the
# first user message. Cleared + persisted right away so a server restart or
# session reconnect doesn't double-fire.
function fire_auto_prompt!(model::ChatModel)
    isempty(model.project_id) && return
    haskey(model.state.projects[], model.project_id) || return
    proj = model.state.projects[][model.project_id]
    ap = proj.auto_prompt
    (ap === nothing || isempty(ap) || !isempty(model.msgs_store)) && return
    proj.auto_prompt = nothing
    try
        save_projects!(model.state)
    catch e
        @warn "auto_prompt: persist clear failed" exception = e
    end
    send_message!(model, UserMsg(String(ap)))
    return nothing
end

# What the next prompt opens with when the agent's session does not have this
# chat's conversation (another provider, or a session that can't be loaded any
# more): where to read it. Never the conversation itself: its last 60 messages
# were pasted here once, about 9k tokens the agent had no say in. History import
# (`prompt_text`) and the worker's `acp_title` recognize it by its first words
# and its last line.
const HISTORY_PRELUDE = """
This chat has an earlier conversation that is not in this session. Read its newest \
messages with `bt_history` (action="read") before you answer, and more of it when you need it.

My new message:

"""

# The same for a forked chat's first message. Its context is empty because the
# user wants it so: the agent looks things up when it needs them, and doesn't
# start by reading. Opens like `HISTORY_PRELUDE`, which the worker's `acp_title`
# knows it by.
const FORK_PRELUDE = """
This chat has an earlier conversation that is not in this session: I forked the chat \
to go on with an empty context. Look things up in it with `bt_history` when you need them.

My new message:

"""

# A fork nobody has written in yet: no user message since its fork note.
function unstarted_fork(model::ChatModel)
    @lock model.lock begin
        i = findlast(m -> m isa UserMsg || (m isa NoteMsg && m.fork), model.msgs_store)
        return i !== nothing && model.msgs_store[i] isa NoteMsg
    end
end

# Put `prelude` in front of the next prompt, once.
function arm_history_replay!(model::ChatModel, prelude::AbstractString = HISTORY_PRELUDE)
    @lock model.lock (model.pending_history_replay[] = prelude)
    @info "the agent's session lacks this chat's conversation; the next prompt says where it is" project_id = model.project_id
    return nothing
end

# Prepend any armed one-shot history prelude to `text`, consuming it. Empty in
# steady state — only set right after a session change that lost claude's jsonl.
function with_prelude(model::ChatModel, text::AbstractString)
    p = model.pending_history_replay[]
    isempty(p) || (model.pending_history_replay[] = "")
    return p * text
end

# ── Reconcile claude's resumed history into the history (keep ours, fill gaps) ───
# On `session/load` claude re-streams the resumed session's full history (see
# `ACP.replay_history`). The stored history is canonical, so we adopt only what we're
# missing: the whole replay when the stored history is empty (importing a claude session),
# or the tail beyond our last recorded turn (e.g. the user used the Claude Code
# CLI directly). Our history is always an in-order prefix of claude's — every
# turn goes through claude — so we match the shared prefix and append the rest.

# Which replayed messages belong in persisted history. Redacted/empty thoughts
# and empty text turns leave no trace (consistent with `process!(::Thought)`).
keep_in_history(m::AgentClientProtocol.AgentMessage) = !isempty(strip(AgentClientProtocol.text(m)))
keep_in_history(m::AgentClientProtocol.UserMessage)  = !isempty(strip(AgentClientProtocol.text(m)))
keep_in_history(m::AgentClientProtocol.Thought)      = false
keep_in_history(m::AgentClientProtocol.ToolCall)     = true
# A SEALED plan is not a history entry — it is the end-of-life signal for a list
# already replayed above it, so adopting it would append a second, identical todo
# card to the resumed conversation. (Replay ends like any other stream, so
# `close_turn!` seals whatever plan the history left live.)
keep_in_history(m::AgentClientProtocol.Plan)         = m.live
# A compaction that went through is history (its summary line); one that failed
# or was cancelled changed nothing.
keep_in_history(m::AgentClientProtocol.Compaction)   = m.status == "completed"
# Metadata messages (config/mode/usage/commands) are session state, not
# history. Explicit methods, not a `::Message` fallback: a NEW message kind
# reaching `adopt_replay!` should fail loudly so its history policy is a
# decision, not an accident.
keep_in_history(::AgentClientProtocol.ConfigUpdate)   = false
keep_in_history(::AgentClientProtocol.SessionNotice)  = false
keep_in_history(::AgentClientProtocol.ModeUpdate)     = false
keep_in_history(::AgentClientProtocol.UsageUpdate)    = false
keep_in_history(::AgentClientProtocol.CommandsUpdate) = false

# Does an existing (stored) message correspond to a replayed one? Tools key on
# claude's tool_use id (the one id that survives the replay, stored as ToolMsg.id);
# user/agent turns on text; plans on entries. Different shapes never match.
msg_matches(a::ToolMsg,  b::AgentClientProtocol.ToolCall)     = tool_id(a) == b.id
msg_matches(a::UserMsg, b::AgentClientProtocol.UserMessage) =
    strip(a.text) == strip(AgentClientProtocol.text(b))
# A compaction has a different id live and replayed (claude-agent-acp), and its
# summary was stored in other forms before (the framed user text, or nothing
# but the old `compact` tool card), so any compaction stands for any other at
# the same place.
msg_matches(::SummaryMsg, ::AgentClientProtocol.Compaction)        = true
msg_matches(::CompactionToolMsg, ::AgentClientProtocol.Compaction) = true
msg_matches(a::AgentMsg, b::AgentClientProtocol.AgentMessage) =
    strip(a.text) == strip(AgentClientProtocol.text(b))
msg_matches(a::TodoListMsg, b::AgentClientProtocol.Plan)         = plan_entries_compatible(a.entries, b.entries)
msg_matches(a::TodoListMsg, b::AgentClientProtocol.TodoWriteCall) = plan_entries_compatible(a.entries, b.entries)
msg_matches(::ChatMsg,   ::AgentClientProtocol.Message)       = false

# Ordered content SUBSEQUENCE, statuses ignored. Exact (content, status)
# equality is unattainable for plans on two counts: the history round-trip
# maps `in_progress` to `pending` (history_block writes only [x]/[ ]), and a
# stored bubble may be display-stripped of finished carry-over
# (`process_todo!`) while the replay re-sends claude's full cumulative list.
# A stored list "matches" a replayed one when its contents appear in the
# replayed contents in order: tight enough to anchor `plan_adopt`, loose
# enough that neither transform breaks it.
function plan_entries_compatible(stored, replayed)
    isempty(stored) && return isempty(replayed)
    i = 1
    for e in replayed
        i <= length(stored) || break
        stored[i].content == e.content && (i += 1)
    end
    return i > length(stored)
end

# Length of the leading run where our store and the replay candidates line up
# index-for-index (the shared prefix). Everything after is claude-only → adopt.
function longest_matched_prefix(existing, candidates)
    n = min(length(existing), length(candidates))
    i = 1
    while i <= n && msg_matches(existing[i], candidates[i])
        i += 1
    end
    return i - 1
end

"""
    plan_adopt(existing, candidates) -> (; mode, adopt)

Which messages of the agent's history (`candidates`, already `keep_in_history`
filtered) come after this chat's newest ones (`existing`). Pure: returns a plan,
mutates nothing.

- `mode == :noop`     nothing to add: the same history, or the agent's is a
                      start of ours (it knows less than we do, e.g. a forked
                      session).
- `mode == :append`   `adopt` (agent messages, in order) goes after our last one.
- `mode == :diverged` our newest messages are not in the agent's history, so
                      there is no place to add after.

Anchoring: the shared start first. When the agent's history starts differently
(it compacted, so it opens with a summary we never stored), anchor on our last
messages instead: the longest run (up to 5) of them found in a row inside the
agent's history, nearest its end. Only what follows that run is adopted, so
overlap can never duplicate.
"""
function plan_adopt(existing::AbstractVector, candidates::AbstractVector)
    none = candidates[1:0]
    isempty(existing) && return isempty(candidates) ? (; mode = :noop, adopt = none) :
                                                      (; mode = :append, adopt = candidates)
    p = longest_matched_prefix(existing, candidates)
    if p == length(existing)
        adopt = candidates[(p + 1):end]
        return (; mode = isempty(adopt) ? :noop : :append, adopt)
    end
    # The whole agent history matched but ours continues past it.
    p == length(candidates) && return (; mode = :noop, adopt = none)
    # Our newest messages as a run in the agent's history, scanning for the run
    # CLOSEST to its end, so a text repeated earlier can't take the anchor.
    for k in min(5, length(existing)):-1:1
        run = @view existing[(end - k + 1):end]
        for j in (length(candidates) - k):-1:0
            if all(msg_matches(run[i], candidates[j + i]) for i in 1:k)
                adopt = candidates[(j + k + 1):end]
                return (; mode = isempty(adopt) ? :noop : :append, adopt)
            end
        end
    end
    return (; mode = :diverged, adopt = none)
end

# Convert one replayed ACP message into its stored ChatMsg form, with NO store or
# history mutation here (`adopt_replay!` appends). The only side effect is the id-keyed tool-content
# file, which is position-independent.
replayed_to_msg(model::ChatModel, m::AgentClientProtocol.AgentMessage) =
    AgentMsg(string(uuid4()), AgentClientProtocol.text(m))
# The UserMsg carries the chat back-ref so its wire dict can resolve the
# project's /attachment URLs (msg_to_dict) — a parentless UserMsg renders
# the raw "[attached files …]" suffix instead of the inline gallery.
replayed_to_msg(model::ChatModel, m::AgentClientProtocol.UserMessage) =
    UserMsg(shared(model), AgentClientProtocol.text(m))
replayed_to_msg(model::ChatModel, m::AgentClientProtocol.Compaction) = SummaryMsg(m.summary)
function replayed_to_msg(model::ChatModel, m::AgentClientProtocol.ToolCall)
    isempty(m.content) || persist_tool_content!(model.history, m)
    msg = replayed_tool_msg(m)
    # The call is finished, but its background run can reconnect later. Adopt
    # it into the shared chat just like a live tool, so its taskbar and stream
    # have an owner when the MCP announces that run.
    msg.message.chat = shared(model)
    return msg
end
replayed_to_msg(model::ChatModel, m::AgentClientProtocol.TodoWriteCall) =
    TodoListMsg(string(uuid4()), collect(PlanEntry, m.entries), time(), time(), nothing)
replayed_to_msg(model::ChatModel, m::AgentClientProtocol.Plan) =
    TodoListMsg(string(uuid4()), collect(PlanEntry, m.entries), time(), time(), nothing)

# Mirror of `build_tool_msg` for the replay path: no `chat`, finished_at
# stamped now so the timer doesn't tick. The typed variants persist their
# subtype-specific fields too (so e.g. a replayed background bash still
# rendered the right way).
function replayed_tool_msg(tc::AgentClientProtocol.GenericTool)
    r = resolve_mcp_tool(agent_tool_label(tc))     # same recovery as the live path
    if r !== nothing
        server, tool = r
        m = build_mcp_msg(mcp_msg_type(tool), tool_message(tc, nothing; finished = true),
                          server, tool)
        apply_input!(m, tc.raw_input)
        return m
    end
    m = builtin_msg_type(tc.kind, tc.name)(tool_message(tc, nothing; finished = true))
    apply_input!(m, tc.raw_input)
    return m
end
replayed_tool_msg(tc::AgentClientProtocol.BashCall) =
    BashToolMsg(tool_message(tc, nothing; finished = true);
                command = tc.command, description = tc.description,
                is_background = tc.run_in_background)   # bg fields default: history → already done, never in the bar
replayed_tool_msg(tc::AgentClientProtocol.TaskCall) =
    TaskToolMsg(tool_message(tc, nothing; finished = true);
                description = tc.description, is_background = tc.run_in_background,
                task_name = tc.task_name,                # replayed = history, never in the bar…
                agent_id = tc.agent_id, output_file = tc.output_file)   # …until a SendMessage revives it
function replayed_tool_msg(tc::AgentClientProtocol.MCPCall)
    T = mcp_msg_type(tc.tool_name)
    m = build_mcp_msg(T, tool_message(tc, nothing; finished = true), tc.server, tc.tool_name)
    apply_input!(m, tc.raw_input)
    return m
end

# ── Taking the agent's history ───────────────────────────────────────────────
"""
    adopt_replay!(model, replay; note = false) -> (; mode, added)

Add the messages of the agent's `replay` that come after this chat's newest
ones (`plan_adopt`), and nothing else: no message of the chat is changed or
removed. `mode` is `:append` when it added `added` messages, `:noop` when the
replay has nothing new, and `:diverged` when this chat's newest messages are not
in it, so there is no place to add after (nothing is added then). `note` puts a
line before what was added, saying where it came from.
"""
function adopt_replay!(model::ChatModel, replay; note::Bool = false)
    candidates = filter(keep_in_history, replay)
    # Mutate under the lock; emit after it (listeners, the JS bridges, must
    # never run while we hold the lock).
    plan, n = lock(model.lock) do
        existing = model.msgs_store
        plan = plan_adopt(existing, candidates)
        plan.mode == :append || return (plan, length(existing))
        adopted = ChatMsg[replayed_to_msg(model, m) for m in plan.adopt]
        note && pushfirst!(adopted, NoteMsg("Added $(length(plan.adopt)) messages from work on " *
                                            "this session outside BonitoAgents."))
        append!(existing, adopted)
        foreach(m -> append_block(model.chat_session, m), adopted)
        (plan, length(existing))
    end
    added = plan.mode == :append ? length(plan.adopt) : 0
    added > 0 && chat_emit(model, Dict{String,Any}("type" => "msgs.count", "n" => n))
    @info "took the agent's history" project_id = model.project_id mode = plan.mode added
    return (; mode = plan.mode, added)
end

"""
    sync_outside_work!(model) -> (; mode, added)

"Sync with outside work": restart the chat's session with the agent's whole
history and add what it has after this chat's newest messages, i.e. what was
done on the session outside BonitoAgents (the agent's own app, another server).
Only adds (`adopt_replay!`). Throws when a restart is already running or the
session could not be brought up.
"""
function sync_outside_work!(model::ChatModel)
    s = shared(model)
    lock(() -> s.restart_inflight[], s.restart_lock) === nothing ||
        error("the session is restarting; try again once it is up")
    r = restart_chat_session!(model; sync = true)
    r === nothing || return r
    isempty(s.last_error[]) || error(s.last_error[])
    # Up, but the agent sent no history (a fresh session, or an agent that
    # cannot resume one): nothing to add from.
    return (; mode = :noop, added = 0)
end

# ── DOM building (split into header / messages / input / banner) ──────────
# ── Header metadata line ─────────────────────────────────────────────────────
# One `header_pill` method per metadata kind in `session_meta` — future agents
# add a struct + a method here, never touch the header skeleton. Display-only:
# plain text spans (tooltip carries the full description), joined with " · "
# on a second header line below the title/sync row.

function pill_tooltip(o::AgentClientProtocol.ConfigOption)
    c = AgentClientProtocol.current_choice(o)
    c === nothing && return "$(o.name): $(o.current_value)"
    isnothing(c.description) || isempty(c.description) ?
        "$(o.name): $(c.name)" : "$(o.name): $(c.name) — $(c.description)"
end

# The model label ("Opus 4.7 with 1M context") is self-explanatory; the other
# options need their name as a prefix to read well ("mode: Default").
#
# `pick` is an Observable{Tuple{String,String}} ((configId, value)) the model
# pill posts into on selection; nothing for the static (no-picker) rendering
# path (e.g. unit tests of `header_meta_line` with a plain item list).
# Config options the user can change live from the header (model, permission
# mode, reasoning effort). All three drive the SAME `set_config_option` path —
# verified to actually take effect mid-session (model switch flips the model used
# for the next turn; mode/effort are accepted too).
const SELECTABLE_CONFIG = ("model", "mode", "thought_level")

# Friendly category prefix shown on each pill so two "default" values aren't
# ambiguous — "[permissions: default] [model: Opus 4.8 …]" instead of
# "[default] [default]". The permission-mode category reads "permissions" (the
# user-facing word), not "mode".
pill_category_label(o::AgentClientProtocol.ConfigOption) =
    o.category == "model"         ? "model" :
    o.category == "mode"          ? "permissions" :
    o.category == "thought_level" ? "effort" :
    lowercase(o.name)

# `lowercase_modes` lower-cases the PERMISSION-MODE labels (claude reports them
# title-cased — "Default", "Bypass Permissions"); set for the Claude provider so
# the mode pill reads in the same lower-case style as the underlying values.
const MODEL_SEARCH_THRESHOLD = 8  # add the filter input when choices exceed this

# The picker behind every selectable config pill: our own dropdown, not a native
# `<select>`. A native one cannot be styled where it matters — the OPEN list is
# drawn by the OS, so a 6-item effort menu appeared as a bare white box with
# square corners over the chat. This one is ours end to end; a filter input is
# added only when the list is long enough to need it (OpenCode reports ~100
# models). Filtering is pure DOM via the ChatLib module's `msearch*` exports — no
# Julia round-trip per keystroke, and nothing published on `window` (see
# `toolSlot` for the same pattern).
# The generic half: one styled dropdown pill. `items` are `(label, value, title,
# current)` rows and `onpick(value)` supplies each row's click handler, so the
# same widget serves a session-config option and the provider switcher. The
# filter input appears only past `MODEL_SEARCH_THRESHOLD` rows; `msearchOpen` /
# `msearchFilter` both guard on its absence.
function dropdown_pill(category::AbstractString, current_label::AbstractString,
                       items, onpick; tooltip::AbstractString = "",
                       extra_class::AbstractString = "")
    rows = [
        DOM.div(it.label;
            class = "bt-msearch-item" * (it.current ? " bt-msearch-item-cur" : ""),
            dataLabel = lowercase(it.label) * " " * lowercase(String(it.value)),
            title = it.title,
            onclick = onpick(it.value))
        for it in items
    ]
    search_input = length(rows) > MODEL_SEARCH_THRESHOLD ?
        DOM.input(;
            type = "text", placeholder = "Search…", class = "bt-msearch-input",
            oninput = js"""event => { const t = event.target;
                    $(ChatLib).then(lib => lib.msearchFilter(t)); }""") :
        nothing
    trigger = DOM.div(
        DOM.span(category * ": "; class = "bt-header-meta-cat"),
        DOM.span(current_label; class = "bt-msearch-value"),
        # A styled span, not the bare text node `" ▾"` it used to be: that
        # inherited the pill's 12px font and sat on the text baseline, so the
        # glyph rode low and crowded the label.
        DOM.span("▾"; class = "bt-msearch-caret");
        class = strip("bt-header-meta-item bt-header-meta-pick bt-msearch-trigger " * extra_class),
        onclick = js"""event => { event.stopPropagation(); const t = event.currentTarget;
            $(ChatLib).then(lib => lib.msearchOpen(t)); }""",
        title = tooltip)
    DOM.div(
        trigger,
        DOM.div(
            search_input,
            DOM.div(rows; class = "bt-msearch-items");
            class = "bt-msearch-list");
        class = "bt-msearch")
end

function config_pick_pill(o::AgentClientProtocol.ConfigOption, pick::Observable;
                          lc::Bool = false)
    cfg_id = o.id
    cur    = o.current_value
    lab(c) = let s = AgentClientProtocol.choice_label(o, c); lc ? lowercase(s) : s end
    cur_label = let idx = findfirst(c -> c.value == cur, o.choices)
        idx !== nothing ? lab(o.choices[idx]) : cur
    end
    items = [(label = lab(c), value = c.value,
              title = isnothing(c.description) ? c.name : c.description,
              current = c.value == cur) for c in o.choices]
    return dropdown_pill(pill_category_label(o), cur_label, items,
        v -> js"""event => { const t = event.currentTarget;
                $(ChatLib).then(lib => lib.msearchSelect(t, $(pick), $(cfg_id), $(v))); }""";
        tooltip = pill_tooltip(o))
end

function header_pill(o::AgentClientProtocol.ConfigOption,
                     pick::Union{Observable,Nothing} = nothing;
                     lowercase_modes::Bool = false)
    lc = lowercase_modes && o.category == "mode"
    if pick !== nothing && o.category in SELECTABLE_CONFIG && length(o.choices) > 1
        return config_pick_pill(o, pick; lc = lc)
    end
    label = AgentClientProtocol.pill_label(o)
    lc && (label = lowercase(label))
    # Category prefix + the (resolved) value, so the pill reads e.g.
    # "model: Opus 4.8 with 1M context".
    DOM.span(DOM.span(pill_category_label(o) * ": "; class = "bt-header-meta-cat"), label;
             class = "bt-header-meta-item", title = pill_tooltip(o))
end
# Fallback so an unknown meta kind degrades to its string form, not an error.
header_pill(x, pick::Union{Observable,Nothing} = nothing; lowercase_modes::Bool = false) =
    DOM.span(string(x); class = "bt-header-meta-item")

# ── Home "Defaults" control ──────────────────────────────────────────────────
# Server-wide default model / permission mode / effort for NEW & unconfigured
# chats. Overlaid UNDER each chat's own picks (see `effective_session_config`).
# Reuses the header pill picker. Choice lists come from the last config options
# any session reported (`state.last_config_options`); mode/effort carry a built-in
# fallback so the control is usable before any chat is open (model needs a live
# agent to enumerate, so it only appears once one has reported).
const DEFAULTS_FALLBACK = AgentClientProtocol.ConfigOption[
    AgentClientProtocol.ConfigOption("mode", "Mode", nothing, "mode", "default",
        [AgentClientProtocol.ConfigOptionChoice("default", "Default", "Standard behavior, prompts for dangerous operations"),
         AgentClientProtocol.ConfigOptionChoice("acceptEdits", "Accept Edits", "Auto-accept file edit operations"),
         AgentClientProtocol.ConfigOptionChoice("bypassPermissions", "Bypass Permissions", "Bypass all permission checks"),
         AgentClientProtocol.ConfigOptionChoice("plan", "Plan Mode", "Planning mode, no actual tool execution")]),
    AgentClientProtocol.ConfigOption("effort", "Effort", nothing, "thought_level", "default",
        [AgentClientProtocol.ConfigOptionChoice(v, titlecase(v), nothing)
         for v in ("default", "low", "medium", "high", "xhigh", "max")]),
]

# The options to offer in the Defaults bar, header order (model first), using the
# agent-reported option where available, else the built-in fallback.
function defaults_options(reported)
    by_id = Dict{String,Any}(o.id => o for o in reported
                             if o isa AgentClientProtocol.ConfigOption)
    rows = AgentClientProtocol.ConfigOption[]
    haskey(by_id, "model") && push!(rows, by_id["model"])
    for fb in DEFAULTS_FALLBACK
        push!(rows, get(by_id, fb.id, fb))
    end
    return rows
end

# The agents with a row in the home "Session defaults": those whose sessions
# reported options, those with defaults set, and the default agent, so a fresh
# server can set its mode and effort before any chat ran.
function defaults_agents(state::ServerState, reported, defs)
    shown = union(keys(reported), keys(defs), (provider_name(default_provider()),))
    return [p for p in current_providers() if provider_name(p) in shown]
end

# One agent's row: its options, each showing its default.
function defaults_row(provider, reported, defs, pick::Observable)
    pills = [begin
        cur = get(defs, base.id, base.current_value)
        o = AgentClientProtocol.ConfigOption(base.id, base.name, base.description,
                                             base.category, String(cur), base.choices)
        config_pick_pill(o, pick; lc = o.category == "mode")
    end for base in defaults_options(reported)]
    return DOM.div(DOM.span(label(provider); class = "bt-defaults-agent"), pills;
                   class = "bt-header-meta bt-defaults-bar")
end

# `state` must be the SHARED state (default_session_config / last_config_options
# are shared, not bridged — see `Base.copy`), so a pick reaches every session +
# `effective_session_config`.
function session_defaults_bar(session::Bonito.Session, state::ServerState)
    # One pick channel per agent: a pick says which agent's default it sets.
    picks = Dict{String,Observable}()
    for p in current_providers()
        name = provider_name(p)
        pick = Observable(["", ""])
        on(session, pick) do sel
            (sel isa AbstractVector && length(sel) == 2 && !isempty(String(sel[1]))) || return
            cfg_id, value = String(sel[1]), String(sel[2])
            pick[] = ["", ""]                       # reset so the same pill can re-fire
            @lock state.lock let
                d = deepcopy(state.default_session_config[])
                get!(Dict{String,String}, d, name)[cfg_id] = value
                state.default_session_config[] = d  # shared → all home views + bring-ups
            end
            save_settings!(state)
        end
        picks[name] = pick
    end
    bar = map(session, state.last_config_options, state.default_session_config) do reported, defs
        DOM.div([defaults_row(p, get(reported, provider_name(p), Any[]),
                              get(defs, provider_name(p), Dict{String,String}()), picks[provider_name(p)])
                 for p in defaults_agents(state, reported, defs)];
                class = "bt-defaults-rows")
    end
    DOM.div(DOM.span("Session defaults"; class = "bt-defaults-label"), bar;
            class = "bt-defaults")
end

# Display policy: which meta items make it into the header line. We surface the
# three controllable claude options — model, permission mode, reasoning effort —
# as interactive pills. Their displayed values are now TRUSTWORTHY because we
# assert them at bring-up (`apply_session_config!`) instead of passively echoing
# claude's reported value (which is "default" on resume regardless of reality).
# Future meta kinds default to visible.
show_in_header(o::AgentClientProtocol.ConfigOption) = o.category in SELECTABLE_CONFIG
show_in_header(::Any) = true

# Lead with the model, then permission mode, then effort; other config kinds and
# non-config meta trail.
meta_order(x) = x isa AgentClientProtocol.ConfigOption ?
    (x.category == "model" ? 0 : x.category == "mode" ? 1 :
     x.category == "thought_level" ? 2 : 3) : 4

function header_meta_line(items, pick::Union{Observable,Nothing} = nothing;
                          lowercase_modes::Bool = false)
    shown = sort(filter(show_in_header, collect(Any, items)); by = meta_order)
    # Keep the `.bt-header-meta` element (and its `margin-left:auto`) even when
    # empty — e.g. while a provider switch has cleared `session_meta`. A bare,
    # class-less span here drops the auto-margin, so the whole control cluster
    # (provider/sync/restart) collapses leftward and snaps back when the new
    # model loads — a jarring header jump on every switch.
    isempty(shown) && return DOM.div(; class = "bt-header-meta")
    # Each pill is a bordered button (see `.bt-header-meta-pick`); spacing comes
    # from the flex `gap`, so no " · " text separators between them.
    DOM.div((header_pill(x, pick; lowercase_modes) for x in shown); class = "bt-header-meta")
end

# The chat header: status dot, editable title and worker path on the left; on
# the right the session group (context meter · model · permissions · effort ·
# provider), the Review button and the ⋯ menu with every other action.
# Long-running actions report through `header_status` (the muted line left of
# the controls) and outcomes through toasts — a button's label is never
# rewritten to carry a result.
# The DOM of a `ChatHeader`.
function chat_header(session::Bonito.Session, model::ChatModel)
    state = model.state
    # Whom this tab serves: what the menu offers is theirs to use.
    viewer = model.viewer
    project_id = model.project_id
    cwd = model.cwd
    # The folder shown to the user is the project's path ON THE WORKER — where the
    # agent and `bt_julia_eval` actually run, and the same path the projects scan
    # list shows (`ProjectInfo.worker_path`). `model.cwd` is the server-side mirror
    # under the state dir (`/…/state/working/<worker>-<name>`), which is
    # meaningless to the user. Fall back to `cwd` only when there's no project yet.
    project_now = isempty(project_id) ? nothing : get(state.projects[], project_id, nothing)
    worker_dir = (project_now === nothing || isempty(project_now.worker_path)) ?
        cwd : project_now.worker_path

    status_dot = map(model.session_alive) do alive
        DOM.span(""; class=alive ? "bt-dot bt-dot-online" : "bt-dot bt-dot-offline",
            title=alive ? "session live" : "session ended")
    end

    # ── Editable chat title ───────────────────────────────────────────────
    # An inline-editable input bound to the chat's one title observable
    # (`ProjectInfo.title`), so it cannot disagree with the homebar row or
    # with any other tab. A chat with no project entry (removed while open)
    # shows the folder name, read-only.
    title_node = if project_now === nothing
        DOM.div(DOM.span(basename(rstrip(cwd, '/')); title=worker_dir), class="bt-header-title")
    else
        chat_title_input(session, project_now;
            class   = "bt-header-title bt-header-title-edit",
            tooltip = "Chat title — click to edit · folder: $worker_dir")
    end

    # Project environment this chat's eval sessions run in (the Project.toml /
    # working dir). A muted monospace sub-line under the title row so each tab
    # makes its env unmistakable. Home-contracted for readability; full path on
    # hover.
    env_line = DOM.div(replace(worker_dir, homedir() => "~"); class="bt-header-env", title=worker_dir)

    # Session config (model / mode / effort …) as a plain-text second header
    # line; re-renders whenever the agent reports a change (bring-up,
    # config_option_update). The model pill is a native `<select>` and posts
    # `(configId, value)` into `config_pick` when the user chooses; the
    # handler below sends `session/set_config_option` and optimistically
    # patches `session_meta` so the new choice is reflected immediately
    # (the agent's follow-up `config_option_update` reconciles).
    # The model <select>'s JS posts `[configId, value]` as a JSON array, which
    # arrives over the wire as a `Vector{Any}`. A `Observable{Tuple{String,String}}`
    # REJECTS that ("Cannot convert Vector{Any} to Tuple{String,String}") and the
    # pick is dropped on the floor — the agent's model never changes, so the
    # session stays on whatever it defaulted to (e.g. a paid model that returns
    # empty turns). Hold the raw payload and normalize in the handler.
    config_pick = Observable{Any}(["", ""])
    # Always lower-case the permission-mode labels (claude reports them
    # title-cased — "Default", "Bypass Permissions"). Unconditional: the
    # provider-gated version didn't reliably detect Claude at render time, and
    # lower-case reads fine for any provider's mode option.
    meta_line = map(items -> header_meta_line(items, config_pick; lowercase_modes = true),
                    model.session_meta)
    # Context meter + running cost, straight off the wire's `usage_update`
    # (tokens in context / window size after every assistant message; the
    # cumulative session cost rides along since claude-agent-acp 0.44).
    # Empty until the first turn — CSS hides the empty pill.
    usage_node = DOM.span(map(usage_label, model.usage);
        class = map(usage_class, model.usage),
        title = "Context window usage · cumulative session cost")

    # ── Status line + the window's progress card ─────────────────────────────
    # ONE transient status for the header's own short actions (a provider
    # switch). It sits in the flexible left area of the row, so its width
    # changes are absorbed by the gap and never shove the controls.
    #
    # Anything the user has to ACT on goes to the window's progress card
    # instead: `problem` is a failure, so it stays there until dismissed and can
    # be selected and copied. Both are no-ops outside the unified shell, where
    # `plotpane` is `nothing`.
    header_status = Observable("")

    # A mode picked mid-turn on an agent that applies it only from its next
    # turn (Codex) says so until the turn ends: the running turn keeps the mode
    # it started with, guardian reviews included.
    next_turn_note = Ref("")
    on(session, config_pick) do pick
        (pick isa AbstractVector || pick isa Tuple) && length(pick) == 2 || return
        cfg_id, value = String(pick[1]), String(pick[2])
        isempty(cfg_id) && return
        apply_config_pick!(model, cfg_id, value) || return
        # Remember the pick on the thread so resume restores it (claude won't).
        persist_desired_config!(model, cfg_id, value)
        provider = shared(model).agent.provider
        if cfg_id == "mode" && model.busy_active[] && mode_waits_for_next_turn(provider)
            next_turn_note[] = "$(mode_choice_name(model, value)) applies from $(label(provider))'s next turn"
            safe_set!(header_status, next_turn_note[])
        end
    end
    on(session, model.busy_active) do busy
        busy && return
        header_status[] == next_turn_note[] && !isempty(next_turn_note[]) && safe_set!(header_status, "")
        next_turn_note[] = ""
    end
    pane = model.plotpane
    problem(msg::AbstractString, detail::AbstractString = "") =
        show_problem!(pane, msg, detail)

    # ── Session restart ──────────────────────────────────────────────────────
    # One Observable, two controls: the menu's Restart item, and the reconnect
    # chip that appears next to the title when the session has died (the ONE
    # failure the user must notice without opening anything). Plain `DOM.button`
    # + Observable click, one DOM element for the lifetime of the chat: a button
    # rebuilt inside a conditional `map(…)` sometimes left its click bound to an
    # orphaned element. Mid-restart the chip reads "Restarting…" in a working
    # state (not the red pulse), so it reads as busy rather than as a failure to
    # click again; the handler ignores clicks during a restart either way.
    restart_status = Observable("")
    reconnect_label = map(model.session_alive, restart_status) do alive, status
        status == "Restarting…" ? status : (alive ? "" : "Session ended · Reconnect")
    end
    reconnect_class = map(model.session_alive, restart_status) do alive, status
        if status == "Restarting…"
            "bt-header-reconnect bt-header-restart-busy"
        elseif alive
            "bt-header-reconnect bt-hidden"
        else
            "bt-header-reconnect bt-header-restart-dead"
        end
    end
    reconnect_title = map(model.session_alive, model.last_error) do alive, err
        alive && return "Restarting the agent process for this chat"
        isempty(err) ? "The agent session ended — click to reconnect" :
                       "The agent session ended: $err — click to reconnect"
    end
    reconnect_chip = DOM.button(reconnect_label;
        class   = reconnect_class,
        title   = reconnect_title,
        onclick = js"event => $(restart_status).notify('__click__')")

    on(session, restart_status) do s
        s == "__click__" || return
        # The dead chip stays clickable through the seconds-long bring-up, so a
        # quick second click (or an e2e poller that re-clicks until the dead
        # class clears) would otherwise bump the restart generation and trigger a
        # redundant second bring-up — which tears down the just-revived session
        # and drops the next prompt. Ignore a click while a restart is running.
        sh = shared(model)
        lock(() -> sh.restart_inflight[], sh.restart_lock) === nothing || return
        restart_status[] = "Restarting…"
        # A restart the user asked for ends what the chat was doing: neither a
        # worker crash's cut-off turn nor a note about a run it ended continues it.
        user_ended!(model)
        @async begin
            try
                restart_chat_session!(model)
            finally
                safe_set!(restart_status, "")
            end
        end
    end

    # ── Review ───────────────────────────────────────────────────────────────
    # The one action that stays outside the menu: the change-review tab
    # (review.jl), the project's git diff with a comment affordance on every
    # line. Needs the window's workspace, so it says so outside the unified shell.
    review_click = Observable("")
    on(session, review_click) do s
        s == "__click__" || return
        review_click[] = ""
        pane === nothing && (problem("Review needs the app window"); return)
        isempty(project_id) && (problem("This chat has no project to review"); return)
        try
            open_review!(pane, model)
        catch e
            @warn "opening the review tab failed" project_id exception = (e, catch_backtrace())
            problem("Could not open the review: " * first(split(sprint(showerror, e), '\n')))
        end
    end

    # ── The ⋯ menu ───────────────────────────────────────────────────────────
    # Every other one-shot action lives here, so the strip only shows what the
    # user reads all the time. Each item notifies `menu_pick` with its action
    # name.
    menu_pick = Observable("")
    # Picking an item closes whatever holds it: the Menu closes its popover by
    # itself, and on narrow panes this closes the expanded ⋯ panel the items
    # are laid out in.
    close_menu_js = """
        const header = event.currentTarget.closest('.bt-header');
        const more = header?.querySelector('.bt-header-more-check');
        if (more) { more.checked = false; header.classList.remove('bt-header-open'); }"""
    menu_item(text, action; class = "", title = "") = DOM.button(text;
        class = strip("bw-menu-item " * class),
        title = title,
        onclick = js"""event => {
            $(Bonito.JSString(close_menu_js))
            $(menu_pick).notify($(action));
        }""")

    # "Continue on <worker>": a NEW chat on another machine that picks up here,
    # with the project's files and the agent's own memory. This chat stays as it
    # is. One item per OTHER online worker, following the worker list; the group
    # disappears when there is nowhere else to go. See `continue_on!`.
    continue_pick = Observable("")
    continue_items = map(session, state.workers) do workers
        cur = isempty(project_id) ? nothing : get(state.projects[], project_id, nothing)
        cur === nothing && return DOM.div(; class = "bt-menu-group bt-hidden")
        others = sort([w for w in values(workers)
                       if isopen(w) && w.worker_id != cur.worker_id && visible(viewer, w)];
                      by = w -> w.name)
        isempty(others) && return DOM.div(; class = "bt-menu-group bt-hidden")
        DOM.div(
            DOM.div("Continue on"; class = "bw-menu-title"),
            (DOM.button(w.name;
                class = "bw-menu-item bt-menu-continue",
                title = "Open a new chat on $(w.name) that picks up here: the files and the agent's memory. This chat stays as it is.",
                onclick = js"""event => {
                    $(Bonito.JSString(close_menu_js))
                    $(continue_pick).notify($(w.worker_id));
                }""") for w in others),
            DOM.div(; class = "bw-menu-sep");
            class = "bt-menu-group")
    end
    continuing = Ref(false)
    on(session, continue_pick) do wid
        isempty(wid) && return
        continue_pick[] = ""
        isempty(project_id) && return
        p = get(state.projects[], project_id, nothing)
        p === nothing && return
        w = get(state.workers[], wid, nothing)
        # Not one this person may use: as if it did not exist.
        (w === nothing || !visible(viewer, w)) && (problem("There is no such worker"); return)
        isopen(w) || (problem("That worker is offline"); return)
        wid == p.worker_id && return
        # The new chat resumes the conversation as it is when this starts. Mid-turn
        # that would be half an answer: finish (or stop) the turn first.
        sh = shared(model)
        if lock(() -> sh.turn_in_flight[], sh.lock)
            problem("Wait for the current turn to finish, or stop it, before continuing on $(w.name)")
            return
        end
        if continuing[]
            problem("This chat is already being continued on another worker")
            return
        end
        continuing[] = true
        job = BonitoMCP.BonitoProgress.progress(ChatProgress(state, project_id), "Continuing on $(w.name)"; unit="files")
        report = sync_job_progress(job)
        Base.errormonitor(@async try
            new_p = continue_on!(state, p, wid; progress=report)
            BonitoMCP.BonitoProgress.update!(job, job.snapshot["completed"]; label="New chat on $(w.name)")
            report(:completed, (msg=new_p.resume_session_id === nothing ?
                "New chat on $(w.name). The agent starts fresh there; this chat stays as it is." :
                "New chat on $(w.name), with the agent's memory. This chat stays as it is.",))
            pane === nothing || (pane.navigate[] = new_p.id)
        catch e
            bt = catch_backtrace()
            @warn "continue on worker failed" project = p.name target = w.name exception = (e, bt)
            if e isa InterruptException
                BonitoMCP.BonitoProgress.cancel!(job)
            else
                BonitoMCP.BonitoProgress.fail!(job, error_detail(e, bt))
            end
        finally
            continuing[] = false
        end)
    end

    # Fork: a new chat here with this chat's history and an empty context
    # (`fork_chat!`), opened when its copy is done. Works mid-turn as well.
    forking = Ref(false)
    function fork_this_chat()
        project_now === nothing && return
        lock(() -> isempty(model.msgs_store), model.lock) &&
            (problem("Nothing to fork yet: this chat is empty"); return)
        forking[] && return
        forking[] = true
        safe_set!(header_status, "Forking the chat…")
        Base.errormonitor(@async try
            fork = fork_chat!(state, project_now)
            pane.navigate[] = fork.id
        catch e
            @warn "forking the chat failed" project_id exception = (e, catch_backtrace())
            problem("Could not fork the chat: " * first(split(sprint(showerror, e), '\n')))
        finally
            forking[] = false
            safe_set!(header_status, "")
        end)
        return
    end

    # Compact: fires Claude's `/compact` as a turn — the agent summarizes the
    # conversation so far (freeing up context) and replies with a summary
    # boundary, rendered as a centered separator (`SummaryMsg`). Rides the normal
    # send path, so a turn in flight just queues it.
    # Debug BonitoAgents: same destination as the dashboard's button, one click
    # from wherever the user noticed the problem. Runs on THIS chat's worker,
    # which provides the checkout (see `ensure_debug_project!`); needs the window.
    delete_prompt = delete_chat_prompt(session, state; progress = pane === nothing ? nothing : pane.progress)
    rules_dialog = rules_prompt(session, viewer)
    on(session, menu_pick) do action
        isempty(action) && return
        menu_pick[] = ""
        if action == "compact"
            isempty(project_id) && return
            model.session_alive[] || (problem("No live session to compact"); return)
            try
                send_message!(model, UserMsg("/compact"))
            catch e
                @warn "compact failed" exception = (e, catch_backtrace())
                problem("Compact failed: " * first(split(sprint(showerror, e), '\n')))
            end
        elseif action == "fork"
            fork_this_chat()
        elseif action == "restart"
            restart_status[] = "__click__"
        elseif action == "sync"
            isempty(project_id) && return
            sh = shared(model)
            if lock(() -> sh.turn_in_flight[], sh.lock)
                problem("Wait for the current turn to finish, or stop it, before syncing")
                return
            end
            safe_set!(header_status, "Syncing with outside work…")
            Base.errormonitor(@async try
                r = sync_outside_work!(model)
                safe_set!(header_status, "")
                # What was added shows in the chat, after a note saying so.
                r.mode == :noop && show_toast!(pane, "Nothing new outside BonitoAgents")
                r.mode == :diverged && problem("Nothing was added: this chat's newest messages are not in the " *
                                               "agent's session, so there is no place to add its messages after")
            catch e
                safe_set!(header_status, "")
                @warn "sync with outside work failed" project_id exception = (e, catch_backtrace())
                problem("Sync failed: " * first(split(sprint(showerror, e), '\n')))
            end)
        elseif action == "delete"
            delete_prompt.ask[] = project_id
        elseif action == "rules"
            isempty(project_id) || (rules_dialog.ask[] = project_id)
        elseif action == "debug"
            pane === nothing && return
            safe_set!(header_status, "Preparing the BonitoAgents checkout…")
            Base.errormonitor(@async try
                p = ensure_debug_project!(state; worker_id = project_now === nothing ? "" :
                                                            project_now.worker_id)
                ensure_project_session!(state, p)
                safe_set!(header_status, "")
                pane.navigate[] = p.id
            catch e
                @warn "opening the debug chat failed" exception = (e, catch_backtrace())
                safe_set!(header_status, "")
                # All things the user can act on (no worker connected, the
                # checkout could not be set up), so say which.
                problem("Debug chat failed: " * first(split(sprint(showerror, e), '\n')))
            end)
        end
    end

    # ── Dev mode (dangerous) ───────────────────────────────────────────────
    # Grants THIS chat the `bt_dev_*` introspection tools without moving it onto
    # the BonitoAgents checkout: the "my Create button timed out, what does the
    # server log say" case, answered in the chat where it happened rather than by
    # opening a second one.
    #
    # Gated behind a JS `confirm()` for the same reason as the worker card's
    # remove ✕ — the call must never fire without an explicit OK. It earns that
    # because `bt_dev_control` is NOT scoped to the calling chat: the agent here
    # can inspect, restart or close any chat on this server, and move
    # chats between machines.
    #
    # The server revokes access immediately. Restarting also refreshes tool
    # discovery by respawning MCP with the new environment (`set_dev_mode!`).
    # A chat with no project
    # has nowhere to persist the flag, so it gets no item. While ON, the menu
    # trigger itself turns red: that this chat's agent can drive the whole
    # server should be legible at a glance, not something you discover by opening
    # the menu.
    # ── Per-chat capability switches (the ⋯ menu) ────────────────────────────
    # Dev mode, Remote julia and Chat messaging share one capability widget:
    # granted to this chat's agent, off by default and flipped rarely.
    # ONE implementation, because the first two shipped broken in
    # DIFFERENT ways while they were two hand-rolled copies, and neither failure
    # was visible from the UI.
    #
    # Four rules, each of which is a bug that actually happened:
    #
    #  1. ONE DOM node, built once. A button rebuilt inside a `map(…)` loses its
    #     click to an orphaned element (the restart button above carries the
    #     same warning) — that is how the remote-julia switch came to do nothing
    #     in EITHER direction while the header cheerfully read "on".
    #  2. The state is carried by the CLASS, never by a text Observable, and CSS
    #     renders ": on" / ": off" / ": …" from it. A label you cannot read is a
    #     switch you cannot trust; a text update aimed at a pane that has since
    #     been pruned throws in the browser, where a class update does not.
    #  3. The click sends "toggle" and nothing else. No direction is captured at
    #     render time or read back out of the DOM, so nothing can be stale when
    #     it lands: the server flips whatever the record says at that moment.
    #  4. While a flip is in flight the item says so and further clicks are
    #     DROPPED, so an impatient double-click on a slow one (dev mode restarts
    #     the session) cannot queue two opposite flips.
    function capability_item(name, reads, apply!; hook::String, danger = false,
                             confirm_text = "", title = "")
        # `is_on` exists even with no project (the menu trigger's colour reads
        # it), so the caller never has to special-case a missing switch.
        is_on = map(session, state.projects) do projects
            q = isempty(project_id) ? nothing : get(projects, project_id, nothing)
            return q !== nothing && reads(q)
        end
        isempty(project_id) && return (item = nothing, is_on = is_on)
        pending = Observable(false)
        cls = map(session, is_on, pending) do on, busy
            # `hook` is the stable selector the e2e suite queries by; the
            # `bt-cap-*` classes carry the STATE. Keeping them separate means a
            # restyle cannot silently break a test's handle on the control.
            "bw-menu-item bt-cap-item $(hook)" *
                (danger ? " bw-menu-danger" : "") *
                (on ? " bt-cap-on" : "") * (busy ? " bt-cap-busy" : "")
        end
        trigger = Observable("")
        # The confirm (dev mode only) needs a direction, and reads it from the
        # item's own class. Worst case on a stale class is a confirm shown while
        # turning OFF, which is harmless — the grant itself never depends on it.
        gate = isempty(confirm_text) ? "" :
            "if (!el.classList.contains('bt-cap-on') && !confirm($(repr(confirm_text)))) return;"
        item = DOM.button(name;
            class = cls, title = title,
            onclick = js"""event => {
                const el = event.currentTarget;
                $(Bonito.JSString(close_menu_js))
                if (el.classList.contains('bt-cap-busy')) return;
                $(Bonito.JSString(gate))
                $(trigger).notify('toggle');
            }""")
        on(session, trigger) do v
            isempty(v) && return
            trigger[] = ""
            pending[] && return                       # a flip is already running
            q = get(state.projects[], project_id, nothing)
            q === nothing && return
            want = !reads(q)                          # decided HERE, against the record
            pending[] = true
            Base.errormonitor(@async try
                apply!(want)
            catch e
                @warn "capability toggle failed" name project_id want exception = (e, catch_backtrace())
                problem("$(name) could not be turned " * (want ? "on" : "off"),
                        error_detail(e, catch_backtrace()))
            finally
                safe_set!(pending, false)
            end)
        end
        return (item = item, is_on = is_on)
    end

    remote = capability_item("Remote julia", q -> q.remote_eval,
        want -> set_remote_eval!(state, project_id, want);
        hook = "bt-header-remote",
        title = "Let this chat's agent run Julia and copy folders on OTHER " *
                "workers (bt_julia_eval with worker=…, bt_sync_folder). Off by " *
                "default; the server enforces it, and switching it off stops " *
                "the evals running there.")
    remote_item = remote.item

    messaging = capability_item("Chat messaging", q -> q.chat_messaging,
        want -> set_chat_messaging!(viewer, project_id, want);
        hook = "bt-header-messaging",
        title = "Allow this agent to send and receive messages with your other opted-in chats. " *
                "Both chats must enable it. Off by default; disabling pauses messages not yet handed over. " *
                "Takes effect immediately without restarting the agent.")
    messaging_item = messaging.item

    history_item = capability_item("Search other chats", q -> q.history_search,
        want -> set_history_switch!(viewer, project_id, :history_search, want);
        hook = "bt-header-history",
        title = "Let this agent search and read your other chats' history with bt_history " *
                "(its own it can always read). Off by default; chats marked private stay hidden. " *
                "Takes effect immediately.").item
    private_item = capability_item("Private history", q -> q.history_private,
        want -> set_history_switch!(viewer, project_id, :history_private, want);
        hook = "bt-header-private",
        title = "Hide this chat from your other chats' history search, whatever their " *
                "switch says. Takes effect immediately.").item

    dev = capability_item("Dev mode", q -> q.dev_mode,
        function (want)
            safe_set!(header_status, want ? "Enabling dev mode…" : "Disabling dev mode…")
            set_dev_mode!(state, project_id, want)
            # The restart IS the switch as far as the agent is concerned: its
            # new MCP process asks for the tools at its handshake
            # (`chat_session`).
            user_ended!(model)
            restart_chat_session!(model)
            safe_set!(header_status, "")
        end;
        hook = "bt-header-devmode",
        danger = true,
        confirm_text = "Enable dev mode for this chat?\n\nIts agent gets tools that " *
                       "read AND DRIVE this server: it can inspect, restart " *
                       "or close ANY chat here, and move chats between machines.\n\n" *
                       "This restarts the chat session.",
        title = "Dangerous: give this chat's agent live introspection into " *
                "the server it runs on, and the ability to drive it. " *
                "Restarts the session.")
    devmode_item = dev.item
    devmode_on   = dev.is_on
    # Both reach past this chat (other workers; the whole server): admins only.
    is_admin(viewer) || (remote_item = DOM.div(); devmode_item = DOM.div())

    menu_trigger_class = map(session, devmode_on) do on
        on ? "bw-btn-secondary bw-btn-sm bt-menu-trigger-danger" : "bw-btn-secondary bw-btn-sm"
    end
    # In the ⋯ menu with every other one-shot action, not as a lone button in
    # the strip. The strip is for what the user READS continuously (the context
    # meter) and for the pickers that describe the session; a verb parked next
    # to them reads as a sixth setting.
    review_item = DOM.button("Review changes";
        class   = "bw-menu-item bt-header-review",
        title   = "Review this project's uncommitted changes or a branch — ask about or comment on any line",
        onclick = js"""event => {
            $(Bonito.JSString(close_menu_js))
            $(review_click).notify('__click__');
        }""")

    # Export the chat as a clean, self-contained Markdown file: a native download
    # link to the `/export/<pid>` route, built on demand from this live ChatModel
    # (`export_chat_markdown`). In the ⋯ menu with the other one-shot actions.
    # Hidden for legacy chats without a project id (nothing to key the route on).
    export_item = isempty(project_id) ? nothing :
        DOM.a("Export as Markdown";
            href     = "/export/$(project_id)",
            download = export_filename(model),
            class    = "bw-menu-item bt-header-export",
            title    = "Download this chat as a Markdown file (full tool bodies, files by path)",
            onclick  = js"""event => {
                $(Bonito.JSString(close_menu_js))
            }""")

    delete_item = (project_now === nothing || app_of(state, project_now) !== nothing) ? nothing :
        menu_item("Delete chat", "delete"; class = "bw-menu-danger bt-header-delete",
            title = "Delete this chat for good")
    fork_item = (delete_item === nothing || pane === nothing) ? nothing :
        menu_item("Fork chat", "fork"; class = "bt-header-fork",
            title = "Open a new chat in this folder with a copy of this chat's history, whose agent " *
                    "starts with an empty context. This chat stays as it is.")

    menu = Menu(
        [
            review_item,
            export_item,
            DOM.div(; class = "bw-menu-sep"),
            continue_items,
            fork_item,
            menu_item("Compact", "compact";
                title = "Summarize the conversation so far to free up context (/compact)"),
            menu_item("Restart session", "restart"; class = "bt-header-restart",
                title = "Stop and respawn the agent process for this chat"),
            menu_item("Sync with outside work", "sync"; class = "bt-header-sync",
                title = "Add what was done on this session outside BonitoAgents (in the agent's " *
                        "own app, on another server). Restarts the session; adds messages, never removes any."),
            menu_item("Rules", "rules"; class = "bt-header-rules",
                title = "The rules this chat's agent follows: this folder's, yours, the project's own"),
            pane === nothing ? nothing : DOM.div(; class = "bw-menu-sep"),
            pane === nothing ? nothing :
                menu_item("Debug BonitoAgents", "debug"; class = "bt-header-debug",
                    title = "Open a chat on BonitoAgents' own source on this worker, with live " *
                            "introspection into the server running this window"),
            remote_item,
            messaging_item,
            history_item,
            private_item,
            devmode_item,
            delete_item === nothing ? nothing : DOM.div(; class = "bw-menu-sep"),
            delete_item,
        ];
        title = "More actions", class = "bt-header-menu", trigger_class = menu_trigger_class)

    # (The Yolo toggle lives in the composer — see `chat_composer` — not in
    # the header: it repurposes the message input as the reminders editor, so
    # the control sits next to what it changes.)

    # ── Provider switcher ──────────────────────────────────────────────────
    # Switch between Claude Code, MiMo Code, OpenCode, Kimi Code and Codex per
    # chat; changing it restarts the session with the new backend. Wiring follows
    # the restart button above: the DOM event notifies a plain Observable, Julia
    # reacts via `on(session, …)` (a DOM node itself is not observable —
    # `on(session, ::Node)` has no method).
    #
    # The same `dropdown_pill` as the config pills, so the whole session group is
    # one widget repeated — and no native `<select>`, whose OPEN list the OS
    # draws and no stylesheet can reach. It also drops the old select's hazard:
    # a reactive `value=` binding does not work there (it sticks on the first
    # option, so the header lied about the backend), which forced a rebuild on
    # every `model.provider` change; this rebuilds for display only.
    # `msearchSelect` posts `[configId, value]` (its one wire shape, shared with
    # the config pills), which arrives as a `Vector{Any}` — an `Observable{String}`
    # would REFUSE that and drop the pick silently, so hold the raw payload and
    # unpack in the handler. Same reasoning as `config_pick` above.
    provider_choice = Observable{Any}(["", ""])
    # Each entry is a provider singleton (a `BinAgent` descriptor): the stable
    # `provider_name` ("ClaudeCode", …) is the value, `label` the text. The set
    # offered is `current_providers()` — the mock appears only when its env is set.
    # Label of the provider a switch is bringing up, "" when idle. The pill
    # ITSELF carries the in-flight state ("switching to OpenCode…", spinner,
    # not clickable): the feedback sits on the control that was used, not in
    # a muted status line at the far end of the header.
    switching = Observable("")
    provider_select = map(session, model.provider, switching) do cur, sw
        items = [(label = label(p), value = provider_name(p),
                  title = "Switch this chat to " * label(p), current = p === cur)
                 for p in current_providers()]
        busy = !isempty(sw)
        dropdown_pill("agent", busy ? "switching to $(sw)…" : label(cur), items,
            v -> js"""event => { const t = event.currentTarget;
                    $(ChatLib).then(lib => lib.msearchSelect(t, $(provider_choice), 'provider', $(v))); }""";
            tooltip = busy ? "Bringing up $(sw)…" : "Switch AI agent backend",
            extra_class = "bt-header-provider-pick" * (busy ? " bt-msearch-busy" : ""))
    end
    on(session, provider_choice) do pick
        (pick isa AbstractVector || pick isa Tuple) && length(pick) == 2 || return
        val = String(pick[2])
        isempty(val) && return
        # Resolve the wire name back to the provider singleton (default Claude).
        new_provider = try
            find_provider(val)
        catch e
            e isa InterruptException && rethrow()
            find_provider("ClaudeCode")
        end
        current = model.provider[]
        new_provider === current && return
        switching[] = label(new_provider)
        @async begin
            try
                failure = switch_provider!(model, new_provider)
                safe_set!(switching, "")
                failure === nothing ||
                    problem("Switching to $(label(new_provider)) failed",
                            provider_startup_detail(model, new_provider, failure))
            catch e
                bt = catch_backtrace()
                @warn "provider switch failed" exception=(e, bt)
                safe_set!(switching, "")
                problem("Switching to $(label(new_provider)) failed", error_detail(e, bt))
            end
        end
    end

    # ── Narrow-pane collapse toggle ──────────────────────────────────────────
    # Pure-CSS checkbox pattern (label wraps its own input — no id/for pair, so
    # several chat panes never collide). Invisible on wide panes; a container
    # query in styles.jl reveals it when the PANE (not the viewport — panes
    # can be narrow on a wide desktop) drops under the collapse breakpoint and
    # hides the action cluster, lens bar and env line. ONE toggle brings them
    # all back as a full-width panel right below itself. The glyph swaps to ✕
    # on :checked so the open toggle reads as the close button of the panel it
    # sits on top of.
    more_toggle = DOM.label(
        DOM.input(; type = "checkbox", class = "bt-header-more-check",
            onchange = js"""e => e.target.closest('.bt-header')?.classList.toggle('bt-header-open', e.target.checked)"""),
        DOM.span("⋯"; class = "bt-toggle-closed"),
        DOM.span("✕"; class = "bt-toggle-open");
        class = "bt-header-collapse-toggle bt-header-more-toggle",
        title = "Search & session controls")

    # No back arrow — the unified app's sidebar Home icon is the way home.
    # One control row: title (+ the reconnect chip when the session died), the
    # transient status, then the right-anchored actions — the session group
    # (context meter · model · permissions · effort · provider, one segmented
    # control), Review, and the ⋯ menu. Then the always-on lens search bar.
    DOM.div(
        DOM.div(
            status_dot,
            title_node,
            # On the TITLE row, not a row of its own: a full-width line holding
            # one short path wasted a third of the header's height on nothing.
            # It shares the flexible left area with the title and ellipsizes.
            env_line,
            reconnect_chip,
            # Sits LEFT of the actions, in the flexible area: its width changes
            # are absorbed by the gap, so the controls never reflow.
            DOM.span(header_status; class="bt-header-status"),
            more_toggle,
            DOM.div(
                DOM.div(usage_node, meta_line, provider_select;
                        class = "bt-header-session"),
                menu;
                class="bt-header-actions"),
            class="bt-header-row"),
        # Lens search bar — always visible. JS (`setupLens`) builds the input
        # + autocomplete + saved-lens chips inside it and wires it to `comm`.
        DOM.div(class="bt-lens-bar"), delete_prompt.modal, rules_dialog.modal;
        class="bt-header")
end

# ── Provider switching ────────────────────────────────────────────────────────

# Keep the worker's concrete startup error and add the setup commands needed for
# providers whose runtime is not installed by BonitoAgents itself. Provider
# processes run on the project's worker, which may be a different machine from
# the web server; naming it here prevents users from installing the adapter on
# the wrong host.
function provider_startup_detail(model::ChatModel, provider::BinAgent,
                                 failure::AbstractString)
    provider isa CodexAgent || return String(failure)
    agent = shared(model).agent::WorkerAgent
    worker = get(model.state.workers[], agent.worker_id, nothing)
    worker_name = worker === nothing ? agent.worker_id : worker.name
    if occursin("failed to spawn agent", failure) && occursin("permission denied", lowercase(failure))
        return """$(failure)

Worker "$(worker_name)" is connected, but the operating system refused to execute the agent launcher. Check its file permissions; updated managed adapter sync repairs missing executable permissions. This failure happens before Codex authentication."""
    end
    return """$(failure)

Codex setup for worker "$(worker_name)" (run as the same user that runs btworker):
  npm install -g @agentclientprotocol/codex-acp
  npm install -g @openai/codex
  codex login
  command -v codex-acp && codex-acp --version

Instead of `codex login`, set CODEX_API_KEY or OPENAI_API_KEY in the worker's environment and restart the worker."""
end

"""
    switch_provider!(model::ChatModel, new_provider::BinAgent) -> Union{Nothing,String}

Switch the agent backend for a chat. The switch is transactional: it starts a
fresh session under `new_provider` and persists the choice only after that
session is live. If startup fails, it restores the previous provider and its
resumable session id; a previously live chat is brought back up on that
provider. Returns the failed startup's concrete error text, or `nothing` on
success.
"""
function switch_provider!(model::ChatModel, new_provider::BinAgent)
    s = shared(model)
    agent = s.agent::WorkerAgent
    previous_provider = s.provider[]
    previous_resume = agent.resume_session_id
    was_alive = s.session_alive[]
    project = get(model.state.projects[], model.project_id, nothing)
    previous_project_provider = project === nothing ? nothing : project.provider
    previous_project_resume = project === nothing ? nothing : project.resume_session_id

    s.provider[] = new_provider
    # Drop the previous provider's session config (model/mode pills) right away:
    # otherwise the header keeps showing e.g. Claude's model list while we bring
    # up MiMo, which reads as "switched, but the model picker is still Claude's".
    # `start_chat_client!` repopulates it from the new session's config.
    s.session_meta[] = Any[]
    s.available_commands[] = AgentClientProtocol.CommandInfo[]
    chat_emit(s, commands_event(s.available_commands[]))
    # The context meter too: those numbers were the OLD provider's session (a
    # codex window of 258.4k kept showing under "Opus (1M context)"). The new
    # session reports its own on its first turn; until then, or for an agent
    # that never sends usage, the meter stays hidden rather than stale.
    s.usage[] = nothing

    # Every chat's agent is a `WorkerAgent`: keep the worker wiring, change only
    # WHICH provider it spawns. A switch must start a FRESH session:
    # `resume_session_id` is the OLD provider's session id (e.g. a
    # claude-agent-acp UUID). Asking MiMo to `session/load` a session it never
    # created errors ("Internal error") and the restart fails — leaving the chat
    # dead with no model picker. Clearing it routes start! through `session/new`;
    # the new agent is told where to read the chat's history (see
    # `arm_history_replay!` in start_chat_client!).
    agent.provider = new_provider
    agent.resume_session_id = nothing
    # The project's persisted id belongs to the previous provider too. Clear it
    # in memory before bring-up: `record_bound_session!` replaces it when the
    # new provider supports session/load; providers that do not must persist no
    # id rather than reopening with (say) Claude's UUID next time.
    project === nothing || (project.resume_session_id = nothing)

    # Another agent now: whatever a worker crash cut off stays cut off, and
    # what the old session ran is not reported to the new one unasked.
    user_ended!(model)
    restart_chat_session!(model)
    if s.session_alive[]
        # Commit only after the worker spawned the provider and ACP completed
        # initialize + session/new. A missing binary must not poison future
        # reconnects by persisting an agent that never ran.
        record_project_provider!(model, new_provider)
        return nothing
    end

    failure = isempty(s.last_error[]) ?
        "$(label(new_provider)) did not establish an ACP session" : s.last_error[]

    # Roll back the in-memory selection and the provider-specific session id.
    # If this chat was alive before the switch, reconnect the old provider now
    # instead of leaving the user with a dead chat and a Reconnect button that
    # only retries the backend that just failed.
    agent.provider = previous_provider
    agent.resume_session_id = previous_resume
    if project !== nothing
        # Restore and persist the pair together. The target can get far enough
        # to bind a session id before a later startup step fails; in that case
        # `record_bound_session!` has already written it, so an in-memory-only
        # rollback would leave the next reopen with mismatched provider/id data.
        project.provider = previous_project_provider
        project.resume_session_id = previous_project_resume
        try
            @lock model.state.lock begin; save_projects!(model.state); end
        catch e
            @warn "switch_provider!: could not persist rollback" exception = e
        end
        notify_projects!(model.state)
    end
    s.provider[] = previous_provider
    if was_alive
        restart_chat_session!(model)
        if !s.session_alive[]
            restore_error = isempty(s.last_error[]) ?
                "the previous provider also did not establish a session" : s.last_error[]
            failure *= "\n\nRestoring $(label(previous_provider)) also failed: $restore_error"
        end
    end
    return failure
end

# Persist which agent a project's thread now belongs to. Same shape as
# `record_bound_session!`: no-op without a project, write + save + notify only
# on a real change, so a re-select of the current agent doesn't churn the file.
function record_project_provider!(model::ChatModel, provider::BinAgent)
    pid = model.project_id
    isempty(pid) && return nothing
    haskey(model.state.projects[], pid) || return nothing
    p = model.state.projects[][pid]
    name = provider_name(provider)
    p.provider == name && return nothing
    p.provider = name
    # A failed write must not fail the switch — the agent has already changed in
    # memory and the chat is live; only the record across restarts is lost.
    try
        @lock model.state.lock begin; save_projects!(model.state); end
    catch e
        @warn "record_project_provider!: persist failed" exception = e
    end
    notify_projects!(model.state)
    return nothing
end

# Icons live as standalone SVG files under assets/icons/ and ship as
# Bonito.Asset (hashed URL, served by the same machinery as bonitoagents.js).
# Colors are baked into the SVGs since <img> doesn't inherit currentColor.
send_icon()   = bonito_asset("icons", "send.svg")
stop_icon()   = bonito_asset("icons", "stop.svg")
check_icon()  = bonito_asset("icons", "check.svg")
attach_icon() = bonito_asset("icons", "attach.svg")
icon_img(asset, alt) = DOM.img(src=asset, alt=alt, draggable="false",
    style=Styles("pointer-events" => "none",
        "user-select" => "none"))

# The DOM of a `ChatComposer`.
function chat_composer(session::Session, model::ChatModel)
    # The input widgets are JS-owned: `BonitoChat` (assets/bonitoagents.js →
    # `setupInputs`) attaches capture-phase click + Enter listeners, reads
    # the textarea on submit, posts a `{type: 'send', text, attachments}`
    # event over `comm`, and clears the textarea locally. The stop button
    # posts `{type: 'cancel'}`. On the Julia side, those land as
    # `SendCommand` / `CancelCommand` in `chat_dispatch!` — there's no
    # Observable round-trip for the textarea value or for clearing it, which
    # removes a whole class of echo-bug ("server-echoed stale value
    # overwrites user keystroke").
    #
    # Yolo mode REPURPOSES the composer: while `yolo` is on, the textarea is
    # the reminders editor (red-ish accent, prefilled with the current
    # reminders) and the send button is a lock-in button. The SAME wire event
    # carries the lock-in — `handle_command!(…, ::SendCommand)` writes
    # `yolo_reminders` instead of sending while yolo is armed — so no new
    # command is needed and no user message can slip through server-side.
    # Mode styling/labels bind reactively to the per-session bridged
    # `model.yolo` (the header-button idiom); the prefill/draft swap is the
    # small inline script below.
    text_input = DOM.textarea(
        model.yolo[] ? model.yolo_reminders[] : "";
        placeholder = map(y -> y ? YOLO_INPUT_PLACEHOLDER : "Message…", model.yolo),
        title = "Write a message",
        enterkeyhint = "enter",
        class = map(y -> y ? "bt-text-input bt-text-input-yolo" : "bt-text-input",
                    model.yolo),
        rows = 1)
    # Yolo toggle in the composer controls. Reads the per-session bridged child
    # (`model.yolo`) for label/class; WRITES through the shared source of
    # truth (`shared(model).yolo[]`) so every tab flips.
    yolo_click = Observable("")
    yolo_bar = DOM.button(map(y -> y ? "Yolo ●" : "Yolo", model.yolo);
        type = "button",
        class = map(y -> y ? "bt-yolo-bar bt-yolo-bar-on" : "bt-yolo-bar", model.yolo),
        title = "Autonomous mode: auto-continue after each turn until the agent says it's done",
        onclick = js"event => $(yolo_click).notify('__click__')")
    on(session, yolo_click) do s
        s == "__click__" || return
        yolo_click[] = ""
        shared(model).yolo[] = !shared(model).yolo[]
    end
    # Send and Stop are SEPARATE, both always present: the user can submit a
    # message at any time — even mid-turn — and it queues (see `send_message!`'s
    # `queued` bubble). A single toggling button would hide Send during a turn
    # and break that type-ahead/queue flow, so we deliberately keep two.
    # While Yolo is armed, Send is the LOCK-IN button (check glyph, amber) —
    # the base `bt-send-btn` class stays so the JS delegated click handler
    # keeps matching.
    send_btn = DOM.button(
        map(y -> y ? icon_img(check_icon(), "Lock in") : icon_img(send_icon(), "Send"),
            model.yolo);
        type = "button",
        class = map(y -> y ? "bt-send-btn bt-send-btn-yolo" : "bt-send-btn", model.yolo),
        title = map(y -> y ? "Lock in reminders" : "Send", model.yolo))
    stop_btn = DOM.button(icon_img(stop_icon(), "Stop"); type="button",
        class="bt-stop-btn", title="Stop generation and pause queued messages")
    cancel_status = DOM.div(
        DOM.span("Stopping the agent…"),
        DOM.button("Force stop"; type="button",
            class="bw-btn bw-btn-danger bw-btn-sm bt-force-stop-btn",
            title="End an unresponsive agent connection. Your next message reconnects.");
        class="bt-cancel-status", role="status", var"aria-live"="polite", hidden=true)
    # Attaching had exactly two ways in: paste and drag-drop. Neither exists on
    # a phone, so the feature was desktop-only by accident. A file input is the
    # affordance a mobile browser turns into its camera/gallery/files sheet.
    # Any file: an image the agent can see goes inline, anything else (a PDF, a
    # video, an image type not stored inline) is uploaded and copied to the
    # worker for the agent to open (`attachAdd` in bonitoagents.js). No
    # `accept`: it is what would narrow the sheet to the gallery.
    #
    # The input is hidden and driven by the button, because a raw file input
    # can't be styled to match and reads as a form control in a chat composer.
    attach_input = DOM.input(; type = "file", multiple = true,
                               class = "bt-attach-input", tabindex = "-1",
                               ariaHidden = "true")
    attach_btn = DOM.button(icon_img(attach_icon(), "Attach"); type = "button",
        class = "bt-attach-btn", title = "Attach files")
    # Prefill/draft swap for Yolo mode. Runs as an inline script child (the
    # ES6Module/init-script idiom): `$(text_input)` is a direct node ref, the
    # interpolated observables are live proxies. Toggle ON stashes the user's
    # in-progress draft on the node and shows the current reminders (the
    # composer IS the reminders editor while armed); toggle OFF restores the
    # draft. While armed the composer mirrors the shared reminders: `submit`
    # clears the field optimistically, and the server's reminders write echoes
    # the locked text back (which also syncs concurrent tabs).
    yolo_mode_js = js"""
        (() => {
            const input = $(text_input);
            const yolo = $(model.yolo);
            const reminders = $(model.yolo_reminders);
            const resize = () => {
                input.dispatchEvent(new Event('bt-composer-resize'));
            };
            yolo.on(on => {
                if (on) {
                    input.dataset.btDraft = input.value;
                    input.value = reminders.value;
                } else {
                    input.value = input.dataset.btDraft ?? '';
                    delete input.dataset.btDraft;
                }
                resize();
            });
            reminders.on(text => {
                if (yolo.value) { input.value = text; resize(); }
            });
        })();
    """
    # What a message typed during a turn does. "next" by default: it reaches the
    # agent between its steps, without stopping it (an agent that cannot take
    # it waits for the turn, and says so). The labels are the same length, so
    # the button keeps its size; the hint says what each one means.
    send_mode = DOM.div(
        DOM.button(DOM.span("Queue in between"; class="bt-send-mode-label"); type="button",
            class="bw-btn bw-btn-ghost bt-send-mode-trigger",
            title="Queue in between: after the agent's current step",
            var"aria-label"="Queue in between: after the agent's current step",
            var"aria-haspopup"="menu", var"aria-expanded"="false"),
        DOM.div(
            [DOM.button(DOM.span(label; class="bt-send-mode-name"), DOM.span(hint; class="bt-send-mode-hint");
                type="button", role="menuitemradio",
                class="bw-btn bw-btn-ghost bt-send-mode-option", title="$label: $hint",
                var"data-send-mode"=mode, var"aria-checked"=mode == "next" ? "true" : "false")
             for (mode, label, hint) in (("next", "Queue in between", "after the agent's current step"),
                                         ("done", "Queue when done", "after the agent's whole turn"))];
            class="bt-send-mode-menu", role="menu", hidden=true),
        class="bt-send-mode")
    DOM.div(
        DOM.div(; class="bt-message-queue", role="region", var"aria-label"="Pending messages"),
        DOM.div(; class="bt-queue-delivery", role="status", var"aria-live"="polite"),
        cancel_status,
        DOM.div(
            attach_btn, attach_input,
            text_input,
            DOM.div(
                yolo_bar,
                DOM.div(send_mode, stop_btn, send_btn; class="bt-input-btn-row"),
                class="bt-input-controls"),
            class="bt-input-row"),
        yolo_mode_js;
        class="bt-input-area")
end

# ── Image attachments ─────────────────────────────────────────────────────
# The JS input area collects pasted / dropped images locally and ships them
# as a base64 + mime payload in the "send" comm event. This helper saves
# each one to `<cwd>/.bt-attachments/<ts>-<short>.<ext>` so:
#   1. The bubble's UserMsg text carries a `[attached: …]` reference that
#      survives a history replay (claude can `Read` the file on resume).
#   2. The worker mirror has the same file when send_file_to_worker! lands.
#   3. The multimodal blocks let claude see the image *right now* without
#      doing an extra Read tool call.
const ATTACHMENT_DIR_NAME = ".bt-attachments"

# Map mime types to the canonical file extension we save under. Anything
# not in this table is rejected (caller raises) — silently saving foreign
# blobs as `.bin` would surprise users on replay.
const ATTACHMENT_EXTENSIONS = Dict(
    "image/png" => "png",
    "image/jpeg" => "jpg",
    "image/jpg" => "jpg",
    "image/gif" => "gif",
    "image/webp" => "webp",
    "image/svg+xml" => "svg",
)

# Reverse direction: extension (as saved on disk) → the mime the attachment
# route serves it with. Keyed by the canonical extensions above ("jpg", not
# "jpeg" — attachment_ext never saves a ".jpeg").
const ATTACHMENT_MIME_BY_EXT = Dict(
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "gif" => "image/gif",
    "webp" => "image/webp",
    "svg" => "image/svg+xml",
)

# 5 MB per image. ACP / claude will balk much later than this, but we want
# a clear error path before we burn bandwidth sending bytes downstream.
const ATTACHMENT_MAX_BYTES = 5 * 1024 * 1024

function attachment_ext(mime::AbstractString)
    ext = get(ATTACHMENT_EXTENSIONS, lowercase(String(mime)), nothing)
    ext === nothing || return ext
    allowed = join(sort(collect(keys(ATTACHMENT_EXTENSIONS))), ", ")
    error("Unsupported attachment mime type: $mime (allowed: $allowed)")
end

# Save one attachment to disk under the project's `.bt-attachments/` dir.
# Returns the path RELATIVE to `model.cwd` so it round-trips into the
# UserMsg text as a portable reference. The absolute path is the second
# return value (used by the worker push).
function save_attachment(model::ChatModel,
    mime::AbstractString,
    bytes::AbstractVector{UInt8})
    length(bytes) <= ATTACHMENT_MAX_BYTES ||
        error("Attachment too large: $(length(bytes)) bytes > $(ATTACHMENT_MAX_BYTES)")
    ext = attachment_ext(mime)
    ts = Dates.format(now(UTC), "yyyy-mm-dd_HHMMSS")
    short = string(uuid4())[1:8]
    rel = joinpath(ATTACHMENT_DIR_NAME, "$(ts)_$(short).$(ext)")
    abs = joinpath(model.cwd, rel)
    mkpath(dirname(abs))
    write(abs, bytes)
    return rel, abs
end

# Best-effort push of an attachment from the server mirror to the worker
# mirror. Failure here doesn't abort the send — the file still exists on
# the server, so a subsequent full sync (or move) will replicate it. We
# only push when there's a project bound and the worker is connected.
function push_attachment_to_worker(model::ChatModel, rel_path::AbstractString)
    pid = model.project_id
    isempty(pid) && return
    proj = get(model.state.projects[], pid, nothing)
    proj === nothing && return
    reachable(model.state, proj.worker_id) || return
    src = joinpath(model.cwd, rel_path)
    dst = joinpath(proj.worker_path, rel_path)
    try
        send_file_to_worker!(model.state, proj.worker_id, src, dst;
            handoff_timeout=15.0)
    catch e
        @warn "attachment push to worker failed" worker = proj.worker_id rel_path exception = e
    end
    return
end

# Parse JS-side attachment payloads into a (display_text_suffix,
# [ImageAttachment]) pair. `attachments` may be empty (no-op). An image comes
# inline ({mime, data, filename?}, base64 decoded once) and is also shown to
# the agent; any other file was uploaded beforehand (`attachment_upload`) and
# comes as {kind: "file", path, on_worker}: the agent gets its path only.
function process_attachments!(model::ChatModel, attachments)
    attachments isa AbstractVector || return ("", AgentClientProtocol.ImageAttachment[])
    isempty(attachments) && return ("", AgentClientProtocol.ImageAttachment[])

    suffix_lines = String[]
    blocks = AgentClientProtocol.ImageAttachment[]
    for a in attachments
        a isa AbstractDict || continue
        if get(a, "kind", "image") == "file"
            rel = String(get(a, "path", ""))
            name = basename(rel)
            (rel == joinpath(ATTACHMENT_DIR_NAME, name) && is_attachment_name(name) &&
             isfile(joinpath(model.cwd, rel))) || error("Attachment not found on the server: $(rel)")
            # The upload copies it to the worker; one whose worker was out of
            # reach then goes now.
            get(a, "on_worker", false) === true || push_attachment_to_worker(model, rel)
            push!(suffix_lines, "  - $(rel)")
            continue
        end
        mime = String(get(a, "mime", ""))
        b64 = String(get(a, "data", ""))
        (isempty(mime) || isempty(b64)) && continue
        bytes = Base64.base64decode(b64)
        rel, _ = save_attachment(model, mime, bytes)
        push_attachment_to_worker(model, rel)
        push!(blocks, AgentClientProtocol.ImageAttachment(bytes, mime))
        push!(suffix_lines, "  - $(rel)")
    end
    suffix = isempty(suffix_lines) ? "" :
             "\n\n[attached files in this message]\n" * join(suffix_lines, "\n")
    return suffix, blocks
end

# JS-originated commands sent over the `comm` Observable, modelled as a
# sum type so each command kind is parsed once and routed via dispatch.
# Adding a new JS command = add a struct + a `parse_chat_command` arm +
# a `handle_command!` method. No further branching in the entry point.
abstract type ChatCommand end

# Wire `{type: "init"}` — browser is fresh and asks for the current
# message count to bootstrap virtual scroll.
struct InitCommand <: ChatCommand end

# Lens search (see lens.jl). The query is parsed + applied server-side over
# the full msgs_store; the result is the set of visible indices + actions.
struct LensQueryCommand <: ChatCommand;  query::String;  end
struct LensSaveCommand   <: ChatCommand;  query::String;  end
struct LensDeleteCommand <: ChatCommand;  query::String;  end

# Wire `{type: "msgs.request", range: [s, e] | indices: [...], epoch, req}`:
# the transcript wants messages [s..e] (zero-based, inclusive) or, under a
# search lens, exactly the listed indices. `epoch` is the client's reload
# generation and `req` its request id; both are echoed on the `msgs.range`
# reply, so a reply for a block the tab has since replaced is dropped
# client-side. -1 = absent.
struct MsgsRequestCommand <: ChatCommand
    s::Int
    e::Int
    indices::Union{Vector{Int},Nothing}
    epoch::Int
    req::Int
end

# Wire `{type: "tool.render", id: <tool_id>}` — user expanded the tool
# row; Julia mounts the rich body (Monaco / DiffEditor) via `dom_in_js`.
struct ToolRenderCommand <: ChatCommand
    tool_id::String
end

# Wire `{type: "thought.render", id: <thought_id>}` — same shape for the
# lazy-loaded thought body.
struct ThoughtRenderCommand <: ChatCommand
    thought_id::String
end

# Wire `{type: "send", text, attachments: [...]}` — user submitted a
# message (possibly with image attachments). `attachments` is the raw
# list of `{mime, data, ...}` dicts shipped by JS.
struct SendCommand <: ChatCommand
    text::String
    attachments::Vector{Any}
end

# Wire `{type: "cancel"}` — user clicked stop. Cancels the active ACP
# turn (notification, non-blocking).
# `seq` scopes the cancel to the turn the user was LOOKING AT when they
# clicked (the client echoes the last `turn_begin` it saw). A stale click —
# buffered behind a turn that has since finished — must not murder the next
# turn (observed in a real session: stop-clicks on a desynced UI cancelled
# three consecutive fresh prompts within one frame each). `-1` ⇒ unscoped.
struct CancelCommand <: ChatCommand
    seq::Int
    force::Bool
end
CancelCommand(seq::Int) = CancelCommand(seq, false)
CancelCommand() = CancelCommand(-1)

# Wire `{type: "stop_tool", id: "<tool_id>"}` — user clicked the ⊗ on a
# taskbar slot. Background bash / Task run on the worker outside of any
# ACP-defined cancel primitive (the SDK doesn't surface a KillShell tool;
# only `TaskStop` exists). The handler routes per concrete `ToolMsg`
# subtype — see `request_tool_stop!` below for the per-variant strategy.
struct StopToolCommand <: ChatCommand
    tool_id::String
end

# Wire `{type: "ask_answer", key, answer}`: the user answered a card of the
# chat's open questions (`ask_cards`). `answer` is what the card's kind takes:
# a permission's optionId, a question's field values, a password, "yes" to
# load an app; `null` skips a question or refuses a password or an app load.
struct AskAnswerCommand <: ChatCommand
    key::String
    answer::Union{String,Dict{String,Any},Nothing}
end

# Wire `{type: "edit_file", id: <tool_id>}` or `{type: "edit_file",
# path: <file>}` — user clicked a file-path link (tool title, diff header,
# search hit, a path in an agent message). Opens the file in the plotpane
# Monaco editor. The id form re-derives the path from the tool's stored
# arguments/content; the path form opens directly.
struct EditFileCommand <: ChatCommand
    tool_id::String
    path::String
end
EditFileCommand(tool_id) = EditFileCommand(tool_id, "")

# Wire `{type: "detach_app", id: <tool_id>}` — ⤢ on a bonito_app pill. Routed
# to the window's PlotPane (`pane.detach_app`); the PopupController moves the
# embed DOM to its remembered surface.
struct DetachAppCommand <: ChatCommand
    tool_id::String
end

# Used when `msg` doesn't match any known shape — handler is a no-op.
# Lets `chat_dispatch!` stay total without `return` plumbing.
struct UnknownCommand <: ChatCommand end

function parse_chat_command(msg::AbstractDict)::ChatCommand
    type = String(get(msg, "type", ""))
    if type == "init"
        return InitCommand()
    elseif type == "msgs.request"
        ep  = get(msg, "epoch", -1)
        req = get(msg, "req", -1)
        ep  = ep isa Number ? Int(ep) : -1
        req = req isa Number ? Int(req) : -1
        ids = get(msg, "indices", nothing)
        if ids isa AbstractVector
            all(i -> i isa Number, ids) || return UnknownCommand()
            return MsgsRequestCommand(0, -1, Int[Int(i) for i in ids], ep, req)
        end
        rng = get(msg, "range", nothing)
        rng isa AbstractVector && length(rng) == 2 || return UnknownCommand()
        return MsgsRequestCommand(Int(rng[1]), Int(rng[2]), nothing, ep, req)
    elseif type == "tool.render"
        return ToolRenderCommand(String(get(msg, "id", "")))
    elseif type == "media.size" || type == "tool.size"
        return parse_size_command(msg, type)    # measured_sizes.jl
    elseif type == "thought.render"
        return ThoughtRenderCommand(String(get(msg, "id", "")))
    elseif type == "send"
        atts = get(msg, "attachments", Any[])
        return SendModeCommand(SendCommand(String(get(msg, "text", "")),
            atts isa AbstractVector ? collect(atts) : Any[]),
            send_mode(get(msg, "mode", "next")))
    elseif type == "queue.action"
        return QueueActionCommand(String(get(msg, "id", "")), String(get(msg, "action", "")))
    elseif type == "notice.dismiss"
        return DismissNoticeCommand(String(get(msg, "id", "")))
    elseif type == "cancel"
        return CancelCommand(Int(get(msg, "seq", -1)), get(msg, "force", false) === true)
    elseif type == "stop_tool"
        id = String(get(msg, "id", ""))
        return isempty(id) ? UnknownCommand() : StopToolCommand(id)
    elseif type == "ask_answer"
        key = String(get(msg, "key", ""))
        answer = get(msg, "answer", nothing)
        isempty(key) && return UnknownCommand()
        answer isa AbstractString && return AskAnswerCommand(key, String(answer))
        answer isa AbstractDict &&
            return AskAnswerCommand(key, Dict{String,Any}(String(k) => v for (k, v) in answer))
        return answer === nothing ? AskAnswerCommand(key, nothing) : UnknownCommand()
    elseif type == "edit_file"
        id   = String(get(msg, "id", ""))
        path = String(get(msg, "path", ""))
        return (isempty(id) && isempty(path)) ? UnknownCommand() :
               EditFileCommand(id, path)
    elseif type == "detach_app"
        id = String(get(msg, "id", ""))
        return isempty(id) ? UnknownCommand() : DetachAppCommand(id)
    elseif type == "lens.query"
        return LensQueryCommand(String(get(msg, "q", "")))
    elseif type == "lens.save"
        q = String(get(msg, "q", ""))
        return isempty(strip(q)) ? UnknownCommand() : LensSaveCommand(q)
    elseif type == "lens.delete"
        q = String(get(msg, "q", ""))
        return isempty(strip(q)) ? UnknownCommand() : LensDeleteCommand(q)
    end
    return UnknownCommand()
end

# One `handle_command!` method per concrete `ChatCommand` subtype. The
# `session` argument is needed for `dom_in_js` (tool body rendering); the
# other handlers ignore it but take it uniformly so the dispatch shape
# stays predictable.

handle_command!(::ChatModel, ::Session, ::UnknownCommand) = nothing

# (The TaskBar needs no init handshake: it's an Observable component — a
# tab joining mid-turn renders the current pin-board state on mount.)
"""
    transcript_tail(model; count = 40) -> Dict

The newest `count` messages as the transcript renders them, with the total:
`{n, start, msgs}`, `start` being the store index of the first one.
"""
function transcript_tail(model::ChatModel; count::Int = 40)
    n, s, slice = @lock model.lock let
        store = model.msgs_store
        n = length(store)
        s = max(0, n - count)
        (n, s, store[(s+1):n])
    end
    return Dict{String,Any}("n" => n, "start" => s,
                            "msgs" => [row_dict(model, m) for m in slice])
end

function handle_command!(model::ChatModel, ::Session, ::InitCommand)
    reply!(model, Dict{String,Any}(
        "type" => "msgs.count", "n" => lock(() -> length(model.msgs_store), model.lock)))
    # Seed the lens UI: the chat-derived autocomplete vocabulary + the global
    # saved lenses. Broadcasts are fine — every tab of this chat shares the
    # same vocabulary, and saved lenses are global favorites.
    emit_lens_vocab(model)
    emit_queue!(model)
    emit_saved_lenses(model, load_saved_lenses())
    reply!(model, cancel_state(model))
    reply!(model, asks_event(model))
    if !isempty(model.project_id)
        state = root_state(model.state)
        book = process_book(state,model.project_id)
        workers = lock(() -> Set(d["worker"] for d in values(book.jobs)
                                 if d["status"] in BonitoWorker.PROCESS_ACTIVE),book.lock)
        foreach(worker -> refresh_process_tasks!(state,model.project_id,worker),workers)
    end
    return nothing
end

# (Lens search wiring — emit_lens_vocab / emit_saved_lenses and the
#  Lens*Command handlers — lives in lens.jl, included after this file so the
#  `SavedLens` type is defined.)

function handle_command!(model::ChatModel, ::Session, cmd::MsgsRequestCommand)
    # Snapshot the requested slice under `model.lock` — the single `run_chat!`
    # consumer `push!`es to `msgs_store` on another task, and reading it
    # concurrently (Vector regrow) is the data race the lock exists for (T8).
    # We render `msg_to_dict` OUTSIDE the lock (it can touch disk).
    batch = lock(model.lock) do
        store = model.msgs_store
        n = length(store)
        # Empty store: clamp(x, 0, -1) inverts the bounds and `store[0:0]`
        # throws — a stale request right after a reset must be a no-op.
        n == 0 && return nothing
        if cmd.indices !== nothing
            ids = filter(i -> 0 <= i < n, cmd.indices)
            isempty(ids) ? nothing : (ids, store[ids .+ 1])
        else
            s = clamp(cmd.s, 0, n - 1)
            e = clamp(cmd.e, 0, n - 1)
            s > e ? nothing : (s, store[(s+1):(e+1)])
        end
    end
    batch === nothing && return nothing
    where, slice = batch
    msgs = [row_dict(model, m) for m in slice]
    reply = Dict{String,Any}("type" => "msgs.range", "msgs" => msgs)
    where isa Int ? (reply["start"] = where) : (reply["indices"] = where)
    # Echo the client's reload generation and request id (see
    # MsgsRequestCommand), so a reply that raced a reload or a replaced block is
    # dropped instead of mis-placed.
    cmd.epoch >= 0 && (reply["epoch"] = cmd.epoch)
    cmd.req >= 0 && (reply["req"] = cmd.req)
    reply!(model, reply)
    return nothing
end

function handle_command!(model::ChatModel, session::Session, cmd::ToolRenderCommand)
    isempty(cmd.tool_id) && return nothing
    # Find + grab the ToolMsg under `model.lock` (T8): `findfirst` over
    # `msgs_store` races the consumer's `push!`. The msg object itself is then
    # rendered off-lock below.
    msg = @lock model.lock let
        idx = findfirst(m -> m isa ToolMsg && tool_id(m) == cmd.tool_id, model.msgs_store)
        idx === nothing ? nothing : model.msgs_store[idx]
    end
    msg === nothing && return nothing
    # Run the render OFF the comm task. `render_tool_body` for a live eval result
    # mounts a `RemoteRef` whose `jsrender` attaches the worker bridge
    # host wiring (`attach_bridge_host!`) + may pull proxied assets over the dial-back
    # ws. If we ran it inline, that work would stop EVERY other chat event for this
    # tab (scroll fetches, sends, tab switches) until it returned — multiple stuck
    # tools compound to seconds of frozen UI.
    #
    # Renders for the SAME tool serialize (latest wins): auto-expand can fire
    # more than once, and for a live eval result two CONCURRENT renders each
    # mount their own worker render-subsession (RemoteRef "mount") — the
    # STALE render's DOM could win the slot while the newer mount's
    # subsession is the one still wired, leaving a dead embed on its spinner
    # (hit reproducibly on remounts after a page reload, pre-RemoteRef).
    # Each request bumps the tool's render generation; the async task takes
    # the tool's render lock and SKIPS if it's no longer the newest — so at
    # most one render is in flight per tool and the last request's html ships
    # last. The catch keeps a stale tool id / dead bridge from leaking out as
    # an uncaught task error.
    # Keyed per (page, tool): each browser page ships into its own slot, so
    # only renders for the SAME page supersede each other — another tab's
    # request must not cancel ours. (Entries are tiny and per rendered tool;
    # dead pages leave a few behind until the chat closes — acceptable.)
    render_key = string(Bonito.root_session(session).id, '|', cmd.tool_id)
    render_lock, gen_ref = @lock model.lock begin
        get!(() -> (ReentrantLock(), Ref(0)), shared(model).tool_renders, render_key)
    end
    my_gen = @lock model.lock begin
        gen_ref[] += 1
    end
    Base.errormonitor(@async try
        lock(render_lock) do
            # A newer request superseded us while we waited — it will ship.
            lock(() -> gen_ref[], model.lock) == my_gen || return
            # Render the MESSAGE via jsrender: `JuliaEvalCall` hits its typed
            # render, every other tool type the generic `jsrender(::ToolMsg)`
            # bridge → `render_tool_body`. `dom_in_js` wraps a non-Node through
            # `render_subsession`, so handing it the message is fine.
            # `toolSlot` (a ChatLib module export, no window.* global) finds
            # the slot through the chats' own row maps, not only the document.
            # `bodyMounted`: the row may be far from the view by now, and is
            # freed again at once if so (bonitoagents.js `freeBody`).
            Bonito.dom_in_js(
                session,
                msg,
                js"""(elem) => {
    $(ChatLib).then(lib => {
        const slot = lib.toolSlot($(cmd.tool_id));
        if (slot) { slot.innerHTML = ''; slot.appendChild(elem); lib.bodyMounted(slot); }
    });
}"""
            )
        end
    catch e
        @warn "tool render failed" tool_id = cmd.tool_id exception = e
        # Replace the stale "loading…" with a visible failure so the user knows
        # the body is gone (typically: the eval bridge was rebuilt since this
        # turn, so the result's proxied assets no longer resolve on the worker).
        # We `dom_in_js` a tiny static node — no placeholder, no bridge work,
        # can't repeat the failure.
        try
            Bonito.dom_in_js(
                session,
                DOM.div("tool body unavailable: $(sprint(showerror, e))";
                        class = "bt-tool-error"),
                js"""(elem) => {
    $(ChatLib).then(lib => {
        const slot = lib.toolSlot($(cmd.tool_id));
        if (slot) { slot.innerHTML = ''; slot.appendChild(elem); }
    });
}""")
        catch fallback_e
            # The fallback render itself failed. A tab that closed mid-render has
            # no slot left to fill; anything else is a bug in the fallback.
            is_stale_session_error(fallback_e) ||
                @warn "tool render fallback failed" tool_id = cmd.tool_id exception = (fallback_e, catch_backtrace())
        end
    end)
    return nothing
end

function handle_command!(model::ChatModel, ::Session, cmd::ThoughtRenderCommand)
    isempty(cmd.thought_id) && return nothing
    # Read the matching thought's text under `model.lock` (T8) — the lookup +
    # field read race the consumer's `push!`. Render markdown off-lock.
    text = @lock model.lock let
        idx = findfirst(m -> m isa ThoughtMsg && m.id == cmd.thought_id, model.msgs_store)
        idx === nothing ? nothing : model.msgs_store[idx].text
    end
    text === nothing && return nothing
    # Same renderer as `thought_final` (markdown_html / CommonMark). The
    # stdlib `Markdown.parse` used here before italicized intraword `_` and
    # dropped tables — the body looked different live vs. on reload-expand.
    html = markdown_html(text)
    chat_emit(model, Dict{String,Any}("type" => "thought.body",
        "id" => cmd.thought_id, "html" => html))
    return nothing
end

function handle_command!(model::ChatModel, session, cmd::SendCommand)
    return handle_send!(model, cmd, :done)
end

function handle_send!(model::ChatModel, cmd::SendCommand, mode::Symbol)
    # (Session arg is unused — typed `::Any` so the send path is unit-testable
    # without a Bonito.Session, like the CancelCommand handler.)
    #
    # Yolo mode: the composer is the REMINDERS editor, so the same wire event
    # LOCKS IN the text as reminders instead of sending. Enforced HERE, not in
    # the UI — no user message can slip through while the autonomous loop runs.
    # The loop's own auto-continue calls `send_message!` directly (never
    # SendCommand), so it is unaffected by this guard.
    # Whatever a worker crash cut off here, the user carries on themselves.
    forget_interrupted_turn!(model.state, model.project_id)
    if shared(model).yolo[]
        shared(model).yolo_reminders[] = String(strip(cmd.text))
        return nothing
    end
    # `process_attachments!` decodes user-supplied base64 and writes files
    # to disk. Any failure (bad mime, oversize image, IO error) becomes an
    # `attach_error` event the JS side shows inline — we deliberately
    # surface the showerror message rather than abort silently.
    suffix, blocks = try
        process_attachments!(model, cmd.attachments)
    catch e
        chat_emit(model, Dict{String,Any}(
            "type" => "attach_error", "error" => sprint(showerror, e)))
        return nothing
    end
    display_text = !isempty(strip(cmd.text)) || isempty(suffix) ? cmd.text * suffix :
                   (isempty(blocks) ? "(file attached)" : "(image attached)") * suffix
    # No server-side ack — JS already cleared the input optimistically on
    # submit. Errors (attachment-rejection above, or ACP send failures
    # surfaced by `send_message!`'s downstream code) flow back through
    # their own events.
    send_message!(model, UserMsg(display_text); images=blocks, mode)
    return nothing
end

function handle_command!(model::ChatModel, ::Any, cmd::CancelCommand)
    # Off-band, instant: cancel is a lone ACP notification, not a chat-state
    # mutation, so it never goes through the `run_chat!` consumer. Reading
    # `client(model.agent)` is a single-field read. (Session arg is unused here —
    # typed `::Any` so the cancel path is unit-testable without a Bonito.Session.)
    c = client(model.agent)
    s = shared(model)
    # Turn-scoped: a cancel aimed at a turn that already ended is DROPPED —
    # it must not kill whatever turn happens to be running now.
    if cmd.seq >= 0 && cmd.seq != s.turn_seq[]
        @debug "dropping stale cancel" clicked_turn = cmd.seq current = s.turn_seq[]
        return nothing
    end

    # A stop is a stop, but a stale click must not stop the newer turn's
    # background notifications or crash recovery either.
    user_ended!(model)

    # Stop pauses the outbox even during lazy connection setup or while
    # offline. A stale turn-scoped click above is the only exception.
    drop_queued_sends!(model)
    # Every turn the agent still has to end, a prompt whose answer it holds
    # included: a chat waiting on such an answer is busy with no turn open, and
    # a Stop that looked only at open turns did nothing at all (2026-12-09).
    turns = c === nothing ? AgentClientProtocol.Turn[] : AgentClientProtocol.all_turns(c)
    if isempty(turns)
        publish_busy!(model)
        return nothing
    end

    # A graceful `session/cancel` makes ACP close the active turn's update
    # channel; the `prompt!` loop ends, `run_turn!`'s `finally` clears
    # `busy_active`, and the partial bubble is sealed. We do NOT force-close on a
    # timer: the agent's honor latency is large + unbounded on a cold/resumed turn,
    # so a timer races it, and a premature mid-turn teardown leaves an orphaned
    # tool_use that wedges a future resume. An unresponsive agent may never honor
    # the notification, so the pending state offers an explicit Force stop.
    #
    # The hammer is reserved for a genuinely-wedged agent (resumed onto an
    # already-orphaned tool call, ignores cancel, connection still alive so no
    # `ConnectionClosed` fires). The explicit Force stop is the user's call;
    # repeated ordinary Stop clicks retain the older 20 s escalation window so
    # a double-click never force-closes a slow-but-honoring cancel.
    now      = time()
    first_at = (@atomic c.conn.cancel_at)              # 0.0 ⇒ first cancel this turn
    # 20 s is well past the worst observed cold-start honor latency (warm ≈ 0.1s,
    # cold-fresh ≈ 3.9s, cold-resumed ≈ 6–18s), so an impatient double-click never
    # force-closes a turn that's about to honor.
    escalate = first_at > 0 && (cmd.force || (now - first_at) ≥ 20.0)
    # The turns it reaches are recorded first:
    # a prompt sent in between must see them winding down (`await_cancel_settled!`).
    lock(() -> (s.cancelled_turns[] = turns), s.lock)
    if escalate
        @warn "deliberate re-cancel: agent not honoring — force-closing" project_id = model.project_id
        s.last_error[] = "The agent connection was force-stopped. Your next message reconnects."
        try
            close(c)
        catch e
            @warn "force-close after cancel failed" exception = e
        end
    else
        AgentClientProtocol.cancel!(c)
    end
    chat_emit(model, cancel_state(model))
    return nothing
end

# ── Stop background tool ───────────────────────────────────────────────────
# Find the tool by id, then dispatch on its concrete subtype so each tool
# family decides its own honest stop strategy. We deliberately don't fake
# anything: the SDK has no `KillShell`, only `TaskStop` for subagents and
# `BashOutput` polling for background bashes. So we route a synthetic user
# message asking Claude to stop the thing — visible in the chat history,
# honest about what the agent is being asked to do. The slot keeps pulsing
# until the actual tool transitions to terminal status (no fake "Stopping…"
# state that might never resolve).
# What an agent's ask takes from its card: the option the user picked, the
# question's field values, or `:skip` (the agent decides itself).
function ask_reply(a::PermissionAsk, option::AbstractString)
    any(o -> o["optionId"] == option, a.options) ||
        throw(ArgumentError("'$option' is not one of the permission's options"))
    return String(option)
end
ask_reply(::QuestionAsk, content::AbstractDict) = content
ask_reply(::QuestionAsk, ::Nothing) = :skip

# One answer path for every card. An agent's ask is answered on the SHARED
# model, where it waits: its blocked request takes the reply, and its `finally`
# shows the cards without it. A second click (another tab, double-click) finds
# the key gone — no-op. A password prompt or an app load is answered on its
# own path (`answer_prompt_card!`).
function handle_command!(model::ChatModel, ::Any, cmd::AskAnswerCommand)
    s = shared(model)
    pending = @lock s.lock get(s.pending_asks, cmd.key, nothing)
    pending === nothing && return answer_prompt_card!(model, cmd.key, cmd.answer)
    reply = ask_reply(pending.ask, cmd.answer)
    taken = @lock s.lock pop!(s.pending_asks, cmd.key, nothing)
    taken === nothing || answer!(taken, reply)
    return nothing
end

function handle_command!(model::ChatModel, ::Any, cmd::StopToolCommand)
    isempty(cmd.tool_id) && return nothing
    managed_process_control!(model, cmd.tool_id) && return nothing
    target = @lock model.lock let
        idx = findfirst(m -> m isa ToolMsg && tool_id(m) == cmd.tool_id, model.msgs_store)
        idx === nothing ? nothing : model.msgs_store[idx]
    end
    target === nothing && return nothing
    request_tool_stop!(model, target)
    return nothing
end

# Per-variant: each tool kind we surface in the taskbar gets its own arm.
# The default (`::ToolMsg`) is a no-op — we'd never have shown a slot for a
# one-shot tool, so a stop click on it is the user clicking a transient UI
# affordance after the tool already finished. Silent ignore is correct.
request_tool_stop!(::ChatModel, ::ToolMsg) = nothing

# Background bash: a DIRECT stop, never a chat message. claude-agent-acp
# completes the tool_call at LAUNCH and delivers the real exit as a separate
# task-notification (a new assistant turn) — it never sends a terminal
# tool_call_update on this tool id, and the SDK exposes no ACP kill. So:
#   1. SIGTERM the shell ourselves — it holds its `>> output` redirect fd
#      open until it exits, so the writers of `bg_output_path` ARE the shell
#      (worker-side `kill_file_writers`; the worker runs locally in dev too).
#   2. Finalize the pill immediately. The user asked to stop and we issued
#      the kill — the UI must reflect that deterministically, not wait on a
#      file-quiesce signal the script can defeat by redirecting elsewhere
#      (the exact "pill stuck in_progress forever" bug).
# Idempotent: a second click on an already-finalized pill is a no-op.
function request_tool_stop!(model::ChatModel, t::BashToolMsg)
    in_taskbar(t) || return nothing   # in the bar ⇒ a live background bash
    wid = bg_worker_id(model.state, model)
    if wid !== nothing && !isempty(t.bg_output_path)
        try
            r = kill_worker_file_writers(model.state, wid, t.bg_output_path)
            @info "stop bg bash" tool_id = tool_id(t) killed = r.killed supported = r.supported
        catch e
            @warn "kill_file_writers failed; finalizing pill anyway" tool_id = tool_id(t) exception = e
        end
    end
    finished!(t)   # finalize! (persist + emit done) + drop from the bar
    return nothing
end

# ACP has no per-subagent cancellation here. This control only dismisses the
# entry; its label and persisted summary must not claim to stop execution.
function request_tool_stop!(model::ChatModel, t::TaskToolMsg)
    in_taskbar(t) || return nothing   # in the bar ⇒ a live background subagent
    t.message.summary = "Dismissed (execution not cancelled)"
    finished!(t; reason = "dismissed_without_cancellation")
    chat_emit(model, Dict{String,Any}("type" => "tool_update", "id" => tool_id(t),
        "status" => "completed", "summary" => "Dismissed (execution not cancelled)"))
    return nothing
end

# Eval family (bt_julia_eval / bt_julia_continue): a REAL interrupt, not a
# synthetic chat message. The project's BonitoMCP process holds a control
# channel back to this server (see `interrupt_project_eval!`); over it we
# SIGINT exactly the eval session this call runs in. The agent's pending
# checkpoint then returns the InterruptException blocks and the TURN KEEPS
# GOING — the agent sees the interrupt as a tool result and reacts to it,
# unlike the chat-level cancel which kills the whole turn.
function request_tool_stop!(model::ChatModel, t::JuliaEvalCall)
    is_live(t) || return nothing
    # A card whose run the chat knows stops exactly that run, wherever it runs
    # (eval_runs.jl). What follows is for cards from before runs.
    stop_run!(model, t) && return nothing
    tid      = tool_id(t)
    env_path = isempty(t.env_path) ? nothing : t.env_path
    # Immediate visual ack; the result itself arrives with the eval's next
    # checkpoint (tool_update from the agent).
    chat_emit(model, Dict{String,Any}("type" => "tool_update", "id" => tid,
        "status" => "in_progress", "summary" => "interrupting…"))
    Base.errormonitor(@async try
        n = interrupt_project_eval!(model.state, model.project_id; env_path)
        n == 0 && chat_emit(model, Dict{String,Any}("type" => "tool_update",
            "id" => tid, "status" => "in_progress",
            "summary" => "nothing in flight to interrupt"))
    catch e
        @warn "eval interrupt failed" tool_id = tid exception = e
        chat_emit(model, Dict{String,Any}("type" => "tool_update", "id" => tid,
            "status" => "in_progress",
            "summary" => "interrupt failed: $(sprint(showerror, e))"))
    end)
    return nothing
end

# ── Open a tool's file in the plotpane editor ───────────────────────────────
# Resolve the tool's path (Read title / bt_show ref), mirror the file to the
# server (ShowTool fetch path — may block on a worker transfer, so this runs
# off the comm task), then mount a `FileEditor` into the plotpane via
# `dom_in_js` and reveal the pane through the popup controller.
function handle_command!(model::ChatModel, session::Session, cmd::EditFileCommand)
    path = if !isempty(cmd.path)
        # Direct path-link click (diff header, search hit, agent-message
        # path). A trailing `:line` from grep-style hits is display sugar.
        # No pre-filtering by kind (#35): the user clicked a real link, so it
        # either opens in the viewer or produces a TOAST via
        # `open_project_file!`'s open-guard — never a silent no-op.
        replace(String(cmd.path), r":\d+$" => "")
    else
        msg = @lock model.lock let
            idx = findfirst(m -> m isa ToolMsg && tool_id(m) == cmd.tool_id, model.msgs_store)
            idx === nothing ? nothing : model.msgs_store[idx]
        end
        msg === nothing && return nothing
        content = tool_content_for_render(msg, model.history)
        pretty_title, _ = pretty_tool_title(tool_title(msg))
        hd = Dict{String,Any}("kind" => tool_kind(msg), "title" => pretty_title)
        # Live raw_input first; persisted rawInput covers history-reloaded
        # pills whose in-RAM arguments are gone.
        hint = tool_path_hint(msg)
        hint === nothing && (hint = stored_path_hint(model.history, tool_id(msg)))
        hint === nothing || (hd["path_hint"] = hint)
        editable_path_from(hd, content)
    end
    path === nothing && return nothing
    pane = model.plotpane
    if pane === nothing
        @warn "edit_file: no plotpane bound to this chat view (rendered outside the unified shell?)" path
        return nothing
    end
    open_file!(pane, model, path; tab = tab_id(session))
end

# Build the workspace-tab view of `path` — a `FilePanel`, which picks the right
# renderer for the file's kind and (for text-backed kinds) fetches the bytes to
# the server mirror. Blocks on that transfer and THROWS on failure;
# `open_project_file!` catches and flashes a toast rather than leaving an
# empty/error panel behind (the user clicked a link; a dead panel reads as
# "nothing happened").
file_panel_content(model::ChatModel, path::AbstractString) =
    file_panel_content(model.state, model.project_id, model.cwd, path)

file_panel_content(state::ServerState, project_id::AbstractString,
                   server_cwd::AbstractString, path::AbstractString) =
    FilePanel(state, project_id, server_cwd, path)

# Ask the worker to stat the file BEFORE fetching — return a human-readable
# refusal (shown as a toast) when we can't open it, else `nothing`.
#
# The refusals are now only about the file being un-openable AT ALL — missing, a
# directory, not a regular file, or too large for the viewer its kind gets.
# "Not a text file" is no longer one of them: images, video, PDFs, notebooks,
# meshes and opaque blobs all have a viewer, so clicking any of them opens a tab
# (the whole point of the file viewer). We still stat FIRST so we never start a
# transfer that ends in an empty panel.
open_guard_reject_reason(model::ChatModel, path::AbstractString) =
    open_guard_reject_reason(model.state, model.project_id, path)

open_guard_reject_reason(state::ServerState, project_id::AbstractString, path::AbstractString) =
    open_guard_reject_reason(open_guard_stat(state, project_id, path), path)

# The worker's stat of `path`, or what to do without one: `nothing` lets the fetch
# try, a String is already the refusal.
function open_guard_stat(state::ServerState, project_id::AbstractString, path::AbstractString)
    proj = get(state.projects[], project_id, nothing)
    proj === nothing && return nothing      # no worker to stat → let the fetch try
    worker_src = isabspath(path) ? String(path) : joinpath(proj.worker_path, path)
    return try
        stat_worker_path(state, proj.worker_id, worker_src)
    catch e
        # Fail CLOSED when the worker itself is unreachable (not connected, or
        # the stat timed out — the zombie-link case): the follow-up fetch is
        # then guaranteed to burn its full 60s doing nothing, which is exactly
        # the "click does nothing for a minute, looks like a crash" incident.
        # Any other stat error is a genuine worker-side hiccup → keep the old
        # fail-open behavior and let the fetch report.
        e isa WorkerUnreachableError &&
            return "Can't open $(basename(String(path))) — worker not responding"
        @warn "open-guard stat failed; allowing the fetch to try" path exception = e
        nothing                             # worker hiccup → don't block; fetch reports
    end
end

open_guard_reject_reason(::Nothing, path::AbstractString) = nothing
open_guard_reject_reason(reason::String, path::AbstractString) = reason

function open_guard_reject_reason(info::NamedTuple, path::AbstractString)
    name = basename(String(path))
    info.exists || return "Can't open $name — not found on the worker"
    info.isdir  && return "Can't open $name — it's a folder"
    info.isfile || return "Can't open $name — not a regular file"
    # Per-kind cap: a 4 GB mp4 opens fine (it streams), a 4 GB .log does not.
    kind = file_kind(path)
    limit = view_size_limit(kind)
    info.size > limit &&
        return "Can't open $name — $(format_bytes(info.size)) is too large to open as " *
               "$(kind_label(kind)) (limit $(format_bytes(limit)))"
    return nothing
end

# A refused file that is there (only its size stops the viewer) can still be
# downloaded: the URL for the refusal card's Download button, "" for none. The
# signed worker-file URL, since an agent may name a file outside the project.
refused_file_download(::ServerState, ::AbstractString, ::Union{Nothing,String}, ::AbstractString) = ""
function refused_file_download(state::ServerState, project_id::AbstractString,
                               info::NamedTuple, path::AbstractString)
    info.isfile || return ""
    proj = get(state.projects[], project_id, nothing)
    proj === nothing && return ""
    return worker_file_url(state, proj.worker_id, String(path))
end

# Short one-line reason for a fetch/build failure toast.
open_error_brief(e) = e isa EOFError ? "couldn't read the file" :
                      first(split(sprint(showerror, e), '\n'))

function handle_command!(model::ChatModel, ::Session, cmd::DetachAppCommand)
    pane = model.plotpane
    if pane === nothing
        @warn "detach_app: no plotpane bound to this chat view" tool_id = cmd.tool_id
        return nothing
    end
    pane.detach_app[] = cmd.tool_id
    return nothing
end

"""
    open_file!(pane::PlotPane, model::ChatModel, path)

Open `path` (a worker-side file path) as a PANEL in the window's
[`Workspace`](@ref BonitoWidgets.Workspace) — a [`FilePanel`](@ref) the user can
tab / split / float next to the chat and any other open files. ANY file opens:
the panel renders it as whatever it is (image, video, markdown, table, notebook,
3D geometry, PDF, source, or a hex dump), with an editable Monaco behind a
Source toggle for anything text-backed.

Re-opening a path activates its existing panel — the editor keeps cursor/scroll/
unsaved edits, since the Workspace renders it once and only ever moves its node
— and refreshes it from the worker. A refusal or a failed fetch flashes a toast
and opens NO panel; the user clicked a link and must see SOMETHING happen.
"""
open_file!(pane::PlotPane, model::ChatModel, path::AbstractString; tab::AbstractString = "") =
    open_project_file!(pane, model.state, model.project_id, model.cwd, path; tab)

"""
    open_project_file!(pane, state, project_id, server_cwd, path)

Core of [`open_file!`](@ref), parameterized by `(state, project_id, server_cwd)`
instead of a `ChatModel` so the sidebar file-tree can open files even when the
chat's ACP session isn't up. Guards (worker stat) → fetches → adds the panel; a
refusal or fetch failure flashes a toast and opens NO panel.

Every open is logged with its outcome and `tab` (the window that asked, as
"tab opened" names it): a phone reported a markdown file that never showed, and
the server had no line saying whether it had opened it.
"""
function open_project_file!(pane::PlotPane, state::ServerState, project_id::AbstractString,
                            server_cwd::AbstractString, path::AbstractString;
                            tab::AbstractString = "")
    ws = pane.workspace[]
    if ws === nothing
        @warn "file not opened: this window has no workspace" path project_id tab
        return nothing
    end
    # Identify the tab by the file's absolute WORKER path, never by the string we
    # were handed. The two ways in disagree: the file tree passes an absolute
    # path, a tool pill passes whatever the agent printed (usually relative to
    # the chat's cwd). Keyed on the raw string those are two different tabs for
    # ONE file — you edit in one, save, and the other quietly holds the old text.
    # Worse, tab disambiguation then dresses the pair up as `uxprobe/notes.md`
    # and `notes.md`, which reads as two genuinely different files.
    given = String(path)
    path = show_worker_path(ShowTool(state, String(project_id), String(server_cwd), given))
    if activate_file_tab!(ws, state, project_id, path)
        @info "file tab shown again" path project_id tab
        return nothing
    end
    t0 = time()
    # Fetch (worker transfer — can take seconds) off the event task, then add the
    # panel as the workspace panel's DIRECT content. NOT via a placeholder +
    # reactive `DOM.div(Observable)` swap: that inserts auto-height
    # `bonito-fragment` wrappers between the panel and `.bt-file-view`, breaking
    # its `height:100%` chain (Monaco collapses to ~1px). `add_panel!` dedupes by
    # id, so racing re-clicks still land one panel.
    Base.errormonitor(@async begin
        # Pre-fetch guard: a missing or oversize file says so in the window's
        # progress card and opens NO panel, instead of streaming bytes
        # into an empty view (the worker stat is the gate — see
        # open_guard_reject_reason).
        target = path
        info = open_guard_stat(state, project_id, target)
        found = info isa NamedTuple && !info.exists && !isabspath(given) ?
                project_file_ending_in(state, project_id, given) : nothing
        if found !== nothing
            target = found
            activate_file_tab!(ws, state, project_id, target) && return
            info = open_guard_stat(state, project_id, target)
        end
        if info isa NamedTuple && info.isdir
            p = state.projects[][project_id]
            return open_folder!(pane, state, p.worker_id, info.path)
        end
        reason = open_guard_reject_reason(info, target)
        if reason !== nothing
            @info "file not opened" path = target reason project_id tab
            show_problem!(pane, reason, "", refused_file_download(state, project_id, info, target))
            return
        end
        elem = try
            file_panel_content(state, project_id, server_cwd, target)
        catch e
            @warn "file open failed" path = target project_id tab exception = e
            show_problem!(pane, "Can't open $(basename(target)) — $(open_error_brief(e))",
                          error_detail(e))
            return
        end
        BonitoWidgets.add_panel!(ws, BonitoWidgets.Panel(file_tab_id(target), elem;
            label = basename(target), closable = true))
        relabel_file_tabs!(ws)
        @info "file tab opened" path = target bytes = elem.size_bytes seconds = round(time() - t0; digits = 1) project_id tab
        # Mark the tab while the buffer differs from what was last saved. Closing
        # a tab discards it WITHOUT asking, so this dot is the only warning you
        # get that unsaved work is about to go.
        fe = elem isa FilePanel ? elem.editor : nothing
        fe === nothing || on(fe.dirty) do _
            relabel_file_tabs!(ws)
        end
    end)
    return nothing
end

# Focus the tab already showing worker file `path`; `false` when there is none.
function activate_file_tab!(ws, state::ServerState, project_id::AbstractString,
                            path::AbstractString)
    id = file_tab_id(path)
    existing = findfirst(p -> p.id == id, ws.panels[])
    existing === nothing && return false
    BonitoWidgets.activate_panel!(ws, id)
    # The content was loaded when the panel first opened; the agent may have
    # edited the file on the worker since (#34). Async — the activation must
    # not wait on a worker round-trip.
    panel = ws.panels[][existing].content
    panel isa FilePanel && Base.errormonitor(@async try
        # Same worker-liveness gate as a fresh open; an unreachable /
        # invalid target just keeps showing what we already have.
        open_guard_reject_reason(state, project_id, path) === nothing &&
            refresh_file_panel!(panel)
    catch e
        @warn "file panel refresh-on-activate failed" path exception = e
    end)
    return true
end

# The agent's relative paths are relative to the project root, but not always: it
# wrote `Mantle/docs/examples.jl` for `dev/Mantle/docs/examples.jl`. When the
# path isn't there, the one project file whose path ends in it is what was meant.
# `nothing` for no match or several (the caller then reports "not found").
function project_file_ending_in(state::ServerState, project_id::AbstractString,
                                given::AbstractString)
    proj = get(state.projects[], project_id, nothing)
    (proj === nothing || !reachable(state, proj.worker_id)) && return nothing
    task = ensure_project_file_index!(state, proj)
    task === nothing || wait(task)
    # A Windows worker lists its files with backslashes.
    slashed(p) = replace(p, '\\' => '/')
    suffix = "/" * slashed(normpath(given))
    matches = filter(f -> endswith("/" * slashed(f), suffix), project_index_files(proj))
    length(matches) == 1 || return nothing
    return joinpath(proj.worker_path, only(matches))
end

# Is this panel's editor holding unsaved edits right now?
panel_is_dirty(p) = p isa FilePanel && p.editor !== nothing && p.editor.dirty[]

# Give every open file tab a label that identifies it. Runs after each open, over
# ALL of them, because a new tab can make an EXISTING label ambiguous — the tab
# that has to grow is usually the one that was already there. `Panel.label` is an
# Observable, so this is a live rename rather than a rebuild.
#
# Closing a tab can leave its former partner longer than it now needs to be; that
# corrects itself on the next open, and a label that is too specific still names
# the right file.
function relabel_file_tabs!(ws)
    panels = [p for p in ws.panels[] if startswith(p.id, "file:")]
    isempty(panels) && return nothing
    paths = [p.id[length("file:") + 1:end] for p in panels]
    # A lone tab needs no disambiguation, but it can still be dirty — so the
    # basename is the baseline here rather than an early return.
    names = length(panels) == 1 ? [basename(paths[1])] : disambiguate_labels(paths)
    for (p, name) in zip(panels, names)
        l = (panel_is_dirty(p.content) ? "● " : "") * name
        p.label[] == l || (p.label[] = l)
    end
    return nothing
end

# The DOM of a `ChatNotice`.
function chat_notice(session::Bonito.Session, model::ChatModel)
    box = DOM.div(
        DOM.details(DOM.summary(; class="bt-session-notice-title"),
                    DOM.div(; class="bt-session-notice-text"); class="bt-session-notice-body"),
        DOM.button("×"; class="bw-btn bw-btn-ghost bw-btn-sm", type="button",
                   title="Dismiss notice");
        class="bt-session-notice", role="status", hidden=true)
    Bonito.onload(session, box, js"""(el) => {
        const notice = $(model.session_notice);
        const render = info => {
            if (el.dataset.noticeId !== info.id) el.querySelector('details').open = false;
            el.hidden = !info.id || info.dismissed === true || info.resolved === true;
            el.dataset.noticeId = info.id || '';
            el.dataset.severity = info.severity || '';
            el.setAttribute('aria-label', info.severity === 'error' ? 'Agent error' : 'Agent warning');
            el.querySelector('summary').textContent = info.title || '';
            el.querySelector('summary').title = info.title || '';
            el.querySelector('.bt-session-notice-text').textContent =
                typeof info.details === 'string' && info.details !== info.title ? info.details : '';
        };
        el.querySelector('button').onclick = () => {
            el.hidden = true;
            $(model.comm).notify({type: 'notice.dismiss', id: el.dataset.noticeId});
        };
        notice.on(render);
        render(notice.value);
    }""")
    return box
end

# Thin entry point for the per-session `comm` listener wired up in
# `jsrender(::ChatModel)`. Parses once, dispatches once. The
# `session::Session` closure binding flows through unchanged because
# `handle_command!(::Any, ::Any, ::ToolRenderCommand)` needs it for
# `dom_in_js`.
# Runs on the tab's message task (Bonito handles a tab's messages one at a
# time), so a command that waits holds up everything else in that tab: every
# chat in it stays as it is while the page looks connected. Slow ones are
# logged with the tab (`tab_id`; "tab opened" says whose it is).
function chat_dispatch!(model::ChatModel, session::Session, msg::AbstractDict)
    t0 = time()
    type = string(get(msg, "type", "?"))
    try
        handle_command!(model, session, parse_chat_command(msg))
    finally
        took = time() - t0
        record_timing!(model.state, :chat_command, took; type, project_id = model.project_id, tab = tab_id(session))
        took > SLOW_COMMAND_S &&
            @warn "slow chat command: its tab waited on it" project_id = model.project_id type took_s = round(took; digits = 1) tab = tab_id(session)
    end
    return nothing
end

const SLOW_COMMAND_S = 1.0

"A browser tab, short, as the log names it (see \"tab opened\")."
tab_id(session::Session) = first(Bonito.root_session(session).id, 8)

# `ChatModel` is a Bonito component. Per the convention, the shared instance
# (the one in `state.chat_models[pid]`) should never be rendered directly —
# we make a per-session view via `copy(model)` and bind handlers to *that*
# session. The shared bits (msgs_store, ACP client, lock) are still shared
# (sessions cooperate); the Observable `comm` is a connected child so each
# tab's JS bridge GC's cleanly when the tab closes.
#
# What the pane shows is `chat_pane`: the ordinary chat, or the layout of the
# app the chat belongs to (apps.jl). Either way it sits in the one root that
# ties the widgets to this chat (`.bt-app`: the chat's browser code finds the
# composer, lens bar and taskbar by searching it from the message list), and
# the commands from this tab reach the chat through one dispatcher.
function Bonito.jsrender(session::Session, m::ChatModel)
    # `model` is the per-session view: its `comm`, `session_alive`, and
    # `last_error` are connected children of the shared parent's, so the JS
    # bridge stays scoped to this tab. Rendering reads from `model`.
    # Handlers reach the shared parent via `shared(m)` so writes broadcast
    # to every connected tab — see the `parent` field doc on ChatModel.
    # ChatPaneRef hands us an ALREADY-copied view (it attaches the window's
    # plotpane to it); rendering a shared parent directly (tests, ad-hoc
    # display) makes the copy here.
    model = m.parent === nothing ? copy(m, session) : m

    # Single per-session dispatcher. `chat_dispatch!` itself does
    # `shared(m)` for any state-mutating writes, so passing `model` is
    # safe AND gives the handler access to `session` (for `dom_in_js`).
    on(session, model.comm) do msg
        chat_dispatch!(model, session, msg)
    end
    app = chat_app(model)
    # NOTE: there is deliberately NO mount curtain here. The dashboard's load
    # overlay (`ChatWaitingView`, sidebar.jl) covers this pane from the moment
    # the user clicks until the chat module shows its first rows (the
    # `bt-chat-settled` event from `markReady` in bonitoagents.js): one loading
    # surface, gone as soon as there is something to read.
    Bonito.jsrender(session, DOM.div(pane_nodes(chat_pane(app, model));
                                     class = "bt-app", dataApp = app === nothing ? "" : app_id(app)))
end

# What `chat_pane` returned, as the root's children: several nodes, or one.
pane_nodes(nodes::Union{Tuple,AbstractVector}) = nodes
pane_nodes(node) = (node,)

"""
    chat_pane(app, view) -> DOM node(s)

The open chat pane of one tab: what `view` (that tab's copy of the chat's
model) shows, for a chat of `app`, or `nothing` for an ordinary chat. An app
implements its own method to lay its chat out. What it returns, one node or a
tuple of them, is placed in the chat's root: a flex column filling the pane,
with `data-app` set to the app's id for its styles.

The pieces it can use are the ordinary chat's, as components:
[`ChatHeader`](@ref), [`ChatNotice`](@ref), [`ChatTranscript`](@ref),
[`ChatComposer`](@ref) and [`ChatToolbar`](@ref). Each can appear once per
pane, nested as deep as the layout wants.
"""
chat_pane(::Nothing, view::ChatModel) =
    (ChatHeader(view), ChatNotice(view), ChatTranscript(view), ChatComposer(view), ChatToolbar())

"The chat's header: title, folder, session pills, menu and the lens bar."
struct ChatHeader
    view::ChatModel
end

"The provider's warnings and errors about the chat's session, hidden until there is one."
struct ChatNotice
    view::ChatModel
end

"""
The message list: the transcript with its rail, the busy, thinking and waiting
lines under the last message, and the taskbar floating over it. Takes the
space its parent gives it (a flex child that grows).
"""
struct ChatTranscript
    view::ChatModel
end

"The composer: the message input with its attachments, send modes, queue, Stop and Send."
struct ChatComposer
    view::ChatModel
end

"The row below the composer, filled by the chat module."
struct ChatToolbar end

Bonito.jsrender(session::Session, w::ChatHeader)     = Bonito.jsrender(session, chat_header(session, w.view))
Bonito.jsrender(session::Session, w::ChatNotice)     = Bonito.jsrender(session, chat_notice(session, w.view))
Bonito.jsrender(session::Session, w::ChatTranscript) = Bonito.jsrender(session, chat_transcript(session, w.view))
Bonito.jsrender(session::Session, w::ChatComposer)   = Bonito.jsrender(session, chat_composer(session, w.view))
Bonito.jsrender(session::Session, ::ChatToolbar)     = Bonito.jsrender(session, DOM.div(class = "bt-chat-toolbar"))

# The DOM of a `ChatTranscript`.
function chat_transcript(session::Session, model::ChatModel)
    # Spinner class follows the shared busy_active observable so the
    # `bt-busy-active` class is set correctly on remount — the comm
    # `busy_start` / `busy_end` events only forward to FUTURE bridges,
    # so a tab that opens mid-prompt would otherwise miss the start.
    busy_class = map(b -> b ? "bt-busy bt-busy-active" : "bt-busy", model.busy_active)

    # The chat's single live-task board (taskbar.jl) — the shared source of
    # truth. Its KeyedList bridges the shared `items` per session; its ⊗ is
    # handled once for the chat (`ChatModel` constructor), not per tab.
    taskbar = shared(model).taskbar

    messages_container = DOM.div(
        # Message rows go in before this marker (bonitoagents.js `insertRows`).
        DOM.div(class="bt-rows-end"),
        # Busy dots + transient "reasoning…" indicator live INSIDE the
        # scroll content, after the rows and before the overscroll tail, so
        # they show up directly under the last message, not below the tail's
        # empty space down by the composer.
        DOM.div(DOM.div(class="bt-busy-dot"),
            DOM.div(class="bt-busy-dot"),
            DOM.div(class="bt-busy-dot");
            class=busy_class),
        # Idle indicator — visible when the busy dots are NOT (CSS
        # adjacent-sibling rule on `.bt-busy`, so it MUST stay the dots'
        # immediate next sibling) AND the chat has agent replies on display
        # (`bt-waiting-on`, toggled by `updateWaiting` in bonitoagents.js).
        # The slot under the last message thus says what the agent is
        # doing: dots/reasoning mid-turn, waiting between turns — and
        # nothing at all in a chat that hasn't been asked anything yet.
        DOM.div("Waiting for your next instruction"; class="bt-waiting"),
        # Transient "reasoning…" indicator (toggled by the `thinking` comm
        # event in bonitoagents.js). Hidden until an agent thought is in flight.
        DOM.div("💭 reasoning…", DOM.span(class="bt-thinking-count"); class="bt-thinking"),
        # Overscroll tail: empty space the user can scroll into below the
        # last message (~30% of the pane; JS sizes it from clientHeight).
        DOM.div(class="bt-messages-tail");
        class="bt-messages",
        onclick = chat_icon_click(session, model))

    # Init snapshot: comm events fired before this tab connected are gone, so
    # bake the CURRENT slash-command set into the connect call (a tab opened
    # after the session's first turn would otherwise have no autocomplete
    # until the next available_commands_update).
    # The last messages ride along too, so the transcript shows them the moment
    # the pane mounts instead of after two more round trips (count, then range).
    init_snapshot = Dict{String,Any}(
        "commands" => commands_event(shared(model).available_commands[])["items"],
        "tail"     => transcript_tail(model))
    # The chat module looks for the other widgets once it is connected, on a
    # microtask: by then the whole pane is in the document, wherever the layout
    # put them.
    # The transcript scrolls on BonitoWidgets' endless-list engine (`RowBlock`),
    # and its rows collapse with `Collapsible`, both handed to the chat so both
    # packages run the one copy.
    init_script = js"""
        Promise.all([$(ChatLib), $(BonitoWidgets.ROW_BLOCK_LIB), $(BonitoWidgets.COLLAPSIBLE_LIB)]).then(([lib, rows, collapsible]) =>
            lib.connect($(messages_container), $(model.comm), $(init_snapshot), rows.RowBlock, collapsible.Collapsible))
    """
    # The messages area + the taskbar share a positioning context so the
    # taskbar floats over the MESSAGES, anchored below the (variable-height)
    # header instead of on top of it. The rail positions itself in it too.
    return DOM.div(messages_container, taskbar,
        job_progress_view(session,job_book(model.state,model.project_id)),
        init_script; class = "bt-messages-wrap")
end
