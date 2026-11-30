# Server side of the worker connection. Every worker dials ONE websocket, `/w`,
# and runs a WorkerLink over it (`handle_worker_link`):
#
#   control channel  MsgPack commands to the worker and its replies; a reply
#                    finds its caller through `request_id`.
#   other channels   one per agent session and one per file transfer, opened
#                    by the SERVER with the request as the channel's header
#                    (`open_worker_channel`); and one per MCP process and eval
#                    worker bridge, opened by the WORKER's local relay
#                    (`accept_worker_channel`).
#
# A dropped connection DETACHES the link instead of ending it: the worker shows
# offline, its agents keep running, and a reconnect within
# `state.worker_link_grace` resumes every channel where it stopped. Only a dead
# link tears the worker's registration down (`teardown_worker!`).

using HTTP, HTTP.WebSockets, JSON, AgentClientProtocol, RemoteSync

# All worker-related state lives on `state::ServerState`:
#   state.worker_links      — worker id → its WorkerLink.Link
#   state.pending_rpcs      — request_id → Channel{Any}, one dict for every RPC
#                              type (list_dir, scan_sessions, clone_repo, …). The
#                              keys are uuids, so types can't collide.
#   state.pending_chunks    — request_id → ChunkAccumulator for replies that span
#                              MULTIPLE frames (git_diff's patch); `deliver_chunk!`
#                              reassembles per frame and resolves once complete.

"The worker's link, or `nothing` when it has none."
worker_link(state::ServerState, worker_id::AbstractString) =
    lock(() -> get(state.worker_links, worker_id, nothing), state.lock)

"""
    worker_connected(state, worker_id) -> Bool

Whether the worker has a connection right now: it has a link, and the link has
a connection. A detached link, waiting for the worker to come back, has none.
The instant answer, for status; a request asks [`reachable`](@ref).
"""
function worker_connected(state::ServerState, worker_id::AbstractString)
    link = worker_link(state, worker_id)
    return link !== nothing && WorkerLink.state(link) === :connected
end

"""
    reachable(state, worker_id; within = RECONNECT_WAIT_S) -> Bool

Whether a request can go to the worker: it is connected, or its link is only
detached and has its connection back within `within` seconds. Behind a tunnel
a connection drops now and then without either end doing anything (cloudflared
closing its streams), and the worker dials straight back: failing every
request in those seconds showed as broken images and "worker is not
connected" although nothing was wrong. A worker without a link, or whose link
died, is not waited for.
"""
function reachable(state::ServerState, worker_id::AbstractString; within::Real = RECONNECT_WAIT_S)
    detached(l) = l !== nothing && WorkerLink.state(l) === :detached
    worker_connected(state, worker_id) && return true
    detached(worker_link(state, worker_id)) || return false
    timedwait(() -> !detached(worker_link(state, worker_id)), within; pollint = 0.1)
    return worker_connected(state, worker_id)
end

const RECONNECT_WAIT_S = 20.0

# The link of a worker a request can go to (`reachable`); throws otherwise.
function connected_link(state::ServerState, worker_id::AbstractString)
    link = reachable(state, worker_id) ? worker_link(state, worker_id) : nothing
    link === nothing && error("Worker '$worker_id' is not connected")
    return link
end

# Send a command to a worker over its control channel.
function send_command(state::ServerState, worker_id::String, payload::AbstractDict)
    send_control(WorkerLink.control_channel(connected_link(state, worker_id)), payload)
    return nothing
end

# ── The control-WS wire ─────────────────────────────────────────────────────
# MsgPack in a BINARY frame; the worker's half of this lives in BonitoWorker and
# the two must move together. See the long note there for why it is not JSON: a
# TEXT frame is UTF-8 validated by the receiver, this protocol carries filenames
# and diff hunks and file previews, and one byte that isn't valid UTF-8 closed
# the link with 1007 — then again on every reconnect, because the server re-sent
# the same command. A binary frame is never validated, so a bad byte is data to
# handle rather than a severed connection.
#
send_control(ws, payload::AbstractDict) = WebSockets.send(ws, MsgPack.pack(payload))

"""
    decode_control(frame) -> Dict{String,Any}

Decode one control-WS frame. Binary only — a text frame means the worker still
speaks the old JSON wire, and saying so beats letting half a migration run.
"""
decode_control(frame::AbstractVector{UInt8}) = normalize_wire(MsgPack.unpack(frame))
decode_control(frame::AbstractString) = error(
    "BonitoAgents: got a TEXT control frame — this worker still speaks the old " *
    "JSON wire. Update the worker (re-run the installer against this server).")

"""
    normalize_wire(x)

Put a decoded MsgPack value back into the shape the handlers expect:
`Dict{String,Any}` with `Int64` integers.

MsgPack encodes integers in the narrowest type that fits, so `0` arrives as
`UInt8` and `12345` as `UInt16`, and maps arrive as `Dict{Any,Any}`. Unsigned
arithmetic WRAPS, which turns a narrowed `size - 1` into 255 somewhere far from
here, so it is normalised once rather than guarded at every use. `Bool` is
matched ahead of `Integer` because it is one, and widening would make `true`
into `1`.
"""
normalize_wire(x::Bool)           = x
normalize_wire(x::Integer)        = Int64(x)
normalize_wire(x::AbstractDict)   = Dict{String,Any}(String(k) => normalize_wire(v) for (k, v) in x)
normalize_wire(x::Vector{UInt8})  = x          # a msgpack bin (`BonitoWorker.WireBytes`)
normalize_wire(x::AbstractVector) = Any[normalize_wire(v) for v in x]
normalize_wire(x)                 = x

"""
    WorkerUnreachableError(op, detail)

A worker RPC failed because the worker cannot be reached: it has no connection
("not connected") or the RPC hit its deadline ("timed out"). Callers that gate a user
action on worker liveness (the editor open-guard) match on this TYPE to fail
closed immediately, instead of parsing message strings.
"""
struct WorkerUnreachableError <: Exception
    op     :: String
    detail :: String
end
Base.showerror(io::IO, e::WorkerUnreachableError) = print(io, e.op, " ", e.detail)

# Register a pending RPC: returns (request_id, channel). Caller sends the
# command (with `request_id` set to the returned id) and waits on the channel
# via `take_pending!`. The matching control-frame handler pops the id out of
# `pending_rpcs` and puts the response on the channel.
function register_rpc!(state::ServerState)
    rid = string(uuid4())
    ch  = Channel{Any}(1)
    @lock state.lock begin
        state.pending_rpcs[rid] = ch
    end
    return (rid, ch)
end

"""
    register_chunked_rpc!(state)

Register a pending RPC whose reply arrives as a SERIES of frames, not one.
Same contract as [`register_rpc!`](@ref) — the caller sends the command with
`request_id` set to the returned id and waits via `take_pending!` — but the
reply frames go through [`deliver_chunk!`](@ref), which reassembles them into
the single value `git_diff_on_worker` exposes. The accumulator lives in
`state.pending_chunks`; the timeout/cancel paths evict it with the plain
`pending_rpcs` entry.
"""
function register_chunked_rpc!(state::ServerState)
    rid = string(uuid4())
    ch  = Channel{Any}(1)
    @lock state.lock begin
        state.pending_chunks[rid] = ChunkAccumulator(ch, nothing, 0, IOBuffer(),
                                                     Dict{String,Any}())
    end
    return (rid, ch)
end

# Drop a pending-RPC registration if it's still present (T10). `take_pending!`
# already evicts on timeout/success, but if `send_command` (or the command
# dict-build) throws between `register_rpc!` and `take_pending!`, the entry
# would leak — the RPC wrappers run this in a `finally` to cover that gap.
# No-op once the key is gone (the normal success path already removed it).
function unregister_rpc!(state::ServerState, key::AbstractString)
    @lock state.lock let
        rid = String(key)
        haskey(state.pending_rpcs, rid) && delete!(state.pending_rpcs, rid)
        haskey(state.pending_chunks, rid) && delete!(state.pending_chunks, rid)
    end
    return nothing
end

# Take from a pending-RPC channel with a bounded wait. If `timeout` seconds
# elapse without the worker replying, evict the entry (so a late reply gets
# "unknown id") and surface a clear error to the caller.
#
# With `worker_id`, the wait grows by two of that link's ping round trips: a link
# busy with bulk data (a chat's history replay, a sync) delays every reply about
# as long as a ping, and a fixed 5 s failed a stat on a laptop while its link
# was carrying a 114 MB replay (11-24). The error then says what was true.
take_pending!(state::ServerState, ch::Channel, key::String, timeout::Real, op_name::AbstractString;
              worker_id::AbstractString = "") =
    timed(() -> wait_pending!(state, ch, key, timeout + 2 * link_rtt(state, worker_id), op_name, worker_id),
          state, :worker_rpc; op = String(op_name))

# The worker's last measured ping round trip, 0.0 before the first or without a link.
function link_rtt(state::ServerState, worker_id::AbstractString)
    isempty(worker_id) && return 0.0
    link = worker_link(state, worker_id)
    link === nothing && return 0.0
    rtt = WorkerLink.ping_rtt(link)
    return isnan(rtt) ? 0.0 : rtt
end

# Why a request to `worker_id` got no answer within `waited` seconds.
function rpc_timeout_detail(state::ServerState, worker_id::AbstractString, waited::Real)
    after = "no answer within $(round(waited; digits = 1)) s"
    isempty(worker_id) && return "$after; the worker may be offline or stuck"
    worker_connected(state, worker_id) || return "$after; the worker is not connected"
    rtt = link_rtt(state, worker_id)
    rtt >= WorkerLink.SLOW_PING_S &&
        return "$after; its connection is slow (a ping takes $(round(rtt; digits = 1)) s)"
    return "$after, although the worker is connected and its connection is fast"
end

function wait_pending!(state::ServerState, ch::Channel, key::String,
                       timeout::Real, op_name::AbstractString, worker_id::AbstractString = "")
    # Fire the timeout from a `Timer` rather than an `@async sleep(timeout)`
    # task (T15): the old design left one sleeping task alive for the FULL
    # timeout (15–120 s, and the 1 Hz bg poller calls this every tick) even when
    # the reply landed in milliseconds. The timer is `close`d the instant the
    # take returns, so a fast reply doesn't strand anything.
    timer = Timer(timeout) do _
        # Atomic "take if present" so we don't race a concurrent
        # deliver_rpc_response!/deliver_chunk! popping the same key.
        had = @lock state.lock begin
            if haskey(state.pending_rpcs, key)
                delete!(state.pending_rpcs, key)
                true
            elseif haskey(state.pending_chunks, key)
                delete!(state.pending_chunks, key)
                true
            else
                false
            end
        end
        if had
            # The channel may have been closed by a peer-cleanup between the
            # `had` check above and this put!. That's exactly the race this
            # whole timeout dance handles — not a real error.
            try
                put!(ch, nothing)
            catch e
                e isa InvalidStateException || rethrow()
            end
        end
    end
    val = try
        take!(ch)
    finally
        close(timer)
    end
    if val === nothing
        log_rpc_timeout(state, String(op_name), timeout)
        throw(WorkerUnreachableError(String(op_name), rpc_timeout_detail(state, worker_id, timeout)))
    end
    # A definitive failure arrives as an Exception (`deliver_rpc_error!`), so
    # the caller fails fast instead of waiting out the timeout.
    val isa Exception && throw(val)
    return val
