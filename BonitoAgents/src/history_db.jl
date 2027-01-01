# ── The server's database: one SQLite file ──────────────────────────────────
# Every chat's transcript, tool bodies and ACP traffic, and the rules agents
# follow, in `<state_dir>/bonitoagents.sqlite`. Only the server opens the file;
# agents on workers reach it through tools. It replaced the per-chat files
# `chat.md`, `tools/*.json` and `acp.jsonl`, and `AGENTS.md` (history_import.jl
# brings old ones in once).
#
#   chats            a chat's agent session id, folder and creation time
#   messages         what the chat shows, in order: user, agent, thought, tool,
#                    plan and summary messages. A reload rebuilds the chat from it.
#   messages_fts     full-text index over the messages' titles and text
#   tools            a tool call's body (part `call`: content, arguments,
#                    response) and an eval run's final content (part `run`),
#                    with when it was stored and whether `trim_history!` has
#                    trimmed it
#   frames           every ACP frame in both directions, verbatim (the raw
#                    agent log)
#   rule_docs        the rules agents get, one markdown text per scope: the
#                    server's, a user's, a project folder's (rules.jl)
#   rule_proposals   rules agents proposed (`bt_rules`) and what the user decided
#
# Messages and tool bodies commit when they are written: a reload right after
# must find them. Frames come per streamed chunk and wait in a buffer for their
# batch (`flush_frames!`), a fraction of a second.
#
# Messages are kept for good. Tool bodies and frames are mostly images and long
# outputs: `trim_history!` cuts old tool bodies down and deletes old frames.

import SQLite, DBInterface, Tables

# One ACP frame waiting for its batch.
struct FrameRow
    chat::String
    ts::String
    dir::String
    msg::String
end

mutable struct ServerDB
    const path::String
    const lock::ReentrantLock          # every use of `db` and `frames` holds it
    const db::SQLite.DB
    const frames::Vector{FrameRow}     # waiting for `flush_frames!`
    flush_due::Bool                    # a flush is scheduled
end

"""
    ChatHistory(db, chat)

One chat's part of the history: its rows in `db`, keyed by the chat's id.
"""
struct ChatHistory
    db::ServerDB
    chat::String
end

Base.show(io::IO, h::ServerDB) = print(io, "ServerDB(", repr(h.path), ")")

"""
    ServerDB(path) -> ServerDB

Open (or create) the history database at `path`.
"""
function ServerDB(path::AbstractString)
    mkpath(dirname(path))
    db = SQLite.DB(path)
    # Readers on their own connections (the search tools) briefly lock the file.
    SQLite.busy_timeout(db, 5000)
    exec!(db, "PRAGMA journal_mode = WAL")
    exec!(db, "PRAGMA synchronous = NORMAL")
    create_schema!(db)
    return ServerDB(String(path), ReentrantLock(), db, FrameRow[], false)
end

function Base.close(h::ServerDB)
    flush_frames!(h)
    @lock h.lock DBInterface.close!(h.db)
    return nothing
end

# A statement whose rows nobody reads stays open, and an open statement makes
# the next transaction fail ("cannot open savepoint"): close it.
exec!(db::SQLite.DB, sql::AbstractString, args = ()) =
    DBInterface.close!(DBInterface.execute(db, sql, args))
exec!(stmt::SQLite.Stmt, args) = DBInterface.close!(DBInterface.execute(stmt, args))

# A query's rows, each made a value by `f` while the cursor is on it: SQLite.jl
# rows are only valid while they are iterated.
function query(f, db::SQLite.DB, sql::AbstractString, args = ())
    q = DBInterface.execute(db, sql, args)
    try
        return [f(r) for r in q]
    finally
        DBInterface.close!(q)
    end
end

