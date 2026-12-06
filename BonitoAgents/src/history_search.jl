# ── bt_history: agents search and read what chats said and did ──────────────
# Every chat may search and read its own history, including everything before a
# compaction. With its "Search other chats" switch on (⋯ menu), it may also read
# the other chats of the same owner, except those marked private. Which chats a
# call may see is decided here, from the chat whose MCP asked (`caller`, set by
# the control channel, never by the request), and every query is built with
# that list; the agent never writes SQL.

"""
    readable_chats(state, me) -> Vector{ProjectInfo}

The chats whose history the chat `me` may read: itself, and with its
`history_search` switch on, every other chat of the same owner that is not
`history_private`.
"""
function readable_chats(state::ServerState, me::ProjectInfo)
    me.history_search || return [me]
    owner = chat_owner(state, me)
    return [p for p in values(state.projects[])
            if p.id == me.id || (!p.history_private && chat_owner(state, p) == owner)]
end

"""
    set_history_switch!(state, project_id, field, on)

Flip one of a chat's history switches, `:history_search` (it may search the
owner's other chats) or `:history_private` (other chats never see it), and save
it. Takes effect on the next `bt_history` call; nothing restarts.
"""
function set_history_switch!(state::ServerState, project_id::AbstractString, field::Symbol, on::Bool)
    field in (:history_search, :history_private) ||
        throw(ArgumentError("not a history switch: $field"))
    p = get(state.projects[], String(project_id), nothing)
    p === nothing && error("unknown chat '$(project_id)'")
    if getfield(p, field) != on
        setfield!(p, field, on)
        @lock state.lock begin; save_projects!(state); end
        notify_projects!(state)
        @info "history switch flipped" project_id = p.id name = p.name field on
    end
    return p
end

const HISTORY_OFF_NOTE ="Only this chat's own history is searched. The user can turn on " *
    "\"Search other chats\" in this chat's ⋯ menu to let it search their other chats."

# The chats one call covers: all it may read, only itself (`"this"`), or one of them.
function history_scope(state::ServerState, me::ProjectInfo, chat::AbstractString)
    readable = readable_chats(state, me)
    (isempty(chat) || chat == "all") && return readable
    chat == "this" && return [me]
    i = findfirst(p -> p.id == chat, readable)
    i === nothing && error("chat '$chat' is not one this chat may read. " *
        (me.history_search ? "action=\"chats\" lists the ones it may." : HISTORY_OFF_NOTE))
    return [readable[i]]
end

function dev_op(state::ServerState, ::Val{:history}, args::AbstractDict, caller::String)
    me = get(state.projects[], caller, nothing)
    me === nothing && error("bt_history needs a chat: this MCP server is not attached to one")
    action = String(get(args, "action", "search"))
    action in ("search", "read", "chats") ||
        error("unknown bt_history action '$action': expected search, read or chats")
    return history_action(state, me, Val(Symbol(action)), args)
end

# ── search ───────────────────────────────────────────────────────────────────

struct HistoryHit
    id::Int
    chat::String
    ts::String
    kind::String
    title::String
    snippet::String
end

# A day ("2026-11-30") or a time ("2026-11-30T14:05", "…:05.123Z"): compared as
# text against the stored ISO times, which sort as text.
function history_bound(args::AbstractDict, key::AbstractString)
    v = String(get(args, key, ""))
    isempty(v) && return nothing
    occursin(r"^\d{4}-\d{2}-\d{2}(T\d{2}(:\d{2}(:\d{2}(\.\d{1,3})?)?)?Z?)?$", v) ||
        error("`$key` must be a date like 2026-11-30 or a time like 2026-11-30T14:05, not '$v'")
    return v
end

# The words of `q`, each a quoted FTS5 phrase: what text that is not FTS5 syntax
# (`bt-sudo`, `path/to.jl`, `name:value`) is searched as.
plain_fts_query(q::AbstractString) = join(("\"" * replace(w, "\"" => "\"\"") * "\"" for w in split(q)), " ")

# FTS5 reports a query it cannot parse as a syntax error, or reads `word:` and
# `a-b` as a column filter on a column that does not exist.
fts_syntax_error(e::SQLite.SQLiteException) = startswith(e.msg, "fts5:") || startswith(e.msg, "no such column")

