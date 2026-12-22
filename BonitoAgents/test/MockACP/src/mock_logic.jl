# A drop-in replacement for the `claude-agent-acp` Node binary, written in
# Julia. Speaks the SAME JSON-RPC dialect over stdin/stdout: tests can point
# `BonitoAgents.LocalTransport`'s `agent_bin` at this script and exercise the
# full real-subprocess path — process spawn, stdin/stdout buffering, `kill`
# semantics, reader-loop EOF cascade — instead of an in-memory Channel
# mock. This is what `MockTransport` cannot do: it shorts the real
# transport teardown plumbing the restart pipeline depends on.
#
# Behaviour for `session/prompt` is selected by the `BT_MOCK_ACP_SCENARIO`
# env var, set by tests. `initialize`, `session/new`, `session/load`,
# `session/cancel` follow the real protocol so chat bring-up is identical.
#
# Scenarios (all chunks are short — tests assert on prefixes, not lengths):
#
#   normal              — N agent chunks, then end_turn response.
#   normal_with_thought — emit thought_chunk(empty) before each agent
#                         chunk, then end_turn (exercises the thinking
#                         indicator pair-emit guarantee).
#   hang_after_chunks   — N agent chunks, then NEVER respond. Used to
#                         simulate the "session got wedged mid-stream"
#                         case the restart UI exists to recover from.
#   hang_in_thought     — one thought_chunk then never respond. Tests that
#                         `thinking=false` is emitted on restart even
#                         though the agent never sent a closing thought.
#   hang_in_tool        — one tool_call (status=pending) then never
#                         respond. Tests that the orphan sweep flips the
#                         tool to "failed" on restart.
#   crash               — exit(1) immediately after `session/prompt`
#                         (simulates an agent that died mid-turn). The
#                         reader-loop's EOF surfaces as session_alive=false.
#   ignore_cancel       — stream forever, ignore `session/cancel`. Lets a
#                         test prove the cancel-then-restart escalation
#                         works against an uncooperative agent.
#
# ── Badly-behaved cancel (the shapes that actually broke us) ────────────────
# Every cancel bug we shipped lived in the gap between "the client asked to
# stop" and "the agent finished stopping". The scenarios above are all polite:
# they break their loop on `cancelled[]` and answer `cancelled` immediately, so
# that gap is zero and the interesting states never occur. These three make it
# real.
#
#   cancel_orphan_tool  — open a tool, then on cancel answer `cancelled`
#                         WITHOUT ever sending a terminal frame for it. The
#                         real adapter does this when its interrupt floor
#                         elapses. A tool's update channel closes on its
#                         terminal frame and the chat's consumer BLOCKS
#                         draining it, so an orphan parks the renderer: the
#                         agent keeps talking and nothing shows up until a
#                         reload replays it.
#   slow_cancel         — keep streaming for BT_MOCK_ACP_CANCEL_DELAY_MS after
#                         the cancel before answering. Models
#                         claude-agent-acp's `DEFAULT_FORCE_CANCEL_GRACE_MS`
#                         (30 s) wait for the SDK to yield. The window a
#                         message can be typed into, and lost.
#   swallow_next_prompt — once cancelled, answer the NEXT prompt `end_turn`
#                         with no output at all, the way the adapter settles a
#                         turn queued during an interrupt ("no in-flight SDK
#                         work to interrupt"). The user's message vanishes.
#   cancel_pending_tool — announce a tool call `pending` (Claude still writing
#                         its input), and on cancel send what claude-agent-acp
#                         sends: the result (cost, origin human), THEN the
#                         call's `failed` close ("stopped before it ran"), THEN
#                         the `cancelled` answer. The close after the reply's
#                         end opened a turn nothing ended: the chat stayed busy
#                         until Force stop.
#
# Stdin EOF → exit(0). The `LocalTransport` close(); `kill` cycle relies on
# this: closing stdin makes us drop out of the dispatcher loop cleanly.

using JSON, Sockets

# Runtime config. This is a PACKAGE now (`julia -m MockACP`), so the spawner's
# env must be read when `main` RUNS, not at precompile — hence typed globals
# filled by `_configure!()` (called from `main`) rather than `const`s.
# Dispatcher mode (scenario = "dispatcher"): connect back to a TCP socket in the
# parent test process. Per `session/prompt` we send a single JSON object
# {"prompt": "..."} and the dispatcher streams back a list of events terminated
# by a line {"type":"end"} which carries the optional stopReason. Each event maps
# to one ACP frame.
SCENARIO::String        = "normal"
N_CHUNKS::Int           = 3
SESSION::String         = "s"
CHUNK_MS::Int           = 0
DISPATCHER_ADDR::String = ""
# When set (BT_MOCK_ACP_IGNORE_CANCEL=1), dispatcher mode keeps streaming despite
# a `session/cancel` — simulates a wedged agent that ignores cancel, so a test can
# exercise the chat's re-cancel → force-close escalation.
IGNORE_CANCEL::Bool     = false
# How long `slow_cancel` keeps streaming after `session/cancel` before it
# answers. The real floor is 30 s; tests want it short but non-zero.
CANCEL_DELAY_MS::Int    = 1500
# Refuse `session/load` unless the transcript sits under the cwd it is loaded
# in (see `transcript_path`). Declared here, before `_configure!` assigns it.
STRICT_LOAD::Bool       = false
# The number of the next tool call this session opens. ACP tool call ids are
# unique within a session (Claude's are `toolu_…`); counted from 1 in every
# prompt, a chat's second turn reused the first one's `tool-1`, and the chat
# delivered the second card's body into the first card (e2e:sidebar, now and
# then).
TOOL_SEQ::Int           = 1
const CONFIG_OPTIONS = Ref{Vector{Any}}(Any[])
const ACTIVE_PROMPTS = Ref(0)
# Requests this agent sent the client (an `ask` event), by JSON-RPC id: the
# dispatcher loop hands each response to the turn that waits on it.
const CLIENT_REPLIES = Dict{Int,Channel{Any}}()
const CLIENT_REPLIES_LOCK = ReentrantLock()
const NEXT_CLIENT_ID = Ref(1_000_000)
# A prompt the dispatcher is answering, and the tool call it waits on, if any.
mutable struct Answering
    tool::Union{Nothing,String}
end
# The prompts being answered right now. Claude Code takes a prompt that arrives
# during a turn in only at the next step, after the running tool returns
# (claude-agent-acp reports it inserted then), so an overlapping prompt or a
# steer waits while one of these has a tool out. Without the wait, a queued
# message started a second eval while the turn's first was still running.
const ANSWERING = Set{Answering}()
tool_out() = any(a -> a.tool !== nothing, ANSWERING)
# The prompt whose answer a `hold` event keeps back, as claude-agent-acp holds the
# answer while a background subagent the prompt started or revived runs. The next
# prompt hands it off: `put!` asks the holder to answer, which then clears this.
const HELD = Ref{Union{Nothing,Channel{Nothing}}}(nothing)
take_tool_seq!() = (global TOOL_SEQ += 1; TOOL_SEQ - 1)

function _configure!()
    CONFIG_OPTIONS[] = if get(ENV, "BT_MOCK_ACP_SESSION_CONFIG", "") == "1"
        second = get(ENV, "BT_MOCK_ACP_VARIANT", "") == "second"
        names = second ? ("Gamma", "Delta") : ("Alpha", "Beta")
        Any[Dict("id" => "model", "name" => "Model", "category" => "model", "type" => "select",
            "currentValue" => lowercase(first(names)),
            "options" => [Dict("value" => lowercase(n), "name" => n) for n in names]),
            Dict("id" => "mode", "name" => "Permissions", "category" => "mode", "type" => "select",
            "currentValue" => "review", "options" => [Dict("value" => "review", "name" => "Auto review"),
                Dict("value" => "full", "name" => "Full access")])]
    elseif get(ENV, "BT_MOCK_ACP_MANY_CHOICES", "") == "1"
        Any[many_choice_model_option()]
    else
        Any[]
    end
    global SCENARIO        = String(get(ENV, "BT_MOCK_ACP_SCENARIO", "normal"))
    global N_CHUNKS        = parse(Int, String(get(ENV, "BT_MOCK_ACP_CHUNKS",  "3")))
    global SESSION         = String(get(ENV, "BT_MOCK_ACP_SESSION", "s"))
    global CHUNK_MS        = parse(Int, String(get(ENV, "BT_MOCK_ACP_CHUNK_MS", "0")))
    global DISPATCHER_ADDR = String(get(ENV, "BT_MOCK_ACP_DISPATCHER", ""))
    global IGNORE_CANCEL   = get(ENV, "BT_MOCK_ACP_IGNORE_CANCEL", "") == "1"
    global CANCEL_DELAY_MS = parse(Int, String(get(ENV, "BT_MOCK_ACP_CANCEL_DELAY_MS", "1500")))
    # Advertise a config option with MORE choices than the client's searchable-
    # dropdown threshold, so the model picker renders as `.bt-msearch` instead of
    # a native <select>. Opt-in: every other suite asserts against the plain
    # pills, and a real agent only reports this many models for some providers.
    global MANY_CHOICES    = get(ENV, "BT_MOCK_ACP_MANY_CHOICES", "") == "1"
    # Behave like Claude Code about WHERE a session lives: `session/load` only
    # succeeds when the transcript for that session sits under the encoded cwd
    # it is asked to load in (see `transcript_path`). Opt-in: the resume suites
    # bind ids the mock never created, and keep the unconditional ack.
    global STRICT_LOAD     = get(ENV, "BT_MOCK_ACP_STRICT_LOAD", "") == "1"
    return nothing