# UTC, ISO 8601, to the millisecond: sorts as text.
history_time(t::DateTime = now(UTC)) = Dates.format(t, dateformat"yyyy-mm-dd\THH:MM:SS.sss\Z")
parse_history_time(s::AbstractString) = DateTime(s, dateformat"yyyy-mm-dd\THH:MM:SS.sss\Z")

# `user_version` counts the schema's versions. A later change adds its step
# below the existing ones and bumps the number.
function create_schema!(db::SQLite.DB)
    version = only(query(r -> Int(r.user_version), db, "PRAGMA user_version"))
    version < 1 && create_schema_v1!(db)
    version < 2 && SQLite.transaction(db) do
        # When a tool body was stored, for `trim_history!`. Bodies from before
        # count as stored now: nothing of them is cut before its time.
        exec!(db, "ALTER TABLE tools ADD COLUMN ts TEXT NOT NULL DEFAULT ''")
        exec!(db, "ALTER TABLE tools ADD COLUMN trimmed INTEGER NOT NULL DEFAULT 0")
        exec!(db, "UPDATE tools SET ts = ?", (history_time(),))
        exec!(db, "CREATE INDEX tools_untrimmed ON tools(ts) WHERE trimmed = 0")
        exec!(db, "CREATE INDEX frames_ts ON frames(ts)")
        exec!(db, "PRAGMA user_version = 2")
    end
    version < 3 && SQLite.transaction(db) do
        # When a chat was last active (`last_activity`) comes from this index
        # alone. Without it, SQLite read every message of the chat for its time,
        # and the overview asks for every chat: the whole table, from disk.
        exec!(db, "CREATE INDEX messages_chat_ts ON messages(chat, ts)")
        exec!(db, "PRAGMA user_version = 3")
    end
    return nothing
end

function create_schema_v1!(db::SQLite.DB)
    # Pages freed by `trim_history!` go back to the file system
    # (`PRAGMA incremental_vacuum`). Only takes effect before the first table.
    exec!(db, "PRAGMA auto_vacuum = INCREMENTAL")
    message_columns = """
        chat TEXT NOT NULL, ts TEXT NOT NULL,
        kind TEXT NOT NULL, ref TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL,
        tool_kind TEXT NOT NULL, tool_status TEXT NOT NULL, tool_key TEXT NOT NULL"""
    SQLite.transaction(db) do
        for sql in (
            """CREATE TABLE chats (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL, cwd TEXT NOT NULL,
                created TEXT NOT NULL)""",
            "CREATE TABLE messages (id INTEGER PRIMARY KEY, $message_columns)",
            "CREATE INDEX messages_chat ON messages(chat, id)",
            """CREATE VIRTUAL TABLE messages_fts USING fts5(
                title, text, content = 'messages', content_rowid = 'id')""",
            """CREATE TRIGGER messages_fts_insert AFTER INSERT ON messages BEGIN
                INSERT INTO messages_fts (rowid, title, text) VALUES (new.id, new.title, new.text);
            END""",
            """CREATE TRIGGER messages_fts_delete AFTER DELETE ON messages BEGIN
                INSERT INTO messages_fts (messages_fts, rowid, title, text)
                VALUES ('delete', old.id, old.title, old.text);
            END""",
            """CREATE TRIGGER messages_fts_update AFTER UPDATE ON messages BEGIN
                INSERT INTO messages_fts (messages_fts, rowid, title, text)
                VALUES ('delete', old.id, old.title, old.text);
                INSERT INTO messages_fts (rowid, title, text) VALUES (new.id, new.title, new.text);
            END""",
            """CREATE TABLE tools (
                chat TEXT NOT NULL, id TEXT NOT NULL, part TEXT NOT NULL, body TEXT NOT NULL,
                PRIMARY KEY (chat, id, part))""",
            """CREATE TABLE frames (
                id INTEGER PRIMARY KEY, chat TEXT NOT NULL, ts TEXT NOT NULL,
                dir TEXT NOT NULL, msg TEXT NOT NULL)""",
            "CREATE INDEX frames_chat ON frames(chat, id)",
            """CREATE TABLE rule_docs (
                scope TEXT NOT NULL, target TEXT NOT NULL, text TEXT NOT NULL,
                updated TEXT NOT NULL, updated_by TEXT NOT NULL,
                PRIMARY KEY (scope, target))""",
            """CREATE TABLE rule_proposals (
                id INTEGER PRIMARY KEY, chat TEXT NOT NULL, scope TEXT NOT NULL,
                target TEXT NOT NULL, text TEXT NOT NULL, status TEXT NOT NULL,
                created TEXT NOT NULL, decided TEXT NOT NULL)""",
            "PRAGMA user_version = 1")
            exec!(db, sql)
        end
    end
    return nothing
