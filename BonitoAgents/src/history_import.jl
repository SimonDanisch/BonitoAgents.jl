# ── Bringing the old per-chat files into the history database ───────────────
# Until 2026-12 every chat kept its history in `<state_dir>/chats/<id>/`:
# `chat.md` (the transcript), `tools/<tool id>.json` (tool bodies),
# `tools/<tool id>.run.json` (eval runs' final content) and `acp.jsonl` (the raw
# agent log). The first server with the database imports them once, a chat per
# transaction, and leaves the files where they are, so the version before still
# finds them. A chat whose row is in the database is never imported again.
#
# None of the files has the whole history. The version before replaced a chat's
# transcript with the agent's record whenever the two did not line up and kept
# only the transcript from before the LAST replacement (`chat.md.bak`): on the
# Mini, 7,423 of the user's prompts were left only in the raw log. The raw log in
# turn lacks what came from the agent's record (a session brought in from
# outside) and what came before it. So a chat's history is all three: the turns
# of `chat.md.bak`, those of `chat.md` it lacks, then those of the raw log both
# lack, read back from the log. Each turn once, in order (`merge_turns`).
#
# The raw log is read twice, a line at a time: once to find its turns, once to
# read the turns the transcripts lack. Of its frames, only the ones
# `trim_history!` would keep come in; old tool bodies come in trimmed.

"""
    import_chat_dirs!(db, chats_dir; now, frames_for, tools_for) -> NamedTuple

Import every chat folder in `chats_dir` that has a `chat.md` and no row in `db`
yet. Returns how many chats, messages, tool bodies and frames came in, and how
many turns were missing from `chat.md` and taken from `chat.md.bak` and the raw
log. `frames_for` and `tools_for` are `trim_history!`'s.
"""
function import_chat_dirs!(db::ServerDB, chats_dir::AbstractString; now::DateTime = Dates.now(UTC),
                           frames_for::Period = Day(14), tools_for::Period = Day(30))
    counts = (chats = 0, messages = 0, tools = 0, frames = 0, from_backup = 0, from_log = 0)
    isdir(chats_dir) || return counts
    t0 = time()
    ids = filter(id -> isfile(joinpath(chats_dir, id, "chat.md")), sort!(readdir(chats_dir)))
    for (i, id) in enumerate(ids)
        h = ChatHistory(db, id)
        chat_row(h) === nothing || continue
        t1 = time()
        n = import_chat_dir!(h, joinpath(chats_dir, id); now, frames_for, tools_for)
        counts = map(+, counts, (chats = 1, n...))
        @info "imported a chat into the database ($i of $(length(ids)))" chat = id n... seconds = round(time() - t1; digits = 1)
    end
    counts.chats > 0 && @info "imported chat histories into the database" counts... seconds = round(time() - t0; digits = 1)
    return counts
end

"""
    import_chat_dir!(h, dir; now, frames_for, tools_for) -> NamedTuple

Import one chat folder in one transaction. Returns how many messages, tool
bodies and frames came in, and how many turns came from `chat.md.bak` and from
the raw log.
"""
function import_chat_dir!(h::ChatHistory, dir::AbstractString; now::DateTime = Dates.now(UTC),
                          frames_for::Period = Day(14), tools_for::Period = Day(30))
    meta, stamped = parse_chat_md(read(joinpath(dir, "chat.md"), String))
    bak = joinpath(dir, "chat.md.bak")
    older = isfile(bak) ? md_turns(last(parse_chat_md(read(bak, String)))) : ImportTurn[]
    current = md_turns(stamped)
    log = joinpath(dir, "acp.jsonl")
    frames_from = history_time(now - frames_for)
    tools_from = history_time(now - tools_for)
    nframes = 0
    nmessages = 0
    from_backup = 0
    from_log = 0
    bodies = Dict{Tuple{String,String},Tuple{String,String}}()   # (id, part) => (ts, body)
    @lock h.db.lock SQLite.transaction(h.db.db) do
        exec!(h.db.db, "INSERT INTO chats (id, session_id, cwd, created) VALUES (?, ?, ?, ?)",
              (h.chat, meta.session_id, meta.cwd, meta.created))
        stmt = DBInterface.prepare(h.db.db, "INSERT INTO frames (chat, ts, dir, msg) VALUES (?, ?, ?, ?)")
        logged = ImportTurn[]
        if isfile(log)
            logged = scan_log(log) do dir, msg, ts
                ts >= frames_from || return
                exec!(stmt, (h.chat, ts, dir, String(msg)))
                nframes += 1
            end
        end
        DBInterface.close!(stmt)

        base = merge_turns(older, current)
        turns = merge_turns(base, logged)
        from_backup = length(base) - length(current)
        from_log = count(t -> !isempty(t.span), turns)
        stmt = DBInterface.prepare(h.db.db, INSERT_MESSAGE_SQL)
        io = isempty(logged) ? nothing : open(log)
        try
            for t in turns
                rows = isempty(t.span) ? t.rows : log_turn_rows!(bodies, io, t)
                foreach(((ts, row),) -> exec!(stmt, message_args(h.chat, ts, row)), rows)
                nmessages += length(rows)
            end
        finally
            io === nothing || close(io)
        end
        DBInterface.close!(stmt)

        # The tool folder's bodies are what the chat kept; the log's fill in
        # the ones it lacks.
        for t in tool_files(joinpath(dir, "tools"))
            bodies[(t.id, t.part)] = (t.ts, t.body)
        end
        stmt = DBInterface.prepare(h.db.db, UPSERT_TOOL_SQL)
        for ((id, part), (ts, body)) in bodies
            old = ts < tools_from
            exec!(stmt, (h.chat, id, part, old ? trim_tool_body(body) : body, ts, Int(old)))
        end
        DBInterface.close!(stmt)
        return nothing
    end
    return (messages = nmessages, tools = length(bodies), frames = nframes, from_backup, from_log)