end

# The mock's "transcript": the same per-cwd layout Claude Code keeps under
# `~/.claude/projects/<encoded cwd>/<session id>.jsonl`, here under `~/.mockacp`
# (`AgentProviders.session_state_format(MockAgent())`), so "continue this chat
# on another worker" — which moves that file and rewrites its recorded cwd — is
# testable end to end without a real agent. Written on session/new while
# `STRICT_LOAD` is set.
transcript_path(cwd::AbstractString, sid::AbstractString) =
    joinpath(homedir(), ".mockacp", "projects",
             replace(String(cwd), r"[^A-Za-z0-9]" => "-"), String(sid) * ".jsonl")
function write_transcript!(cwd::AbstractString)
    isempty(cwd) && return nothing
    path = transcript_path(cwd, SESSION)
    mkpath(dirname(path))
    open(path, "w") do io
        println(io, JSON.json(Dict("type" => "user", "cwd" => String(cwd),
                                   "sessionId" => SESSION, "version" => "mock")))
    end
    return nothing
end

# Flushing line writer: the real claude-agent-acp emits each frame as one
# line + flush; mirror it so the reader-loop in `ACP.Connection` sees
# frames promptly under tests. Default `stdout` write is line-buffered
# when wired to a terminal but block-buffered to a pipe; explicit flush
# avoids 8 kB delays.
emit(d::AbstractDict) = (println(stdout, JSON.json(d)); flush(stdout); nothing)

upd(kind::AbstractString, payload::AbstractDict) = emit(Dict(
    "jsonrpc" => "2.0", "method" => "session/update",
    "params"  => Dict("sessionId" => SESSION,
                      "update"    => merge(Dict("sessionUpdate" => kind), payload))))

# `id`: the chunk's `messageId`, which claude-agent-acp puts on every piece of a
# message (live and on replay); `nothing` sends none.
text_chunk(kind, text, id) = upd(kind, merge(
    Dict{String,Any}("content" => Dict("type" => "text", "text" => text)),
    id === nothing ? Dict{String,Any}() : Dict{String,Any}("messageId" => id)))
agent_chunk(text; id = nothing)   = text_chunk("agent_message_chunk", text, id)
user_chunk(text; id = nothing)    = text_chunk("user_message_chunk", text, id)
thought_chunk(text; id = nothing) = text_chunk("agent_thought_chunk", text, id)

# A context compaction, as claude-agent-acp reports it to a client with the
# `session.compaction` capability (TestKit's `compaction`).
function compaction_update(ev::AbstractDict)
    fields = Dict{String,Any}("compactionId" => String(get(ev, "id", "compaction-1")),
                              "status" => String(get(ev, "status", "completed")))
    summary = String(get(ev, "summary", ""))
    isempty(summary) || (fields["summary"] = [Dict("type" => "text", "text" => summary)])
    err = String(get(ev, "error", ""))
    isempty(err) || (fields["error"] = err)
    upd("compaction_update", fields)
end
tool_call(status; id = "tc1", kind = "execute", title = "mock tool",
          extra = Dict{String,Any}()) = upd("tool_call",
    merge(Dict{String,Any}(
        "toolCallId" => id, "kind" => kind,
        "title" => title, "status" => status), extra))

# `tool_call_update` is the partial-update variant the agent emits to flip
# an existing tool's status / content without restating its identity.
tool_call_update(id, fields::AbstractDict) = upd("tool_call_update",
    merge(Dict{String,Any}("toolCallId" => id), fields))

# TodoWrite tool emits content as a JSON-encoded list of `{content, status,
# activeForm}` entries. The chat side parses it into `TodoListMsg`.
todo_write_content(entries::Vector) = [Dict(
    "type" => "text",
    "text" => JSON.json(Dict("todos" => entries)))]

todo_write(entries::Vector; id = "todo1", status = "completed") = upd("tool_call",
    Dict("toolCallId" => id, "kind"   => "edit",
         "title"      => "TodoWrite", "status" => status,
         "content"    => todo_write_content(entries)))

# Pack the dispatcher's content specs into ACP content blocks. A `diff` spec
# becomes a DiffContent, an `image` one an ImageContent (base64 bytes, the shape
# claude-agent-acp ships for a Read of a picture), everything else a text block
# in the `type:"content"` envelope (TextContent). Used by the generic `tool` /
# `tool_update` events.
pack_tool_content(items) = Any[pack_block(Val(Symbol(get(c, "type", "text"))), c) for c in items]

pack_block(::Val{:diff}, c) =
    Dict{String,Any}("type" => "diff", "path" => String(c["path"]),
                     "oldText" => String(get(c, "old", "")),
                     "newText" => String(get(c, "new", "")))
pack_block(::Val{:image}, c) =
    Dict{String,Any}("type" => "content",
                     "content" => Dict("type" => "image", "data" => String(c["data"]),
                                       "mimeType" => String(c["mimeType"])))
pack_block(::Val, c) =
    Dict{String,Any}("type" => "content",
                     "content" => Dict("type" => "text", "text" => String(c["text"])))

# The `_meta` envelope claude-agent-acp stamps on every forwarded SUBAGENT
# update: the parent Task's tool_use id. Used by the sub_text / sub_tool
# dispatcher events.
sub_meta(ev::AbstractDict) =
    Dict{String,Any}("claudeCode" =>
        Dict{String,Any}("parentToolUseId" => String(ev["parent"])))

resp(id, result) =
    id === nothing ? nothing : emit(Dict("jsonrpc" => "2.0", "id" => id, "result" => result))

# Send the client a request, as an agent asks its user, and wait for the answer:
# the response frame, with its `result` or `error`.
function client_request(method::AbstractString, params)
    ch = Channel{Any}(1)
    id = lock(CLIENT_REPLIES_LOCK) do
        NEXT_CLIENT_ID[] += 1
        CLIENT_REPLIES[NEXT_CLIENT_ID[]] = ch
        NEXT_CLIENT_ID[]
    end
    emit(Dict("jsonrpc" => "2.0", "id" => id, "method" => String(method), "params" => params))
    return take!(ch)
end

resp_error(id, code, message) =
    emit(Dict("jsonrpc" => "2.0", "id" => id,
              "error" => Dict("code" => code, "message" => message)))

# Per-prompt sleep helper: zero-cost in normal scenarios, configurable for
# the "stress timing" tests that want pacing in the stream.
pause() = CHUNK_MS > 0 && sleep(CHUNK_MS / 1000)

# Track whether the agent is currently honoring cancel — toggled by the
# `session/cancel` handler (also drives "ignore_cancel" which clears it).
# PER-PROMPT: `session/prompt` clears it, so a streaming loop that watches it
# runs afresh for each turn.
const cancelled = Ref(false)

# Whether a cancel has EVER been seen. Sticky, precisely because `cancelled` is
# not: a scenario about what happens to prompts sent AFTER an interrupt cannot
# ask `cancelled[]`, which the arriving prompt has already cleared. That is what
# broke `swallow_next_prompt` — it read `cancelled[]` to decide whether to
# swallow, so the very prompt it was meant to swallow had reset the flag and it
# took the streaming branch instead, looping forever on a cancel that was never
# coming. The chat then stayed legitimately busy and the suite blamed the
# product (`e2e:cancel_misbehaving`'s "chat is usable again" timeout).
const INTERRUPTED = Ref(false)