end

# ── Chats ────────────────────────────────────────────────────────────────────

# A chat's row: its agent session id, folder and creation time.
struct ChatRow
    session_id::String
    cwd::String
    created::String
end

function chat_row(h::ChatHistory)::Union{ChatRow,Nothing}
    rows = @lock h.db.lock query(h.db.db,
        "SELECT session_id, cwd, created FROM chats WHERE id = ?", (h.chat,)) do r
        ChatRow(r.session_id, r.cwd, r.created)
    end
    return isempty(rows) ? nothing : only(rows)
end

function store_chat_row!(h::ChatHistory, row::ChatRow)
    @lock h.db.lock exec!(h.db.db,
        """INSERT INTO chats (id, session_id, cwd, created) VALUES (?, ?, ?, ?)
           ON CONFLICT (id) DO UPDATE SET session_id = excluded.session_id, cwd = excluded.cwd""",
        (h.chat, row.session_id, row.cwd, row.created))
    return nothing
end

"""
    forget_chat!(h::ChatHistory)

Delete everything the history holds of one chat: what deleting a chat does.
"""
function forget_chat!(h::ChatHistory)
    @lock h.db.lock begin
        filter!(f -> f.chat != h.chat, h.db.frames)
        SQLite.transaction(h.db.db) do
            for table in ("messages", "tools", "frames")
                exec!(h.db.db, "DELETE FROM $table WHERE chat = ?", (h.chat,))
            end
            exec!(h.db.db, "DELETE FROM chats WHERE id = ?", (h.chat,))
        end
    end
    return nothing
end

"""
    copy_chat!(from::ChatHistory, to::ChatHistory; batch = 500)

Copy the transcript and tool bodies of `from` to the new chat `to`, as they are
when this starts. The agent's session and its ACP frames are not copied. In
batches, so a long chat doesn't hold the database from everyone else.
"""
function copy_chat!(from::ChatHistory, to::ChatHistory; batch::Int = 500)
    db = from.db
    columns = "ts, kind, ref, title, text, tool_kind, tool_status, tool_key"
    _, newest = message_version(from)
    copied = 0
    while copied < newest
        copied = @lock db.lock begin
            upto = only(query(r -> Int(r.id), db.db,
                """SELECT max(id) AS id FROM
                   (SELECT id FROM messages WHERE chat = ? AND id > ? AND id <= ? ORDER BY id LIMIT ?)""",
                (from.chat, copied, newest, batch)))
            exec!(db.db, """INSERT INTO messages (chat, $columns) SELECT ?, $columns FROM messages
                            WHERE chat = ? AND id > ? AND id <= ? ORDER BY id""",
                  (to.chat, from.chat, copied, upto))
            upto
        end
        yield()
    end
    keys = @lock db.lock query(r -> (String(r.id), String(r.part)), db.db,
        "SELECT id, part FROM tools WHERE chat = ?", (from.chat,))
    for part_of in Iterators.partition(keys, batch)
        @lock db.lock SQLite.transaction(db.db) do
            stmt = DBInterface.prepare(db.db,
                """INSERT INTO tools (chat, id, part, body, ts, trimmed)
                   SELECT ?, id, part, body, ts, trimmed FROM tools WHERE chat = ? AND id = ? AND part = ?""")
            foreach(((id, part),) -> exec!(stmt, (to.chat, from.chat, id, part)), part_of)
            DBInterface.close!(stmt)
        end
        yield()
    end
    return nothing