end

# A `string(::DateTime)` from a chat.md header or block title, as `history_time`.
function old_time(s::AbstractString)::Union{String,Nothing}
    t = tryparse(DateTime, s)
    return t === nothing ? nothing : history_time(t)
end

"""
    parse_chat_md(src) -> (meta, stamped)

A `chat.md`: its `+++` TOML front matter (`session_id`, `cwd`, `created`) and
its admonition blocks (`!!! <category> "<title>"` and a body indented by four
spaces) as `(ts, MessageRow)` pairs. Blocks without a time of their own (tools,
thoughts, plans) take the time of the block before.
"""
function parse_chat_md(src::AbstractString)
    lines = split(src, '\n')
    n = length(lines)
    i = 1
    front = Dict{String,Any}()
    if i <= n && strip(lines[i]) == "+++"
        j = i + 1
        while j <= n && strip(lines[j]) != "+++"
            j += 1
        end
        front = TOML.parse(join(lines[(i + 1):(j - 1)], '\n'))
        i = j + 1
    end
    created = something(old_time(String(get(front, "created", ""))), history_time())
    meta = (session_id = String(get(front, "session_id", "")), cwd = String(get(front, "cwd", "")),
            created = created)
    stamped = Tuple{String,MessageRow}[]
    ts = created
    header = r"^!!! (\w+)(?:\s+\"(.*)\")?\s*$"
    while i <= n
        h = match(header, lines[i])
        if h === nothing
            i += 1
            continue
        end
        category = String(h.captures[1])
        title = h.captures[2] === nothing ? "" : String(h.captures[2])
        i += 1
        body_lines = String[]
        while i <= n && match(header, lines[i]) === nothing
            ln = lines[i]
            push!(body_lines, startswith(ln, "    ") ? chop(ln; head = 4, tail = 0) : ln)
            i += 1
        end
        body = String(strip(join(body_lines, '\n')))
        if category in ("user", "assistant", "summary")
            ts = something(old_time(title), ts)
        end
        row = chat_md_row(Val(Symbol(category)), title, body)
        row === nothing || push!(stamped, (ts, row))
    end
    return meta, stamped
end

chat_md_row(::Val{:user}, title, body) = MessageRow("user", body)
chat_md_row(::Val{:assistant}, title, body) = MessageRow("agent", body)
# `chat.md` wrote two things as `summary` blocks: a compaction's summary, and
# our own note that a resume rebuilt the history. Nothing but our note's fixed
# wording tells them apart in the old files.
chat_md_row(::Val{:summary}, title, body) =
    MessageRow(startswith(body, REBUILT_NOTE) ? "note" : "summary", body)