end

# A request to a worker got no answer in time. Logged at most once a minute per
# kind of request (`op_name` names the request and the worker), with how many
# timed out since the last line.
function log_rpc_timeout(state::ServerState, op_name::String, timeout::Real; every::Real = 60.0)
    now_ = time()
    suppressed = lock(state.lock) do
        last, count = get(state.rpc_timeouts, op_name, (0.0, 0))
        if now_ - last < every
            state.rpc_timeouts[op_name] = (last, count + 1)
            return nothing
        end
        state.rpc_timeouts[op_name] = (now_, 0)
        count
    end
    suppressed === nothing && return nothing
    @warn "a worker request timed out" request = op_name timeout since_last_line = suppressed
    return nothing
end

# Try to deliver a worker-pushed RPC reply by request_id. No-op if the id is
# unknown (caller already timed out, or the response races a re-registration).
# Also serves CHUNKED requests: a worker replying to a chunked request in one
# legacy-shaped frame (or an error frame) reaches the same channel through the
# accumulator.
function deliver_rpc_response!(state::ServerState, rid::AbstractString, value)
    ch = @lock state.lock begin
        if haskey(state.pending_rpcs, rid)
            pop!(state.pending_rpcs, rid)
        elseif haskey(state.pending_chunks, rid)
            pop!(state.pending_chunks, rid).ch
        else
            nothing
        end
    end
    ch === nothing && return
    # Caller may have given up (closed the channel) between our pop!
    # above and this put!. Same race as `take_pending!`; not an error.
    try
        put!(ch, value)
    catch e
        e isa InvalidStateException || rethrow()
    end
    return
end

# Fail a pending RPC: deliver an Exception so `take_pending!` rethrows it (M9),
# e.g. an MCP request whose relay channel went away.
function deliver_rpc_error!(state::ServerState, rid::AbstractString, message::AbstractString)
    deliver_rpc_response!(state, rid, ErrorException(message))
    return
end

"""
    deliver_chunk!(state, cmd)

Assemble the fragments of a chunked worker reply (`git_diff_chunk`). The
dispatch arm in the worker control loop feeds every decoded frame here; the
frame carries `request_id`, `index`/`total` (Int — `normalize_wire` widened
them), `chunk` (String, binary-safe on the MsgPack wire), and on the FIRST
frame every other field of the reply (`repo`, `branch`, `scope`, …). Once
`received == total` the accumulator's channel gets the reassembled payload and
`git_diff_on_worker`'s `take_pending!` returns it.

Edge cases resolve exactly like the single-frame path:
  * error chunk                        → whole dict via `deliver_rpc_response!`
  * `total < 1` announced              → ErrorException
  * `index > total`                    → ErrorException
  * unknown/expired request_id         → no-op (caller already timed out)
"""
function deliver_chunk!(state::ServerState, cmd::AbstractDict)
    rid = String(get(cmd, "request_id", ""))
    isempty(rid) && return
    if haskey(cmd, "error")
        # A chunked request can also fail as ONE small frame (e.g. repo path
        # not inside the working copy); the caller checks for the `error` key.
        deliver_rpc_response!(state, rid, Dict{String,Any}(cmd))
        return
    end
    chunk = String(get(cmd, "chunk", ""))
    index = Int(get(cmd, "index", 0))
    total = Int(get(cmd, "total", 0))
    r = lock(state.lock) do
        acc = get(state.pending_chunks, rid, nothing)
        acc === nothing && return nothing  # timed out / never registered
        if acc.total === nothing
            # First frame: the worker ships the reply's other fields here
            # (repo, branch, the branch list, …).
            if total < 1
                delete!(state.pending_chunks, rid)
                return (acc.ch, ErrorException("git_diff: chunk frame announced total < 1"))
            end
            acc.total = total
            for (k, v) in cmd
                k in ("type", "request_id", "index", "total", "chunk") || (acc.meta[k] = v)
            end
        elseif index > acc.total
            delete!(state.pending_chunks, rid)
            return (acc.ch, ErrorException("git_diff: chunk index $index exceeds the announced $(acc.total)"))
        end
        write(acc.buf, chunk)
        acc.received += 1
        acc.received == acc.total || return nothing  # more frames to come
        # Last frame: reassemble and resolve the RPC with the full reply.
        acc.meta["patch"] = String(take!(acc.buf))
        delete!(state.pending_chunks, rid)
        return (acc.ch, acc.meta)
    end
    r === nothing && return
    ch, value = r
    try
        put!(ch, value)
    catch e
        e isa InvalidStateException || rethrow()
    end
    return
end

# What the hello frame says about this worker's install, against the spec this
# server hands out. A worker from before self-updating sends neither
# `auto_update` nor `update_spec`: it cannot install anything by itself and does
# not understand `force_update`, so the only remedy is a reinstall, and the card
# has to say so instead of showing it green. A current worker without a
# configured spec (a dev worker spawned from a checkout) cannot be judged and
# counts as current. Whether auto-update is on only changes the message: an
# outdated worker is outdated either way.
function worker_update_state(hello::AbstractDict, update_spec::Union{AbstractDict,Nothing})
    haskey(hello, "auto_update") || return (:reinstall, update_note(:reinstall))
    installed = get(hello, "update_spec", nothing)
    # Nothing to compare: an install that recorded no build, or a server that
    # has not resolved its own yet (`worker_update_spec`).
    (installed === nothing || update_spec === nothing || installed == update_spec) && return (:current, "")
    return (:available, update_note(:available; auto = get(hello, "auto_update", false) === true))
end

# The worker card's words for where an update stands (`WorkerInfo.update_state`).
# Each says whether anything is left to do, and what happens next by itself:
# without that, an update in progress, one waiting for its chats and a stuck one
# all look alike. `busy` is what a queued update waits out, `error` why it failed
# (for `:reinstall`: why the worker cannot update itself), `auto` whether it
# updates by itself at all.
function update_note(st::Symbol; busy::Integer = 0, error::AbstractString = "", auto::Bool = true)
    why = rstrip(error, '.')
    st === :current && return ""
    st === :available && return auto ?
        "A new worker version is available. It installs by itself once no chat runs here, or right away with Update now." :
        "A new worker version is available. Auto-update is off here: install it with Update now, or reinstall."
    st === :waiting && return string(
        "A new worker version is ready. It installs by itself once no chat runs here",
        busy > 0 ? " ($(busy) running now)" : "",
        ". Update now installs it right away; its chats restart on their next message.")
    st === :requested && return "Update requested; waiting for the worker to start it."
    st === :installing &&
        return "Installing the new version, which takes a few minutes. Nothing to do: the worker restarts and reconnects by itself."
    st === :restarting &&
        return "Installed. The worker restarts and reconnects by itself; if it stays away for more than a few minutes, read its log on that machine."
    st === :failed &&
        return "The update failed: $(why). The worker tries again in five minutes; Update now tries right away."
    st === :reinstall && return isempty(why) ?
        "This worker is too old to update itself. Reinstall it on that machine with the install command." :
        "This worker cannot update itself: $(why). Reinstall it on that machine with the install command."
    throw(ArgumentError("unknown worker update state $(repr(st))"))
end

"""
    handle_worker_link(state, ws, request)

One connection to `/w`. Reads the worker's hello, admits it by the credential on
`request` (identity.jl: checked by the proxy, or by the server itself on a
trusted network; one machine's server admits it outright), and
either resumes the worker's link (the hello names it and it is still alive) or
starts a new one, which kills and tears down whatever link the worker had
before. Returns once this connection ends; the link can outlive it.
"""
function handle_worker_link(state::ServerState, ws, request)
    t = WorkerLink.WebSocketTransport(ws)
    worker_id = "?"
    try
        hello = WorkerLink.read_hello(t; timeout = 10)
        info = decode_control(hello.app)
        credential = worker_credential(state.auth, request, state.worker_credentials[])
        if credential === nothing
            WorkerLink.refuse(t, "unauthorized: no valid worker credential (none given, revoked, or not through the proxy)")
            return
        end
        name      = String(get(info, "name", get(info, "hostname", "anon")))
        worker_id = String(get(info, "worker_id", name))
        # A rename in the UI survives reconnects: the worker knows nothing of it.
        existing  = get(state.workers[], worker_id, nothing)
        shown_as  = existing === nothing ? name : existing.name
        link, resumed = claim_worker_link!(state, worker_id, hello.link_id)
        ack = Dict{String,Any}(
            "ok"            => true,
            "registered_as" => shown_as,
            "worker_id"     => worker_id,
            # The same spec /install.jl serves, over the authenticated link.
            # Never resolved here: that asks GitHub, and a handshake waiting on
            # a bad network went unanswered (`nothing`: the worker keeps its build).
            "update_spec"   => worker_update_spec(state))
        # The agent adapters to keep installed (the worker's harnesses.jl).
        spec = state.harness_spec[]
        spec === nothing || (ack["harnesses"] = spec)
        WorkerLink.welcome!(link, t, hello, MsgPack.pack(ack); resumed)
        # A resumed link is the same worker process as before, so its record
        # stands; a new link may be a new install, a renamed host, a new build.
        # Link and record are stored only now, together, with the link
        # connected: whoever sees the worker can reach it, and the other way
        # round.
        if !resumed
            register_worker!(state, worker_id, shown_as, info, link, credential)
            existing === nothing || retire_replaced_credential!(state, worker_id, existing.credential, credential)
            # One reader per link: a resume keeps the control channel, and so
            # the reader that already serves it.
            Base.errormonitor(@async serve_worker_control(state, worker_id, link))
            worker_came_online!(state, worker_id, info)
            # Registered and online: the chats a crash of its previous run cut off
            # can be continued now.
            worker_run_started!(state, worker_id, info)
            # What its previous run left running dies now (processes.jl).
            Base.errormonitor(@async kill_leftovers!(state, worker_id))
            Base.errormonitor(@async update_on_connect!(state, worker_id, info))
        end
        # Returning closes the websocket, so stay until the connection ends.
        wait(t)
    catch e
        # Anything escaping here would vanish into the websocket layer, which
        # closes the socket without a word: the worker redials and loops forever
        # with nothing in our log.
        is_peer_gone(e) ||
            @error "Worker connection handler failed" worker_id exception = (e, catch_backtrace())
        WorkerLink.close_transport(t)
    end
    return nothing
end

# A machine installed again with a credential "Add worker" issued anew: the one
# it came with before is spare from now on, and a spare credential is only a way
# in for whoever finds the old install command. It stays while another worker
# still uses it (one command run on two machines).
function retire_replaced_credential!(state::ServerState, worker_id::String,
                                     old::AbstractString, new::AbstractString)
    (isempty(old) || old == new) && return nothing
    root = root_state(state)
    spare = @lock root.lock begin
        haskey(root.worker_credentials[], old) &&
            !any(w -> w.worker_id != worker_id && w.credential == old, values(root.workers[]))
    end
    spare || return nothing
    @info "worker credential retired: its machine came back with a new one" credential = old worker_id
    revoke_worker_credential!(root, old)
    return nothing