end

# ── Messages ─────────────────────────────────────────────────────────────────

"""
    MessageRow

One message of a transcript as the history stores it. `kind` is one of `user`,
`agent`, `thought`, `tool`, `plan`, `summary` and `note`; `ref` is a thought's or
a tool's id, or `fork` for the note a fork starts with, `title` a tool's title,
and `text` the message, a tool's summary or a plan's entries as `[x] entry` lines.
"""
struct MessageRow
    kind::String
    ref::String
    title::String
    text::String
    tool_kind::String
    tool_status::String
    tool_key::String
end
MessageRow(kind::AbstractString, text::AbstractString; ref::AbstractString = "",
           title::AbstractString = "", tool_kind::AbstractString = "",
           tool_status::AbstractString = "", tool_key::AbstractString = "") =
    MessageRow(kind, ref, title, text, tool_kind, tool_status, tool_key)

const INSERT_MESSAGE_SQL =
    "INSERT INTO messages (chat, ts, kind, ref, title, text, tool_kind, tool_status, tool_key) " *
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"

message_args(chat::AbstractString, ts::AbstractString, r::MessageRow) =
    (chat, ts, r.kind, r.ref, r.title, r.text, r.tool_kind, r.tool_status, r.tool_key)

function append_message!(h::ChatHistory, row::MessageRow; ts::AbstractString = history_time())
    @lock h.db.lock exec!(h.db.db, INSERT_MESSAGE_SQL, message_args(h.chat, ts, row))
    return nothing
end

"""
    message_rows(h::ChatHistory) -> Vector{MessageRow}

The chat's transcript, in order.
"""
function message_rows(h::ChatHistory)
    @lock h.db.lock query(h.db.db,
        "SELECT kind, ref, title, text, tool_kind, tool_status, tool_key FROM messages " *
        "WHERE chat = ? ORDER BY id", (h.chat,)) do r
        MessageRow(r.kind, r.ref, r.title, r.text, r.tool_kind, r.tool_status, r.tool_key)
    end
end

"The text of the chat's first user message, or `nothing` before there is one."
function first_user_text(h::ChatHistory)::Union{String,Nothing}
    texts = @lock h.db.lock query(r -> String(r.text), h.db.db,
        "SELECT text FROM messages WHERE chat = ? AND kind = 'user' ORDER BY id LIMIT 1", (h.chat,))
    isempty(texts) && return nothing
    text = strip(only(texts))
    return isempty(text) ? nothing : String(text)
end

"""
    recent_prompts(snippet, h::ChatHistory, limit) -> Vector{String}

The chat's last `limit` user messages, oldest first, each as `snippet(text)`
makes it. Messages it returns `nothing` for don't count. Reads back from the
newest message only as far as it has to.
"""
function recent_prompts(snippet, h::ChatHistory, limit::Int)
    out = String[]
    @lock h.db.lock begin
        q = DBInterface.execute(h.db.db,
            "SELECT text FROM messages WHERE chat = ? AND kind = 'user' ORDER BY id DESC", (h.chat,))
        try
            for r in q
                s = snippet(String(r.text))
                s === nothing || pushfirst!(out, s)
                length(out) >= limit && break
            end
        finally
            DBInterface.close!(q)
        end
    end
    return out
end

"How many messages the chat has and the newest one's id: changes with every message."
function message_version(h::ChatHistory)::Tuple{Int,Int}
    only(@lock h.db.lock query(r -> (Int(r.n), Int(r.newest)), h.db.db,
        "SELECT count(*) AS n, coalesce(max(id), 0) AS newest FROM messages WHERE chat = ?", (h.chat,)))
end

