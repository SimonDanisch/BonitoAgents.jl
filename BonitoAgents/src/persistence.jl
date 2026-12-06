# A chat's persisted state: its session metadata and transcript, kept in the
# server's history database (history_db.jl), and the folder for the chat's other
# files (icon, send queue, notices).

# Session metadata, and where the chat's history is.
struct ChatSession
    session_id::String      # ACP session ID (for --resume)
    cwd::String             # project working dir (for claude --cwd / display)
    created::DateTime
    history::ChatHistory
end

"""
    chat_storage_dir(state, project_id, cwd) -> String

The folder of a chat's files besides its history (icon, send queue, notices,
measured sizes): `state.state_dir/chats/<project_id>/`, outside the project tree
so syncing a project never touches it.

A pre-existing `<cwd>/.bonitoAgents/` (the layout before) is moved there the
first time the chat loads.
"""
function chat_storage_dir(state, project_id::AbstractString, cwd::AbstractString)
    isempty(project_id) && throw(ArgumentError("a chat's files need its project id"))
    new_dir = joinpath(state.state_dir, "chats", String(project_id))
    old_dir = joinpath(cwd, ".bonitoAgents")
    if isdir(old_dir) && !isdir(new_dir)
        mkpath(dirname(new_dir))
        try
            mv(old_dir, new_dir)
            @info "migrated chat storage to state_dir" project_id from=old_dir to=new_dir
        catch e
            # Cross-device mv fails on some setups; fall back to copy+rm.
            @warn "mv failed during chat-storage migration, copying" exception=e
            mkpath(new_dir)
            cp(old_dir, new_dir; force=true)
            rm(old_dir; recursive=true, force=true)
        end
    end
    mkpath(new_dir)
    return new_dir
end

"""
    load_session(history, cwd) -> ChatSession

The chat's session as the history has it, or a new one, stored at once.
"""
function load_session(history::ChatHistory, cwd::AbstractString)::ChatSession
    row = chat_row(history)
    if row === nothing
        session = ChatSession("", String(cwd), now(UTC), history)
        store_chat_row!(history, ChatRow("", session.cwd, history_time(session.created)))
        return session
    end
    return ChatSession(row.session_id, String(cwd), parse_history_time(row.created), history)
end

update_session_id!(session::ChatSession, new_id::AbstractString) =
    store_chat_row!(session.history, ChatRow(new_id, session.cwd, history_time(session.created)))

# ── Tool bodies ──────────────────────────────────────────────────────────────
# A tool's parsed content blocks, kept so its lazily loaded body survives
# restarts. The typed `Vector{ToolContent}` goes back to the `{"content": [...]}`
# shape `load_tool_content` reads (the inverse of `parse_tool_content_item`).
# Status-only updates carry no content, so there's nothing to keep.
tool_content_to_dict(c::DiffContent) = Dict{String,Any}(
    "type" => "diff", "path" => c.path, "oldText" => c.old_text, "newText" => c.new_text)
tool_content_to_dict(c::TextContent) = Dict{String,Any}(
    "type" => "content", "content" => Dict{String,Any}("type" => "text", "text" => c.text))
tool_content_to_dict(c::ImageContent) = Dict{String,Any}(
    "type" => "content", "content" => Dict{String,Any}(
        "type" => "image", "data" => c.data, "mimeType" => c.mime_type))
# Round-trips as the ACP shape it arrived in, so `load_tool_content` parses it
# straight back on a history reload and the image still renders.
tool_content_to_dict(c::AgentClientProtocol.ResourceLink) = Dict{String,Any}(
    "type" => "content", "content" => Dict{String,Any}(
        "type" => "resource_link", "name" => c.name, "uri" => c.uri))

function persist_tool_content!(history::ChatHistory, tc::AgentClientProtocol.ToolCall)
    isempty(tc.content) && return nothing
    d = Dict{String,Any}("content" => [tool_content_to_dict(c) for c in tc.content])
    # The call's arguments (for the variants that keep them): claude's
    # Read/Edit/Write carry the real `file_path` here — the ✎ editor
    # affordance needs it after a history reload, where the ToolMsg's
    # in-RAM raw_input is gone.
    ri = raw_input_of(tc)
    ri === nothing || isempty(ri) || (d["rawInput"] = ri)
    # What the call's result said, for the card rebuilt after a restart: a
    # background subagent's id and transcript, which a SendMessage that runs it
    # again names (`revive_subagent!`).
    resp = tool_response_of(tc)
    resp === nothing || (d["toolResponse"] = resp)
    store_tool!(history, tc.id, d)
    return nothing
end

raw_input_of(::AgentClientProtocol.ToolCall)      = nothing
raw_input_of(tc::AgentClientProtocol.GenericTool) = tc.raw_input
raw_input_of(tc::AgentClientProtocol.MCPCall)     = tc.raw_input
# BashCall extracts its typed fields at parse time and drops the dict —
# reconstruct the bits history reload needs (the description drives the
# pill title; the command feeds the tooltip).
raw_input_of(tc::AgentClientProtocol.TaskCall) = Dict{String,Any}(
    "description" => tc.description, "prompt" => tc.prompt,
    "run_in_background" => tc.run_in_background)
raw_input_of(tc::AgentClientProtocol.BashCall) = Dict{String,Any}(
    "command" => tc.command,
    "run_in_background" => tc.run_in_background,
    (tc.description === nothing ? () : ("description" => tc.description,))...)

tool_response_of(::AgentClientProtocol.ToolCall) = nothing
tool_response_of(tc::AgentClientProtocol.TaskCall) =
    isempty(tc.agent_id) ? nothing :
    Dict{String,Any}("agentId" => tc.agent_id, "outputFile" => tc.output_file)

