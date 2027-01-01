# ── Rules: what every agent is told, beyond its own chat ────────────────────
# Markdown kept in the server's database (`rule_docs`), one text per scope:
#
#   user     every chat of one user ("never push without asking")
#   folder   every chat in a project folder of that name, on any worker
#
# and, asked from the worker when a session starts, the project's own rule file
# (`AGENTS.md`, else `CLAUDE.md`). A codebase's own rules belong in its
# repository, where CI, other people and agents outside BonitoAgents read them
# too. Of the packages a project develops, the agent is only told that they are
# in `dev/`: with the rules of each, chats started at up to 97k tokens.
#
# `agents_prompt_appendix` composes them, after the built-in rules, into the
# instructions every agent gets: Claude's system prompt and the MCP briefing.

"""
    rule_doc(db, scope, target = "") -> String

The rules of one scope: `"user"` (`target` = the user's name) or `"folder"`
(`target` = the folder's name). "" when there are none.
"""
function rule_doc(db::ServerDB, scope::AbstractString, target::AbstractString = "")
    texts = @lock db.lock query(r -> String(r.text), db.db,
        "SELECT text FROM rule_docs WHERE scope = ? AND target = ?", (scope, target))
    return isempty(texts) ? "" : only(texts)
end

"Whether the rules of one scope were ever stored, even as an empty text."
has_rule_doc(db::ServerDB, scope::AbstractString, target::AbstractString = "") =
    !isempty(@lock db.lock query(r -> 1, db.db,
        "SELECT 1 FROM rule_docs WHERE scope = ? AND target = ?", (scope, target)))

"""
    store_rule_doc!(db, scope, target, text; by)

Replace the rules of one scope. `by` is who changed them (a user's name).
"""
function store_rule_doc!(db::ServerDB, scope::AbstractString, target::AbstractString,
                         text::AbstractString; by::AbstractString)
    scope in ("user", "folder") || throw(ArgumentError("unknown rule scope '$scope'"))
    @lock db.lock exec!(db.db,
        """INSERT INTO rule_docs (scope, target, text, updated, updated_by) VALUES (?, ?, ?, ?, ?)
           ON CONFLICT (scope, target) DO UPDATE SET
               text = excluded.text, updated = excluded.updated, updated_by = excluded.updated_by""",
        (scope, target, String(strip(text)), history_time(), by))
    return nothing
end

"""
    move_server_rules!(state)

Rules for every chat on the server were a scope of their own until 2026-12-21
(`scope = "server"`, and `<state_dir>/AGENTS.md` before the database). For one
person they were a second "all my chats", so each person has just their own
now: the server's text goes, once, in front of the rules of everyone the server
knows (its accounts, its admin, the owners of its chats and whoever has rules
already). The row is deleted and the file renamed to `AGENTS.md.moved`, so
neither is taken again.
"""
function move_server_rules!(s::ServerState)
    db = s.db
    file = joinpath(s.state_dir, "AGENTS.md")
    stored = @lock db.lock query(r -> String(r.text), db.db,
        "SELECT text FROM rule_docs WHERE scope = 'server'")
    text = !isempty(stored) ? only(stored) :
           isfile(file) ? String(strip(read(file, String))) : ""
    if !isempty(text)
        users = Set{String}(keys(s.accounts[]))
        push!(users, default_owner(s.auth))
        foreach(p -> push!(users, chat_owner(s, p)), values(s.projects[]))
        union!(users, @lock db.lock query(r -> String(r.target), db.db,
            "SELECT target FROM rule_docs WHERE scope = 'user'"))
        for user in users
            own = rule_doc(db, "user", user)
            store_rule_doc!(db, "user", user, isempty(own) ? text : text * "\n\n" * own;
                            by = "the server's rules")
        end
        @info "moved the server's rules into every user's" users = sort!(collect(users)) bytes = length(text)
    end
    isempty(stored) || @lock db.lock exec!(db.db, "DELETE FROM rule_docs WHERE scope = 'server'")
    isfile(file) && mv(file, file * ".moved"; force = true)
    return nothing
end

"""
    RuleFile

A rule file as its worker read it, cut at the worker's limit: the project
folder's own, or Claude Code's global `~/.claude/CLAUDE.md`. `file` is the
file's name, `AGENTS.md` or `CLAUDE.md`.
"""
struct RuleFile
    file::String
    text::String
    truncated::Bool
end

RuleFile(d::AbstractDict) = RuleFile(d["file"], d["text"], d["truncated"] === true)