# Drive ONE `session/prompt`. The dispatcher catches throws so a scenario
# can `exit(1)` to simulate a crash without crashing the dispatcher first.
function handle_prompt(prompt_id, scenario::AbstractString; prompt_text = LAST_PROMPT[])
    # `remote_control_notice` differs only once a session is set up.
    if scenario in ("normal", "remote_control_notice")
        for i in 1:N_CHUNKS
            cancelled[] && break
            agent_chunk("chunk$i "); pause()
        end
        resp(prompt_id, Dict("stopReason" =>
                             cancelled[] ? "cancelled" : "end_turn"))
    elseif scenario == "normal_with_thought"
        for i in 1:N_CHUNKS
            cancelled[] && break
            thought_chunk("")   # redacted — exercises the thinking-on/off pair
            agent_chunk("chunk$i "); pause()
        end
        resp(prompt_id, Dict("stopReason" =>
                             cancelled[] ? "cancelled" : "end_turn"))
    elseif scenario == "hang_after_chunks"
        for i in 1:N_CHUNKS
            agent_chunk("chunk$i "); pause()
        end
        # Sit forever waiting for kill / stdin EOF.
        while true
            sleep(1.0)
        end
    elseif scenario == "hang_in_thought"
        thought_chunk("")
        while true
            sleep(1.0)
        end
    elseif scenario == "hang_in_tool"
        tool_call("pending")
        while true
            sleep(1.0)
        end
    elseif scenario == "todo_hang"
        # Emit a TodoWrite with one in-progress + one pending entry, then
        # hang. Exercises restart-while-live-plan: the plan stays in
        # msgs_store, the JS taskbar shows it (`bt-plan-live`), and the
        # orphan sweep on restart must close it (finished_at set) so a
        # fresh agent's first TodoWrite starts a new plan instead of
        # absorbing into the dead one.
        emit(Dict("jsonrpc" => "2.0", "method" => "session/update", "params" => Dict(
            "sessionId" => SESSION,
            "update" => Dict(
                "sessionUpdate" => "tool_call",
                "toolCallId" => "todo1", "kind" => "edit",
                "title"  => "TodoWrite", "status" => "completed",
                "_meta"  => Dict("claudeCode" => Dict("toolName" => "TodoWrite")),
                "rawInput" => Dict("todos" => [
                    Dict("content" => "Step 1", "priority" => "high", "status" => "in_progress"),
                    Dict("content" => "Step 2", "priority" => "high", "status" => "pending")])))))
        while true
            sleep(1.0)
        end
    elseif scenario == "bg_bash_hang"
        # Background bash via two frames: the initial `tool_call` opens
        # the bubble with status="pending" so the per-tool snap channel
        # stays open, then a `tool_call_update` ships the "completed"
        # status WITH Claude Code's "Command running in background with ID: …"
        # content snap — that's what the chat-side update loop iterates
        # to push the bash into the taskbar. (One frame with status=completed
        # closes the channel synchronously with no snap delivered, so the
        # detection loop never runs.) Then hang without finishing the
        # prompt — restart must leave the bg bubble intact (worker owns
        # the shell, not the ACP session).
        emit(Dict("jsonrpc" => "2.0", "method" => "session/update", "params" => Dict(
            "sessionId" => SESSION,
            "update" => Dict(
                "sessionUpdate" => "tool_call",
                "toolCallId" => "bash1", "kind" => "execute",
                "title"  => "Bash", "status" => "pending",
                "_meta"  => Dict("claudeCode" => Dict("toolName" => "Bash")),
                "rawInput" => Dict(
                    "command" => "sleep 10; echo done",
                    "run_in_background" => true,
                    "description" => "mock background bash")))))
        # IMPORTANT: tool-call CONTENT items use the `{type:"content",
        # content:{type:"text", text:"…"}}` envelope, NOT `{type:"text",
        # text:"…"}`. `parse_tool_content_item` peels the inner block via
        # `parse_content_block`; a bare `type:"text"` falls through to a
        # placeholder string and the "written to:" detection misses.
        emit(Dict("jsonrpc" => "2.0", "method" => "session/update", "params" => Dict(
            "sessionId" => SESSION,
            "update" => Dict(
                "sessionUpdate" => "tool_call_update",
                "toolCallId" => "bash1",
                "status"  => "completed",
                "content" => [Dict("type"    => "content",
                                   "content" => Dict("type" => "text",
                                                     "text" => "Command running in background with ID: bash1. Output is being written to: /tmp/mock-bg.log"))]))))
        while true
            sleep(1.0)
        end
    elseif scenario == "multi_tool"
        # Two tools, sequential. Exercises the multi-tool turn coalescer
        # AND the orphan sweep — if a restart lands here mid-stream we
        # want EVERY non-terminal pill failed, not just the last.
        tool_call("pending"; id = "tc-a", title = "tool A")
        tool_call_update("tc-a", Dict("status" => "completed"))
        tool_call("pending"; id = "tc-b", title = "tool B")
        # Don't close the second — let the test exercise both:
        # - if `n_chunks > 0`, the next iteration completes it
        # - if the test fires restart here, "tc-b" should land failed
        for i in 1:N_CHUNKS
            agent_chunk("a$i "); pause()
        end
        tool_call_update("tc-b", Dict("status" => "completed"))
        resp(prompt_id, Dict("stopReason" => "end_turn"))
    elseif scenario == "cancel_orphan_tool"
        # A tool is running when the stop lands, and it NEVER reports terminal.
        tool_call("in_progress"; id = "orphan-1", title = "long tool")
        while !cancelled[]
            sleep(0.05)
        end
        # Deliberately no `tool_call_update` for orphan-1 — that is the whole
        # point. Keep TALKING first, THEN answer: these chunks arrive while the
        # client is still parked on the orphan's stream, so they only ever reach
        # the screen if the response's boundary releases it. A client that never
        # releases shows none of this, which is exactly what the test asserts.
        for i in 1:3
            agent_chunk("after-cancel$i "); sleep(0.05)
        end
        resp(prompt_id, Dict("stopReason" => "cancelled"))
    elseif scenario == "cancel_pending_tool"
        # The frames after the cancel, in the order of the real adapter
        # (AgentClientProtocol/test/fixtures/claude_cancel_pending_tool_wire.jsonl).
        id = "toolu_pending_$(take_tool_seq!())"
        tool_call("pending"; id, title = "Terminal")
        while !cancelled[]
            sleep(0.05)
        end
        emit_usage(Dict{String,Any}("used" => 32252, "size" => 1000000, "cost" => 0.31,
                                    "origin" => "human"))
        tool_call_update(id, Dict{String,Any}("status" => "failed", "content" => pack_tool_content(
            [Dict("text" => "Claude stopped this tool call before it ran.")])))
        resp(prompt_id, Dict("stopReason" => "cancelled"))
    elseif scenario == "slow_cancel"
        # Stream until cancelled, then keep going for the grace window before
        # answering — the adapter's interrupt floor, where a typed message can
        # be swallowed.
        # Paced deliberately: `pause()` is a no-op at the default CHUNK_MS=0, and
        # an unpaced loop floods the socket faster than the client can drain,
        # which tests the buffer rather than the cancel.
        i = 0
        while !cancelled[]
            i += 1; agent_chunk("pre$i "); sleep(0.1)
        end
        t0 = time()
        while time() - t0 < CANCEL_DELAY_MS / 1000
            agent_chunk("winddown "); sleep(0.1)
        end
        resp(prompt_id, Dict("stopReason" => "cancelled"))
    elseif scenario == "swallow_next_prompt"
        # First prompt streams and honors the cancel. EVERY later prompt is
        # answered `end_turn` with no output — the adapter settling a turn that
        # was queued while it was interrupting. Keys on the STICKY latch: the
        # per-prompt `cancelled` was cleared by this very prompt's arrival.
        if INTERRUPTED[]
            resp(prompt_id, Dict("stopReason" => "end_turn"))
        else
            i = 0
            while !cancelled[]
                i += 1; agent_chunk("work$i "); sleep(0.1)
            end
            resp(prompt_id, Dict("stopReason" => "cancelled"))
        end
    elseif scenario == "crash"
        # Mimic an agent that segfaulted mid-turn: no response, just exit.
        exit(1)
    elseif scenario == "ignore_cancel"
        i = 0
        # NOTE: deliberately doesn't observe `cancelled[]` — that's the
        # whole point of this scenario. Sits looping until killed.
        while true
            i += 1
            agent_chunk("loop$i ")
            pause()
        end
    elseif scenario == "dispatcher"
        # Ask the parent test process what to emit for this prompt. The
        # dispatcher TCP server in TestServer translates the user's
        # `agent::Function` into a stream of typed events; we map each
        # event to one ACP frame. This is the path real e2e tests take
        # to swap claude-agent-acp with a test-process responder while
        # keeping the entire LocalTransport spawn/wire path real.
        run_dispatcher_prompt(prompt_id; prompt_text)
    else
        error("unknown BT_MOCK_ACP_SCENARIO: $(scenario)")
    end
end

# Dispatcher mode plumbing ─────────────────────────────────────────────────
# Open one TCP connection on startup; reuse for every prompt. The
# dispatcher protocol is line-delimited JSON in both directions:
#
#   client → server: {"prompt": "<text>"}              (one line per prompt)
#   server → client: stream of {"type":"text|edit|bash|thought|end", ...}
#                    until the server sends `{"type":"end", ...}`.
#
# The `end` event optionally carries `stopReason` (default "end_turn") which
# we forward as the `session/prompt` response.
const DISPATCHER_SOCK = Ref{Union{Nothing, Sockets.TCPSocket}}(nothing)

