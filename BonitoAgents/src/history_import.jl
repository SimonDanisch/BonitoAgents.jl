# ── Bringing the old per-chat files into the history database ───────────────
# Until 2026-12 every chat kept its history in `<state_dir>/chats/<id>/`:
# `chat.md` (the transcript), `tools/<tool id>.json` (tool bodies),
# `tools/<tool id>.run.json` (eval runs' final content) and `acp.jsonl` (the ACP
# frames). The first server with the database imports them once, a chat per
# transaction, and leaves the files where they are, so the version before still
# finds them. A chat whose row is in the database is never imported again.

"""
    import_chat_dirs!(db, chats_dir) -> NamedTuple

Import every chat folder in `chats_dir` that has a `chat.md` and no row in `db`
yet. Returns how many chats, messages, tool bodies and frames came in.
"""
function import_chat_dirs!(db::ServerDB, chats_dir::AbstractString)
    counts = (chats = 0, messages = 0, tools = 0, frames = 0)
    isdir(chats_dir) || return counts
    t0 = time()
    for id in sort!(readdir(chats_dir))
        dir = joinpath(chats_dir, id)
        isfile(joinpath(dir, "chat.md")) || continue
        h = ChatHistory(db, id)
        chat_row(h) === nothing || continue
        n = import_chat_dir!(h, dir)
        counts = (chats = counts.chats + 1, messages = counts.messages + n.messages,
                  tools = counts.tools + n.tools, frames = counts.frames + n.frames)
    end
    counts.chats > 0 && @info "imported chat histories into the database" counts.chats counts.messages counts.tools counts.frames seconds = round(time() - t0; digits = 1)
    return counts
end

"Import one chat folder in one transaction. Returns how many messages, tool bodies and frames."
function import_chat_dir!(h::ChatHistory, dir::AbstractString)
    meta, stamped = parse_chat_md(read(joinpath(dir, "chat.md"), String))
    tools = tool_files(joinpath(dir, "tools"))
    frames = frame_lines(joinpath(dir, "acp.jsonl"))
    @lock h.db.lock SQLite.transaction(h.db.db) do
        exec!(h.db.db, "INSERT INTO chats (id, session_id, cwd, created) VALUES (?, ?, ?, ?)",
              (h.chat, meta.session_id, meta.cwd, meta.created))
        stmt = DBInterface.prepare(h.db.db, INSERT_MESSAGE_SQL)
        foreach(((ts, row),) -> exec!(stmt, message_args(h.chat, ts, row)), stamped)
        DBInterface.close!(stmt)
        stmt = DBInterface.prepare(h.db.db, "INSERT INTO tools (chat, id, part, body) VALUES (?, ?, ?, ?)")
        foreach(t -> exec!(stmt, (h.chat, t.id, t.part, t.body)), tools)
        DBInterface.close!(stmt)
        stmt = DBInterface.prepare(h.db.db, "INSERT INTO frames (chat, ts, dir, msg) VALUES (?, ?, ?, ?)")
        foreach(f -> exec!(stmt, (h.chat, f.ts, f.dir, f.msg)), frames)
        DBInterface.close!(stmt)
    end
    return (messages = length(stamped), tools = length(tools), frames = length(frames))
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
    MessageRow(startswith(body, "History reloaded from the live session") ? "note" : "summary", body)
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

# `tools/<id>.json` (part `call`) and `tools/<id>.run.json` (part `run`).
function tool_files(dir::AbstractString)
    out = @NamedTuple{id::String, part::String, body::String}[]
    isdir(dir) || return out
    for f in readdir(dir)
        endswith(f, ".json") || continue
        run = endswith(f, ".run.json")
        id = run ? chopsuffix(f, ".run.json") : chopsuffix(f, ".json")
        push!(out, (id = String(id), part = run ? "run" : "call", body = read(joinpath(dir, f), String)))
    end
    return out
end

# `acp.jsonl`: one `{"ts", "dir", "msg"}` envelope per line. A server killed
# while it appended a frame left that line cut off; such a line is reported and
# left out, the rest of the chat comes in.
function frame_lines(path::AbstractString)
    out = @NamedTuple{ts::String, dir::String, msg::String}[]
    isfile(path) || return out
    for (n, line) in enumerate(eachline(path))
        isempty(strip(line)) && continue
        env = try
            JSON.parse(line)
        catch e
            e isa ArgumentError || rethrow()
            @warn "an ACP log line is not JSON; it is left out of the import" path line = n exception = e
            continue
        end
        push!(out, (ts = String(env["ts"]), dir = String(env["dir"]), msg = JSON.json(env["msg"])))
    end
    return out
end