end

# The link this connection continues: the worker's current one when the hello
# names it and it is still alive, otherwise a new one (stored by
# `register_worker!`). A link replaced here is killed first, so its `:dead`
# handler tears the old registration down (its agents and chats' sessions are
# gone with the worker process that ran them) before the new one exists.
function claim_worker_link!(state::ServerState, worker_id::String, link_id::Vector{UInt8})
    old = worker_link(state, worker_id)
    if old !== nothing && WorkerLink.link_id(old) == link_id && WorkerLink.state(old) !== :dead
        return old, true
    end
    old === nothing || WorkerLink.kill!(old, "the worker connected with a new link")
    link = WorkerLink.Link(:server; id = link_id, name = worker_id,
                           grace         = state.worker_link_grace,
                           ping_interval = state.heartbeat_interval,
                           ping_deadline = state.heartbeat_deadline,
                           on_open       = ch -> accept_worker_channel(state, worker_id, ch),
                           on_state      = (l, st) -> worker_link_changed!(state, worker_id, l, st))
    return link, false
end

# A channel the worker opened: its relay's connection for a chat's MCP process
# (`"mcp"`), for an eval worker's live-render bridge (`"eval"`) or for a value
# exchange between two eval sessions (`"values"`, remote_values.jl), see
# BonitoWorker's mcp_relay.jl. A worker speaks for the chats it runs, and, as an
# eval host (`host`), for the chats that let it run their Julia. Answered the way
# the worker answers ours: `{ok: true}` (`accept_channel`) as the first frame
# once it is served, or an abort with the reason; the relay passes either on to
# the local process that asked.
accept_channel(ch::WorkerLink.LinkChannel) = send_control(ch, Dict{String,Any}("ok" => true))

function accept_worker_channel(state::ServerState, worker_id::String, ch::WorkerLink.LinkChannel)
    header = decode_control(WorkerLink.header(ch))
    project_id = String(get(header, "project_id", ""))
    project_id == SHARES_PROJECT && return accept_share_host_channel(state, worker_id, ch, header)
    host = get(header, "host", false) === true
    p = get(state.projects[], project_id, nothing)
    if p === nothing || (host ? !p.remote_eval : p.worker_id != worker_id)
        WorkerLink.abort(ch, "no chat '$(project_id)' this worker may speak for")
        return nothing
    end
    kind = get(header, "kind", "")
    if kind == "mcp"
        accept_channel(ch)
        serve_mcp_channel(state, MCPChannel(state, ch, project_id, host ? worker_id : ""))
    elseif kind == "progress"
        accept_channel(ch)
        serve_progress_channel(state, ch, project_id, worker_id)
    elseif kind == "eval"
        serve_eval_bridge(state, ch, eval_bridge_key(project_id, host ? worker_id : ""),
                          String(get(header, "prefix", "")))
    elseif kind == "values"
        serve_values_channel(state, ch, project_id, host ? worker_id : "", header)
    else
        WorkerLink.abort(ch, "unknown channel kind '$(kind)'")
    end
    return nothing
end

# Record the worker a hello describes and the link it is reachable over, and
# return its record. The user's initials survive (the worker knows nothing of
# them), and so does the `online` observable: chats hold on to it, so it must
# stay the same object.
function register_worker!(state::ServerState, worker_id::String, name::String,
                          hello::AbstractDict, link::WorkerLink.Link,
                          credential::AbstractString = "")
    existing = get(state.workers[], worker_id, nothing)
    update_state, update_message = worker_update_state(hello, worker_update_spec(state))
    online = existing === nothing ? Observable(false) : existing.online
    # The worker belongs to whoever issued its credential.
    cred = get(state.worker_credentials[], credential, nothing)
    w = WorkerInfo(
        worker_id,
        name,
        existing === nothing ? nothing : existing.initials,
        cred === nothing ? default_owner(state.auth) : cred.owner,
        String(credential),
        existing === nothing ? String[] : existing.shared_with,
        nothing,                 # ssh_target reserved for future rsync-over-ssh
        String(get(hello, "hostname", "")),
        String(get(hello, "home", "")),
        String(get(hello, "mcp_path", "")),
        Vector{String}(get(hello, "mcp_args", String[])),
        String(get(hello, "projects_root", "")),
        online,
        now(UTC),
        update_state,
        update_message,
        reported_harnesses(get(hello, "harnesses", nothing)),
        "",
    )
    w.capabilities = String[String(c) for c in get(hello, "capabilities", Any[]) if c isa AbstractString]
    @lock state.lock begin
        w.color_slot = existing === nothing ? free_color_slot(state.workers[], worker_id) : existing.color_slot
        state.worker_links[worker_id] = link
        state.workers[][worker_id] = w
        migrate_legacy_worker_refs!(state, w)
        save_workers!(state)
    end
    # From here on the link keeps it current (`worker_link_changed!`); what it
    # did before it was stored went unseen, so catch up once.
    WorkerLink.state(link) === :dead && (teardown_worker!(state, worker_id, link); return w)
    @lock state.link_events let
        connected = WorkerLink.state(link) === :connected
        online[] == connected || (online[] = connected)
        connected && wake_worker_chats!(state, worker_id)
    end
    # `migrate_legacy_worker_refs!` may have rewritten project rows, and the
    # project cards show the worker's name.
    notify_workers!(state)
    notify_projects!(state)
    @info "Worker registered" worker_id name hostname = w.hostname
    return w
end

# First contact of a new link: reconcile the worker's projects with its disk.
# Async, so the round trips never hold up the connection.
function worker_came_online!(state::ServerState, worker_id::String, hello::AbstractDict)
    # Drop projects whose scratch folder is gone (cleared on reboot).
    scratch = String[String(d) for d in get(hello, "scratch_dirs", Any[]) if d isa AbstractString && !isempty(d)]
    Base.errormonitor(@async try
        prune_missing_projects!(state, worker_id, scratch)
    catch e
        @warn "prune_missing_projects! failed" worker = worker_id exception = e
    end)
    # Chats start lazily, when the user opens one; only the folder→threads
    # browser is filled, and only the first time (later: the Rescan button). A
    # scan starts every installed agent, so what an earlier one found is kept,
    # without the folders deleted since.
    if state.scan_on_connect && !haskey(state.discovered[], worker_id)
        Base.errormonitor(@async try
            scan_and_store!(state, worker_id)
        catch e
            @warn "auto-scan on connect failed" worker_id exception = e
        end)
    else
        Base.errormonitor(@async prune_missing_discovered!(state, worker_id))
    end
    return nothing
end

"""
    prune_missing_discovered!(state, worker_id) -> Int

Drop the worker's discovered sessions (the folder→threads browser on its card)
whose folder no longer exists there, and return how many folders went. The list
comes from the last scan, and a folder deleted since would stay listed until the
next Rescan. One stat per folder on the worker; a folder it cannot answer for is
kept.
"""
function prune_missing_discovered!(state::ServerState, worker_id::AbstractString)
    wid = String(worker_id)
    rows = lock(() -> copy(get(state.discovered[], wid, Dict{String,Any}[])), state.lock)
    paths = unique(String(r["path"]) for r in rows if haskey(r, "path"))
    gone = Set(p for p in paths if worker_folder_gone(state, wid, p))
    isempty(gone) && return 0
    @lock state.lock let
        current = get(state.discovered[], wid, nothing)
        current === nothing || filter!(r -> !(get(r, "path", "") in gone), current)
        save_discovered!(state)
    end
    safe_notify!(state.discovered)
    @info "dropped discovered sessions in folders that no longer exist" worker = wid folders = length(gone)
    return length(gone)
end

# Does the connected worker say `path` is not there? An unreachable worker or a
# failed stat says nothing either way: false.
function worker_folder_gone(state::ServerState, worker_id::String, path::String)
    info = try
        stat_worker_path(state, worker_id, path)
    catch e
        (e isa WorkerUnreachableError || e isa ErrorException) || rethrow()
        return false
    end
    return !info.exists
end

# The link's state is the worker's: connected is online, detached is offline
# with everything kept for the reconnect, dead is gone.

# A worker that comes (back) online can take the messages its chats held while
# no session could be brought up there.
function wake_worker_chats!(state::ServerState, worker_id::AbstractString)
    chats = @lock state.lock let
        ChatModel[m for (pid, m) in state.chat_models
                  if (p = get(state.projects[], pid, nothing)) !== nothing && p.worker_id == worker_id]
    end
    foreach(wake_outbox!, chats)
    return nothing
end

function worker_link_changed!(state::ServerState, worker_id::String,
                              link::WorkerLink.Link, st::Symbol)
    worker_link(state, worker_id) === link || return nothing   # replaced or removed
    # The moment the link stops being connected is the moment to know which
    # chats were mid-turn: a crash cuts exactly those off (crash_recovery.jl).
    if st === :dead
        note_interrupted_turns!(state, worker_id)
        return teardown_worker!(state, worker_id, link)
    end
    w = get(state.workers[], worker_id, nothing)
    w === nothing && return nothing
    # A redial's handler can finish before the handler of the drop it resumes:
    # each acts on the link's state NOW, one at a time, so the last one leaves
    # it current. One that finds nothing to change was overtaken.
    lock(state.link_events) do
        online = WorkerLink.state(link) === :connected
        w.online[] == online && return
        if online
            forget_interrupted_turns!(state, worker_id)   # resumed: the same run goes on
        else
            note_interrupted_turns!(state, worker_id)
        end
        w.online[] = online
        progress_worker_connected!(state,worker_id,online)
        notify_workers!(state)
        if online
            @info "Worker connected" worker_id name = w.name
            wake_worker_chats!(state, worker_id)
            projects = lock(() -> collect(keys(state.process_jobs)), state.lock)
            foreach(pid -> refresh_process_tasks!(state,pid,worker_id), projects)
        else
            @info "Worker connection lost; its agents keep running until it reconnects" worker_id grace = state.worker_link_grace
        end
    end
    return nothing
end