function ensure_dispatcher!()
    DISPATCHER_SOCK[] === nothing || isopen(DISPATCHER_SOCK[]) || (DISPATCHER_SOCK[] = nothing)
    DISPATCHER_SOCK[] === nothing || return DISPATCHER_SOCK[]
    isempty(DISPATCHER_ADDR) &&
        error("scenario=dispatcher requires BT_MOCK_ACP_DISPATCHER=host:port")
    host, port_str = rsplit(DISPATCHER_ADDR, ":"; limit = 2)
    DISPATCHER_SOCK[] = Sockets.connect(host, parse(Int, port_str))
    return DISPATCHER_SOCK[]
end

# Context/cost telemetry — the shape claude-agent-acp ≥ 0.44 emits after every
# assistant message, tagged with the cycle's origin at a cycle's result.
function emit_usage(ev::AbstractDict)
    fields = Dict{String,Any}("used" => get(ev, "used", 0),
                              "size" => get(ev, "size", 0))
    haskey(ev, "cost") && (fields["cost"] =
        Dict("amount" => ev["cost"], "currency" => "USD"))
    meta = Dict{String,Any}()
    haskey(ev, "origin") && (meta["_claude/origin"] = Dict("kind" => String(ev["origin"])))
    # claude-agent-acp's estimate while the model thinks (patched, or upstream).
    haskey(ev, "thinking_tokens") && (meta["_claude/thinkingTokens"] = ev["thinking_tokens"])
    isempty(meta) || (fields["_meta"] = meta)
    upd("usage_update", fields)
    return nothing
end

# One BETWEEN-TURN frame (the `post_turn` event's payload, emitted after the
# prompt response — like the real agent streaming a bg subagent's activity and
# its auto-wake announcement after end_turn). Supports the shapes the
# between-turn wire actually carries (fixtures/bg_subagent_wire.jsonl):
# untagged text, tagged sub_text/sub_tool, and the usage that ends the agent's
# own turn. `recorded` replays any captured update as it was.
function emit_post_event(ev::AbstractDict)
    et = String(get(ev, "type", ""))
    if et == "text"
        agent_chunk(String(ev["text"]))
    elseif et == "compaction"
        compaction_update(ev)       # the adapter compacting an idle session
    elseif et == "usage"
        emit_usage(ev)
    elseif et == "recorded"
        # A captured frame's update, verbatim (TestKit's `recorded`).
        u = ev["update"]
        upd(String(u["sessionUpdate"]), Dict{String,Any}(k => v for (k, v) in u if k != "sessionUpdate"))
    elseif et == "sub_text"
        upd("agent_message_chunk", Dict{String,Any}(
            "content" => Dict("type" => "text", "text" => String(ev["text"])),
            "_meta"   => sub_meta(ev)))
    elseif et == "sub_tool"
        tid = String(get(ev, "id", "post-subtool"))
        if Bool(get(ev, "update", false))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid,
                "status" => String(get(ev, "status", "completed")),
                "_meta"  => sub_meta(ev)))
        else
            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => String(get(ev, "kind", "execute")),
                "title" => String(get(ev, "title", "sub tool")),
                "status" => String(get(ev, "status", "in_progress")),
                "_meta"  => sub_meta(ev)))
        end
    end
    return nothing
end

# session/load replay via the dispatcher: ask the test process for the
# session's scripted history ({"replay": sid}) and emit each event as one
# session/update frame — user/agent turns land whole (one chunk per turn, the
# shape `replay_history`'s coalescer expects between message-kind switches).
# Terminated by the dispatcher's {"type":"end"} line; no prompt response here
# (the caller acks session/load itself).
function run_dispatcher_replay()
    sock = ensure_dispatcher!()
    println(sock, JSON.json(Dict("replay" => SESSION)))
    flush(sock)
    next_tool_id = 1
    next_msg_id = 1
    while !eof(sock)
        line = try readline(sock) catch e; e isa Base.IOError || rethrow(); break end   # TestKit hung up
        isempty(line) && continue
        ev = JSON.parse(line)
        et = String(get(ev, "type", ""))
        # Every replayed event is a whole message of its own, with its own id,
        # as claude-agent-acp's replay sends them.
        msg_id = "replay-msg-$(next_msg_id)"
        next_msg_id += 1
        if et == "user"
            user_chunk(String(ev["text"]); id = msg_id)
        elseif et == "text"
            agent_chunk(String(ev["text"]); id = msg_id)
        elseif et == "thought"
            thought_chunk(String(ev["text"]); id = msg_id)
        elseif et == "compaction"
            compaction_update(ev)
        elseif et == "tool"
            tool_call(String(get(ev, "status", "completed"));
                      id    = String(get(ev, "id", "replay-tc$(next_tool_id)")),
                      kind  = String(get(ev, "kind", "execute")),
                      title = String(get(ev, "title", "replayed tool")))
            next_tool_id += 1
        elseif et == "end"
            break
        end
    end
    return nothing
end

