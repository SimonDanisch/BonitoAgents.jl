# Control channel from THIS process (the stdio MCP server) through its local
# worker daemon — the lever that lets the chat's per-tool ⊗ button
# interrupt an in-flight bt_julia_eval WITHOUT cancelling the whole agent
# turn.
#
# Why control lives outside user code: the live-render bridge (RemoteProxy) lives in the Malt
# EVAL worker, the same process that runs the user's code — a busy eval can
# starve its event loop, so it can't be trusted to deliver an interrupt. THIS
# process never runs user code (evals are remote_eval'd into the Malt
# worker), so its tasks stay responsive, and it already owns the stop lever:
# `request_interrupt!` — the same one `bt_julia_interrupt` and the MCP
# `notifications/cancelled` path use.
#
# Wire: one JSON object per WS message.
#   server → us:  {"op": "interrupt_eval", "request_id": id, "run"?: "r4", "env_path"?: p}
#                 {"op": "ping", "request_id": id}
#   us → server:  {"type": "interrupt_result", "request_id": id, "interrupted": n}
#                 {"type": "pong", "request_id": id}
#                 {"type": "run_update", "run": "r4", "status": …}   (unsolicited, runs.jl)
#
# The channel also runs in the OTHER direction, for the dev tools (`tools/dev.jl`):
#   us → server:  {"type": "dev_request", "dev_id": n, "op": "...", "args": {…}}
#   server → us:  {"op": "dev_reply", "dev_id": n, "ok": true,  "result": …}
#                 {"op": "dev_reply", "dev_id": n, "ok": false, "error": "…"}
# The id field is deliberately `dev_id`, NOT `request_id`: the server treats any
# frame carrying `request_id` as the REPLY to one of its own requests, so a
# request of ours using that name would be routed into its pending-RPC table and
# never handled.
#
# The worker supplies CONTROL_URL (its local relay, loopback only) and two
# chat-scoped tokens explicitly in the ACP launch config; the relay turns each
# connection into a channel on its link to the server. No server URL or secret
# is involved. The process takes them out of its environment at startup
# (`take_relay_grant!`). Standalone BonitoMCP use (no BonitoAgents) has none set
# → no dial, zero overhead.

using HTTP.WebSockets: WebSockets

mutable struct AgentWaits
    lock::ReentrantLock
    active::Set{Channel{Nothing}}
end
AgentWaits() = AgentWaits(ReentrantLock(), Set{Channel{Nothing}}())

function wake_agent_waits!()
    @lock SERVER.waits.lock begin
        foreach(close, SERVER.waits.active)
        empty!(SERVER.waits.active)
    end
    return nothing
end

# The worker relay's address and the two tokens it handed this process: `token`
# opens the control channel, `eval_token` the eval workers' live-render bridges
# and value exchanges. `values_addr` is the relay's TCP address for the latter
# ("" from a worker too old to have one).
struct RelayGrant
    url::String
    token::String
    eval_token::String
    values_addr::String
end

# The MCP process's one control channel to the BonitoAgents server. The live
# value is `SERVER.control` (see context.jl) — this is just its type.
#   grant — how to reach the server, `nothing` outside BonitoAgents (`take_relay_grant!`).
#   task — the dial-loop task; nothing until start_ctrl_dialback! arms it once.
#   stop — test/embedder hook: production never sets it (the channel's lifetime
#          IS the process's). Flipping it exits the dial loop at the next
#          reconnect boundary instead of retrying forever.
#   ws   — the live socket, set only while connected (see ctrl_dial_loop);
#          nothing when no server is attached (then sends no-op).
#   host_worker — the worker this process serves evals on as an eval host
#          (`run_eval_host`); "" for a chat's own MCP.
#   session — what the server told this chat's MCP about its chat (`chat_session`);
#          nothing until asked.
mutable struct ControlChannel
    grant::Union{RelayGrant,Nothing}
    task::Union{Task,Nothing}
    stop::Bool
    ws::Any
    host_worker::String
    session::Union{Dict{String,Any},Nothing}
    # Outbound request bookkeeping for the dev tools: dev_id → reply channel.
    # Empty in every normal MCP process (nothing calls the server), so this costs
    # a dict allocation and nothing else.
    pending::Dict{Int,Channel{Any}}
    pending_lock::ReentrantLock
    next_id::Threads.Atomic{Int}