# The worker's replies on its control channel, for as long as `link` lives.
function serve_worker_control(state::ServerState, worker_id::String, link::WorkerLink.Link)
    ctrl = WorkerLink.control_channel(link)
    try
        # Every typed reply maps back to a pending RPC by request_id;
        # deliver_rpc_response! is a no-op if the caller already timed out.
        for frame in ctrl
            try
                cmd = decode_control(frame)
                t   = get(cmd, "type", "")
                rid = String(get(cmd, "request_id", ""))
                if t == "update_status"
                    apply_update_status!(state, worker_id, cmd)
                elseif t == "harness_status"
                    apply_harness_status!(state, worker_id, cmd)
                elseif t == "managed_process_update"
                    managed_process_update!(state, worker_id, cmd["job"])
                elseif t in ("list_dir_response", "make_dir_response", "ensure_dir_response",
                             "stat_path_response", "read_file_range_response",
                             "list_project_files_response", "clone_repo_response",
                             "kill_file_writers_response", "git_diff_response",
                             "find_repos_response", "worker_state_response",
                             "read_log_response", "debug_checkout_response",
                             "stage_session_response", "install_session_response",
                             "discard_staging_response", "delete_session_response",
                             "open_eval_host_response",
                             "close_eval_host_response", "kill_processes_response", "managed_process_response")
                    deliver_rpc_response!(state, rid, Dict{String,Any}(cmd))
                elseif t == "scan_sessions_result"
                    sessions = [Dict{String,Any}(s) for s in get(cmd, "sessions", Any[])]
                    deliver_rpc_response!(state, rid, sessions)
                elseif t == "git_diff_chunk"
                    deliver_chunk!(state, cmd)
                else
                    # An allow-list: a NEW worker RPC whose reply type isn't
                    # listed above lands here, and its caller would otherwise
                    # sit out its full timeout with no clue why.
                    @warn "Worker control: unhandled reply type — the caller will time out" *
                          " (add it in serve_worker_control)" type = t worker_id maxlog = 5
                end
            catch e
                e isa InterruptException && rethrow()
                @warn "Worker control frame error" worker_id exception = (e, catch_backtrace())
            end
        end
    catch e
        # The control channel ends only with its link (aborted when it dies).
        e isa WebSockets.WebSocketError || rethrow()
    end
    return nothing
end

"""
    teardown_worker!(state, worker_id, link) -> Bool

Tear a worker's registration down once its link is dead, but ONLY if `link` is
still the worker's link. Returns `true` if it ran.

The chats are KEPT: their models, messages and panes stay, and the worker's
shared `online` observable shows them offline. Their agent sessions are stopped
(the agents died with the link), and a new link rebinds them on the next
message.
"""
function teardown_worker!(state::ServerState, worker_id::AbstractString, link::WorkerLink.Link)
    affected = String[]
    kept     = ChatModel[]
    is_current = lock(state.lock) do
        get(state.worker_links, worker_id, nothing) === link || return false
        delete!(state.worker_links, worker_id)
        for p in values(state.projects[])
            if p.worker_id == worker_id
                m = get(state.chat_models, p.id, nothing)
                m === nothing || push!(kept, m)
                push!(affected, p.id)
            end
        end
        return true
    end
    is_current || return false
    # Observable writes and agent teardown OUTSIDE the lock. The `online`
    # observable is shared into every one of the worker's ChatModels, so this
    # one flip pauses their pollers and shows the banner everywhere.
    haskey(state.workers[], worker_id) && (state.workers[][worker_id].online[] = false)
    for m in kept
        try; stop!(m.agent); catch e
            @warn "stopping agent on worker disconnect" project_id = m.project_id exception = e
        end
        shared(m).session_alive[] = false
    end
    # The worker's eval workers (and their bridges) are gone with it. So are its
    # chats' agent sessions, and with them the eval hosts those chats had on
    # OTHER workers: nobody is left to talk to them. Same as `stop_session!`.
    for pid in affected
        teardown_eval_bridge!(state, pid)
        close_eval_hosts!(state, pid)
    end
    notify_workers!(state)
    # NOT notify_chats!: the chats are kept, so the active-chats list is
    # unchanged; they render offline until the worker returns.
    release_projects_for_worker!(state, worker_id)
    @info "Worker gone (chats kept for its return)" worker_id
    return true
end

"""
    migrate_legacy_worker_refs!(state, w::WorkerInfo)

Pre-UUID `projects.json` rows stored the worker's display name in their
`worker_id` field (the JSON key was `worker_name` then; on load we feed it
into the same struct field). When the matching worker reconnects we know
the real UUID, so this rewrites those entries in place. Safe to call on
every connect — it's a no-op once everything is on the new schema.
"""
function migrate_legacy_worker_refs!(state::ServerState, w::WorkerInfo)
    legacy_keys = (w.name, w.hostname)
    rewrote = 0
    for p in values(state.projects[])
        if p.worker_id != w.worker_id && p.worker_id in legacy_keys
            @info "migrating project worker reference" project=p.name from=p.worker_id to=w.worker_id
            p.worker_id = w.worker_id
            rewrote += 1
        end
    end
    rewrote > 0 && save_projects!(state)
    return rewrote
end

"""
    rename_worker!(state, worker_id, new_name)

Update the display name of a connected worker. The worker_id (dict key)
is unchanged so all FK references in `projects` keep resolving.
"""
function rename_worker!(state::ServerState, worker_id::AbstractString,
                         new_name::AbstractString)
    haskey(state.workers[], worker_id) || error("Unknown worker_id: $worker_id")
    new = strip(String(new_name))
    isempty(new) && error("Worker name must not be empty")
    state.workers[][worker_id].name = new
    save_workers!(state)
    notify_workers!(state)
    return state.workers[][worker_id]
end

# Per-worker `[XX]` tag shown next to chat / project labels in the sidebar.
# Empty string clears the override (the UI then falls back to
# `derive_initials(name)`). Capped at 4 chars to leave room for short
# emoji sequences but not freeform text — that's what `name` is for.
function set_worker_initials!(state::ServerState, worker_id::AbstractString,
                              new_initials::AbstractString)
    haskey(state.workers[], worker_id) || error("Unknown worker_id: $worker_id")
    s = strip(String(new_initials))
    state.workers[][worker_id].initials = isempty(s) ? nothing :
        (length(s) > 4 ? String(first(s, 4)) : String(s))
    save_workers!(state)
    notify_workers!(state)
    return state.workers[][worker_id]
end

# A user's rename of a chat. Blank puts the default (the folder name) back.
# Writing the observable is all there is to it: the title hook
# (`track_project!`) persists and fans out. Same value = no-op, so committing
# an unchanged input doesn't rewrite projects.json.
function set_project_title!(p::ProjectInfo, new_title::AbstractString)
    s = String(strip(new_title))
    isempty(s) && (s = default_title(p))
    p.title[] == s || (p.title[] = s)
    return p
end
function set_project_title!(state::ServerState, project_id::AbstractString,
                            new_title::AbstractString)
    haskey(state.projects[], project_id) || error("Unknown project_id: $project_id")
    return set_project_title!(state.projects[][project_id], new_title)
end

"""
    remove_worker!(state, worker_id; remove_projects=true)

Forget a worker: drop it from `state.workers`, kill its link, and evict any
cached `ChatModel`s for its projects. By default its projects are also removed
from the list (their server-side chat history under `state_dir/chats/<id>/` is
left on disk, so a later re-import can still find it).

A worker whose process is still running dials again and re-registers itself
(on a new link: the old one is dead), so removal primarily targets
decommissioned (offline) workers.
"""
function remove_worker!(state::ServerState, worker_id::AbstractString;
                         remove_projects::Bool = true)
    wid = String(worker_id)
    link, dropped, evicted, affected = @lock state.lock let
        # Out of the table BEFORE the kill below, so its `:dead` handler finds
        # it replaced and leaves the teardown to this function.
        l = get(state.worker_links, wid, nothing)
        delete!(state.worker_links, wid)
        delete!(state.workers[], wid)
        dropped  = String[]
        evicted  = ChatModel[]
        affected = String[]
        for p in collect(values(state.projects[]))
            p.worker_id == wid || continue
            push!(affected, p.id)
            m = get(state.chat_models, p.id, nothing)
            m === nothing || push!(evicted, m)
            delete!(state.chat_models, p.id)
            if remove_projects
                delete!(state.projects[], p.id)
                # Same reason as in `prune_projects_with_missing_paths`: the
                # review state is keyed by project id and carries pending
                # comments, so it goes when the project does. NOT on a plain
                # session stop — that keeps the project, and a review you were
                # halfway through should survive restarting the agent.
                delete!(state.review_states, p.id)
                push!(dropped, p.id)
            end
        end
        save_workers!(state)
        remove_projects && save_projects!(state)
        (l, dropped, evicted, affected)
    end
    # Close evicted models so their consumer + background poller don't leak (see
    # teardown_worker!). Outside the lock — close()/stop! signal tasks.
    for m in evicted
        try; close(m); stop!(m.agent); catch e
            @warn "evicting chat model on worker removal" exception=e
        end
    end
    # The worker host is gone → its eval-bridge workers AND host-side wiring
    # (EVAL_WORKERS / BRIDGE_ATTACHED / MOUNTS) are dead. Tear them down for every
    # affected project so they don't leak — the worker-DISCONNECT path does this
    # too; explicit removal must not skip it. Idempotent.
    for pid in affected
        teardown_eval_bridge!(state, pid)
    end
    link === nothing || WorkerLink.kill!(link, "worker removed")
    notify_workers!(state)
    remove_projects && notify_projects!(state)
    notify_chats!(state)        # evicted chats drop out of the active-chats sidebar
    @info "Worker removed" worker_id=wid removed_projects=length(dropped)
    return nothing
end

"""
    close_worker_links!(state)

End every worker link, for a server that is shutting down. A link's tasks run
until it dies, and a detached one would otherwise wait out its grace period.
"""
function close_worker_links!(state::ServerState)
    links = lock(() -> collect(values(state.worker_links)), state.lock)
    foreach(link -> WorkerLink.kill!(link, "server shutting down"), links)
    return nothing
end

"""
    open_worker_channel(state, worker_id, header; priority, timeout = 30) -> LinkChannel

A channel to the worker for one agent session or one file transfer. `header` is
the request; its `kind` says which. The worker answers `{ok: true}` once it is
ready, or aborts the channel with the reason it can't, which is thrown here.
Lower `priority` goes first on the shared connection; the control channel is 0.
"""
function open_worker_channel(state::ServerState, worker_id::AbstractString,
                             header::AbstractDict; priority::Int, timeout::Real = 30.0)
    what = "$(header["kind"]) on '$(worker_id)'"
    ch = WorkerLink.open_channel(connected_link(state, worker_id), MsgPack.pack(header); priority)
    timed_out = Threads.Atomic{Bool}(false)
    timer = Timer(timeout) do _
        timed_out[] = true
        WorkerLink.abort(ch, "no answer within $(timeout)s")
    end
    unreachable() = WorkerUnreachableError(what, rpc_timeout_detail(state, worker_id, timeout))
    reply = try
        WebSockets.receive(ch)
    catch e
        e isa WebSockets.WebSocketError || rethrow()
        timed_out[] && throw(unreachable())
        reason = e.message.reason
        error("$(what) failed: $(isempty(reason) ? "the worker closed the channel" : reason)")
    finally
        close(timer)
    end
    timed_out[] && throw(unreachable())      # the answer and the timer crossed
    if get(decode_control(reply), "ok", false) !== true
        WorkerLink.abort(ch, "unexpected answer")
        error("$(what): unexpected answer from the worker")
    end
    return ch
end

# A RemoteSync transfer's channel. Bulk data: the lowest priority, so control
# traffic and agent sessions never wait behind it.
transfer_channel(state::ServerState, worker_id::AbstractString, header::AbstractDict;
                 timeout::Real) =
    open_worker_channel(state, worker_id, merge(Dict{String,Any}("kind" => "transfer"), header);
                        priority = 3, timeout)