function run_dispatcher_prompt(prompt_id; prompt_text = LAST_PROMPT[])
    # Steering opens overlapping prompts. Each must read its own script;
    # concurrent readers on the shared replay socket steal each other's events.
    host, port = rsplit(DISPATCHER_ADDR, ":"; limit=2)
    sock = Sockets.connect(host, parse(Int, port))
    me = Answering(nothing)
    push!(ANSWERING, me)
    try
    # Pull the user's prompt text out of the original message — the
    # dispatcher loop already parsed it, but we don't have it here. The
    # test process keys its agent fn on whatever the user typed; carry
    # the last seen prompt text in this Ref. Set by the dispatcher loop.
    if get(ENV, "BT_MOCK_ACP_SESSION_CONFIG", "") == "1"
        mode = only(o["currentValue"] for o in CONFIG_OPTIONS[] if o["id"] == "mode")
        prompt_text *= " (effective permissions: $mode)"
    end
    # The environment our MCP server's launch entry carries (the worker relay's
    # grant for this chat): the test process runs the MCP tools in-process, as
    # this chat's MCP server would.
    cfg = MCP_CONFIG[]
    mcp_env = cfg === nothing ? nothing :
        Dict(String(e["name"]) => String(e["value"]) for e in cfg["env"])
    println(sock, JSON.json(Dict("prompt" => prompt_text, "mcp_env" => mcp_env)))
    flush(sock)

    stop_reason = "end_turn"
    resp_meta = nothing   # the prompt response's `_meta` (`codex_failure`)
    post_blocks = Any[]   # `post_turn` events, emitted AFTER the prompt response
    holding = nothing     # this prompt's `HELD` channel while a `hold` keeps its answer
    while !eof(sock)
        # Cancel arriving mid-stream (set by the concurrently-running stdin
        # reader in `dispatch_loop`) ends the turn the way real claude does:
        # stop emitting further frames and resolve the prompt with
        # `stopReason: "cancelled"`. The chat side's `cancel!` has already
        # flipped its consumer into drain-mode, and the `cancelled` response
        # below is what actually unblocks `run_turn!`.
        #
        # We must still DRAIN this turn's remaining events off the socket
        # (without emitting them) up to and including the `{"type":"end"}`
        # the dispatcher always appends — otherwise the unread events sit in
        # the socket buffer, the dispatcher blocks writing them and never
        # reads the NEXT prompt line, and the follow-up turn would also read
        # this turn's stale tail. Draining keeps the persistent connection
        # clean for the next prompt.
        if cancelled[] && !IGNORE_CANCEL
            stop_reason = "cancelled"
            while !eof(sock)
                tail = try readline(sock) catch e; e isa Base.IOError || rethrow(); break end
                isempty(tail) && continue
                tev = JSON.parse(tail)
                String(get(tev, "type", "")) == "end" && break
            end
            break
        end
        line = try readline(sock) catch e; e isa Base.IOError || rethrow(); break end   # TestKit hung up
        isempty(line) && continue
        ev = JSON.parse(line)
        et = String(get(ev, "type", ""))
        if et == "text"
            agent_chunk(String(ev["text"]))
        elseif et == "thought"
            thought_chunk(String(ev["text"]))
        elseif et == "compaction"
            compaction_update(ev)
        elseif et == "sub_text"
            # A SUBAGENT's prose: the same agent_message_chunk frame as
            # `text`, but tagged with the parent Task's tool_use id via
            # `_meta.claudeCode.parentToolUseId` — exactly how
            # claude-agent-acp forwards subagent output (its acp-agent.js
            # stamps every forwarded subagent update with that meta).
            upd("agent_message_chunk", Dict{String,Any}(
                "content" => Dict("type" => "text", "text" => String(ev["text"])),
                "_meta"   => sub_meta(ev)))
        elseif et == "sub_tool"
            # A SUBAGENT's tool use: tool_call (announcement) or
            # tool_call_update (status flip on the announced id), tagged
            # like sub_text above.
            tid = String(get(ev, "id", "subtool-$(take_tool_seq!())"))
            if Bool(get(ev, "update", false))
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid,
                    "status" => String(get(ev, "status", "completed")),
                    "_meta"  => sub_meta(ev)))
            else
                upd("tool_call", Dict{String,Any}(
                    "toolCallId" => tid,
                    "kind"   => String(get(ev, "kind", "other")),
                    "title"  => String(get(ev, "title", "tool")),
                    "status" => String(get(ev, "status", "in_progress")),
                    "_meta"  => sub_meta(ev)))
            end
        elseif et == "edit"
            # Edit tool. Faithful to real claude-agent-acp (captured acp.jsonl):
            #   1. tool_call: rawInput {} (empty!), status "pending", GENERIC title
            #      "Edit", kind "edit", content [].
            #   2. tool_call_update: rawInput streams {file_path,old_string,
            #      new_string,replace_all}, title becomes DESCRIPTIVE ("Edit <path>"),
            #      and the diff content rides along. ACP merges the rawInput → the
            #      ✎ editable path-link affordance materialises here, not upfront.
            #   3. tool_call_update: status "completed".
            tid = String(get(ev, "id", "edit-$(take_tool_seq!())"))
            path = String(get(ev, "path", "/unknown"))
            old_text = String(get(ev, "old", ""))
            new_text = String(get(ev, "new", ""))
            meta = Dict("claudeCode" => Dict("toolName" => "Edit"))
            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "edit", "title" => "Edit",
                "status" => "pending", "rawInput" => Dict{String,Any}(),
                "content" => Any[], "_meta" => meta))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "edit",
                "title" => "Edit $(basename(path))",
                "rawInput" => Dict{String,Any}("file_path" => path,
                    "old_string" => old_text, "new_string" => new_text,
                    "replace_all" => false),
                "content" => [Dict{String,Any}(
                    "type" => "diff", "path" => path,
                    "oldText" => old_text, "newText" => new_text)],
                "_meta" => meta))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "status" => "completed", "_meta" => meta))
        elseif et == "bash"
            # Bash tool. Faithful to real claude: tool_call opens with rawInput {},
            # status "pending", GENERIC title "Terminal", kind "execute"; a
            # tool_call_update streams rawInput {command,description}, the title
            # becomes the COMMAND, and the output content rides along; then complete.
            tid = String(get(ev, "id", "bash-$(take_tool_seq!())"))
            command = String(get(ev, "command", ""))
            meta = Dict("claudeCode" => Dict("toolName" => "Bash"))
            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "execute", "title" => "Terminal",
                "status" => "pending", "rawInput" => Dict{String,Any}(),
                "content" => Any[], "_meta" => meta))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "execute",
                "title" => isempty(command) ? "Terminal" : command,
                "rawInput" => Dict{String,Any}("command" => command, "description" => ""),
                "content" => [Dict{String,Any}(
                    "type" => "content",
                    "content" => Dict("type" => "text",
                                       "text" => String(get(ev, "output", ""))))],
                "_meta" => meta))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "status" => "completed", "_meta" => meta))
        elseif et == "worker_mcp_call"
            me.tool = String(get(ev, "id", "real-mcp"))
            emit_real_mcp_call(ev)
            me.tool = nothing
        elseif et == "bt_eval_open"
            # The dispatcher announces the eval BEFORE running it (mirrors real
            # claude: the tool opens, the args stream in on an update, and the
            # status stays PENDING for the whole MCP call — the real wire never
            # flips to in_progress while the tool runs; observed live. The old
            # in_progress frame here was mock-only fiction and masked a chat
            # bug that gated the live stdout tail on in_progress.
            # `bt_eval_result` below arrives when the eval finishes and
            # carries `opened => true` so the open frames aren't repeated.
            tid = String(ev["tool_id"])
            me.tool = tid
            code = String(get(ev, "code", ""))
            raw_input = Dict{String,Any}()
            isempty(code) || (raw_input["code"] = code)
            get(ev, "env_path", nothing) === nothing ||
                (raw_input["env_path"] = String(ev["env_path"]))
            haskey(ev, "timeout") && (raw_input["timeout"] = ev["timeout"])
            haskey(ev, "worker")  && (raw_input["worker"]  = String(ev["worker"]))
            # Every other argument of the call (background, run, runs, …), as
            # claude streams the full argument dict into rawInput.
            for (k, v) in get(ev, "args", Dict{String,Any}())
                haskey(raw_input, k) || v === nothing || (raw_input[String(k)] = v)
            end
            toolname = String(get(ev, "tool", "mcp__btworker__bt_julia_eval"))
            meta = Dict("claudeCode" => Dict("toolName" => toolname))
            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "other",
                "title" => toolname, "status" => "pending",
                "rawInput" => Dict{String,Any}(), "content" => Any[],
                "_meta" => meta))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "status" => "pending",
                "rawInput" => raw_input, "title" => toolname, "kind" => "other",
                "_meta" => meta))
        elseif et == "bt_eval_result"
            # MCP returned its content blocks; wrap each in ACP's `type:"content"`
            # envelope (TextContent/ImageContent expect that shape). The chat
            # keys off `_meta.claudeCode.toolName == "mcp__btworker__bt_julia_eval"`
            # for the bt_julia_eval-specific rendering path; matches production.
            tid = String(ev["tool_id"])
            code = String(ev["code"])
            raw_input = Dict{String,Any}("code" => code)
            ev["env_path"] === nothing || (raw_input["env_path"] = String(ev["env_path"]))
            # Mirror EXACTLY what real claude-agent-acp emits for an MCP tool
            # (verified against captured acp.jsonl for `mcp__julia__julia_eval`):
            #   1. tool_call: rawInput {} (empty!), status "pending", kind "other",
            #      title = the RAW `mcp__<server>__<tool>` name (the chat prettifies
            #      it), content [].  Claude does NOT know/ship the MCP args yet.
            #   2. tool_call_update: rawInput streams the FULL args (code/env/…) —
            #      ACP merges it into the live MCPCall (drives the eval extras).
            #   3. tool_call_update: status "completed" (or "failed") + content.
            # A title/kind/upfront-rawInput mock would mask the prettify + merge +
            # finalize paths a real user exercises.
            toolname = String(get(ev, "tool", "mcp__btworker__bt_julia_eval"))
            meta = Dict("claudeCode" => Dict("toolName" => toolname))
            if !Bool(get(ev, "opened", false))
                upd("tool_call", Dict{String,Any}(
                    "toolCallId" => tid, "kind" => "other",
                    "title" => toolname, "status" => "pending",
                    "rawInput" => Dict{String,Any}(), "content" => Any[],
                    "_meta" => meta))
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => "pending",
                    "rawInput" => raw_input, "title" => toolname, "kind" => "other",
                    "_meta" => meta))
            end
            if Bool(get(ev, "is_error", false))
                # Real claude-agent-acp ships a FAILED MCP tool's result as ONE
                # fused `rawOutput` STRING with NO content blocks (verified on
                # acp.jsonl) — mirror that shape so the suite exercises the
                # chat's rawOutput→content normalization, not a tidier fiction.
                fused = join(String[String(get(c, "text", ""))
                                    for c in get(ev, "content", Any[])
                                    if get(c, "type", "") == "text"], "\n")
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => "failed",
                    "rawOutput" => fused, "_meta" => meta))
            else
                packed = Any[]
                for c in get(ev, "content", Any[])
                    push!(packed, Dict{String,Any}("type" => "content", "content" => c))
                end
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => "completed",
                    "content" => packed, "_meta" => meta))
            end
            # After its result frame: a waiting prompt goes in only once the
            # client has the result, as with the real adapter.
            me.tool = nothing
        elseif et == "kimi_tool"
            # A tool call in KIMI's wire dialect rather than claude's. Captured
            # verbatim from kimi 0.29.2 (see AgentClientProtocol/test/fixtures/
            # kimi_*.jsonl); the differences that matter to the chat are:
            #
            #   • NO `_meta.claudeCode` envelope anywhere — the tool's identity
            #     is the ACP `title` on the OPENING frame only.
            #   • That title is then REPLACED by a human sentence ("Running:
            #     echo hi") on a later frame, so a consumer that re-reads it
            #     loses the name.
            #   • The arguments STREAM as growing `content` text (partial JSON),
            #     and `rawInput` appears only once, near the end.
            #
            # Claude's shape is emitted by every other event here, so both live
            # side by side and the chat has to handle each.
            tid  = String(get(ev, "id", "ktool-$(take_tool_seq!())"))
            name = String(ev["name"])
            kind = String(get(ev, "kind", "other"))
            args = Dict{String,Any}(get(ev, "args", Dict{String,Any}()))
            args_json = JSON.json(args)
            text_block(s) = Any[Dict{String,Any}(
                "type" => "content", "content" => Dict("type" => "text", "text" => s))]

            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => kind,
                "title" => name, "status" => "pending",
                "content" => text_block("")))
            # Partial-JSON prefixes, the way kimi types the arguments out. A few
            # cut points are enough to prove none of them leak into the output.
            n = lastindex(args_json)
            for frac in (0.25, 0.5, 0.75)
                cut = thisind(args_json, max(1, floor(Int, n * frac)))
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => "in_progress",
                    "content" => text_block(args_json[1:cut])))
                pause()
            end
            # The one frame that carries `rawInput` — and swaps in a human title.
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid, "status" => "in_progress", "kind" => kind,
                "title" => String(get(ev, "human_title", "Running $name")),
                "rawInput" => args, "content" => text_block(args_json)))
            upd("tool_call_update", Dict{String,Any}(
                "toolCallId" => tid,
                "status" => String(get(ev, "status", "completed")),
                "content" => pack_tool_content(get(ev, "content", Any[]))))
        elseif et == "codex_tool"
            # A tool call in CODEX's wire dialect. Captured verbatim from
            # @agentclientprotocol/codex-acp 1.11.0 (see
            # AgentClientProtocol/test/fixtures/codex_*.jsonl); it breaks in a
            # different place than kimi:
            #
            #   • It names NO tool anywhere — no `_meta.claudeCode`, and its
            #     titles are display strings (a shell call is titled with the
            #     command line itself, spaces and all).
            #   • An MCP call is WRAPPED: `rawInput` is
            #     {server, tool, arguments} and the title is `mcp.<server>.<tool>`.
            #   • The RESULT never appears as content — an MCP call reports
            #     `rawOutput.result` (the MCP CallToolResult) or
            #     `rawOutput.error`, a shell call `rawOutput.formatted_output`,
            #     and a shell call's opening content is a bare `terminal`
            #     pointer we never subscribe to.
            tid    = String(get(ev, "id", "cxtool-$(take_tool_seq!())"))
            args   = Dict{String,Any}(get(ev, "args", Dict{String,Any}()))
            status = String(get(ev, "status", "completed"))
            server = get(ev, "server", nothing)
            if server !== nothing
                # MCP call: the envelope rides BOTH frames, and the terminal
                # frame carries no `_meta` at all.
                tool  = String(ev["tool"])
                envelope = Dict{String,Any}("server" => String(server),
                                            "tool" => tool, "arguments" => args)
                upd("tool_call", Dict{String,Any}(
                    "toolCallId" => tid, "kind" => "execute",
                    "title" => "mcp.$(server).$(tool)", "status" => "in_progress",
                    "rawInput" => envelope,
                    "_meta" => Dict{String,Any}("is_mcp_tool_call" => true)))
                pause()
                # Success AND tool-reported failure both come back as a normal
                # `CallToolResult` under `result` — a bt_julia_eval that raised
                # is still a COMPLETED call whose content is the stacktrace
                # (verified: codex_mcp_tool_error.jsonl). `error` is reserved
                # for a failure at the MCP layer itself.
                err = get(ev, "error", nothing)
                rout = err === nothing ?
                    Dict{String,Any}("result" => Dict{String,Any}(
                                         "content" => [Dict{String,Any}("type" => "text",
                                                                        "text" => String(t))
                                                       for t in get(ev, "output", String[])],
                                         "structuredContent" => nothing,
                                         "_meta" => Dict{String,Any}("elapsed_s" => 0.26,
                                                                     "status" => "completed")),
                                     "error" => nothing) :
                    Dict{String,Any}("result" => nothing,
                                     "error" => Dict{String,Any}("message" => String(err)))
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => status,
                    "rawInput" => envelope, "rawOutput" => rout))
            else
                # Shell call: title IS the command, output only in rawOutput.
                cmd = String(ev["command"])
                upd("tool_call", Dict{String,Any}(
                    "toolCallId" => tid, "kind" => "execute",
                    "title" => cmd, "status" => "in_progress",
                    "content" => [Dict{String,Any}("type" => "terminal",
                                                   "terminalId" => tid)],
                    "rawInput" => Dict{String,Any}("command" => cmd,
                                                   "cwd" => String(get(ev, "cwd", pwd())))))
                pause()
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => status,
                    "rawOutput" => Dict{String,Any}(
                        "formatted_output" => String(get(ev, "output", "")),
                        "exit_code" => Int(get(ev, "exit_code", 0)))))
            end
        elseif et == "codex_image"
            # Codex's image VIEW: a `resource_link` naming a file on the worker,
            # not the bytes. Frame shape copied from the real capture in
            # AgentClientProtocol/test/fixtures/codex_image_view.jsonl —
            # claude/kimi send `ImageContent` instead, so this is the only
            # dialect that makes the chat go and fetch the file.
            tid  = String(get(ev, "id", "cximg-$(take_tool_seq!())"))
            path = String(ev["path"])
            upd("tool_call", Dict{String,Any}(
                "toolCallId" => tid, "kind" => "read",
                "title" => "View Image $(path)", "status" => "completed",
                "content" => [Dict{String,Any}("type" => "content",
                    "content" => Dict{String,Any}("type" => "resource_link",
                                                  "name" => path, "uri" => path))],
                "locations" => [Dict{String,Any}("path" => path)],
                "rawInput" => Dict{String,Any}("path" => path)))
        elseif et == "tool"
            # Generic tool call of any kind (edit/search/execute/other). Opens
            # the bubble, then (unless complete=false) ships content + a final
            # status. Set complete=false to leave it live for `tool_update`s.
            tid = String(get(ev, "id", "tool-$(take_tool_seq!())"))
            open = Dict{String,Any}(
                "toolCallId" => tid, "kind" => String(get(ev, "kind", "other")),
                "title" => String(get(ev, "title", "tool")),
                "status" => String(get(ev, "open_status", "in_progress")))
            haskey(ev, "tool_name") &&
                (open["_meta"] = Dict("claudeCode" => Dict("toolName" => String(ev["tool_name"]))))
            haskey(ev, "raw_input") && (open["rawInput"] = ev["raw_input"])
            upd("tool_call", open)
            if Bool(get(ev, "complete", true))
                upd("tool_call_update", Dict{String,Any}(
                    "toolCallId" => tid, "status" => String(get(ev, "status", "completed")),
                    "content" => pack_tool_content(get(ev, "content", Any[]))))
            end
        elseif et == "tool_update"
            fields = Dict{String,Any}("toolCallId" => String(ev["id"]))
            haskey(ev, "status")  && (fields["status"]  = String(ev["status"]))
            haskey(ev, "content") && (fields["content"] = pack_tool_content(ev["content"]))
            # Streamed tool input: the real arguments ride a later
            # tool_call_update; ACP merges this `rawInput` into the live
            # MCPCall/GenericTool so the eval extras + ✎ path hint materialise.
            haskey(ev, "raw_input") && (fields["rawInput"] = ev["raw_input"])
            # A terminal tool_call_update can carry a `rawOutput` STRING with NO
            # content (real claude-agent-acp for a completed Edit: the diff rode
            # earlier updates, the completed frame just has the "… updated
            # successfully …" rawOutput). The chat's ACP layer normalizes that.
            haskey(ev, "raw_output") && (fields["rawOutput"] = String(ev["raw_output"]))
            upd("tool_call_update", fields)
        elseif et == "todo"
            # Live plan/todo list. Real claude-agent-acp reports todos as
            # `plan` SessionUpdates (NOT TodoWrite tool_calls — that path is
            # inert on the chat side), so emit a `plan` update. Re-emitting
            # with the same set mutates the one live list in place; the chat
            # pins it to the taskbar until the turn ends or all items finish.
            upd("plan", Dict("entries" => get(ev, "entries", Any[])))
        elseif et == "session_notice"
            if SESSION_NOTICE_SUPPORTED[]
                upd("session_info_update", Dict("_meta" => Dict("jetbrains" => Dict(
                    "air" => Dict("version" => 1, "sessionFailure" => ev["record"])))))
            else
                upd("agent_message_chunk", Dict("content" => Dict("type" => "text",
                    "text" => "Warning: " * ev["record"]["title"])))
            end
        elseif et == "codex_compaction"
            # Codex compacting the conversation, in its wire dialect: a nameless
            # `think` tool tagged only by `_meta.jetbrains.air.contextCompaction`.
            # Captured from @agentclientprotocol/codex-acp 2.2.2
            # (AgentClientProtocol/test/fixtures/codex_usage_limit_compaction.jsonl).
            # A compaction that FAILS never gets a closing update, so
            # `complete = false` leaves it open exactly like the real one.
            tid = String(get(ev, "id", "compact-$(take_tool_seq!())"))
            meta = Dict("jetbrains" => Dict("air" => Dict("version" => 1,
                "contextCompaction" => Dict("version" => 1))))
            upd("tool_call", Dict{String,Any}("toolCallId" => tid, "kind" => "think",
                "title" => "Compact conversation", "status" => "in_progress", "_meta" => meta))
            Bool(get(ev, "complete", true)) &&
                upd("tool_call_update", Dict{String,Any}("toolCallId" => tid,
                    "title" => "Compact conversation", "status" => "completed", "_meta" => meta))
        elseif et == "codex_failure"
            # How codex-acp 2.2.2 ends a turn that FAILED (out of credits, …),
            # captured in AgentClientProtocol/test/fixtures/codex_usage_limit_responses.json.
            # With the AIR `sessionFailure` capability the turn resolves as a
            # plain `end_turn` and the failure rides ONLY the response's `_meta`.
            # Without it codex streams the failure's title as agent text.
            record = ev["record"]
            if SESSION_NOTICE_SUPPORTED[]
                resp_meta = Dict("jetbrains" => Dict("air" => Dict(
                    "version" => 1, "sessionFailure" => record)))
            else
                agent_chunk(String(record["title"]) * "\n\n")
            end
        elseif et == "usage"
            emit_usage(ev)
        elseif et == "commands"
            # The agent's slash-command set (complete state).
            upd("available_commands_update",
                Dict("availableCommands" => get(ev, "commands", Any[])))
        elseif et == "ask"
            # The agent asks the user: a permission request (`session/request_permission`)
            # or a form question (`elicitation/create`, AskUserQuestion), and the
            # turn waits for the answer, which it then says.
            answer = client_request(String(ev["method"]), merge(ev["params"], Dict("sessionId" => SESSION)))
            agent_chunk("Answer: " * JSON.json(get(answer, "result", get(answer, "error", nothing))))
        elseif et == "delay"
            # Pace the stream WITHOUT ending the turn — the frames already
            # emitted stay live (e.g. the pinned todo panel) while the test
            # asserts against them. The prompt response is only sent after the
            # `end` event, so the turn is held open for this whole sleep.
            # Sliced so a `session/cancel` landing mid-delay is honored
            # promptly (the cancel test streams chunk/`delay` pairs and yanks
            # the turn mid-way): bail out of the slice loop and let the
            # loop-top `cancelled[]` check resolve `stopReason: "cancelled"`.
            # `IGNORE_CANCEL` (wedged-agent sim) also ignores cancel HERE — keep
            # pacing the full delay so the turn stays genuinely open/busy after a
            # cancel (otherwise cancel would make every delay bail and the stream
            # races to `end_turn`, ending the turn instead of wedging).
            remaining = Float64(get(ev, "ms", 0)) / 1000
            until_file = String(get(ev, "until_file", ""))
            while remaining > 0 && !(cancelled[] && !IGNORE_CANCEL)
                # A browser test can release a stream only after observing
                # its intermediate DOM, independent of machine speed.
                !isempty(until_file) && isfile(until_file) && break
                slice = min(remaining, 0.05)
                sleep(slice)
                remaining -= slice
            end
        elseif et == "error_reply"
            # Agent is alive but answers the prompt with a JSON-RPC error — the
            # chat shows an inline `[error: ...]` bubble. Reply here and skip
            # the normal `resp` below.
            emit(Dict("jsonrpc" => "2.0", "id" => prompt_id,
                      "error" => Dict("code" => -32603,
                                      "message" => String(get(ev, "message", "error")))))
            return
        elseif et == "crash"
            # Hard-kill the agent subprocess MID-PROMPT, exactly like a real
            # claude-agent-acp dying. We never send a `session/prompt` response,
            # so the chat's pending read on this connection fails with
            # EOFError/ConnectionClosed → `is_session_dead_error` → the chat
            # flips `session_alive=false` and the header restart button pulses.
            # This is the black-box, dispatcher-protocol analog of the `crash`
            # scenario (`exit(1)` after `session/prompt`).
            flush(stdout); flush(stderr)
            exit(1)
        elseif et == "post_turn"
            # Remember for AFTER the response: the real agent keeps streaming
            # past end_turn (bg-subagent activity, the auto-wake completion
            # announcement) — see emit_post_event.
            push!(post_blocks, ev)
        elseif et == "recorded"
            # A captured frame's update, verbatim (TestKit's `recorded`).
            u = ev["update"]
            upd(String(u["sessionUpdate"]), Dict{String,Any}(k => v for (k, v) in u if k != "sessionUpdate"))
        elseif et == "hold"
            # The reply is over (the script sent its result first); the answer
            # waits until `until_file` exists, the script's stand-in for the
            # subagent ending. The next prompt hands it off instead: the adapter
            # answers a held prompt with its recorded outcome at once, and what
            # the script had for after the subagent is dropped.
            holding = Channel{Nothing}(1)
            HELD[] = holding
            until_file = String(ev["until_file"])
            while !(isready(holding) || isfile(until_file) || cancelled[])
                sleep(0.05)
            end
            if isready(holding)
                while !eof(sock)
                    tail = try readline(sock) catch e; e isa Base.IOError || rethrow(); break end
                    isempty(tail) && continue
                    String(get(JSON.parse(tail), "type", "")) == "end" && break
                end
                break
            end
            HELD[] = nothing
            holding = nothing
        elseif et == "end"
            stop_reason = String(get(ev, "stopReason", "end_turn"))
            break
        end
        # Unknown event types: silently skip. Lets the dispatcher add
        # new event types without churning the binary in lockstep.
    end
    result = Dict{String,Any}("stopReason" => stop_reason)
    resp_meta === nothing || (result["_meta"] = resp_meta)
    resp(prompt_id, result)
    holding === nothing || (HELD[] = nothing)
    # Between-turn emission: each post_turn block waits its delay, then streams
    # its frames with NO turn open. Async so the dispatcher loop is free to
    # read the next prompt — same concurrency the real agent has.
    for pt in post_blocks
        @async try
            sleep(Float64(get(pt, "delay_ms", 300)) / 1000)
            for ev in get(pt, "events", Any[])
                ev isa AbstractDict && emit_post_event(ev)
            end
        catch e
            @warn "post_turn emission failed" exception = e
        end
    end
    finally
        delete!(ANSWERING, me)
        close(sock)
    end