end
ControlChannel() =
    ControlChannel(nothing, nothing, false, nothing, "", nothing, Dict{Int,Channel{Any}}(),
                   ReentrantLock(), Threads.Atomic{Int}(0))

# Best-effort JSON send over the control socket. Returns false (never throws) if
# no socket is up or the send fails — the caller (a live-display forwarder) must
# not care: the stream is a display side-channel, the agent's copy rides the MCP
# response separately. No send lock needed: the stream forwarder sends from the
# pump threads while the dial loop sends replies, but HTTP.WebSockets.send takes
# the socket's own `sendlock`, so concurrent sends are already serialised.
function send_ctrl_frame(payload::AbstractDict)
    ws = SERVER.control.ws
    ws === nothing && return false
    try
        WebSockets.send(ws, JSON.json(payload))
        return true
    catch e
        (e isa WebSockets.WebSocketError || e isa Base.IOError || e isa EOFError) || rethrow()
        return false
    end
end

# Forward a live stdout/stderr chunk of a running eval to the chat. `route` keys
# it to the eval session (see stream_route); the server routes it to the matching
# eval card's tail (serve_mcp_channel → route_eval_chunk!).
send_eval_stream_chunk(route::AbstractString, chunk::AbstractString) =
    send_ctrl_frame(Dict("type" => "eval_stream_chunk",
                         "route" => String(route), "chunk" => String(chunk)))

"""
    take_relay_grant!(env = ENV) -> Union{RelayGrant,Nothing}

Take this process's relay grant out of `env`, where the worker put it, and keep
it in `SERVER.control`. Taken rather than read: the eval workers this process
starts inherit its environment and run user code, which must not find the
control token there. `nothing` outside BonitoAgents.
"""
function take_relay_grant!(env::AbstractDict = ENV)
    url         = pop!(env, "BONITOAGENTS_CONTROL_URL", "")
    token       = pop!(env, "BONITOAGENTS_CONTROL_TOKEN", "")
    eval_token  = pop!(env, "BONITOAGENTS_EVAL_TOKEN", "")
    values_addr = pop!(env, "BONITOAGENTS_VALUES_ADDR", "")
    grant = if isempty(url)
        nothing
    elseif isempty(token) || isempty(eval_token)
        error("the local worker relay at $(url) granted no tokens")
    else
        RelayGrant(url, token, eval_token, values_addr)
    end
    SERVER.control.grant = grant
    return grant
end

relay_grant() = SERVER.control.grant

function start_ctrl_dialback!()
    grant = relay_grant()
    grant === nothing && return nothing
    SERVER.control.task === nothing || return nothing
    SERVER.control.task = Base.errormonitor(@async ctrl_dial_loop(grant.url, grant.token))
    log_info("control channel armed through the local worker")
    return nothing
end

# Tear the control channel down and forget its grant, so a later
# take_relay_grant! + start_ctrl_dialback! can re-arm (against a DIFFERENT server). Production never calls this — the channel's
# lifetime is the process's — but a test process stands in for many short-lived
# MCP servers in one process, so it must re-point between them. Waits for the old
# dial loop to fully exit BEFORE clearing `stop`, so there's no resurrection race.
function reset_ctrl_dialback!()
    SERVER.control.stop = true
    w = SERVER.control.ws
    if w !== nothing
        try
            close(w)                            # unblock the receive loop
        catch e
            e isa InterruptException && rethrow()
            @debug "reset_ctrl_dialback!: closing control ws failed (already gone?)" exception = e
        end
    end
    t = SERVER.control.task
    if t !== nothing
        try
            wait(t)                             # loop exits at its next stop check
        catch e
            e isa InterruptException && rethrow()
            @debug "reset_ctrl_dialback!: waiting for dial loop failed" exception = e
        end
    end
    SERVER.control.task  = nothing
    SERVER.control.ws    = nothing
    SERVER.control.grant = nothing
    SERVER.control.host_worker = ""
    SERVER.control.session = nothing
    SERVER.control.stop  = false
    return nothing