chat_md_row(::Val{:plan}, title, body) = MessageRow("plan", body)
chat_md_row(::Val{:thought}, title, body) = MessageRow("thought", body; ref = title)
# The title is "kind · status · id · key" (chats from before the key have three
# parts); the body the tool's title in backticks, then its summary.
function chat_md_row(::Val{:tool}, title, body)
    parts = split(title, " · "; limit = 4)
    kind, status, id, key =
        length(parts) == 4 ? parts :
        length(parts) == 3 ? (parts..., "") : ("other", "completed", "", "")
    m = match(r"`([^`]*)`", body)
    tool_title = m === nothing ? "" : String(m.captures[1])
    summary = m === nothing ? "" :
        String(strip(body[nextind(body, m.offset + ncodeunits(m.match) - 1):end]))
    return MessageRow("tool", summary; ref = id, title = tool_title, tool_kind = kind,
                      tool_status = status, tool_key = key)
end
chat_md_row(::Val, title, body) = nothing

const REBUILT_NOTE = "History reloaded from the live session"

# `tools/<id>.json` (part `call`) and `tools/<id>.run.json` (part `run`), with
# when each was written.
function tool_files(dir::AbstractString)
    out = @NamedTuple{id::String, part::String, body::String, ts::String}[]
    isdir(dir) || return out
    for f in readdir(dir)
        endswith(f, ".json") || continue
        run = endswith(f, ".run.json")
        id = run ? chopsuffix(f, ".run.json") : chopsuffix(f, ".json")
        path = joinpath(dir, f)
        push!(out, (id = String(id), part = run ? "run" : "call", body = read(path, String),
                    ts = history_time(unix2datetime(mtime(path)))))
    end
    return out
end

# ── Turns ────────────────────────────────────────────────────────────────────

# One turn of a transcript: a user message and what came after it, up to the
# next user message (the rows before the first one are a turn without a user
# message). `keys` name the user message the same way in every source
# (`turn_keys`). A turn from a chat.md has its `rows`; one from the raw log has
# where it is in the file (`span`, bytes), read only when it is needed.
struct ImportTurn
    keys::Vector{String}
    ts::String
    rows::Vector{Tuple{String,MessageRow}}
    span::UnitRange{Int}
end

# A chat.md's rows as turns. Our note that a resume rebuilt the history is
# left out: the import puts back what that rebuild lost.
function md_turns(stamped::AbstractVector)
    turns = ImportTurn[]
    for (ts, row) in stamped
        row.kind == "note" && startswith(row.text, REBUILT_NOTE) && continue
        if row.kind == "user" || isempty(turns)
            keys = row.kind == "user" ? turn_keys(row.text) : String[]
            push!(turns, ImportTurn(keys, ts, Tuple{String,MessageRow}[], 1:0))
        end
        push!(turns[end].rows, (ts, row))
    end
    return turns
end

const INTERRUPTED = r"\[Request interrupted by user(?: for tool use)?\]"

# What identifies a user message across the sources: its text without the
# attached files, in short. The agent's record joins a prompt that was
# interrupted to the next one ("A[Request interrupted by user]B"), where the
# chat and the raw log have two, so each part is a key of its own.
function turn_keys(text::AbstractString)
    shown, files = split_attachment_suffix(text)
    shown = replace(shown, "(image attached)" => "", "(file attached)" => "")
    keys = String[]
    for part in split(shown, INTERRUPTED)
        k = replace(strip(part), r"\s+" => " ")
        isempty(k) || push!(keys, first(k, 200))
    end
    isempty(keys) && push!(keys, "files: " * join(files, " "))
    return keys
end