end

# Most-recent prompt text — used by the dispatcher handler to know what
# message the test process should respond to. Written by the dispatcher
# loop on each `session/prompt`.
const LAST_PROMPT = Ref{String}("")
const SESSION_NOTICE_SUPPORTED = Ref(false)
const NOTICES_SUPPORTED = Ref(false)        # the client announced `session.notices`

# claude-agent-acp 0.113 under `remoteControlAtStartup`: once a session is set
# up, new or loaded, it connects Remote Control and says so, 0.6 s after its
# answer and with no prompt open. A `notice` to a client that announced
# `session.notices`, else agent text (the adapter's `noticeOrTranscriptUpdate`).
function remote_control_notice()
    sleep(0.6)
    title = "Remote Control connected"
    link = "Continue this session from claude.ai/code or the Claude mobile app: https://claude.ai/code/session_mock"
    if NOTICES_SUPPORTED[]
        upd("notice", Dict("severity" => "info", "title" => title,
                           "description" => link * "\nRun /remote-control off to disconnect."))
    else
        agent_chunk("\n\n> **$(title):** $(link)\n> Run /remote-control off to disconnect.\n\n")
    end
    return nothing
end

# A `model` config option with 12 choices — past the client's
# MODEL_SEARCH_THRESHOLD (8), which is what makes it render the searchable
# dropdown. Distinct, greppable labels so a filter test can assert on exactly
# which rows survive.
function many_choice_model_option()
    Dict(
        "id" => "model", "name" => "Model", "category" => "model",
        "currentValue" => "alpha-01",
        "options" => [
            Dict("value" => "alpha-01", "name" => "Alpha One",   "description" => "first alpha"),
            Dict("value" => "alpha-02", "name" => "Alpha Two",   "description" => "second alpha"),
            Dict("value" => "alpha-03", "name" => "Alpha Three", "description" => "third alpha"),
            Dict("value" => "beta-01",  "name" => "Beta One",    "description" => "first beta"),
            Dict("value" => "beta-02",  "name" => "Beta Two",    "description" => "second beta"),
            Dict("value" => "beta-03",  "name" => "Beta Three",  "description" => "third beta"),
            Dict("value" => "gamma-01", "name" => "Gamma One",   "description" => "first gamma"),
            Dict("value" => "gamma-02", "name" => "Gamma Two",   "description" => "second gamma"),
            Dict("value" => "gamma-03", "name" => "Gamma Three", "description" => "third gamma"),
            Dict("value" => "delta-01", "name" => "Delta One",   "description" => "first delta"),
            Dict("value" => "delta-02", "name" => "Delta Two",   "description" => "second delta"),
            Dict("value" => "delta-03", "name" => "Delta Three", "description" => "third delta"),
        ])