"When the chat's newest message was stored (unix time), or `nothing` without one."
function last_activity(h::ChatHistory)::Union{Float64,Nothing}
    stamps = @lock h.db.lock query(r -> r.ts, h.db.db,
        "SELECT max(ts) AS ts FROM messages WHERE chat = ?", (h.chat,))
    ts = only(stamps)
    ts === missing && return nothing
    return datetime2unix(parse_history_time(ts))
end

# ── Tool bodies ──────────────────────────────────────────────────────────────

"""
    store_tool!(h::ChatHistory, id, body; part = "call")

Keep a tool's body (replacing the one stored before): for part `call` the
content, arguments and response of the call, for part `run` an eval run's final
content.
"""
function store_tool!(h::ChatHistory, id::AbstractString, body::AbstractDict;
                     part::AbstractString = "call")
    @lock h.db.lock exec!(h.db.db, UPSERT_TOOL_SQL, (h.chat, id, part, JSON.json(body), history_time(), 0))
    return nothing
end

const UPSERT_TOOL_SQL = """
    INSERT INTO tools (chat, id, part, body, ts, trimmed) VALUES (?, ?, ?, ?, ?, ?)
    ON CONFLICT (chat, id, part) DO UPDATE SET
        body = excluded.body, ts = excluded.ts, trimmed = excluded.trimmed"""

"The tool body `store_tool!` kept, parsed, or `nothing`."
function tool_body(h::ChatHistory, id::AbstractString; part::AbstractString = "call")
    bodies = @lock h.db.lock query(r -> String(r.body), h.db.db,
        "SELECT body FROM tools WHERE chat = ? AND id = ? AND part = ?", (h.chat, id, part))
    return isempty(bodies) ? nothing : JSON.parse(only(bodies))
end

"""
    subagent_launch(h::ChatHistory, agent_id) -> Union{String,Nothing}

The id of the tool call that launched background subagent `agent_id`: the call
whose kept response names it (`persist_tool_content!`), or `nothing`.
"""
function subagent_launch(h::ChatHistory, agent_id::AbstractString)
    ids = @lock h.db.lock query(r -> String(r.id), h.db.db,
        """SELECT id FROM tools WHERE chat = ? AND part = 'call'
           AND json_extract(body, '\$.toolResponse.agentId') = ?""", (h.chat, agent_id))
    return isempty(ids) ? nothing : only(ids)
end

# ── ACP frames ───────────────────────────────────────────────────────────────

"""
    log_frame!(h::ChatHistory, dir, msg)

Keep one ACP frame (`dir` is `:in` or `:out`). It is written with its batch.
"""
function log_frame!(h::ChatHistory, dir::Symbol, msg::AbstractDict)
    row = FrameRow(h.chat, history_time(), String(dir), JSON.json(msg))
    schedule = @lock h.db.lock begin
        push!(h.db.frames, row)
        due = h.db.flush_due
        h.db.flush_due = true
        !due
    end
    schedule && Base.errormonitor(Threads.@spawn begin
        sleep(0.2)
        flush_frames!(h.db)
    end)
    return nothing
end

"Write the frames waiting for their batch."
function flush_frames!(h::ServerDB)
    @lock h.lock begin
        h.flush_due = false
        isempty(h.frames) && return nothing
        SQLite.transaction(h.db) do
            stmt = DBInterface.prepare(h.db, "INSERT INTO frames (chat, ts, dir, msg) VALUES (?, ?, ?, ?)")
            foreach(f -> exec!(stmt, (f.chat, f.ts, f.dir, f.msg)), h.frames)
            DBInterface.close!(stmt)
        end
        empty!(h.frames)
    end
    return nothing
end