"""
    WorkerRules

The rule files a chat's worker has for it, asked when its session starts:
`folder`, the project's own `AGENTS.md` or `CLAUDE.md`; `home`, Claude Code's
global `~/.claude/CLAUDE.md` on that worker; `nothing` where there is none.
`dev`: whether the project has a `dev/` folder, for the packages it develops.
"""
struct WorkerRules
    dev::Bool
    folder::Union{RuleFile,Nothing}
    home::Union{RuleFile,Nothing}
end
WorkerRules() = WorkerRules(false, nothing, nothing)

rule_file(::Nothing) = nothing
rule_file(d::AbstractDict) = RuleFile(d)

"""
    worker_rules(state, p) -> WorkerRules

Ask chat `p`'s worker for its rule files (`WorkerRules`). A worker that is
offline, or too old to answer, has none to give: the session starts without
them, and an error is logged. A worker of an older build does not say whether
there is a `dev/`.
"""
function worker_rules(state::ServerState, p::ProjectInfo; timeout::Real = 5.0)
    w = get(state.workers[], p.worker_id, nothing)
    (w === nothing || !reachable(state, p.worker_id) || !can(w, "rule_files")) && return WorkerRules()
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, p.worker_id, Dict{String,Any}("type" => "rule_files",
            "request_id" => rid, "root" => p.worker_path))
        take_pending!(state, ch, rid, timeout, "rule_files on '$(w.name)'"; worker_id = p.worker_id)
    catch e
        e isa ErrorException || rethrow()
        @warn "the rule files could not be read; the session starts without them" project = p.id exception = e
        return WorkerRules()
    finally
        unregister_rpc!(state, rid)
    end
    if haskey(resp, "error")
        @warn "the worker could not read the rule files" project = p.id error = resp["error"]
        return WorkerRules()
    end
    return WorkerRules(get(resp, "dev", false),
                       rule_file(get(resp, "folder", nothing)), rule_file(get(resp, "home", nothing)))
end

"""
    import_home_rules!(state, p, rules)

A user's rules from before BonitoAgents had them: Claude Code's global
`~/.claude/CLAUDE.md`, from the worker of their first chat that starts with
nothing of theirs stored, taken once into the user's rules (which the Rules
dialog edits). Their Claude sessions load nothing from `~/.claude` any more
(`session_meta`). A user who has rules, empty ones included, keeps them.
"""
function import_home_rules!(state::ServerState, p::ProjectInfo, rules::WorkerRules)
    home = rules.home
    (home === nothing || isempty(strip(home.text))) && return nothing
    owner = chat_owner(state, p)
    has_rule_doc(state.db, "user", owner) && return nothing
    w = get(state.workers[], p.worker_id, nothing)
    from = "~/.claude/CLAUDE.md on " * (w === nothing ? p.worker_id : w.name)
    store_rule_doc!(state.db, "user", owner, home.text; by = from)
    @info "took Claude Code's global instructions as the user's rules" user = owner from bytes = length(home.text)
    return nothing
end

# One heading and its text, or nothing for an empty text.
rules_section(heading::AbstractString, text::AbstractString) =
    isempty(strip(text)) ? nothing : "# " * heading * "\n\n" * strip(text)

# A rule file under its heading, saying where the rest is when it was cut.
rules_section(heading::AbstractString, f::RuleFile, path::AbstractString) =
    rules_section(heading, f.text * (f.truncated ? "\n\n[cut here; the whole file is $(path)]" : ""))

"""
    rules_sections(state, p; files = WorkerRules()) -> Vector{String}

The rules chat `p`'s agent gets besides the built-in ones, each under a
heading: its user's, its folder's, and the project's own rule file when its
agent does not read that itself (`reads_project_rule_file`).
"""
function rules_sections(state::ServerState, p::ProjectInfo; files::WorkerRules = WorkerRules())
    owner = chat_owner(state, p)
    sections = Any[
        rules_section("Rules from the user", rule_doc(state.db, "user", owner)),
        rules_section("Rules for the $(p.name) folder", rule_doc(state.db, "folder", p.name)),
    ]
    f = files.folder
    (f === nothing || reads_project_rule_file(project_provider(p))) ||
        push!(sections, rules_section("Rules of this project ($(f.file))", f, f.file))
    return String[s for s in sections if s !== nothing]
end

# ── The agent's instructions ─────────────────────────────────────────────────

# Where the chat works. Claude Code's own prompt said it, and ours replaces it.
# With `dev`, also where the packages the project develops are.
function where_section(s::ServerState, p::ProjectInfo; dev::Bool = false)
    w = get(s.workers[], p.worker_id, nothing)
    return "# This chat\n\nProject folder: `$(p.worker_path)` on the worker " *
           (w === nothing ? p.worker_id : w.name) * "." *
           (dev ? " The packages it develops are in `dev/`, each with its own rules in its " *
                  "`AGENTS.md` or `CLAUDE.md`, if it has any." : "")
end