# File transport: RemoteSync (librsync) over a transfer channel. The worker
# runs its side in its own task; the server's runs here in the caller's task,
# interleaved with channel reads/writes and file IO that both yield.

"""
    sync_dir_to_worker!(worker_name, src, dst; on_progress=nothing, quick_check=true)

Send the contents of server-side `src` to worker-side `dst` via librsync.
Additive: files under `dst` that `src` lacks are left alone, always. The
only receiver that mirrors (deletes what the sender lacks) is the server's own
pull, `sync_dir_from_worker!`.
Resumable: subsequent calls compute deltas against the worker's existing
files, so unchanged content isn't retransmitted. `quick_check=false` makes
the worker delta-check files even when size+mtime match (rsync --checksum
semantics) — required for directional overwrites where the destination may
hold different content with identical metadata.
"""
function sync_dir_to_worker!(state::ServerState, worker_name::String,
                              src::String, dst::String;
                              handoff_timeout::Real = 30.0,
                              on_progress = nothing,
                              quick_check::Bool = true)
    isdir(src) || error("Source path is not a directory: $src")
    notify_progress(on_progress, :phase, (msg = "Connecting to worker…",))
    ch = transfer_channel(state, worker_name, Dict(
        "direction"   => "to_worker",
        "dst_path"    => dst,
        "quick_check" => quick_check); timeout = handoff_timeout)
    try
        notify_progress(on_progress, :phase, (msg = "Streaming via librsync…",))
        RemoteSync.send_directory(src, RemoteSync.WebSocketIO(ch); on_progress = on_progress)
        notify_progress(on_progress, :phase, (msg = "Done",))
    finally
        close(ch)
    end
    return nothing
end

"""
    sync_dir_from_worker!(worker_name, src, dst; on_progress=nothing, quick_check=true)

Inverse: receive worker-side `src` into server-side `dst` via librsync.
Resumable in the same way as `sync_dir_to_worker!`; `quick_check=false`
forces delta-checking files whose size+mtime already match locally.
"""
function sync_dir_from_worker!(state::ServerState, worker_name::String,
                                src::String, dst::String;
                                handoff_timeout::Real = 30.0,
                                on_progress = nothing,
                                quick_check::Bool = true)
    mkpath(dst)
    notify_progress(on_progress, :phase, (msg = "Connecting to worker…",))
    ch = transfer_channel(state, worker_name, Dict(
        "direction" => "from_worker",
        "src_path"  => src); timeout = handoff_timeout)
    try
        notify_progress(on_progress, :phase, (msg = "Streaming via librsync…",))
        # The server's mirror tracks the worker, deletions included: this is the
        # ONE receiver that mirrors, and the folder is the server's own. The
        # receiver still refuses to empty a populated mirror for an empty worker
        # folder.
        RemoteSync.receive_directory(dst, RemoteSync.WebSocketIO(ch); on_progress = on_progress,
                                     quick_check = quick_check, delete_extraneous = true)
        notify_progress(on_progress, :phase, (msg = "Done",))
    finally
        close(ch)
    end
    return nothing
end

# Human-readable byte counts used by the progress callbacks above.
function format_bytes(n::Integer)
    n < 1024            && return "$n B"
    n < 1024^2          && return string(round(n / 1024;     digits=1), " KB")
    n < 1024^3          && return string(round(n / 1024^2;   digits=1), " MB")
                           return string(round(n / 1024^3;   digits=2), " GB")
end
format_bytes(n) = format_bytes(Int(n))

