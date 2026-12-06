# ── Rules: what every agent is told, beyond its own chat ────────────────────
# Markdown kept in the server's database (`rule_docs`), one text per scope:
#
#   server   every chat on this server; admins edit it (it was `AGENTS.md`)
#   user     every chat of one user ("never push without asking")
#   folder   every chat in a project folder of that name, on any worker
#
# and, asked from the worker when a session starts, the rule files of the
# packages the project develops in `dev/` (`AGENTS.md`, else `CLAUDE.md`). A
# codebase's own rules belong in its repository, where CI, other people and
# agents outside BonitoAgents read them too; they reach this chat's agent from
# its first message on, not only once it opens a file there.
#
# `agents_prompt_appendix` composes them, after the built-in rules, into the
# instructions every agent gets: Claude's system prompt and the MCP briefing.

"""
    rule_doc(db, scope, target = "") -> String

The rules of one scope: `"server"`, `"user"` (`target` = the user's name) or
`"folder"` (`target` = the folder's name). "" when there are none.
"""
function rule_doc(db::ServerDB, scope::AbstractString, target::AbstractString = "")
    texts = @lock db.lock query(r -> String(r.text), db.db,
        "SELECT text FROM rule_docs WHERE scope = ? AND target = ?", (scope, target))
    return isempty(texts) ? "" : only(texts)
end

"""
    store_rule_doc!(db, scope, target, text; by)

Replace the rules of one scope. `by` is who changed them (a user's name).
"""
function store_rule_doc!(db::ServerDB, scope::AbstractString, target::AbstractString,
                         text::AbstractString; by::AbstractString)
    scope in ("server", "user", "folder") || throw(ArgumentError("unknown rule scope '$scope'"))
    @lock db.lock exec!(db.db,
        """INSERT INTO rule_docs (scope, target, text, updated, updated_by) VALUES (?, ?, ?, ?, ?)
           ON CONFLICT (scope, target) DO UPDATE SET
               text = excluded.text, updated = excluded.updated, updated_by = excluded.updated_by""",
        (scope, target, String(strip(text)), history_time(), by))
    return nothing
end

# The server's rules from before the database: `<state_dir>/AGENTS.md`, taken
# once; the file stays for the version before.
function import_agents_md!(db::ServerDB, state_dir::AbstractString)
    f = joinpath(state_dir, "AGENTS.md")
    (isfile(f) && isempty(rule_doc(db, "server"))) || return nothing
    text = strip(read(f, String))
    isempty(text) && return nothing
    store_rule_doc!(db, "server", "", text; by = "AGENTS.md")
    @info "imported AGENTS.md as the server's rules" bytes = length(text)
    return nothing
end

"""
    RuleFile

The rule file of one package the project develops in `dev/`, as its worker read
it: `dev/<package>/AGENTS.md` or `CLAUDE.md`, cut at the worker's limit.
"""
struct RuleFile
    package::String
    file::String
    text::String
    truncated::Bool
end

"""
    package_rule_files(state, p) -> Vector{RuleFile}

Ask chat `p`'s worker for the rule files of the packages in `p`'s `dev/`. A
worker that is offline, or too old to answer, has none to give: the session
starts without them, and an error is logged.
"""
function package_rule_files(state::ServerState, p::ProjectInfo; timeout::Real = 5.0)
    w = get(state.workers[], p.worker_id, nothing)
    (w === nothing || !reachable(state, p.worker_id) || !can(w, "rule_files")) && return RuleFile[]
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, p.worker_id, Dict{String,Any}("type" => "rule_files",
            "request_id" => rid, "root" => p.worker_path))
        take_pending!(state, ch, rid, timeout, "rule_files on '$(w.name)'"; worker_id = p.worker_id)
    catch e
        e isa ErrorException || rethrow()
        @warn "the packages' rule files could not be read; the session starts without them" project = p.id exception = e
        return RuleFile[]
    finally
        unregister_rpc!(state, rid)
    end
    if haskey(resp, "error")
        @warn "the worker could not read the packages' rule files" project = p.id error = resp["error"]
        return RuleFile[]
    end
    return [RuleFile(f["package"], f["file"], f["text"], f["truncated"] === true) for f in resp["files"]]
end

# One heading and its text, or nothing for an empty text.
rules_section(heading::AbstractString, text::AbstractString) =
    isempty(strip(text)) ? nothing : "# " * heading * "\n\n" * strip(text)