# The arguments kept with the tool's body, for consumers running after a
# history reload (the ToolMsg's in-RAM fields are gone).
function stored_raw_input(history::ChatHistory, tool_id::AbstractString)
    body = tool_body(history, tool_id)
    body === nothing && return nothing
    ri = get(body, "rawInput", nothing)
    return ri isa AbstractDict ? ri : nothing
end

# Path argument from the kept arguments (rawInput.file_path / path / …) —
# feeds the path-link derivation after a history reload.
function stored_path_hint(history::ChatHistory, tool_id::AbstractString)
    ri = stored_raw_input(history, tool_id)
    ri === nothing && return nothing
    return mcp_path_hint(ri)
end

"An ACP `on_frame` tap that keeps every frame in the chat's history."
acp_frame_logger(history::ChatHistory) = (dir::Symbol, msg::AbstractDict) -> log_frame!(history, dir, msg)

# ── Transcript ───────────────────────────────────────────────────────────────
# `message_row(msg)` is the one place a message becomes a stored row; `nothing`
# for a message that is not history (yet): an empty agent text or thought, a
# tool that has not finished.

message_row(msg::UserMsg) = MessageRow("user", msg.text)
message_row(msg::AgentMsg) = isempty(msg.text) ? nothing : MessageRow("agent", msg.text)
message_row(msg::ThoughtMsg) =
    isempty(strip(msg.text)) ? nothing : MessageRow("thought", msg.text; ref = msg.id)
message_row(msg::SummaryMsg) = isempty(strip(msg.text)) ? nothing : MessageRow("summary", msg.text)
message_row(msg::TodoListMsg) = MessageRow("plan",
    join(("[$(e.status == "completed" ? "x" : " ")] $(e.content)" for e in msg.entries), '\n'))
function message_row(msg::ToolMsg)
    tool_status(msg) in ("completed", "failed") || return nothing
    return MessageRow("tool", tool_summary(msg); ref = tool_id(msg), title = tool_title(msg),
                      tool_kind = tool_kind(msg), tool_status = tool_status(msg),
                      tool_key = tool_key(msg))
end

"Append `msg` to the chat's transcript, if it is history (`message_row`)."
function append_block(session::ChatSession, msg::ChatMsg)
    row = message_row(msg)
    row === nothing || append_message!(session.history, row)
    return nothing
end

"""
    rewrite_history(session, msgs)

Replace the WHOLE transcript by `msgs`, in one transaction. Used by
`reconcile_replay!` when a resumed session's replay has to be SPLICED into the
middle of the stored history (adopted messages land before the user's
still-unsent bubbles), which an append can't express.
"""
rewrite_history(session::ChatSession, msgs::AbstractVector) =
    replace_messages!(session.history, MessageRow[r for r in map(message_row, msgs) if r !== nothing])

"""
    backup_history!(session) -> Int

Keep the current transcript as the chat's backup (in place of an older one),
right before the fully-diverged reconcile path rebuilds the visible history from
the live session's replay. Returns how many messages it kept.
"""
backup_history!(session::ChatSession) = backup_messages!(session.history)

"""
    load_history(history) -> Vector{ChatMsg}

The chat's transcript as messages, for a chat that is opened or reloaded.
"""
function load_history(history::ChatHistory)::Vector{ChatMsg}
    msgs = ChatMsg[]
    for row in message_rows(history)
        msg = history_msg(Val(Symbol(row.kind)), row, history, length(msgs))
        msg === nothing || push!(msgs, msg)
    end
    return msgs
end
load_history(session::ChatSession) = load_history(session.history)

history_msg(::Val{:user}, row::MessageRow, ::ChatHistory, n::Int) = UserMsg(row.text)
history_msg(::Val{:agent}, row::MessageRow, ::ChatHistory, n::Int) = AgentMsg(string(n), row.text)
# A thought keeps its id, so the lazy `thought.render` round-trip still finds it.
history_msg(::Val{:thought}, row::MessageRow, ::ChatHistory, n::Int) =
    isempty(strip(row.text)) ? nothing : ThoughtMsg(row.ref, row.text)
# A `/compact` boundary: a centered separator, not a user bubble.
history_msg(::Val{:summary}, row::MessageRow, ::ChatHistory, n::Int) =
    isempty(strip(row.text)) ? nothing : SummaryMsg(row.text)
function history_msg(::Val{:plan}, row::MessageRow, ::ChatHistory, n::Int)
    entries = PlanEntry[]
    for line in split(row.text, '\n')
        m = match(r"\[( |x)\] (.+)", line)
        m === nothing && continue
        push!(entries, PlanEntry(String(m.captures[2]), "", m.captures[1] == "x" ? "completed" : "pending"))
    end
    return isempty(entries) ? nothing : TodoListMsg(string(uuid4()), entries, time(), time(), nothing)
end
# Reload restores the BUILTIN display types (`builtin_msg_type`, the same
# kind+name routing the live path uses) and leaves everything else generic: an
# edit's body is its diff, rebuilt from the call's own rawInput
# (`edit_diff_from_input`), which only the typed renderer reaches.
#
# Deliberately NOT the live MCP types: a restored `bt_julia_eval` would try to
# mount a live result embed against a RemoteRef that died with its worker.
# `restored_tool_msg` restores exactly the display-only variants: edit, read,
# search, move, fetch, and the MCP cards that only draw their result
# (bt_process, the JSON tools).
history_msg(::Val{:tool}, row::MessageRow, history::ChatHistory, n::Int) =
    restored_tool_msg(row.tool_kind, row.tool_key,
        Message(row.ref, row.tool_kind, row.tool_key, row.title, row.tool_status, row.text,
                time(), time(), nothing),
        history)