"""
    list_worker_dir(state, worker_name, path; timeout=5.0) → (path, entries) | error

Ask the named worker to readdir() `path` over its control WS. Empty `path`
asks for the worker's \$HOME. Returns a NamedTuple of (path, entries) where
entries is a Vector of NamedTuple (name, dir).
"""
function list_worker_dir(state::ServerState, worker_name::String, path::AbstractString;
                          timeout::Real = 5.0)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")

    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict(
            "type"       => "list_dir",
            "request_id" => rid,
            "path"       => String(path),
        ))
        take_pending!(state, ch, rid, timeout, "list_dir on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)   # T10: no leak on send failure
    end
    resp isa AbstractDict || error("list_dir on '$worker_name': unexpected response shape")
    haskey(resp, "error") && error("list_dir on '$worker_name': $(resp["error"])")
    return (path = String(resp["path"]),
            entries = [(name = String(e["name"]), dir = Bool(e["dir"]),
                        size = Int(get(e, "size", 0)))
                       for e in resp["entries"]])
end

"""
    make_worker_dir(state, worker_name, parent, name; timeout = 5.0) -> String

Create `parent/name` on the worker and return its absolute path. Backs the
folder picker's "New folder", so a project can be started somewhere that doesn't
exist yet. The worker rejects anything but a single path segment.
"""
function make_worker_dir(state::ServerState, worker_name::String,
                          parent::AbstractString, name::AbstractString;
                          timeout::Real = 5.0)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")

    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict(
            "type"       => "make_dir",
            "request_id" => rid,
            "parent"     => String(parent),
            "name"       => String(name),
        ))
        take_pending!(state, ch, rid, timeout, "make_dir on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("make_dir on '$worker_name': unexpected response shape")
    haskey(resp, "error") && error("make_dir on '$worker_name': $(resp["error"])")
    return String(resp["path"])
end

"""
    ensure_worker_dir(state, worker_name, path; timeout = 5.0) -> String

Ask the worker to `mkpath(path)` and return its normalized absolute path.
Unlike [`make_worker_dir`](@ref) the target is a FULL path that may span
several segments, and it is created if it doesn't exist (parents included).
Backs the picker's "type `/newname` to create it" flow. Throws if the path
exists as a non-directory (the worker refuses).
"""
function ensure_worker_dir(state::ServerState, worker_name::String,
                           path::AbstractString; timeout::Real = 5.0)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")

    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict(
            "type"       => "ensure_dir",
            "request_id" => rid,
            "path"       => String(path),
        ))
        take_pending!(state, ch, rid, timeout, "ensure_dir on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("ensure_dir on '$worker_name': unexpected response shape")
    haskey(resp, "error") && error("ensure_dir on '$worker_name': $(resp["error"])")
    return String(resp["path"])
end

"""
    stat_worker_path(state, worker_name, path; timeout=5.0)
        -> (exists, isfile, isdir, size, mtime, path)

Stat a single `path` on the worker (the editor open-guard asks before fetching).
`(size, mtime)` is the file's version stamp — [`fetch_show_file`](@ref) uses it
as the freshness key for the server mirror. Throws if the worker is disconnected
or the RPC errors.
"""
function stat_worker_path(state::ServerState, worker_name::String, path::AbstractString;
                          timeout::Real = 5.0)
    reachable(state, worker_name) ||
        throw(WorkerUnreachableError("stat_path on '$worker_name'", "worker is not connected"))

    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict(
            "type"       => "stat_path",
            "request_id" => rid,
            "path"       => String(path),
        ))
        take_pending!(state, ch, rid, timeout, "stat_path on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("stat_path on '$worker_name': unexpected response shape")
    haskey(resp, "error") && error("stat_path on '$worker_name': $(resp["error"])")
    return (exists = Bool(get(resp, "exists", false)),
            isfile = Bool(get(resp, "isfile", false)),
            isdir  = Bool(get(resp, "isdir", false)),
            range_reads = Bool(get(resp, "range_reads", false)),
            size   = Int(get(resp, "size", 0)),
            # A worker predating the mtime field reports 0.0 — that pins the
            # fingerprint to `size` alone, which is weaker but never WRONG
            # (a same-size rewrite just isn't detected), and the file-editor's
            # `refresh = true` path bypasses the fingerprint entirely.
            mtime  = Float64(get(resp, "mtime", 0.0)),
            path   = String(get(resp, "path", path)))
end

function read_worker_file_range(state::ServerState, worker_id::String,
                                path::String, start::Int, count::Int)
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict{String,Any}("type" => "read_file_range",
            "request_id" => rid, "path" => path, "start" => start, "count" => count))
        take_pending!(state, ch, rid, 30.0, "read_file_range on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    haskey(resp, "error") && error("read_file_range: $(resp["error"])")
    return ctrl_bytes(resp["data"])
end

"""
    list_worker_project_files(state, worker_name, root; timeout=20.0)
        -> (path, files::Vector{String}, truncated::Bool)

Ask the worker to walk `root` (skipping VCS / dependency / build dirs) and return
a flat, sorted list of file paths relative to `root` — the searchable project
file index. `timeout` is generous: a first scan of a large tree can take seconds.
"""
function list_worker_project_files(state::ServerState, worker_name::String,
                                   root::AbstractString; timeout::Real = 20.0)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")

    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict(
            "type"       => "list_project_files",
            "request_id" => rid,
            "path"       => String(root),
        ))
        take_pending!(state, ch, rid, timeout, "list_project_files on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("list_project_files on '$worker_name': unexpected response shape")
    haskey(resp, "error") && error("list_project_files on '$worker_name': $(resp["error"])")
    return (path = String(resp["path"]),
            files = String[String(f) for f in get(resp, "files", Any[])],
            truncated = Bool(get(resp, "truncated", false)))
end

const PROJECT_INDEX_TTL = 60.0   # seconds — re-walk the worker tree if older

# Block-fetch the project file index into `proj.file_index`, replacing the cache.
# Runs inside the shared single-flight task (see `ensure_project_file_index!`).
function refresh_project_file_index!(state::ServerState, proj::ProjectInfo)
    idx = proj.file_index
    try
        res = list_worker_project_files(state, proj.worker_id, proj.worker_path)
        @lock idx.lock begin
            idx.files     = res.files
            idx.truncated = res.truncated
            idx.loaded_at = now(UTC)
        end
    catch e
        @warn "project file index refresh failed" project=proj.id exception=e
        # Record the attempt so a dead worker isn't re-walked on every keystroke;
        # keep whatever files we already had.
        @lock idx.lock begin
            idx.loaded_at = now(UTC)
        end
    end
    return nothing
end

"""
    ensure_project_file_index!(state, proj; ttl=PROJECT_INDEX_TTL, force=false) -> Task | nothing

Single-flight refresh of `proj`'s file index. Returns the in-flight (or freshly
started) refresh `Task` when the cache is missing/stale/forced — concurrent
callers share that one walk and may `wait` on it — or `nothing` when the cache is
already fresh (use [`project_index_files`](@ref) directly).
"""
function ensure_project_file_index!(state::ServerState, proj::ProjectInfo;
                                    ttl::Real = PROJECT_INDEX_TTL, force::Bool = false)
    idx = proj.file_index
    return @lock idx.lock let
        if idx.refresh_task !== nothing && !istaskdone(idx.refresh_task)
            return idx.refresh_task                    # a walk is already running
        end
        age = idx.loaded_at === nothing ? Inf :
              (now(UTC) - idx.loaded_at).value / 1000
        if force || age > ttl
            idx.refresh_task = @async refresh_project_file_index!(state, proj)
            return idx.refresh_task
        end
        return nothing                                 # cache is fresh
    end
end

# Snapshot of the cached index (a copy, so callers can't mutate the shared vec).
project_index_files(proj::ProjectInfo) = @lock proj.file_index.lock begin
    copy(proj.file_index.files)
end

# SIGTERM every process holding `path` open on the worker — the direct stop
# for a background shell (the SDK gives no ACP kill primitive, but the shell
# keeps its `>> output` redirect open until it exits). Returns the killed
# pids; `supported=false` on a non-Linux worker. Best-effort: errors are
# returned, not thrown, so the caller can still finalize the UI.
function kill_worker_file_writers(state::ServerState, worker_id::AbstractString,
                                   path::AbstractString; timeout::Real = 10.0)
    reachable(state, worker_id) ||
        error("Worker '$worker_id' is not connected")
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict(
            "type" => "kill_file_writers", "request_id" => rid, "path" => String(path)))
        take_pending!(state, ch, rid, timeout, "kill_file_writers on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("kill_file_writers: unexpected response shape")
    haskey(resp, "error") && error("kill_file_writers on '$worker_id': $(resp["error"])")
    return (killed    = Int.(get(resp, "killed", Int[])),
            supported = Bool(get(resp, "supported", false)))
end

# Is a project's `worker_path` DEFINITIVELY gone on a connected worker? True only
# when the worker reports no folder there. A worker that cannot answer right now
# (gone, timed out) is UNCERTAIN → false. We never prune on doubt — that would
# delete a perfectly valid project.
#
# A `stat`, and nothing more: this runs for every project of a worker each time
# it connects. It used to be `inspect_path`, which walks the whole tree (file
# counts, sizes, git state): on a large checkout that outlasted its timeout, and
# the walks starved the worker's link while they ran.
function worker_path_missing(state::ServerState, worker_id::AbstractString,
                              path::AbstractString)::Bool
    reachable(state, worker_id) || return false
    st = try
        stat_worker_path(state, String(worker_id), path; timeout = 10.0)
    catch e
        e isa WorkerUnreachableError || rethrow()
        return false
    end
    return !st.isdir
end

# Whether `path` is `dir` or inside it, in the worker's own spelling of paths
# (a Windows worker reports `C:\…`).
function inside_dir(path::AbstractString, dir::AbstractString)
    sep = occursin('\\', dir) ? '\\' : '/'
    return path == dir || startswith(path, dir * sep)
end

# Drop this worker's registered projects in its scratch space (`scratch_dirs`,
# from its hello: `/tmp/jl_*` folders a reboot clears) whose folder is gone.
# Only there: a folder anywhere else that is missing when the worker connects is
# missing for now (a disk being moved, a share not mounted yet), and the chat is
# the user's. Pruning everything missing deleted 26 chats on 11-18, an app's chat
# and its data among them, while the worker's disk was being moved. A worker too old to name
# its scratch space prunes nothing. Never an in-use (locked) project, and only
# definitively-missing paths. Returns the number pruned.
function prune_missing_projects!(state::ServerState, worker_id::AbstractString,
                                 scratch_dirs::Vector{String})
    # Snapshot candidates under the lock (T14) so we don't iterate
    # `state.projects[]` while a locked writer rehashes it.
    candidates = @lock state.lock begin
        [(id, p.worker_path) for (id, p) in state.projects[]
         if p.worker_id == worker_id && p.locked_by === nothing &&
            any(d -> inside_dir(p.worker_path, d), scratch_dirs)]
    end
    dead = String[]
    for (id, wp) in candidates
        worker_path_missing(state, worker_id, wp) && push!(dead, id)
    end
    isempty(dead) && return 0
    @lock state.lock begin
        for id in dead
            haskey(state.projects[], id) && delete!(state.projects[], id)
            # The review state is keyed by project id and holds pending comments.
            # Leaving it behind would hand a future project that reuses the id
            # someone else's half-written review.
            delete!(state.review_states, id)
        end
        save_projects!(state)
    end
    notify_projects!(state)
    @info "pruned project(s) whose scratch folder is gone" worker = worker_id count = length(dead) ids = dead
    return length(dead)
end

"""
    scan_worker_sessions(state, worker_name; timeout = 15.0, agents = true) → Vector{Dict{String,Any}}

Ask the named worker to scan for existing agent sessions (Claude Code's running
processes + ~/.claude/projects/ history, and with `agents` every installed
agent that can list its own, one process each) and return the results. Blocks
until the worker replies or `timeout` seconds elapse.
"""
function scan_worker_sessions(state::ServerState, worker_name::String;
                                timeout::Real = 15.0, agents::Bool = true)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_name, Dict{String,Any}("type" => "scan_sessions", "request_id" => rid,
                                              "agents" => agents))
        take_pending!(state, ch, rid, timeout, "scan_sessions on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)   # T10
    end
    return resp isa AbstractVector ? resp : Dict{String,Any}[]
end

"""
    scan_and_store!(state, worker_id; agents = true) -> Vector{Dict}

Scan a worker for agent sessions and persist the result into
`state.discovered[worker_id]` (→ `discovered.json`), then notify so the
dashboard's folder→threads browser updates. A scan error is stored as a
single `{"error" => …}` entry (the panel surfaces it) rather than thrown, so
this is safe to call from a connect handler or a Rescan click. Returns the
stored vector.

`agents = false` scans Claude Code's session files alone and keeps the other
agents' sessions from the last full scan: the cheap form, for opening a chat.
One scan of each form runs per worker at a time; callers that come while it
runs get its result (tabs opening chats together used to start a scan each,
and the worker, starting every agent for each of them, answered none in time).
"""
function scan_and_store!(state::ServerState, worker_id::AbstractString; agents::Bool = true)
    key = (String(worker_id), agents)
    task, own = lock(state.lock) do
        running = get(state.scan_inflight, key, nothing)
        running === nothing || return (running, false)
        t = @task store_scan!(state, key...)
        state.scan_inflight[key] = t
        return (t, true)
    end
    if own
        schedule(task)
        try
            wait(task)
        finally
            lock(() -> get(state.scan_inflight, key, nothing) === task && delete!(state.scan_inflight, key),
                 state.lock)
        end
    end
    return fetch(task)
end

store_scan!(state::ServerState, wid::String, agents::Bool) =
    timed(() -> scan_and_save!(state, wid, agents), state, :scan; worker_id = wid, agents)

function scan_and_save!(state::ServerState, wid::String, agents::Bool)
    norm = try
        fresh = Dict{String,Any}[Dict{String,Any}(r) for r in scan_worker_sessions(state, wid; agents)]
        agents || keep_agent_rows!(fresh, get(state.discovered[], wid, Dict{String,Any}[]))
        fresh
    catch e
        e isa InterruptException && rethrow()
        # A failed scan says so NEXT TO what the last good one found. Storing the
        # error alone emptied the worker's project list ("projects (0)"), and it
        # stayed empty, on disk, until some later scan got through.
        @warn "scanning a worker's sessions failed; keeping what the last scan found" worker_id = wid exception = e
        kept = [r for r in get(state.discovered[], wid, Dict{String,Any}[]) if !haskey(r, "error")]
        push!(kept, Dict{String,Any}("error" => "the last scan failed: " * sprint(showerror, e)))
    end
    @lock state.lock begin
        state.discovered[][wid] = norm
        state.last_scan[wid] = time()
        save_discovered!(state)
    end
    # Every tab's worker cards rebuild their session lists from this.
    timed(() -> safe_notify!(state.discovered), state, :notify; signal = "discovered", rows = length(norm))
    # A scan never renames an existing chat. Its title is user-controlled.
    return norm
end

# A scan of the session files alone: the agents' own sessions (rows with a
# `provider`) come from the last full scan, unless the worker sent them anyway
# (one that predates `agents = false`).
function keep_agent_rows!(fresh::Vector{Dict{String,Any}}, previous)
    seen = Set(String(get(r, "session_id", "")) for r in fresh)
    for r in previous
        haskey(r, "provider") && !(String(get(r, "session_id", "")) in seen) && push!(fresh, r)
    end
    return fresh
end

# A title is "broken" if the current `meaningful_title` would change it —
# either reject it outright (wrapper-only blob ⇒ `nothing`) or return a
# different cleaned string (wrapper + prose where the wrapper part leaked
# through the older regex). Clean titles round-trip to themselves and the
# sweep ignores them.
function title_is_broken(provider::AgentProvider, t::AbstractString)
    s = String(t)
    cleaned = meaningful_title(provider, s)
    return cleaned === nothing || String(cleaned) != s
end

"""
    refresh_broken_titles!(state, worker_id) -> Int

Re-derive `p.title` for every project on `worker_id` whose saved title would
change under the current `meaningful_title` (wrapper leakage from an older
filter). For each broken title we try the original prompt from `chat.md`
first — that's almost always the best source. If chat.md is missing or its
first prompt also reduces to nothing, we fall back to the cleaned version
of the saved title; that's still better than leaving the leak.

Returns the number of titles touched. Idempotent — running it twice on the
same state is a no-op the second time.
"""
function refresh_broken_titles!(state::ServerState, worker_id::AbstractString)
    wid = String(worker_id)
    # Decide under the lock, write outside it: each title write runs the hook
    # (projects.json + a notify to every tab), which has no business inside
    # the table lock.
    repairs = @lock state.lock let
        out = Pair{ProjectInfo,String}[]
        for (pid, p) in state.projects[]
            p.worker_id == wid || continue
            # The wrappers to peel are the ones of the agent that WROTE the
            # title, so ask the project. A project that predates the field says
            # nothing and resolves to the default — which is Claude, the
            # assumption this used to hardcode for every project alike.
            provider = project_provider(p)
            # A chat still on its default (the folder name) was never titled by
            # a prompt, so there is no wrapper to peel — whatever the filter
            # would make of the folder name.
            titled(p) || continue
            title_is_broken(provider, p.title[]) || continue
            # Prefer the original prompt — re-running the filter against the
            # raw first user message recovers any prose the old truncation
            # dropped on the floor.
            chat_dir = chat_storage_dir(state, pid, p.server_path)
            raw = first_user_prompt(chat_dir)
            new_title = raw === nothing ? nothing : meaningful_title(provider, raw)
            # Fall back to cleaning the saved title in place — strictly an
            # improvement over the leaked form even when chat.md isn't
            # available (cwd moved, project imported, …).
            new_title === nothing && (new_title = meaningful_title(provider, p.title[]))
            # Nothing usable anywhere: back to the default, so the next real
            # prompt can title it cleanly.
            push!(out, p => (new_title === nothing ? default_title(p) : String(new_title)))
        end
        out
    end
    for (p, t) in repairs
        p.title[] = t
    end
    isempty(repairs) ||
        @info "refresh_broken_titles!: repaired $(length(repairs)) project title(s)" worker_id=wid
    return length(repairs)
end

"""
    clone_repo_on_worker(state, worker_name, url, dst_path;
                          pr_number = nothing, timeout = 120.0)

Ask the named worker to `git clone <url>` into `dst_path` (a path on the
worker, must not exist yet). For PRs, also fetches `pull/<n>/head` and
checks it out as `pr-<n>`. Throws on timeout or worker-reported errors.
"""
function clone_repo_on_worker(state::ServerState, worker_name::String,
                                url::AbstractString, dst_path::AbstractString;
                                pr_number::Union{Integer,Nothing} = nothing,
                                timeout::Real = 120.0)
    reachable(state, worker_name) ||
        error("Worker '$worker_name' is not connected")
    rid, ch = register_rpc!(state)

    payload = Dict{String,Any}(
        "type"       => "clone_repo",
        "request_id" => rid,
        "url"        => String(url),
        "dst_path"   => String(dst_path),
    )
    pr_number === nothing || (payload["pr_number"] = Int(pr_number))
    resp = try
        send_command(state, worker_name, payload)
        take_pending!(state, ch, rid, timeout, "clone_repo on '$worker_name'"; worker_id = worker_name)
    finally
        unregister_rpc!(state, rid)   # T10
    end
    resp isa AbstractDict || error("clone_repo '$url' on '$worker_name': unexpected response")
    haskey(resp, "error") &&
        error("clone_repo '$url' on '$worker_name': $(resp["error"])")
    return String(resp["dst_path"])
end

"""
    worker_state(state, worker_id; timeout = 15.0) -> Dict

Ask a worker to describe ITSELF: pid, uptime, memory, the agent binary it
resolves, and its live agent sessions (with whether each agent process is still
running and whether its ACP socket is up). The other half of the debug chat's
picture — the server knows what it *asked* the worker to do, this is what the
worker actually has.
"""
function worker_state(state::ServerState, worker_id::AbstractString; timeout::Real = 15.0)
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError("worker_state on '$worker_id'", "worker is not connected"))
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict{String,Any}("type" => "worker_state", "request_id" => rid))
        take_pending!(state, ch, rid, timeout, "worker_state on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("worker_state on '$worker_id': unexpected response shape")
    haskey(resp, "error") && error(String(resp["error"]))
    return Dict{String,Any}(resp)
end

# Is an agent turn running in any chat on this worker? Only the server knows:
# the worker sees agent processes, which exist for every open chat, busy or not.
function worker_turn_in_flight(state::ServerState, worker_id::AbstractString)
    models = @lock state.lock let
        ChatModel[m for (pid, m) in state.chat_models
                  if (p = get(state.projects[], pid, nothing)) !== nothing &&
                     p.worker_id == worker_id]
    end
    return any(m -> m.busy_active[], models)
end

# "Update now" means now. The worker is told to install immediately, cutting its
# idle agent processes (their chats respawn them on the next message); a turn
# in flight is the one thing we refuse to cut. The card shows `:requested` until
# the worker says it installs, then each step it reports (`apply_update_status!`),
# and `:current` once the replacement worker's hello arrives: the button's
# feedback is the worker's real state, not a banner.
function force_worker_update!(state::ServerState, worker_id::AbstractString)
    wid = String(worker_id)
    reachable(state, wid) ||
        throw(WorkerUnreachableError("force update", "worker is not connected"))
    worker_turn_in_flight(state, wid) &&
        throw(ArgumentError("a chat on this worker is mid-turn; let it finish or stop it, then update"))
    spec = worker_update_spec(state)
    spec === nothing && throw(ArgumentError(
        "the server has not found out which build to install yet (is GitHub reachable from it?); try again in a minute"))
    before = @lock state.lock let
        w = get(state.workers[], wid, nothing)
        w === nothing ? nothing : (w.update_state, w.update_message, w.update_since)
    end
    # Before the command goes out: the worker's answer must land after it, not
    # be overwritten by it. A worker predating `update_status` never answers,
    # so this stays, and stays true.
    set_worker_update!(state, wid, :requested, update_note(:requested))
    try
        send_command(state, wid, Dict{String,Any}("type" => "force_update", "immediate" => true, "update_spec" => spec))
    catch
        # Not requested after all: the card goes back to what it said.
        before === nothing || set_worker_update!(state, wid, before[1], before[2]; since = before[3])
        rethrow()
    end
    return nothing
end

# A new link ended every agent on the worker (its `link_state!`), so an outdated
# worker that updates itself installs the new build now, before chats start
# agents there again. Workers since 2026-11-30 do so by themselves on a new
# link; one from before waits until it is idle, which one open chat or one job
# kept it from: after a deploy, a worker waited 16 hours on 45 dead jobs.
function update_on_connect!(state::ServerState, worker_id::AbstractString, hello::AbstractDict)
    get(hello, "auto_update", false) === true || return nothing
    first(worker_update_state(hello, worker_update_spec(state))) === :available || return nothing
    try
        force_worker_update!(state, worker_id)
    catch e
        (e isa ArgumentError || e isa WorkerUnreachableError) || rethrow()
        @info "an outdated worker was not updated on connect; it updates once idle" worker_id reason = sprint(showerror, e)
    end
    return nothing
end

function set_worker_update!(state::ServerState, worker_id::AbstractString, st::Symbol,
                            msg::AbstractString; since::Float64 = time())
    found = lock(state.lock) do
        w = get(state.workers[], String(worker_id), nothing)
        w === nothing && return false
        w.update_state = st
        w.update_message = String(msg)
        w.update_since = since
        true
    end
    found && notify_workers!(state)
    return found
end

# What a worker says its managed agent adapters are at (its harnesses.jl).
reported_harnesses(x::AbstractDict) =
    Dict{String,String}(String(k) => String(v) for (k, v) in x if v isa AbstractString)
reported_harnesses(::Nothing) = Dict{String,String}()

# A worker finished (or failed) bringing its adapters to the spec: its card shows it.
function apply_harness_status!(state::ServerState, worker_id::AbstractString, cmd::AbstractDict)
    w = lock(() -> get(state.workers[], String(worker_id), nothing), state.lock)
    w === nothing && return false
    installed = get(cmd, "installed", nothing)
    installed isa AbstractDict ||
        (@warn "Worker harness_status carries no versions" worker_id; return false)
    @lock state.lock begin
        w.harnesses = reported_harnesses(installed)
        w.harness_error = String(get(cmd, "error", ""))
    end
    notify_workers!(state)
    return true
end

# The worker's account of an update, requested or its own (`update_status`
# frame): what the card shows from here on is the worker's state, not our guess.
# A worker repeats its step on every new link, since the hello alone reads an
# install under way as merely "available".
function apply_update_status!(state::ServerState, worker_id::AbstractString, cmd::AbstractDict)
    status = String(get(cmd, "status", ""))
    st = status == "waiting"     ? :waiting :
         status == "installing"  ? :installing :
         status == "restarting"  ? :restarting :
         status == "failed"      ? :failed :
         status == "unsupported" ? :reinstall : nothing
    if st === nothing
        @warn "Worker update_status: unknown status" worker_id status
        return false
    end
    msg = update_note(st; busy = Int(get(cmd, "busy", 0)), error = String(get(cmd, "error", "")))
    # How long the worker has been at this step (a worker predating it sends
    # nothing: from now): a card rebuilt by a reconnect keeps counting from
    # when the step began.
    since = time() - Float64(get(cmd, "elapsed", 0.0))
    return set_worker_update!(state, worker_id, st, msg; since)
end

"""
    worker_log(state, worker_id; lines, since, until, grep, timeout = 45.0) -> Dict

That worker's own log file, read ON the worker and returned whole.

Unlike most worker RPCs this does NOT throw when the worker cannot answer the
question — a worker that never started a log file answers `ok = false` with the
reason, because the point of this call is a fan-out across a fleet where a
refusal from one machine must not lose the other five. It still throws when the
worker is UNREACHABLE, which is a different fact.
"""
function worker_log(state::ServerState, worker_id::AbstractString;
                        lines::Integer = 200, since::AbstractString = "",
                        until::AbstractString = "", grep::AbstractString = "",
                        timeout::Real = 45.0)
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError("worker_log on '$worker_id'", "worker is not connected"))
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict{String,Any}("type" => "read_log", "request_id" => rid,
                                            "lines" => Int(lines), "since" => String(since),
                                            "until" => String(until), "grep" => String(grep)))
        take_pending!(state, ch, rid, timeout, "worker_log on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("worker_log on '$worker_id': unexpected response shape")
    return Dict{String,Any}(resp)
end

"""
    debug_checkout_on_worker(state, worker_id; repo, rev, packages, timeout = 900.0)
        -> path

Ask a worker for a BonitoAgents source checkout of its own and return where it
is — a path on the WORKER. That is the checkout it already runs from (a dev
install), or else a clone of `repo` at `rev` under its environment's `dev/`
with `packages` (the monorepo packages the installer put in that environment)
developed from it: `dev --local`, done for the user, so a worker restart runs
what gets edited there.

The timeout covers a first clone plus the precompile that follows the develop;
a repeat call finds the checkout in place and returns in seconds.
"""
function debug_checkout_on_worker(state::ServerState, worker_id::AbstractString;
                                  repo::AbstractString, rev::AbstractString,
                                  packages::Vector{String}, timeout::Real = 900.0)
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError("debug_checkout on '$worker_id'", "worker is not connected"))
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, String(worker_id), Dict{String,Any}(
            "type"       => "debug_checkout",
            "request_id" => rid,
            "repo"       => String(repo),
            "rev"        => String(rev),
            "packages"   => packages))
        take_pending!(state, ch, rid, timeout, "debug_checkout on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("debug_checkout on '$worker_id': unexpected response shape")
    haskey(resp, "error") && error("debug_checkout on '$worker_id': $(resp["error"])")
    path = String(resp["path"])
    @info "debug checkout ready on worker" worker_id path mode = get(resp, "mode", "") created = get(resp, "created", false)
    return path
end

# One request/response round trip for the session-state RPCs below: send
# `{type, request_id, fields...}`, wait for the worker's reply, and turn a reply
# that carries `error` into a thrown error naming the RPC and the worker.
function worker_rpc(state::ServerState, worker_id::AbstractString, kind::AbstractString,
                    fields::AbstractDict; timeout::Real)
    what = "$(kind) on '$(worker_id)'"
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError(what, "worker is not connected"))
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, String(worker_id),
                     merge(Dict{String,Any}("type" => kind, "request_id" => rid), fields))
        take_pending!(state, ch, rid, timeout, what; worker_id = String(worker_id))
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("$(what): unexpected response shape")
    haskey(resp, "error") && error("$(what): $(resp["error"])")
    return resp