"""
    rules_sections(state, p; packages) -> Vector{String}

The rules chat `p`'s agent gets besides the built-in and the server's: its
user's, its folder's and its packages', each under a heading.
"""
function rules_sections(state::ServerState, p::ProjectInfo; packages::AbstractVector{RuleFile} = RuleFile[])
    owner = chat_owner(state, p)
    sections = Any[
        rules_section("Rules from the user", rule_doc(state.db, "user", owner)),
        rules_section("Rules for the $(p.name) folder", rule_doc(state.db, "folder", p.name)),
    ]
    for f in packages
        push!(sections, rules_section("Rules of $(f.package) (dev/$(f.package)/$(f.file))",
            f.text * (f.truncated ? "\n\n[cut here; the whole file is dev/$(f.package)/$(f.file)]" : "")))
    end
    return String[s for s in sections if s !== nothing]
end

# ── The agent's instructions ─────────────────────────────────────────────────

"The built-in rules and the server's: what every agent gets."
function agents_prompt_appendix(s::ServerState)
    server = rule_doc(s.db, "server")
    return isempty(server) ? BUILTIN_AGENT_RULES : BUILTIN_AGENT_RULES * "\n\n" * server
end

"""
    agents_prompt_appendix(state, project_id; packages = RuleFile[]) -> String

The instructions ONE chat's agent gets, as its system prompt (Claude) and its
MCP briefing (everyone): the built-in rules and the server's, then its user's,
its folder's and its packages' (`packages`, read from the worker at session
start), the chats it may search, an app's briefing for an app's chat, and for a
`dev_mode` chat what the `bt_dev_*` tools are for. Delivered as system prompt
rather than as an opening message, so a chat costs nothing until the user
actually asks something.
"""
function agents_prompt_appendix(s::ServerState, project_id::AbstractString;
                                packages::AbstractVector{RuleFile} = RuleFile[])
    base = agents_prompt_appendix(s)
    isempty(project_id) && return base
    p = get(s.projects[], String(project_id), nothing)
    p === nothing && return base
    parts = String[base]
    append!(parts, rules_sections(s, p; packages))
    # An app's chat: what the app tells its agent (apps.jl).
    push!(parts, app_prompt_appendix(s, p))
    # The chats it may search, so it knows they exist (history_search.jl).
    push!(parts, history_briefing(s, p))
    p.dev_mode && push!(parts, dev_mode_briefing(s, p))
    return join(filter(!isempty, parts), "\n\n")
end

# ── Editing them ─────────────────────────────────────────────────────────────

const RULES_STYLES = Styles(
    CSS(".bt-rules-block", "display" => "flex", "flex-direction" => "column",
        "gap" => "var(--bw-space-2)"),
    CSS(".bt-rules-title", "font-weight" => "600"),
    CSS(".bt-rules-hint", "font-size" => "var(--bw-font-size-sm)",
        "color" => "var(--bw-text-muted)", "line-height" => "1.5"),
    CSS(".bt-rules-textarea", "width" => "100%", "box-sizing" => "border-box",
        "padding" => "10px 12px", "border" => "1px solid var(--bw-border-strong)",
        "border-radius" => "var(--bw-radius-sm)", "background" => "var(--bw-bg-panel)",
        "color" => "var(--bw-text)", "font-family" => "ui-monospace, SFMono-Regular, Menlo, monospace",
        "font-size" => "var(--bw-font-size-ui)", "line-height" => "1.5", "resize" => "vertical"),
    CSS(".bt-rules-actions", "display" => "flex", "align-items" => "center", "gap" => "10px",
        "justify-content" => "flex-end"),
    CSS(".bt-rules-status", "font-size" => "var(--bw-font-size-sm)",
        "color" => "var(--bw-text-muted)", "flex" => "1 1 auto", "min-width" => "0"),
    CSS(".bt-rules-preview pre", "max-height" => "40vh", "overflow" => "auto",
        "white-space" => "pre-wrap", "font-size" => "var(--bw-font-size-sm)"),
)

"""
    rules_editor(session, state, scope, target; title, hint, editable = true) -> DOM

A textarea over one scope's rules and its Save button. Saved rules reach chats
from their next session start; a read-only editor shows them without Save.
"""
function rules_editor(session::Bonito.Session, state::ServerState, scope::AbstractString,
                      target::AbstractString; title::AbstractString, hint::AbstractString,
                      editable::Bool = true)
    status = Observable("")
    saved = Observable{Union{Nothing,String}}(nothing)
    on(session, saved) do text
        text === nothing && return
        try
            store_rule_doc!(state.db, scope, target, text; by = acting_owner(state))
            safe_set!(status, "Saved. Chats get it when their session starts or restarts.")
        catch e
            @warn "saving rules failed" scope target exception = (e, catch_backtrace())
            safe_set!(status, "Saving failed: " * sprint(showerror, e))
        end
    end
    text = rule_doc(state.db, scope, target)
    class = "bt-rules-textarea bt-rules-$(scope)"
    area = editable ?
        DOM.textarea(text; class, rows = 6, placeholder = "One rule per line, in Markdown.") :
        DOM.textarea(text; class, rows = 6, readonly = true)
    save = editable ? DOM.button("Save"; class = "bw-btn bw-btn-sm bt-rules-save",
        onclick = js"event => $(saved).notify($(area).value)") : nothing
    return DOM.div(RULES_STYLES,
        DOM.div(title; class = "bt-rules-title"),
        DOM.div(hint; class = "bt-rules-hint"),
        area,
        DOM.div(DOM.span(status; class = "bt-rules-status"), save; class = "bt-rules-actions");
        class = "bt-rules-block")
