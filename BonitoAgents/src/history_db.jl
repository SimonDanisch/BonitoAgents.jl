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
#   messages_backup  the transcript the last diverged reconcile replaced
#   tools            a tool call's body (part `call`: content, arguments,
#                    response) and an eval run's final content (part `run`)
#   frames           every ACP frame in both directions, verbatim
#   rule_docs        the rules agents get, one markdown text per scope: the
#                    server's, a user's, a project folder's (rules.jl)
#   rule_proposals   rules agents proposed (`bt_rules`) and what the user decided
#
# Messages and tool bodies commit when they are written: a reload right after
# must find them. Frames come per streamed chunk and wait in a buffer for their
# batch (`flush_frames!`), a fraction of a second.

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
    version >= 1 && return nothing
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
            "CREATE TABLE messages_backup (id INTEGER PRIMARY KEY, $message_columns)",
            "CREATE INDEX messages_backup_chat ON messages_backup(chat, id)",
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
            for table in ("messages", "messages_backup", "tools", "frames")
                exec!(h.db.db, "DELETE FROM $table WHERE chat = ?", (h.chat,))
            end
            exec!(h.db.db, "DELETE FROM chats WHERE id = ?", (h.chat,))
        end
    end
    return nothing
end

# ── Messages ─────────────────────────────────────────────────────────────────

"""
    MessageRow

One message of a transcript as the history stores it. `kind` is one of `user`,
`agent`, `thought`, `tool`, `plan` and `summary`; `ref` is a thought's or a
tool's id, `title` a tool's title, and `text` the message, a tool's summary or a
plan's entries as `[x] entry` lines.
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

# `messages` and `messages_backup` share their columns.
insert_message_sql(table::AbstractString) =
    "INSERT INTO $table (chat, ts, kind, ref, title, text, tool_kind, tool_status, tool_key) " *
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"

message_args(chat::AbstractString, ts::AbstractString, r::MessageRow) =
    (chat, ts, r.kind, r.ref, r.title, r.text, r.tool_kind, r.tool_status, r.tool_key)

function append_message!(h::ChatHistory, row::MessageRow; ts::AbstractString = history_time())
    @lock h.db.lock exec!(h.db.db, insert_message_sql("messages"), message_args(h.chat, ts, row))
    return nothing
end

"""
    message_rows(h::ChatHistory) -> Vector{MessageRow}

The chat's transcript, in order.
"""
message_rows(h::ChatHistory) = message_rows(h, "messages")

function message_rows(h::ChatHistory, table::AbstractString)
    @lock h.db.lock query(h.db.db,
        "SELECT kind, ref, title, text, tool_kind, tool_status, tool_key FROM $table " *
        "WHERE chat = ? ORDER BY id", (h.chat,)) do r
        MessageRow(r.kind, r.ref, r.title, r.text, r.tool_kind, r.tool_status, r.tool_key)
    end
end

# The whole transcript replaced by `rows`, in one transaction.
function replace_messages!(h::ChatHistory, rows::AbstractVector{MessageRow};
                           ts::AbstractString = history_time())
    @lock h.db.lock SQLite.transaction(h.db.db) do
        exec!(h.db.db, "DELETE FROM messages WHERE chat = ?", (h.chat,))
        stmt = DBInterface.prepare(h.db.db, insert_message_sql("messages"))
        foreach(r -> exec!(stmt, message_args(h.chat, ts, r)), rows)
        DBInterface.close!(stmt)
    end
    return nothing
end

# Keep the transcript as it is now in `messages_backup`, in place of an older
# backup. Returns how many messages it kept.
function backup_messages!(h::ChatHistory)
    @lock h.db.lock SQLite.transaction(h.db.db) do
        exec!(h.db.db, "DELETE FROM messages_backup WHERE chat = ?", (h.chat,))
        exec!(h.db.db,
            """INSERT INTO messages_backup (chat, ts, kind, ref, title, text, tool_kind, tool_status, tool_key)
               SELECT chat, ts, kind, ref, title, text, tool_kind, tool_status, tool_key
               FROM messages WHERE chat = ? ORDER BY id""", (h.chat,))
        only(query(r -> Int(r.n), h.db.db,
                   "SELECT count(*) AS n FROM messages_backup WHERE chat = ?", (h.chat,)))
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
    @lock h.db.lock exec!(h.db.db,
        """INSERT INTO tools (chat, id, part, body) VALUES (?, ?, ?, ?)
           ON CONFLICT (chat, id, part) DO UPDATE SET body = excluded.body""",
        (h.chat, id, part, JSON.json(body)))
    return nothing
end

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