"""
    search_messages(h::ServerDB, text, chats; kind, since, until, limit) -> (hits, searched_as)

Full-text search over the messages of `chats`, best matches first. `text` is
FTS5 syntax; when it does not parse, its words are searched as plain words and
`searched_as` says so.
"""
function search_messages(h::ServerDB, text::AbstractString, chats::AbstractVector{<:AbstractString};
                         kind::Union{Nothing,String} = nothing, since::Union{Nothing,String} = nothing,
                         until::Union{Nothing,String} = nothing, limit::Int = 20)
    isempty(chats) && return HistoryHit[], String(text)
    where = ["messages_fts MATCH ?", "m.chat IN (" * join(fill("?", length(chats)), ", ") * ")"]
    params = Any[nothing; chats]
    kind === nothing || (push!(where, "m.kind = ?"); push!(params, kind))
    since === nothing || (push!(where, "m.ts >= ?"); push!(params, since))
    until === nothing || (push!(where, "m.ts < ?"); push!(params, until))
    push!(params, limit)
    sql = """SELECT m.id AS id, m.chat AS chat, m.ts AS ts, m.kind AS kind, m.title AS title,
                    snippet(messages_fts, -1, '«', '»', ' … ', 16) AS snippet
             FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid
             WHERE $(join(where, " AND "))
             ORDER BY bm25(messages_fts) LIMIT ?"""
    matches(q) = (params[1] = q; @lock h.lock query(h.db, sql, Tuple(params)) do r
        HistoryHit(r.id, r.chat, r.ts, r.kind, r.title, r.snippet)
    end)
    try
        return matches(String(text)), String(text)
    catch e
        e isa SQLite.SQLiteException && fts_syntax_error(e) || rethrow()
        plain = plain_fts_query(text)
        return matches(plain), plain
    end
end

function history_action(state::ServerState, me::ProjectInfo, ::Val{:search}, args::AbstractDict)
    q = strip(String(get(args, "query", "")))
    isempty(q) && error("action=\"search\" needs a `query`")
    scope = history_scope(state, me, String(get(args, "chat", "")))
    kind = String(get(args, "kind", ""))
    isempty(kind) || kind in ("user", "agent", "thought", "tool", "plan", "summary") ||
        error("`kind` must be one of user, agent, thought, tool, plan, summary, not '$kind'")
    limit = clamp(Int(get(args, "limit", 20)), 1, 100)
    hits, searched_as = search_messages(state.db, q, [p.id for p in scope];
        kind = isempty(kind) ? nothing : kind, since = history_bound(args, "since"),
        until = history_bound(args, "until"), limit)
    titles = Dict(p.id => p.title[] for p in scope)
    out = Dict{String,Any}(
        "hits" => [Dict{String,Any}("chat" => x.chat, "chat_title" => titles[x.chat],
                                    "this_chat" => x.chat == me.id, "message" => x.id,
                                    "time" => x.ts, "kind" => x.kind, "title" => x.title,
                                    "snippet" => x.snippet) for x in hits],
        "chats_searched" => length(scope))
    searched_as == q || (out["searched_as"] = searched_as *
        "  (the query was not FTS5 syntax, so its words were searched as plain words)")
    me.history_search || (out["note"] = HISTORY_OFF_NOTE)
    return out
end

# ── read ─────────────────────────────────────────────────────────────────────

struct StoredMessage
    id::Int
    ts::String
    row::MessageRow
end

stored_message(r) = StoredMessage(r.id, r.ts,
    MessageRow(r.kind, r.ref, r.title, r.text, r.tool_kind, r.tool_status, r.tool_key))

const STORED_MESSAGE_COLUMNS = "id, ts, kind, ref, title, text, tool_kind, tool_status, tool_key"

"""
    read_messages(h::ChatHistory; around, before, after, newest) -> Vector{StoredMessage}

Messages of one chat in order: `before` messages before the message `around`,
it, and `after` after it; or without `around`, the chat's `newest` last ones.
"""
function read_messages(h::ChatHistory; around::Union{Nothing,Int} = nothing,
                       before::Int = 5, after::Int = 5, newest::Int = 20)
    sql(cond, order, n) = "SELECT $STORED_MESSAGE_COLUMNS FROM messages WHERE chat = ? AND $cond ORDER BY id $order LIMIT $n"
    @lock h.db.lock begin
        if around === nothing
            return reverse(query(stored_message, h.db.db, sql("1", "DESC", newest), (h.chat,)))
        end
        earlier = query(stored_message, h.db.db, sql("id < ?", "DESC", before), (h.chat, around))
        later = query(stored_message, h.db.db, sql("id >= ?", "ASC", after + 1), (h.chat, around))
        (isempty(later) || first(later).id != around) &&
            error("message $around is not in chat '$(h.chat)'")
        return [reverse(earlier); later]
    end
end

# At most `n` characters of `s`, saying how many more there were.
function cut_text(s::AbstractString, n::Int)
    length(s) <= n && return String(s)
    return string(first(s, n), "\n[… ", length(s) - n, " more characters]")
end

# A kept tool body as text: its text blocks as they are, the rest named.
tool_body_text(c::AbstractDict) = tool_body_text(Val(Symbol(get(c, "type", ""))), c)
tool_body_text(::Val{:diff}, c) = string("diff of ", get(c, "path", ""), "\n--- before\n",
                                         something(get(c, "oldText", nothing), ""), "\n+++ after\n",
                                         get(c, "newText", ""))
function tool_body_text(::Val{:content}, c)
    inner = get(c, "content", Dict{String,Any}())
    t = String(get(inner, "type", ""))
    t == "text" && return String(get(inner, "text", ""))
    t == "image" && return "[image, " * String(get(inner, "mimeType", "")) * "]"
    t == "resource_link" && return "[file " * String(get(inner, "uri", "")) * "]"
    return "[" * t * "]"