end

"""
    rules_settings_section(session, state) -> DOM

The Settings page's rules: the server's, for every chat (admins edit them;
everyone else reads them), and the person's own, for all their chats.
"""
function rules_settings_section(session::Bonito.Session, state::ServerState)
    admin = is_admin(state)
    return DOM.div(
        DOM.div(DOM.h2("Agent instructions"); class = "bt-section"),
        DOM.div(
            rules_editor(session, state, "server", "";
                title = "Every chat on this server",
                hint = "What every agent is told, after the built-in workflow guidance." *
                       (admin ? "" : " Admins edit these."),
                editable = admin),
            rules_editor(session, state, "user", acting_owner(state);
                title = "All your chats",
                hint = "Your own rules, for every chat you start, on every worker. " *
                       "A project folder's rules are in that chat's ⋯ menu → Rules.");
            class = "bt-card bt-rules-settings"))
end

"""
    rules_prompt(session, viewer) -> (; ask, modal)

The chat's ⋯ → Rules dialog: `ask[] = project_id` opens it. `viewer` is the
tab's view of the state, with the person looking. It edits the chat folder's
rules and its owner's (where an accepted `bt_rules` proposal goes; editable by
the owner and admins), and shows the instructions the chat's agent gets, the
packages' rule files from its worker included.
"""
function rules_prompt(session::Bonito.Session, state::ServerState)
    ask = Observable("")
    is_open = Observable(false)
    preview = Observable("")
    on(session, ask) do pid
        isempty(pid) && return
        p = get(state.projects[], pid, nothing)
        (p === nothing || !visible(state, p)) && return
        safe_set!(preview, "Asking the worker for the rule files in dev/ …")
        is_open[] = true
        Base.errormonitor(@async safe_set!(preview,
            agents_prompt_appendix(state, pid; packages = package_rule_files(state, p))))
    end
    modal = Modal(is_open; title = "Rules") do
        p = get(state.projects[], ask[], nothing)
        p === nothing && return DOM.div("This chat no longer exists.")
        owner = chat_owner(state, p)
        own = owner == acting_owner(state)
        DOM.div(RULES_STYLES,
            rules_editor(session, state, "folder", p.name;
                title = "Every chat in the $(p.name) folder",
                hint = "On any worker. A package's own rules belong in its repository: " *
                       "the AGENTS.md or CLAUDE.md of each package in dev/ is read when a session starts."),
            rules_editor(session, state, "user", owner;
                title = own ? "All your chats" : "All of $(owner)'s chats",
                hint = own ? "Your own rules, for every chat you start." :
                             "$(owner)'s own rules, for every chat they start.",
                editable = own || is_admin(state)),
            DOM.details(DOM.summary("What this chat's agent is told"),
                DOM.pre(preview); class = "bt-rules-preview");
            class = "bt-form bt-rules-dialog")
    end
    return (; ask, modal)
end

# ── bt_rules: the agent proposes, the user decides ───────────────────────────
# When the user states a rule ("never push without asking"), the agent can
# propose it with `bt_rules(action="propose")`. Nothing is kept until the user
# accepts it on the card the call draws in the chat; then the rule joins the
# user's or the folder's rules and reaches every session started after.

struct RuleProposal
    id::Int
    chat::String
    scope::String
    target::String
    text::String
    status::String          # open | accepted | dismissed
end

function rule_proposal(db::ServerDB, id::Integer)::Union{RuleProposal,Nothing}
    rows = @lock db.lock query(db.db,
        "SELECT id, chat, scope, target, text, status FROM rule_proposals WHERE id = ?", (id,)) do r
        RuleProposal(r.id, r.chat, r.scope, r.target, r.text, r.status)
    end
    return isempty(rows) ? nothing : only(rows)
end

function propose_rule!(db::ServerDB, chat::AbstractString, scope::AbstractString,
                       target::AbstractString, text::AbstractString)
    @lock db.lock begin
        exec!(db.db, """INSERT INTO rule_proposals (chat, scope, target, text, status, created, decided)
                        VALUES (?, ?, ?, ?, 'open', ?, '')""",
              (chat, scope, target, String(strip(text)), history_time()))
        return Int(SQLite.last_insert_rowid(db.db))
    end