"""
    agents_prompt_appendix(state, project_id; files = WorkerRules()) -> String

The instructions ONE chat's agent gets, as its system prompt (Claude) or its MCP
briefing (every other agent): the built-in rules, where the chat works, then
its rules (`rules_sections`, with the rule `files` read from the worker at
session start), the chats it may search, an app's briefing for an app's chat,
and for a `dev_mode` chat what the `bt_dev_*` tools are for.
Delivered as system prompt rather than as an opening message, so a chat costs
nothing until the user actually asks something.
"""
function agents_prompt_appendix(s::ServerState, project_id::AbstractString;
                                files::WorkerRules = WorkerRules())
    isempty(project_id) && return BUILTIN_AGENT_RULES
    p = get(s.projects[], String(project_id), nothing)
    p === nothing && return BUILTIN_AGENT_RULES
    parts = String[BUILTIN_AGENT_RULES, where_section(s, p; files.dev)]
    append!(parts, rules_sections(s, p; files))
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
    CSS(".bt-rule-proposal", "padding-top" => "var(--bw-space-2)"),
    # The rule as it is kept, line breaks included, and all of it readable.
    CSS(".bt-rule-text", "margin" => "0", "font" => "inherit", "line-height" => "1.5",
        "white-space" => "pre-wrap", "overflow-wrap" => "anywhere"),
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

The Settings page's rules: the person's own, for all their chats.
"""
function rules_settings_section(session::Bonito.Session, state::ServerState)
    return DOM.div(
        DOM.div(DOM.h2("Agent instructions"); class = "bt-section"),
        DOM.div(
            rules_editor(session, state, "user", acting_owner(state);
                title = "All my chats",
                hint = "What the agent of every chat you start is told, on every worker, " *
                       "after the built-in workflow guidance. A project folder's rules are " *
                       "in that chat's ⋯ menu → Rules.");
            class = "bt-card bt-rules-settings"))
end

"""
    rules_prompt(session, viewer) -> (; ask, modal)

The chat's ⋯ → Rules dialog: `ask[] = project_id` opens it. `viewer` is the
tab's view of the state, with the person looking. It edits the chat folder's
rules and its owner's (where an accepted `bt_rules` proposal goes; editable by
the owner and admins), and shows the instructions the chat's agent gets.
"""
function rules_prompt(session::Bonito.Session, state::ServerState)
    ask = Observable("")
    is_open = Observable(false)
    preview = Observable("")
    on(session, ask) do pid
        isempty(pid) && return
        p = get(state.projects[], pid, nothing)
        (p === nothing || !visible(state, p)) && return
        safe_set!(preview, "Asking the worker for the project's rule file …")
        is_open[] = true
        Base.errormonitor(@async safe_set!(preview,
            agents_prompt_appendix(state, pid; files = worker_rules(state, p))))
    end
    modal = Modal(is_open; title = "Rules") do
        p = get(state.projects[], ask[], nothing)
        p === nothing && return DOM.div("This chat no longer exists.")
        owner = chat_owner(state, p)
        own = owner == acting_owner(state)
        DOM.div(RULES_STYLES,
            rules_editor(session, state, "folder", p.name;
                title = "Every chat in the $(p.name) folder",
                hint = "On any worker. A package's own rules belong in its repository, " *
                       "in its AGENTS.md or CLAUDE.md."),
            rules_editor(session, state, "user", owner;
                title = own ? "All my chats" : "All of $(owner)'s chats",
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
            "user" => rule_doc(state.db, "user", chat_owner(state, p)),
            "folder" => Dict{String,Any}("name" => p.name, "rules" => rule_doc(state.db, "folder", p.name)))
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

# The proposal a finished call made; `nothing` for a call that listed the rules.
function proposal_id(m::RulesToolMsg, content)::Union{Int,Nothing}
    tool_status(m) == "completed" || return nothing
    text = reply_text(content)
    isempty(text) && return nothing
    id = get(JSON.parse(text), "proposal", nothing)
    return id === nothing ? nothing : Int(id)
end

function render_tool_content(state::ServerState, m::RulesToolMsg, content, project_id::AbstractString)
    text = reply_text(content)
    isempty(text) && return render_tool_parts(state, m, content, project_id)
    tool_status(m) == "failed" && return CodeView(text; language = "plaintext")
    id = proposal_id(m, content)
    return id === nothing ? CodeView(text; language = "json") : RuleProposalCard(state, id)
end

# A proposal asks the user something: its card is open without a click.
auto_expand_body(m::RulesToolMsg, content) = proposal_id(m, content) !== nothing
snap_summary(m::RulesToolMsg, snap) =
    proposal_id(m, snap.content) === nothing ? content_summary_default(snap.content) : "a rule for you to decide on"