end

# Dial-and-serve until the process exits. A dropped socket (server restart,
# network blip) reconnects with exponential backoff — same shape as
# RemoteProxy.dial_loop.
function ctrl_dial_loop(wsurl::AbstractString, handshake::AbstractString;
                        min_backoff::Float64 = 0.5, max_backoff::Float64 = 8.0)
    backoff = min_backoff
    while !SERVER.control.stop
        connected = false
        try
            WebSockets.open(wsurl) do ws
                WebSockets.send(ws, handshake)
                # The relay says "ok" once the server took the channel; a refusal
                # closes the socket with the server's reason, and the loop backs off.
                verdict = WebSockets.receive(ws)
                verdict == "ok" || error("the worker relay answered $(repr(verdict)) instead of ok")
                connected = true
                SERVER.control.ws = ws                       # arm the stream forwarder
                # The server may be new (restarted) or have missed frames while
                # we were away: tell it about every run it should still show.
                announce_open_runs()
                announce_processes()
                try
                    for msg in ws
                        # Per-frame guard: one malformed frame must not drop the
                        # whole control channel.
                        try
                            handle_ctrl_frame!(ws, JSON.parse(String(msg)))
                        catch e
                            log_info("ctrl frame failed: $(sprint(showerror, e))")
                        end
                    end
                finally
                    # Identity-guarded: a reconnect may already have armed a fresh one.
                    SERVER.control.ws === ws && (SERVER.control.ws = nothing)
                    fail_control_requests!("worker control connection closed")
                end
            end
        catch e
            log_info("ctrl dial failed (will retry in $(backoff)s): $(sprint(showerror, e))")
        end
        backoff = connected ? min_backoff : min(backoff * 2, max_backoff)
        sleep(backoff)
    end
end

function fail_control_requests!(message::AbstractString)
    pending = @lock SERVER.control.pending_lock let
        channels = collect(values(SERVER.control.pending))
        empty!(SERVER.control.pending)
        channels
    end
    for ch in pending
        put!(ch, ErrorException(message))
    end
    return nothing
end

# How long a call waits for a channel that is armed but not connected yet: the
# dial is started at process boot and lands in milliseconds, but the agent's
# first tool call can beat it (and a reconnect after a server restart takes a
# backoff). Not waiting made the FIRST `bt_julia_eval(worker = …)` of a chat
# fail with "no control channel" instead of doing the work.
const CTRL_CONNECT_WAIT_S = 15.0

"""
    call_server(op; timeout = 30.0, kw...) -> Any

Ask the BonitoAgents server something over the control channel and wait for the
answer. Backs the dev tools and the remote-eval relay (tools/eval.jl); an MCP
process with no BonitoAgents behind it never calls it.

Throws when there is no server attached (standalone BonitoMCP), when the call
times out, or when the server reports an error — all three are things the tool
should tell the agent about verbatim rather than paper over.
"""
function call_server(op::AbstractString; timeout::Real = 30.0, kw...)
    ctrl = SERVER.control
    if ctrl.ws === nothing
        # Never armed ⇒ there is no server to reach and no point waiting.
        ctrl.task === nothing &&
            error("no control channel to the BonitoAgents server (is this MCP server " *
                  "running standalone, or has the server gone away?)")
        Base.timedwait(() -> ctrl.ws !== nothing, CTRL_CONNECT_WAIT_S; pollint = 0.05) === :ok ||
            error("the control channel to the BonitoAgents server did not connect within " *
                  "$(CTRL_CONNECT_WAIT_S)s (server unreachable or restarting)")
    end
    id = Threads.atomic_add!(ctrl.next_id, 1)
    ch = Channel{Any}(1)
    @lock ctrl.pending_lock begin; ctrl.pending[id] = ch; end
    try
        send_ctrl_frame(Dict("type" => "dev_request", "dev_id" => id,
                             "op" => String(op),
                             "args" => Dict{String,Any}(String(k) => v for (k, v) in kw))) ||
            error("control channel dropped while sending '$op'")
        Base.timedwait(() -> isready(ch), Float64(timeout)) === :ok ||
            error("server call '$op' timed out after $(timeout)s")
        reply = take!(ch)
        reply isa Exception && throw(reply)
        return reply
    finally
        @lock ctrl.pending_lock begin; delete!(ctrl.pending, id); end
    end