"""
    merge_turns(x, y) -> Vector{ImportTurn}

All turns of `x`, and the turns of `y` that `x` lacks, in order. A turn of `y`
whose user messages all line up with ones of `x` (`align` over their `keys`) is
the same turn and `x`'s is kept. One that lines up with none goes after the turn
of `x` the turn before it lined up with, among the turns of `x` that line up
with nothing by time.

A turn of `y` that lines up only in part ("q1", interrupted, "q2" where `x` has
just "q1") has something `x` lacks, so it is kept whole: in place of the turn of
`x` when that one is all inside it, else right after it.
"""
function merge_turns(x::Vector{ImportTurn}, y::Vector{ImportTurn})
    isempty(y) && return x
    ex = [(t, k) for (t, turn) in enumerate(x) for k in turn.keys]
    ey = [(t, k) for (t, turn) in enumerate(y) for k in turn.keys]
    xs_of = [Int[] for _ in y]                # turns of x each turn of y lines up with, one per key
    ys_of = [Int[] for _ in x]
    for (i, j) in align(last.(ex), last.(ey))
        push!(xs_of[first(ey[j])], first(ex[i]))
        push!(ys_of[first(ex[i])], first(ey[j]))
    end
    kept = copy(x)                            # what goes out in place of each turn of x
    after = [ImportTurn[] for _ in 0:length(x)]   # after[t + 1]: the turns of y that go after x[t]
    slot = 0
    for (t, turn) in enumerate(y)
        xt = xs_of[t]
        if isempty(xt)
            push!(after[slot + 1], turn)
            continue
        end
        slot = max(slot, maximum(xt))
        length(xt) == length(turn.keys) && continue
        s = first(xt)
        if all(==(s), xt) && length(ys_of[s]) == length(x[s].keys) && all(==(t), ys_of[s])
            kept[s] = turn
        else
            push!(after[slot + 1], turn)
        end
    end
    out = ImportTurn[]
    waiting = copy(after[1])
    for (t, turn) in enumerate(x)
        if !isempty(ys_of[t])
            append!(out, waiting)
            empty!(waiting)
        else
            while !isempty(waiting) && !isempty(turn.ts) && !isempty(first(waiting).ts) &&
                  first(waiting).ts < turn.ts
                push!(out, popfirst!(waiting))
            end
        end
        push!(out, kept[t])
        append!(waiting, after[t + 1])
    end
    append!(out, waiting)
    return out
end

"""
    align(a, b) -> Vector{Tuple{Int,Int}}

Which entries of `a` and `b` are the same, as increasing index pairs: a longest
common subsequence the way `patience diff` finds one. Shared starts and ends
first, then the entries that occur once in each as anchors (the longest run of
them in order), the same between the anchors, and a plain longest common
subsequence for a stretch without anchors when it is small enough.
"""
function align(a::AbstractVector, b::AbstractVector; max_cells::Int = 4_000_000)
    pairs = Tuple{Int,Int}[]
    align!(pairs, a, b, 1, length(a), 1, length(b), max_cells)
    return pairs
end

function align!(pairs, a, b, alo, ahi, blo, bhi, max_cells)
    while alo <= ahi && blo <= bhi && a[alo] == b[blo]
        push!(pairs, (alo, blo))
        alo += 1
        blo += 1
    end
    tail = Tuple{Int,Int}[]
    while alo <= ahi && blo <= bhi && a[ahi] == b[bhi]
        push!(tail, (ahi, bhi))
        ahi -= 1
        bhi -= 1
    end
    if alo <= ahi && blo <= bhi
        anchors = unique_anchors(a, b, alo, ahi, blo, bhi)
        if isempty(anchors)
            lcs!(pairs, a, b, alo, ahi, blo, bhi, max_cells)
        else
            for (i, j) in anchors
                align!(pairs, a, b, alo, i - 1, blo, j - 1, max_cells)
                push!(pairs, (i, j))
                alo, blo = i + 1, j + 1
            end
            align!(pairs, a, b, alo, ahi, blo, bhi, max_cells)
        end
    end
    append!(pairs, Iterators.reverse(tail))
    return pairs
end

# The entries that occur exactly once in a[alo:ahi] and once in b[blo:bhi], the
# longest run of them that is in order in both.
function unique_anchors(a, b, alo, ahi, blo, bhi)
    ca = Dict{eltype(a),Int}()
    for i in alo:ahi
        ca[a[i]] = haskey(ca, a[i]) ? 0 : i
    end
    cb = Dict{eltype(b),Int}()
    for j in blo:bhi
        cb[b[j]] = haskey(cb, b[j]) ? 0 : j
    end
    both = sort!([(i, cb[k]) for (k, i) in ca if i != 0 && get(cb, k, 0) != 0])
    return longest_increasing(both)
end

# Of pairs sorted by their first index, the longest run increasing in the second.
function longest_increasing(pairs::Vector{Tuple{Int,Int}})
    tails = Int[]          # the smallest second index ending a run of each length
    ends = Int[]           # which pair that is
    prev = zeros(Int, length(pairs))
    for (k, (_, j)) in enumerate(pairs)
        pos = searchsortedfirst(tails, j)
        if pos > length(tails)
            push!(tails, j)
            push!(ends, k)
        else
            tails[pos] = j
            ends[pos] = k
        end
        prev[k] = pos > 1 ? ends[pos - 1] : 0
    end
    out = Tuple{Int,Int}[]
    k = isempty(ends) ? 0 : ends[end]
    while k != 0
        push!(out, pairs[k])
        k = prev[k]
    end
    return reverse!(out)