end
tool_body_text(::Val, c) = "[" * String(get(c, "type", "")) * "]"

function message_dict(h::ChatHistory, m::StoredMessage, full_tools::Bool, max_text::Int)
    d = Dict{String,Any}("message" => m.id, "time" => m.ts, "kind" => m.row.kind,
                         "text" => cut_text(m.row.text, max_text))
    if m.row.kind == "tool"
        d["title"] = m.row.title
        d["status"] = m.row.tool_status
        d["tool"] = isempty(m.row.tool_key) ? m.row.tool_kind : m.row.tool_key
        if full_tools
            body = tool_body(h, m.row.ref)
            if body !== nothing
                d["output"] = cut_text(join((tool_body_text(c) for c in get(body, "content", Any[])), "\n"), max_text)
                ri = get(body, "rawInput", nothing)
                ri isa AbstractDict && !isempty(ri) && (d["input"] = ri)
            end
        end
    end
    return d
end

function history_action(state::ServerState, me::ProjectInfo, ::Val{:read}, args::AbstractDict)
    chat = String(get(args, "chat", "this"))
    p = only(history_scope(state, me, isempty(chat) ? "this" : chat))
    h = ChatHistory(state.db, p.id)
    message = get(args, "message", nothing)
    msgs = read_messages(h; around = message === nothing ? nothing : Int(message),
                         before = clamp(Int(get(args, "before", 5)), 0, 50),
                         after = clamp(Int(get(args, "after", 5)), 0, 50),
                         newest = clamp(Int(get(args, "limit", 20)), 1, 100))
    full_tools = get(args, "full_tools", false) === true
    budget = 60_000
    out = Dict{String,Any}[]
    for m in msgs
        d = message_dict(h, m, full_tools, 20_000)
        budget -= sum(length(string(v)) for v in values(d))
        if budget < 0 && !isempty(out)
            push!(out, Dict{String,Any}("note" => "cut here to keep the answer short: read on " *
                                         "with message=$(m.id)"))
            break
        end
        push!(out, d)
    end
    return Dict{String,Any}("chat" => p.id, "chat_title" => p.title[], "this_chat" => p.id == me.id,
                            "messages" => out)
end

# ── chats ────────────────────────────────────────────────────────────────────

struct ChatActivity
    messages::Int
    last::String
end

function chat_activity(h::ServerDB, chats::AbstractVector{<:AbstractString})
    isempty(chats) && return Dict{String,ChatActivity}()
    rows = @lock h.lock query(h.db,
        "SELECT chat, count(*) AS n, max(ts) AS last FROM messages WHERE chat IN (" *
        join(fill("?", length(chats)), ", ") * ") GROUP BY chat", Tuple(chats)) do r
        String(r.chat) => ChatActivity(r.n, r.last)
    end
    return Dict(rows)
end

"""
    history_chats(state, me; limit) -> Vector{Dict}

The chats `me` may read that have messages, the most recently active first:
id, title, worker, folder, when it was last active and how many messages.
"""
function history_chats(state::ServerState, me::ProjectInfo; limit::Int = 50)
    readable = readable_chats(state, me)
    activity = chat_activity(state.db, [p.id for p in readable])
    listed = sort!([p for p in readable if haskey(activity, p.id)]; by = p -> activity[p.id].last, rev = true)
    return [Dict{String,Any}("chat" => p.id, "title" => p.title[], "this_chat" => p.id == me.id,
                             "worker" => worker_display_name(state, p.worker_id),
                             "folder" => p.worker_path, "last_active" => activity[p.id].last,
                             "messages" => activity[p.id].messages)
            for p in first(listed, limit)]
end

worker_display_name(state::ServerState, worker_id::AbstractString) =
    (w = get(state.workers[], worker_id, nothing); w === nothing ? String(worker_id) : w.name)

function history_action(state::ServerState, me::ProjectInfo, ::Val{:chats}, args::AbstractDict)
    out = Dict{String,Any}("chats" => history_chats(state, me; limit = clamp(Int(get(args, "limit", 50)), 1, 200)))
    me.history_search || (out["note"] = HISTORY_OFF_NOTE)
    return out
end

# ── the system prompt's index ────────────────────────────────────────────────

"""
    history_briefing(state, p) -> String

What a chat's agent is told about the history it may search: with the "Search
other chats" switch on, the newest chats by name, so a question about earlier
work finds its chat before the agent starts searching files. Empty otherwise.
"""
function history_briefing(state::ServerState, p::ProjectInfo; limit::Int = 20)
    p.history_search || return ""
    chats = [c for c in history_chats(state, p; limit = limit + 1) if !c["this_chat"]]
    isempty(chats) && return ""
    lines = ["- $(c["title"]) (chat $(c["chat"]), $(c["worker"]), last active $(first(c["last_active"], 10)))"
             for c in first(chats, limit)]
    return """
        # Earlier chats

        This chat may search the user's other chats with `bt_history`. The most
        recently active ones:

        """ * join(lines, "\n")
end