end

"""
    stage_session_on_worker(state, worker_id; provider, cwd, session_id, staging)
        -> (path, entries, bytes)

Ask the worker to copy the agent's record of `session_id` (run by `provider` in
`cwd`) into `staging`, a directory under its projects root's
`TRANSFER_DIRNAME`, ready to be pulled with `sync_dir_from_worker!`. Errors when
there is no transcript to carry. First leg of "continue this chat on another
worker" — see `carry_session!`.
"""
function stage_session_on_worker(state::ServerState, worker_id::AbstractString;
                                 provider::AbstractString, cwd::AbstractString,
                                 session_id::AbstractString, staging::AbstractString,
                                 timeout::Real = 300.0)
    resp = worker_rpc(state, worker_id, "stage_session", Dict{String,Any}(
        "provider" => String(provider), "cwd" => String(cwd),
        "session_id" => String(session_id), "staging" => String(staging)); timeout)
    return (path = String(resp["path"]),
            entries = String[String(e) for e in get(resp, "entries", Any[])],
            bytes = Int(get(resp, "bytes", 0)))
end

"""
    install_session_on_worker(state, worker_id; provider, cwd, old_cwd, session_id, staging)
        -> path

Ask the worker to move the session record pushed into `staging` into the
transcript directory for `cwd`, rewriting the working directory it records from
`old_cwd`. Returns that directory. Last leg of `carry_session!`.
"""
function install_session_on_worker(state::ServerState, worker_id::AbstractString;
                                   provider::AbstractString, cwd::AbstractString,
                                   old_cwd::AbstractString, session_id::AbstractString,
                                   staging::AbstractString, timeout::Real = 300.0)
    resp = worker_rpc(state, worker_id, "install_session", Dict{String,Any}(
        "provider" => String(provider), "cwd" => String(cwd), "old_cwd" => String(old_cwd),
        "session_id" => String(session_id), "staging" => String(staging)); timeout)
    return String(resp["path"])