end

function lcs!(pairs, a, b, alo, ahi, blo, bhi, max_cells)
    n, m = ahi - alo + 1, bhi - blo + 1
    if n * m > max_cells
        @warn "two transcripts differ too much to line up; the turns in between are all kept" turns = (n, m)
        return pairs
    end
    L = zeros(Int32, n + 1, m + 1)
    for j in m:-1:1, i in n:-1:1
        L[i, j] = a[alo + i - 1] == b[blo + j - 1] ? L[i + 1, j + 1] + 1 : max(L[i + 1, j], L[i, j + 1])
    end
    i, j = 1, 1
    while i <= n && j <= m
        if a[alo + i - 1] == b[blo + j - 1]
            push!(pairs, (alo + i - 1, blo + j - 1))
            i += 1
            j += 1
        elseif L[i + 1, j] >= L[i, j + 1]
            i += 1
        else
            j += 1
        end
    end
    return pairs
end

# ── The raw log ──────────────────────────────────────────────────────────────

# One line of `acp.jsonl` as `(dir, msg, ts)`, `msg` the frame's JSON text, or
# `nothing` for a line a server killed mid-write cut off. The old writer printed
# every line `{"dir":…,"msg":…,"ts":"…"}`, so the frame is cut out of the line
# rather than parsed and printed again; a line in another shape is parsed.
function log_line(line::AbstractString)
    n = ncodeunits(line)
    for (dir, head) in (("in", "{\"dir\":\"in\",\"msg\":"), ("out", "{\"dir\":\"out\",\"msg\":"))
        h = ncodeunits(head)
        if startswith(line, head) && n > h + 33 && endswith(line, "\"}") &&
           SubString(line, n - 32, n - 26) == ",\"ts\":\""
            return (dir, SubString(line, h + 1, n - 33), SubString(line, n - 25, n - 2))
        end
    end
    env = try
        JSON.parse(line)
    catch e
        e isa ArgumentError || rethrow()
        return nothing
    end
    env isa AbstractDict && haskey(env, "msg") || return nothing
    return (String(env["dir"]), JSON.json(env["msg"]), String(env["ts"]))
end

# Prefilter for a frame's method before parsing it: a frame's own key comes
# out of `JSON.print` without spaces.
has_method(msg::AbstractString, method::AbstractString) = occursin("\"method\":\"$method\"", msg)
is_response(msg::AbstractString) = !occursin("\"method\":", msg)

# The text of a `session/prompt`, as the chat showed it: without what a chat sent
# ahead of the message when its session had lost the conversation (before
# 2026-12-23 a transcript of it, now `HISTORY_PRELUDE` or `FORK_PRELUDE`).
function prompt_text(m::AbstractDict)
    blocks = get(get(m, "params", Dict{String,Any}()), "prompt", Any[])
    text = join((String(get(b, "text", "")) for b in blocks
                 if b isa AbstractDict && get(b, "type", "") == "text"), "")
    for prelude in (HISTORY_PRELUDE, FORK_PRELUDE)
        startswith(text, prelude) && return String(chopprefix(text, prelude))
    end
    startswith(text, "Below is a transcript of our previous conversation") || return text
    r = findlast("My new message:", text)
    return r === nothing ? text : String(lstrip(text[nextind(text, last(r)):end]))
end

"""
    scan_log(on_frame, path) -> Vector{ImportTurn}

Read the raw log a line at a time: `on_frame(dir, msg, ts)` for every frame,
and the turns, each from one of our `session/prompt`s to the next. The history
an agent replays on `session/load` is its record, not the chat's, and is no
turn's.
"""
function scan_log(on_frame, path::AbstractString)
    turns = ImportTurn[]
    cut = 0
    open(path) do io
        load = nothing
        while !eof(io)
            at = position(io)
            line = readline(io)
            isempty(line) && continue
            frame = log_line(line)
            if frame === nothing
                cut += 1
                continue
            end
            dir, msg, ts = frame
            on_frame(dir, msg, String(ts))
            if dir == "out" && has_method(msg, "session/prompt")
                m = JSON.parse(msg)
                get(m, "method", nothing) == "session/prompt" || continue
                end_turn!(turns, at)
                push!(turns, ImportTurn(turn_keys(prompt_text(m)), String(ts),
                                        Tuple{String,MessageRow}[], at:typemax(Int)))
            elseif dir == "out" && has_method(msg, "session/load")
                m = JSON.parse(msg)
                get(m, "method", nothing) == "session/load" && (load = get(m, "id", nothing))
            elseif dir == "in" && load !== nothing && is_response(msg)
                get(JSON.parse(msg), "id", nothing) == load && (load = nothing)
            end
        end
        end_turn!(turns, position(io))
    end
    cut > 0 && @warn "raw agent log lines that are cut off are left out" path lines = cut
    return turns