end

# Dispatcher: read JSON-RPC frames from stdin, route by `method`. Returns
# when stdin EOFs (parent closed our stdin → time to die).
function dispatch_loop()
    while !eof(stdin)
        line = readline(stdin)
        isempty(line) && continue
        msg = try
            JSON.parse(line)
        catch e
            # Not JSON: ArgumentError from JSON 1, ErrorException from 0.21.
            e isa ArgumentError || e isa ErrorException || rethrow()
            @warn "MockACP: a frame from the client is not JSON" line exception = e
            continue
        end
        method = String(get(msg, "method", ""))
        id     = get(msg, "id", nothing)
        if isempty(method) && id isa Integer
            # The client's answer to one of our own requests (`client_request`).
            waiting = lock(() -> pop!(CLIENT_REPLIES, id, nothing), CLIENT_REPLIES_LOCK)
            waiting === nothing || put!(waiting, msg)
        elseif method == "initialize" && id !== nothing
            caps = get(get(msg, "params", Dict()), "clientCapabilities", Dict())
            air = get(get(get(caps, "_meta", Dict()), "jetbrains", Dict()), "air", Dict())
            SESSION_NOTICE_SUPPORTED[] = get(air, "version", 0) == 1 &&
                "sessionFailure" in get(air, "capabilities", [])
            NOTICES_SUPPORTED[] = get(get(caps, "session", Dict()), "notices", nothing) isa AbstractDict
            # `loadSession` must match reality (we answer session/load below):
            # the server reads it to decide whether to persist the session id.
            resp(id, Dict("protocolVersion" => 1,
                          "agentCapabilities" => Dict("loadSession" => true,
                              "_meta" => Dict("promptReceipts" => get(ENV, "BT_MOCK_ACP_PROMPT_RECEIPTS", "false") == "true",
                                  "claudeCode" => Dict("promptQueueing" =>
                                  get(ENV, "BT_MOCK_ACP_PROMPT_QUEUEING", "true") == "true"))),
                          "_meta" => Dict("steering" => Dict("supported" => true,
                              "idleBehavior" => get(ENV, "BT_MOCK_ACP_STEERING_IDLE_BEHAVIOR", ""),
                              "activeOnly" => get(ENV, "BT_MOCK_ACP_ACTIVE_STEERING", "false") == "true"))))
        elseif method == "session/new" && id !== nothing
            set_mcp_config!(get(msg, "params", Dict()))
            # Only under strict_load: the transcript is what that mode checks,
            # and writing one for every mock chat would litter `~/.mockacp`
            # with a folder per temp cwd of every suite.
            STRICT_LOAD && write_transcript!(String(get(get(msg, "params", Dict()), "cwd", "")))
            resp(id, Dict("sessionId" => SESSION, "configOptions" => deepcopy(CONFIG_OPTIONS[])))
            # Real agents push their slash commands right after session/new
            # (verified on claude-agent-acp and kimi), which is what makes `/`
            # autocomplete work on a chat you haven't typed in yet. Emitting
            # them only as turn events made that untestable.
            upd("available_commands_update", Dict("availableCommands" => [
                Dict("name" => "compact", "description" => "Compact the chat history"),
                Dict("name" => "clear",   "description" => "Clear the conversation"),
            ]))
            SCENARIO == "remote_control_notice" && Base.errormonitor(@async remote_control_notice())
        elseif method == "session/load" && id !== nothing
            set_mcp_config!(get(msg, "params", Dict()))
            # An id a real agent no longer knows (rotated, pruned, another
            # agent's). Opt-in by id so the other resume tests keep their ack.
            load_params = get(msg, "params", Dict())
            load_sid = String(get(load_params, "sessionId", ""))
            load_cwd = String(get(load_params, "cwd", ""))
            if occursin("stale", load_sid) ||
               (STRICT_LOAD && !isfile(transcript_path(load_cwd, load_sid)))
                resp_error(id, -32602, "Session not found")
                continue
            end
            # Dispatcher mode: re-stream the scripted history as session/update
            # frames BEFORE the load response — exactly how real claude-agent-acp
            # replays a resumed session's jsonl. Other scenarios keep the bare
            # ack (no replay), which resume tests rely on.
            SCENARIO == "dispatcher" && run_dispatcher_replay()
            resp(id, Dict("sessionId" => SESSION, "configOptions" => deepcopy(CONFIG_OPTIONS[])))
            SCENARIO == "remote_control_notice" && Base.errormonitor(@async remote_control_notice())
        elseif method == "session/set_config_option" && id !== nothing
            params = get(msg, "params", Dict())
            option = findfirst(o -> o["id"] == params["configId"], CONFIG_OPTIONS[])
            if option === nothing || !any(c -> c["value"] == params["value"], CONFIG_OPTIONS[][option]["options"])
                resp_error(id, -32602, "Unsupported config choice")
                continue
            end
            # Let a prompt overtake the request unless the client waits for the
            # acknowledgement, just as a real adapter can during bring-up.
            let request_id = id, option = option, value = params["value"]
                @async begin
                    get(ENV, "BT_MOCK_ACP_SESSION_CONFIG", "") == "1" && sleep(1.5)
                    CONFIG_OPTIONS[][option]["currentValue"] = value
                    resp(request_id, Dict("configOptions" => deepcopy(CONFIG_OPTIONS[])))
                end
            end
        elseif method == "_session/steering" && id !== nothing
            params = get(msg, "params", Dict())
            if ACTIVE_PROMPTS[] == 0
                resp(id, Dict("outcome" => get(get(get(params,"_meta",Dict()),"steering",Dict()),"idleBehavior","") == "promptRequired" ? "promptRequired" : "notInjected"))
                continue
            end
            @assert get(params, "activeOnly", false) === true ||
                get(get(get(params,"_meta",Dict()),"steering",Dict()),"idleBehavior","") == "promptRequired"
            LAST_PROMPT[] = join(String(get(b, "text", "")) for b in get(params, "prompt", Any[])
                if get(b, "type", "") == "text")
            resp(id, Dict("outcome" => "injected"))
            let prompt_text = LAST_PROMPT[]
                Base.errormonitor(@async begin
                    # Injected at the next step, like a queued prompt.
                    while tool_out()
                        sleep(0.02)
                    end
                    handle_prompt(nothing, SCENARIO; prompt_text)
                end)
            end
        elseif method == "session/prompt" && id !== nothing
            overlapping = ACTIVE_PROMPTS[] > 0
            if ACTIVE_PROMPTS[] > 0 && get(ENV, "BT_MOCK_ACP_ACTIVE_STEERING", "false") == "true"
                resp_error(id, -32600, "Overlapping session/prompt is unsupported; use steering")
                continue
            end
            cancelled[] = false
            # Capture the user's prompt text for dispatcher mode. claude's
            # session/prompt carries `params.prompt` as a Vector of content
            # blocks; we concat the text bits. Other scenarios ignore this.
            params = get(msg, "params", Dict())
            prompt_blocks = get(params, "prompt", Any[])
            LAST_PROMPT[] = join(String(get(b, "text", "")) for b in prompt_blocks
                                  if isa(b, AbstractDict) && get(b, "type", "") == "text")
            # A held answer goes out before this prompt starts: the adapter hands
            # it off at this prompt's echo.
            held = HELD[]
            if held !== nothing
                isready(held) || put!(held, nothing)
                while HELD[] === held
                    sleep(0.01)
                end
            end
            # Run the turn CONCURRENTLY with the stdin reader. The real agent
            # processes `session/cancel` notifications while a turn is in
            # flight; if we ran `handle_prompt` inline here the loop couldn't
            # read the cancel line off stdin until the turn already finished,
            # so a mid-stream cancel could never be honored. A turn that hangs
            # (the `hang_*` scenarios) still parks in its own task, leaving the
            # loop free to read the eventual stdin EOF / cancel.
            ACTIVE_PROMPTS[] += 1
            let prompt_text = LAST_PROMPT[], prompt_id = id, prompt_params = params, overlapping = overlapping
                @async try
                    # Reproduce the SDK queue: receiving an ACP request is not
                    # consuming the user message. Stop can discard it first.
                    receipt_delay = overlapping ? parse(Int, get(ENV, "BT_MOCK_ACP_RECEIPT_DELAY_MS", "0")) : 0
                    deadline = time() + receipt_delay / 1000
                    held = receipt_delay > 0 || tool_out()
                    while (time() < deadline || tool_out()) && !cancelled[]
                        sleep(0.02)
                    end
                    if held && cancelled[]
                        resp(prompt_id, Dict("stopReason" => "cancelled"))
                        return
                    end
                    receipt_id = get(get(prompt_params, "_meta", Dict()), "bonitoPromptId", nothing)
                    if receipt_id !== nothing && get(ENV, "BT_MOCK_ACP_PROMPT_RECEIPTS", "false") == "true"
                        emit(Dict("jsonrpc" => "2.0", "method" => "_bonito/prompt_received",
                            "params" => Dict("sessionId" => SESSION, "messageId" => receipt_id)))
                    end
                    handle_prompt(prompt_id, SCENARIO; prompt_text)
                catch e
                    # A scenario-side throw shouldn't kill the dispatcher; the
                    # real agent would either respond or not. We respond with
                    # a synthetic error so the chat side surfaces it.
                    resp(prompt_id, Dict("stopReason" => "error",
                                  "message"    => sprint(showerror, e)))
                finally
                    ACTIVE_PROMPTS[] -= 1
                end
            end
        elseif method == "session/cancel"
            # Notification — no response. Flip the flag so the current
            # prompt's loop (if it's checking) exits and replies cancelled.
            cancelled[] = true
            INTERRUPTED[] = true      # sticky; survives the next prompt's reset
        end
        # Anything else: silently ignore. The real agent does the same
        # for unknown methods.
    end
end