end

"""
    discard_staging_on_worker(state, worker_id; staging)

Remove a staging directory `stage_session_on_worker` left on the worker.
"""
function discard_staging_on_worker(state::ServerState, worker_id::AbstractString;
                                   staging::AbstractString, timeout::Real = 60.0)
    worker_rpc(state, worker_id, "discard_staging",
               Dict{String,Any}("staging" => String(staging)); timeout)
    return nothing
end

"""
    delete_session_on_worker(state, worker_id; provider, cwd, session_id, session = true, memory = false) -> entries

Delete the selected session data and shared project memory on the worker.
Returns the entries removed; a record that is already gone is not an error.
"""
function delete_session_on_worker(state::ServerState, worker_id::AbstractString;
                                  provider::AbstractString, cwd::AbstractString,
                                  session_id::AbstractString, session::Bool = true,
                                  memory::Bool = false, timeout::Real = 60.0)
    resp = worker_rpc(state, worker_id, "delete_session", Dict{String,Any}(
        "provider" => String(provider), "cwd" => String(cwd),
        "session_id" => String(session_id), "session" => session, "memory" => memory); timeout)
    return String[String(e) for e in get(resp, "entries", Any[])]
end

"""
    open_eval_host_on_worker(state, worker_id; project_id, env) -> (pid, existed)

Ask the worker to spawn (or confirm) the BonitoMCP eval host serving
`project_id`'s chat from that machine, with `env` (the project id) in the
process environment. The host connects through that worker's relay on its own;
`ensure_eval_host!` (remote_eval.jl) waits for that.
"""
function open_eval_host_on_worker(state::ServerState, worker_id::AbstractString;
                                  project_id::AbstractString, env::AbstractDict,
                                  timeout::Real = 60.0)
    resp = worker_rpc(state, worker_id, "open_eval_host", Dict{String,Any}(
        "project_id" => String(project_id),
        "env" => Dict{String,String}(String(k) => String(v) for (k, v) in env)); timeout)
    return (pid = Int(get(resp, "pid", 0)), existed = get(resp, "existed", false) === true)
end

"""
    close_eval_host_on_worker(state, worker_id; project_id) -> Bool

Kill the eval host the worker runs for `project_id`. `false` when there was none.
"""
function close_eval_host_on_worker(state::ServerState, worker_id::AbstractString;
                                   project_id::AbstractString, timeout::Real = 30.0)
    resp = worker_rpc(state, worker_id, "close_eval_host",
                      Dict{String,Any}("project_id" => String(project_id)); timeout)
    return get(resp, "killed", false) === true
end

"""
    git_diff_on_worker(state, worker_id, path; target = "", base = "", timeout = 60.0)
        -> (repo, branch, head, base, scope, target, worktree, commits, merge_base,
            dirty, default_base, branches, remote_branches, patch)

Ask the worker for one unified diff of the git repository containing `path` —
what the change-review tab shows. `target` empty means the working tree against
`HEAD` (everything uncommitted, which is what an agent's turn produces).
`target` a branch means what it changed since it split from `base` (the
remote's default branch when empty), like a pull request; for the checked-out
branch that includes the uncommitted work (`worktree`). Untracked files are
included as synthetic "new file" sections whenever the new side is the working
tree, so files the agent CREATED are reviewable too.

The patch comes back as raw text (transport: chunked as `git_diff_chunk`
frames, so no single control frame ever carries the whole multi-MB patch) and
is parsed by [`parse_unified_diff`](@ref) here on the server. `timeout` is
generous: a first diff of a big repo (cold page cache, thousands of files)
can take a while.
"""
function git_diff_on_worker(state::ServerState, worker_id::AbstractString,
                            path::AbstractString; target::AbstractString = "",
                            base::AbstractString = "", timeout::Real = 60.0)
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError("git_diff on '$worker_id'", "worker is not connected"))
    # Chunked reply, not one-frame: the patch runs to tens of MB on a busy
    # repo, and a single giant frame stalls BOTH sides (the worker's send holds
    # the ws send lock while its inline pong queues behind it; the server's
    # inline decode falls behind its heartbeat). register_chunked_rpc! +
    # deliver_chunk! reassemble the same value take_pending! returns here.
    rid, ch = register_chunked_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict(
            "type" => "git_diff", "request_id" => rid, "path" => String(path),
            "base" => String(base), "target" => String(target)))
        take_pending!(state, ch, rid, timeout, "git_diff on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("git_diff on '$worker_id': unexpected response shape")
    haskey(resp, "error") && error(String(resp["error"]))
    # A worker from before branch reviews ignores `target` and answers with the
    # uncommitted changes, which would then be shown as the branch.
    isempty(target) || haskey(resp, "worktree") ||
        error("this worker's BonitoWorker is too old to review a branch; update the worker")
    return (repo   = String(get(resp, "repo", "")),
            branch = String(get(resp, "branch", "")),
            head   = String(get(resp, "head", "")),
            base   = String(get(resp, "base", "")),
            # "" when the project IS the repo root; otherwise the sub-path the
            # diff was limited to.
            scope  = String(get(resp, "scope", "")),
            target = String(get(resp, "target", "")),
            # The new side is the files on disk (always so for an older worker).
            worktree = get(resp, "worktree", true) === true,
            commits  = Int(get(resp, "commits", 0)),
            merge_base = String(get(resp, "merge_base", "")),
            dirty    = get(resp, "dirty", false) === true,
            default_base = String(get(resp, "default_base", "")),
            branches = String[String(b) for b in get(resp, "branches", ())],
            remote_branches = String[String(b) for b in get(resp, "remote_branches", ())],
            patch  = String(get(resp, "patch", "")))
end

"""
    find_repos_on_worker(state, worker_id, path; max_depth = 4, timeout = 15.0)
        -> (repos, truncated, unreadable)

The git checkouts at or under `path` **on the worker**, for the review tab's
folder picker. A project folder is routinely a workspace holding several
checkouts rather than being one itself, and the server cannot answer this by
looking at its own filesystem.

`timeout` is short on purpose. This runs while a tab is opening and the answer
is a convenience — the picker still works from the project folder alone if the
scan is slow or the worker is busy, so waiting a minute for it would trade the
thing the user asked for against the thing they can already do.
"""
function find_repos_on_worker(state::ServerState, worker_id::AbstractString,
                              path::AbstractString; max_depth::Int = 4,
                              timeout::Real = 15.0)
    reachable(state, worker_id) ||
        throw(WorkerUnreachableError("find_repos on '$worker_id'", "worker is not connected"))
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, worker_id, Dict(
            "type" => "find_repos", "request_id" => rid,
            "path" => String(path), "max_depth" => max_depth))
        take_pending!(state, ch, rid, timeout, "find_repos on '$worker_id'"; worker_id = worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    resp isa AbstractDict || error("find_repos on '$worker_id': unexpected response shape")
    haskey(resp, "error") && error(String(resp["error"]))
    repos = String[String(p) for p in get(resp, "repos", [])]
    return (repos      = repos,
            truncated  = get(resp, "truncated", false) === true,
            unreadable = Int(get(resp, "unreadable", 0)))
end

"""
    fetch_file_from_worker(state, worker_name, src_path, dst_path;
                            handoff_timeout = 15.0, on_progress = nothing)

Stream a single file from the named worker into `dst_path` on the server.
A transfer channel like directory sync's, but with direction
`"file_from_worker"` and `RemoteSync.send_file`/`receive_file` for
chunked, memory-bounded transfer. No size cap.

Used by the chat UI's bt_show preview renderer when the file isn't in
`<server_path>/<relpath>` yet (e.g. unsynced project, or a fresh tool
result before the file gets RemoteSync'd as part of a project sync).
"""
function fetch_file_from_worker(state::ServerState, worker_name::String,
                                  src_path::AbstractString,
                                  dst_path::AbstractString;
                                  handoff_timeout::Real = 15.0,
                                  on_progress = nothing)
    ch = transfer_channel(state, worker_name, Dict(
        "direction" => "file_from_worker",
        "src_path"  => String(src_path)); timeout = handoff_timeout)
    try
        RemoteSync.receive_file(String(dst_path), RemoteSync.WebSocketIO(ch); on_progress)
    finally
        close(ch)
    end
    return String(dst_path)
end

"""
    send_file_to_worker!(state, worker_name, src_path, dst_path;
                          handoff_timeout = 15.0, on_progress = nothing)

Inverse of `fetch_file_from_worker`: push a single file from the
server-side `src_path` to the worker-side `dst_path`. No directory
walking — used when only one file changed (image paste, single tool
output, Julia eval artifact) and a full project sync would be
overkill on a large project tree.

Worker writes the bytes via `RemoteSync.receive_file`, which writes
straight to disk in bounded chunks (memory-safe regardless of size)
and creates any missing parent directories.
"""
function send_file_to_worker!(state::ServerState, worker_name::String,
                                src_path::AbstractString,
                                dst_path::AbstractString;
                                handoff_timeout::Real = 15.0,
                                on_progress = nothing)
    isfile(src_path) || error("Source path is not a file: $src_path")
    ch = transfer_channel(state, worker_name, Dict(
        "direction" => "file_to_worker",
        "dst_path"  => String(dst_path)); timeout = handoff_timeout)
    try
        wsio = RemoteSync.WebSocketIO(ch)
        RemoteSync.send_file(String(src_path), wsio; on_progress)
        # The worker closes once the file is on its disk: returning after that
        # means the file is there.
        RemoteSync.wait_peer_close(wsio)
    finally
        close(ch)
    end
    return String(dst_path)
end

# NOTE: WS-backed ACP I/O now lives in `WorkerTransport` (src/transport.jl)
# as `AgentClientProtocol.send` / `recv` and `Base.close` overloads — the
# Connection talks to the transport via dispatched verbs, not callbacks.