end

function end_turn!(turns::Vector{ImportTurn}, at::Int)
    isempty(turns) && return nothing
    t = turns[end]
    turns[end] = ImportTurn(t.keys, t.ts, t.rows, first(t.span):(at - 1))
    return nothing
end

"""
    log_turn_rows!(bodies, io, turn) -> Vector{Tuple{String,MessageRow}}

Read a turn of the raw log back as the rows the chat stored for it: the user
message, then the agent's messages, thoughts, tools, plan and compactions, the
way the live chat turned the same frames into messages. The tools' bodies go
into `bodies`.
"""
function log_turn_rows!(bodies::AbstractDict, io::IO, turn::ImportTurn)
    seek(io, first(turn.span))
    updates = AgentClientProtocol.SessionUpdate[]
    user = nothing
    ts_end = turn.ts
    load = nothing
    while !eof(io) && position(io) <= last(turn.span)
        frame = log_line(readline(io))
        frame === nothing && continue
        dir, msg, ts = frame
        if dir == "out" && user === nothing && has_method(msg, "session/prompt")
            user = prompt_text(JSON.parse(msg))
        elseif dir == "out" && has_method(msg, "session/load")
            m = JSON.parse(msg)
            get(m, "method", nothing) == "session/load" && (load = get(m, "id", nothing))
        elseif dir == "in" && load !== nothing
            is_response(msg) && get(JSON.parse(msg), "id", nothing) == load && (load = nothing)
        elseif dir == "in" && has_method(msg, "session/update")
            m = JSON.parse(msg)
            get(m, "method", nothing) == "session/update" || continue
            params = get(m, "params", Dict{String,Any}())
            push!(updates, AgentClientProtocol.parse_session_update(get(params, "update", params)))
            ts_end = String(ts)
        end
    end
    response = Channel{Any}(1)
    put!(response, Dict{String,Any}())
    msgs, _ = AgentClientProtocol.collect_replayed_updates(updates, response)
    rows = Tuple{String,MessageRow}[(turn.ts, MessageRow("user", something(user, "")))]
    plan_at = 0
    for m in msgs
        row = import_row(m)
        row === nothing && continue
        if row.kind == "plan"
            # One list per turn, where it first showed, as it ended.
            plan_at == 0 || (rows[plan_at] = (ts_end, row); continue)
            plan_at = length(rows) + 1
        end
        push!(rows, (ts_end, row))
        if m isa AgentClientProtocol.ToolCall
            body = tool_body_dict(m)
            body === nothing || (bodies[(m.id, "call")] = (ts_end, JSON.json(body)))
        end
    end
    return rows
end

# An agent message of a live turn as its stored row, the way the live chat
# stores it (`message_row`), or `nothing` for one that is not history.
import_row(::AgentClientProtocol.Message) = nothing
import_row(m::AgentClientProtocol.AgentMessage) =
    keep_in_history(m) ? MessageRow("agent", AgentClientProtocol.text(m)) : nothing
import_row(m::AgentClientProtocol.UserMessage) =
    keep_in_history(m) ? MessageRow("user", AgentClientProtocol.text(m)) : nothing
function import_row(m::AgentClientProtocol.Thought)
    t = AgentClientProtocol.text(m)
    return isempty(strip(t)) ? nothing : MessageRow("thought", t; ref = string(uuid4()))
end
import_row(m::AgentClientProtocol.Compaction) = keep_in_history(m) ? MessageRow("summary", m.summary) : nothing
import_row(m::AgentClientProtocol.ToolCall) = message_row(replayed_tool_msg(m))
import_row(m::AgentClientProtocol.TodoWriteCall) = plan_row(m.entries)
import_row(m::AgentClientProtocol.Plan) = m.live ? plan_row(m.entries) : nothing
plan_row(entries) = message_row(TodoListMsg(string(uuid4()), collect(PlanEntry, entries), time(), time(), nothing))