end

"""
    decide_rule_proposal!(db, id, accept; by) -> RuleProposal

Accept (the rule is appended to its scope's rules) or dismiss a proposal that is
still open. A decided one stays as it was decided.
"""
function decide_rule_proposal!(db::ServerDB, id::Integer, accept::Bool; by::AbstractString)
    p = rule_proposal(db, id)
    p === nothing && error("no rule proposal $id")
    p.status == "open" || return p
    if accept
        old = rule_doc(db, p.scope, p.target)
        store_rule_doc!(db, p.scope, p.target, isempty(old) ? p.text : old * "\n" * p.text; by)
    end
    @lock db.lock exec!(db.db, "UPDATE rule_proposals SET status = ?, decided = ? WHERE id = ?",
                        (accept ? "accepted" : "dismissed", history_time(), id))
    return rule_proposal(db, id)
end

# Where a scope's rules are, for the chat `p`: its owner's, or its folder's.
rule_target(state::ServerState, p::ProjectInfo, scope::AbstractString) =
    scope == "user" ? chat_owner(state, p) :
    scope == "folder" ? p.name :
    error("`scope` must be \"user\" (all the user's chats) or \"folder\" (every chat in this folder), not '$scope'")

function dev_op(state::ServerState, ::Val{:rules}, args::AbstractDict, caller::String)
    p = get(state.projects[], caller, nothing)
    p === nothing && error("bt_rules needs a chat: this MCP server is not attached to one")
    action = String(get(args, "action", "list"))
    if action == "list"
        return Dict{String,Any}(
            "server" => rule_doc(state.db, "server"),
            "user" => rule_doc(state.db, "user", chat_owner(state, p)),
            "folder" => Dict{String,Any}("name" => p.name, "rules" => rule_doc(state.db, "folder", p.name)),
            "packages" => ["dev/$(f.package)/$(f.file)" for f in package_rule_files(state, p)])
    elseif action == "propose"
        scope = String(get(args, "scope", "user"))
        text = strip(String(get(args, "rule", "")))
        isempty(text) && error("action=\"propose\" needs the `rule`")
        id = propose_rule!(state.db, p.id, scope, rule_target(state, p, scope), text)
        return Dict{String,Any}("proposal" => id, "scope" => scope, "rule" => text, "status" => "open",
            "note" => "Shown to the user with Accept and Dismiss. Nothing is kept unless they accept; " *
                      "then it applies to sessions started after.")
    end
    error("unknown bt_rules action '$action': expected list or propose")
end

"The card a proposal is drawn as: the rule, where it goes, and Accept / Dismiss while it is open."
struct RuleProposalCard
    state::ServerState
    id::Int
end

function Bonito.jsrender(session::Bonito.Session, c::RuleProposalCard)
    p = rule_proposal(c.state.db, c.id)
    p === nothing && return Bonito.jsrender(session, DOM.div("This proposal no longer exists."))
    status = Observable(p.status)
    pick = Observable("")
    on(session, pick) do choice
        choice in ("accept", "dismiss") || return
        pick[] = ""
        chat = get(c.state.projects[], p.chat, nothing)
        by = chat === nothing ? "" : chat_owner(c.state, chat)
        status[] = decide_rule_proposal!(c.state.db, c.id, choice == "accept"; by).status
    end
    where_ = p.scope == "user" ? "your rules, for all your chats" : "the rules of every chat in the $(p.target) folder"
    actions = map(session, status) do st
        st == "accepted" ? DOM.div("Added to $(where_)."; class = "bt-rule-decided") :
        st == "dismissed" ? DOM.div("Dismissed."; class = "bt-rule-decided") :
        DOM.div(
            DOM.button("Accept"; class = "bw-btn bw-btn-sm bt-rule-accept",
                       onclick = js"event => $(pick).notify('accept')"),
            DOM.button("Dismiss"; class = "bw-btn bw-btn-sm bw-btn-secondary bt-rule-dismiss",
                       onclick = js"event => $(pick).notify('dismiss')");
            class = "bt-rules-actions")
    end
    return Bonito.jsrender(session, DOM.div(RULES_STYLES,
        DOM.div("The agent proposes a rule for $(where_):"; class = "bt-rules-hint"),
        DOM.pre(p.text; class = "bt-rule-text"),
        actions; class = "bt-rules-block bt-rule-proposal", var"data-proposal" = string(p.id)))
end

function render_tool_content(state::ServerState, m::RulesToolMsg, content, project_id::AbstractString)
    text = reply_text(content)
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    tool_status(m) == "failed" && return CodeView(text; language = "plaintext")
    reply = JSON.parse(text)
    haskey(reply, "proposal") && return RuleProposalCard(state, Int(reply["proposal"]))
    return CodeView(text; language = "json")
end