end

"""
    chat_session() -> Dict{String,Any}

What the server tells this chat's MCP about its chat, asked once over the
control channel and kept: `instructions` (as the session started with them,
rules included), `system_prompt` (the agent has them as its system prompt
already) and `dev_tools` (the chat is in dev mode). Asked, never read from the
environment: the environment is inherited by every eval worker and job this
process starts, and the instructions alone can be past what Linux lets one
variable hold (E2BIG, 2026-12-21). Throws when the server cannot be asked.
"""
function chat_session()
    ctrl = SERVER.control
    ctrl.session === nothing || return ctrl.session
    session = Dict{String,Any}(call_server("session"))
    ctrl.session = session
    return session
end

# workflow.jl's, for a process the server can be asked from.
workflow_instructions(::RelayGrant) = String(chat_session()["instructions"])
function mcp_instructions(::RelayGrant)
    session = try
        chat_session()
    catch e
        e isa ErrorException || rethrow()
        reason = sprint(showerror, e)
        log_info("the chat's instructions could not be asked from the server: $reason")
        return string(AGENT_CORE, "\n\nThis chat's own instructions could not be asked from the ",
                      "server ($reason). `bt_help(topic=\"chat\")` asks again.")
    end
    return session["system_prompt"] === true ? "" : String(session["instructions"])
end

function handle_ctrl_frame!(ws, msg::AbstractDict)
    op  = get(msg, "op", "")
    rid = get(msg, "request_id", nothing)
    if op == "dev_reply"
        # The answer to one of OUR requests. `pop!` under the lock so exactly one
        # side ever owns the channel.
        ctrl = SERVER.control
        id = Int(get(msg, "dev_id", -1))
        ch = @lock ctrl.pending_lock begin
            haskey(ctrl.pending, id) ? pop!(ctrl.pending, id) : nothing
        end
        ch === nothing && return nothing
        put!(ch, get(msg, "ok", false) ? get(msg, "result", nothing) :
                 ErrorException(String(get(msg, "error", "unknown server error"))))
        return nothing
    elseif op == "wake_waits"
        wake_agent_waits!()
    elseif op == "interrupt_eval"
        # The user's ⊗ on one card: that RUN when the chat knows it, else the
        # env's eval (a card from before runs). A user's stop reaches background
        # runs too — only a turn cancel leaves them alone.
        run = get(msg, "run", nothing)
        # Always answered, a failure with its error: the server waits on this
        # reply, and a throw here used to leave it to time out and report the
        # worker as unreachable.
        reply = Dict{String,Any}("type" => "interrupt_result", "request_id" => rid)
        try
            reply["interrupted"] = if run isa AbstractString && !isempty(run)
                r = @lock SERVER.runs.lock get(SERVER.runs.runs, String(run), nothing)
                r !== nothing && interrupt_run!(r) ? 1 : 0
            else
                env_path = get(msg, "env_path", nothing)
                env_path isa AbstractString && isempty(env_path) && (env_path = nothing)
                interrupt_in_flight!(env_path isa AbstractString ? String(env_path) : nothing;
                                     background = true)
            end
        catch e
            e isa InterruptException && rethrow()
            reply["interrupted"] = 0
            reply["error"] = sprint(showerror, e)
        end
        log_info("ctrl interrupt_eval (run=$(run), env=$(get(msg, "env_path", nothing))) → " *
                 (haskey(reply, "error") ? "failed: $(reply["error"])" : "interrupted $(reply["interrupted"]) eval(s)"))
        WebSockets.send(ws, JSON.json(reply))
    elseif op == "ping"
        WebSockets.send(ws, JSON.json(Dict("type" => "pong", "request_id" => rid)))
    elseif op in HOST_OPS
        # A relayed tool call: this process is an eval host for another worker's
        # chat (eval_host.jl). Off-loop inside.
        handle_host_op!(ws, msg)
    else
        log_info("ctrl: unknown op '$op'")
    end
    return nothing
end
