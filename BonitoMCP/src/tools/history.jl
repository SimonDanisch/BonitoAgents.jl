register!("bt_history", """
Search and read what chats said and did: user messages, replies, thinking, tool
calls, plans and compaction summaries, verbatim as the server stored them.

This chat's own history is always readable, including everything before a
compaction. The user's other chats are searchable only while this chat's
"Search other chats" switch (⋯ menu) is on; the server enforces it on every
call. Do not ask to turn it on unless the task needs other chats.

Use it when the user refers to earlier work you cannot see in this chat ("we
did", "last time", "did we ever"), when a compaction summary leaves out a detail
you need, and before redoing work another chat may already have done. Search
the history before searching files for what was done.

action="search": `query` in SQLite FTS5 syntax (words, "a phrase", prefix*, OR,
NOT); a query that is not FTS5 syntax is searched as plain words. Optional:
`chat` ("this" or a chat id), `kind` (user, agent, thought, tool, plan, summary),
`since` / `until` (2026-11-30 or 2026-11-30T14:05), `limit` (default 20). Hits
are ranked by relevance: chat, its title, message id, time, kind and a snippet.

action="read": `chat` (default "this") and `message`, a message id from a hit:
that message with `before` / `after` messages around it (default 5 each).
Without `message`: the chat's newest `limit` messages. `full_tools=true` adds
each tool call's arguments and kept output.

action="chats": the chats this chat may read, the most recently active first.

action="query": `sql`, one SQLite SELECT over the chats this chat may read
(`chat` narrows it to one), for what search can't: counts, time ranges, joins.
At most `limit` rows (default 200), 10 s. Tables, each holding only readable
chats:
  chats(id, session_id, cwd, created)
  messages(id, chat, ts, kind, ref, title, text, tool_kind, tool_status, tool_key)
    kind: user, agent, thought, tool, plan, summary; ref: a tool's or thought's
    id; title: a tool's title; text: the message or a tool's summary
  tools(chat, id, part, body)   a tool call's kept JSON body (part "call" or "run")
  frames(id, chat, ts, dir, msg)   every raw ACP frame as JSON, dir "in"/"out"
Times are ISO 8601 UTC text ("2026-11-30T14:05:00.000Z"), so they compare as
text. Only reading is allowed; full-text search is action="search".
""", Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}(
    "action" => Dict("type" => "string", "enum" => ["search", "read", "chats", "query"], "default" => "search"),
    "sql" => Dict("type" => "string", "description" => "action=query: one SQLite SELECT"),
    "query" => Dict("type" => "string", "description" => "action=search: what to find (FTS5 syntax)"),
    "chat" => Dict("type" => "string", "description" => "\"this\" or a chat id; search: omit for every readable chat"),
    "kind" => Dict("type" => "string", "enum" => ["user", "agent", "thought", "tool", "plan", "summary"]),
    "since" => Dict("type" => "string", "description" => "search: from this date/time on (UTC)"),
    "until" => Dict("type" => "string", "description" => "search: before this date/time (UTC)"),
    "message" => Dict("type" => "integer", "description" => "read: the message id to read around"),
    "before" => Dict("type" => "integer", "description" => "read: messages before `message` (default 5)"),
    "after" => Dict("type" => "integer", "description" => "read: messages after `message` (default 5)"),
    "full_tools" => Dict("type" => "boolean", "description" => "read: add tool calls' arguments and output"),
    "limit" => Dict("type" => "integer", "description" => "search hits / newest messages / chats / query rows to return"))),
    function(args::AbstractDict)
        result = dev_call("history"; (Symbol(k) => v for (k, v) in args)...)
        if !result["isError"]
            # JSON keys and worker paths must remain literal in chat Markdown.
            block = only(result["content"])
            block["text"] = "```json\n" * block["text"] * "\n```"
        end
        return result
    end)