"""
    write_frames(io, h::ChatHistory) -> Int

Write the chat's ACP frames as JSON lines, `{"ts", "dir", "msg"}` each, and
return how many.
"""
function write_frames(io::IO, h::ChatHistory)
    flush_frames!(h.db)
    frames = @lock h.db.lock query(h.db.db,
        "SELECT ts, dir, msg FROM frames WHERE chat = ? ORDER BY id", (h.chat,)) do r
        (ts = String(r.ts), dir = String(r.dir), msg = String(r.msg))
    end
    for f in frames
        JSON.print(io, Dict{String,Any}("ts" => f.ts, "dir" => f.dir, "msg" => JSON.parse(f.msg)))
        println(io)
    end
    return length(frames)
end

"The ids of the chats with ACP frames."
function chats_with_frames(h::ServerDB)
    flush_frames!(h)
    return @lock h.lock query(r -> String(r.chat), h.db, "SELECT DISTINCT chat FROM frames ORDER BY chat")
end

# ── Trimming ─────────────────────────────────────────────────────────────────

"""
    trim_history!(db; now, frames_for = Day(14), tools_for = Day(30), max_text = 16384)

Keep the database from growing without end. Messages are all kept. Frames older
than `frames_for` are deleted. A tool body older than `tools_for` loses its
images, and its texts are cut to `max_text` bytes (`trim_tool_body`), once.
Returns how many frames were deleted and tool bodies trimmed.
"""
function trim_history!(db::ServerDB; now::DateTime = Dates.now(UTC), frames_for::Period = Day(14),
                       tools_for::Period = Day(30), max_text::Int = 16384, batch::Int = 200)
    flush_frames!(db)
    frames = @lock db.lock begin
        exec!(db.db, "DELETE FROM frames WHERE ts < ?", (history_time(now - frames_for),))
        only(query(r -> Int(r.n), db.db, "SELECT changes() AS n"))
    end
    tools = 0
    cutoff = history_time(now - tools_for)
    while true
        # In batches, so a first run over months of bodies doesn't hold the
        # database from everyone else.
        n = @lock db.lock begin
            rows = query(r -> (String(r.chat), String(r.id), String(r.part), String(r.body)), db.db,
                "SELECT chat, id, part, body FROM tools WHERE trimmed = 0 AND ts < ? LIMIT ?",
                (cutoff, batch))
            SQLite.transaction(db.db) do
                stmt = DBInterface.prepare(db.db,
                    "UPDATE tools SET body = ?, trimmed = 1 WHERE chat = ? AND id = ? AND part = ?")
                foreach(((chat, id, part, body),) ->
                            exec!(stmt, (trim_tool_body(body; max_text), chat, id, part)), rows)
                DBInterface.close!(stmt)
            end
            length(rows)
        end
        tools += n
        n < batch && break
    end
    @lock db.lock exec!(db.db, "PRAGMA incremental_vacuum")
    (frames > 0 || tools > 0) && @info "trimmed the history" frames tools
    return (; frames, tools)
end

"""
    trim_tool_body(body::AbstractString; max_text = 16384) -> String

A stored tool body (JSON) without its images, each replaced by a short text
saying so, and with every text longer than `max_text` bytes cut, ending in a
note saying so.
"""
trim_tool_body(body::AbstractString; max_text::Int = 16384) =
    JSON.json(trimmed_value(JSON.parse(body), max_text))

function trimmed_value(d::AbstractDict, max_text::Int)
    get(d, "type", nothing) == "image" && haskey(d, "data") &&
        return Dict{String,Any}("type" => "text", "text" => "(image removed to save space)")
    return Dict{String,Any}(k => trimmed_value(v, max_text) for (k, v) in d)
end
trimmed_value(v::AbstractVector, max_text::Int) = Any[trimmed_value(x, max_text) for x in v]
function trimmed_value(s::AbstractString, max_text::Int)
    ncodeunits(s) <= max_text && return s
    # Whole characters only: the last one that ends within `max_text` bytes.
    return s[1:prevind(s, thisind(s, max_text + 1))] * "\n… (cut to save space)"
end
trimmed_value(x, ::Int) = x
