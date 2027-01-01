# The app chat's pane: the list and the conversation side by side, on a phone as
# two tabs.
function BonitoAgents.chat_pane(app::TodoApp, view)
    list = TodoPanel(app; open_chat = id -> show_chat!(view, id), ask = text -> send_message!(view, text))
    chat = DOM.div(ChatNotice(view), ChatTranscript(view), ChatComposer(view), ChatToolbar(); class = "bt-todo-chat-side")
    panes = BonitoWidgets.Workspace(
        [BonitoWidgets.Panel("list", list; label = "To-dos"), BonitoWidgets.Panel("chat", chat; label = "Chat")];
        layout = BonitoWidgets.workspacelayout(BonitoWidgets.hsplit(
            BonitoWidgets.tabgroup("list"), BonitoWidgets.tabgroup("chat"); fractions = [0.62, 0.38])))
    return (ChatHeader(view), DOM.div(panes; class = "bt-todo-split"))
end

BonitoAgents.app_widgets(::TodoApp) = [AppWidget(:list, "To-dos", "The to-do list, to check off, add and sort.")]
BonitoAgents.app_widget(app::TodoApp, ::Val{:list}, window::WidgetWindow) =
    TodoPanel(app; open_chat = id -> show_chat!(window, id), ask = text -> ask_app!(window, app, text))

"""
    TodoPanel(app; open_chat, ask)

The list, for one tab: the open items as a tree, Triage and the archive.
`open_chat(id)` shows a chat in the tab's window, `ask(text)` sends the app
chat's agent a message. The browser module (`todo.js`) draws the panel from the
data it is sent and sends back what the user does.
"""
struct TodoPanel
    app::TodoApp
    open_chat::Function
    ask::Function
end
TodoPanel(app::TodoApp; open_chat::Function, ask::Function) = TodoPanel(app, open_chat, ask)

const TodoLib = Bonito.ES6Module(joinpath(@__DIR__, "todo.js"))

function Bonito.jsrender(session::Bonito.Session, panel::TodoPanel)
    app = panel.app
    # The user's actions, as `[action, id, value]`.
    act = Observable{Any}(nothing)
    # What this tab looks for in the archive, and what was found.
    archive = Observable(Dict{String,Any}[])
    on(session, act) do a
        a isa AbstractVector && length(a) == 3 || return
        a[1] == "archive" ? (archive[] = archive_rows(app, a[3])) : act!(panel, a[1], a[2], a[3])
    end
    # The list as the page draws it: this tab's child of the shared one. The
    # chats' titles are in it, so it follows them too.
    data = map((l, _) -> panel_data(app, l), session, app.list, app.ctx.server.projects; ignore_equal_values = true)
    root = DOM.div(; class = "bt-todo")
    connect = js"""$(TodoLib).then(lib => new lib.TodoPanel($(root), $(data), $(archive), $(act)))"""
    return Bonito.jsrender(session, DOM.div(AppUIStyles, TodoStyles, root, connect; class = "bt-todo-wrap"))
end

# ── what the page is sent ───────────────────────────────────────────────────

# Everything the panel draws but the archive: the rows from top to bottom, each
# with its depth, and what waits under Triage.
function panel_data(app::TodoApp, l::TodoList)
    gone = is_gone(app)
    rows = [row_data(app, l, depth, t) for (depth, t) in outline(l)]
    triage = Dict{String,Any}[]
    for (_, t) in outline(l; done = false)
        isentry(t) && continue
        reasons = triage_reasons(l, t, gone)
        proposed = [suggestion_data(l, s) for s in l.suggestions if s.todo == t.id]
        isempty(reasons) && isempty(proposed) && continue
        push!(triage, Dict{String,Any}("id" => t.id, "text" => t.text, "path" => path_label(l, t),
                                       "details" => t.details, "reasons" => reasons, "suggestions" => proposed))
    end
    return Dict{String,Any}("rows" => rows, "triage" => triage,
                            "archived" => count(t -> isarchived(t) && !isentry(t), l.todos))
end

function row_data(app::TodoApp, l::TodoList, depth::Int, t::Todo)
    server = app.ctx.server
    parts = [x for x in subtree(l, t.id) if x.id != t.id && !isentry(x) && !isarchived(x)]
    row = Dict{String,Any}(
        "id" => t.id, "parent" => t.parent, "depth" => depth, "text" => t.text, "folded" => t.folded,
        "parts" => length(parts), "parts_done" => count(isdone, parts))
    chat, project = entry_chat(t), entry_project(t)
    if project !== nothing
        worker = get(server.workers[], project.worker_id, nothing)
        row["kind"] = "project"
        row["sub"] = worker === nothing ? "" : worker.name
        row["title"] = project.path
    elseif !isempty(chat)
        there = chat_title(server, chat) !== nothing
        row["kind"] = "chat"
        row["sub"] = there ? "" : "deleted chat"
        row["chat"] = there ? chat : ""
    else
        row["kind"] = "item"
        row["details"] = t.details
        row["priority"] = t.priority
        row["done"] = isdone(t)
        row["done_label"] = isdone(t) ? done_label(app, t) : ""
        row["chats"] = [Dict{String,Any}("id" => c, "title" => title)
                        for c in t.chats for title in (chat_title(server, c),) if title !== nothing]
    end
    return row
end

done_label(app::TodoApp, t::Todo) =
    join(filter(!isempty, ["by " * done_by(app, t; you = "you"), relative_time_label(datetime2unix(t.done_at)), t.note]), " · ")

path_label(l::TodoList, t::Todo) = join((a.text for a in reverse(ancestors(l, t.id))), " › ")

function suggestion_data(l::TodoList, s::Suggestion)
    other() = (n = todo_number(s.value); n == 0 ? "the top" : haskey(l, n) ? "#$n $(l[n].text)" : "#$n")
    label = s.action == "priority" ? "Priority: $(s.value)" :
            s.action == "merge"    ? "Merge into " * other() :
            s.action == "move"     ? "Move to " * other() :
            s.action == "text"     ? "Reword: $(s.value)" :
            s.action == "done"     ? "Looks done" : "No longer needed"
    return Dict{String,Any}("action" => s.action, "label" => label, "reason" => s.reason)
end

# The archive's items that hold `query`, the latest first; at most `limit`.
function archive_rows(app::TodoApp, query::AbstractString; limit::Int = 200)
    l, q = app.list[], lowercase(strip(query))
    found = [t for t in l.todos if isarchived(t) && !isentry(t) &&
             (isempty(q) || any(x -> occursin(q, lowercase(x)), (t.text, t.details, t.note, path_label(l, t))))]
    sort!(found; by = t -> t.archived_at, rev = true)
    return [Dict{String,Any}("id" => t.id, "text" => t.text, "path" => path_label(l, t), "done" => isdone(t),
                             "label" => isdone(t) ? done_label(app, t) :
                                 join(filter(!isempty, ["not done", relative_time_label(datetime2unix(t.archived_at)), t.note]), " · "))
            for t in first(found, limit)]
end

# ── what the page sends ─────────────────────────────────────────────────────

# The actions, checked before one becomes a `Val`.
const TODO_ACTIONS = ("add", "check", "edit", "move", "drop", "restore", "delete", "keep", "fold",
                      "decide", "accept_all", "open", "start", "triage")

# A click in the panel. A stale one (an item another tab just removed) is not
# an error worth more than a line in the log.
function act!(panel::TodoPanel, action::AbstractString, id::Real, value)
    action in TODO_ACTIONS || return @info "to-do action not understood" action
    try
        act!(panel, Val(Symbol(action)), Int(id), value)
    catch e
        e isa AppError || rethrow()
        @info "to-do action skipped" action id reason = e.msg
    end
    return nothing
end

act!(p::TodoPanel, ::Val{:add}, parent::Int, text)   = update!(l -> add!(l, text; parent), p.app)
act!(p::TodoPanel, ::Val{:check}, id::Int, done)     = update!(l -> check!(l, id, done), p.app)
act!(p::TodoPanel, ::Val{:edit}, id::Int, fields)    =
    update!(l -> edit!(l, id; (Symbol(k) => fields[k] for k in ("text", "details", "priority") if haskey(fields, k))...), p.app)
act!(p::TodoPanel, ::Val{:move}, id::Int, to)        =
    update!(l -> move!(l, id, Int(to["parent"]); beside = Int(to["beside"]), after = to["after"]), p.app)
act!(p::TodoPanel, ::Val{:drop}, id::Int, _)         = update!(l -> archive!(l, id), p.app)
act!(p::TodoPanel, ::Val{:restore}, id::Int, _)      = update!(l -> restore!(l, id), p.app)
act!(p::TodoPanel, ::Val{:delete}, id::Int, _)       = update!(l -> delete!(l, id), p.app)
act!(p::TodoPanel, ::Val{:keep}, id::Int, _)         = update!(l -> keep!(l, id, is_gone(p.app)), p.app)
act!(p::TodoPanel, ::Val{:fold}, id::Int, folded)    = update!(l -> l[id] = change(l[id]; folded), p.app)
act!(p::TodoPanel, ::Val{:decide}, id::Int, (action, accept)) = update!(l -> decide!(l, id, action, accept), p.app)
act!(p::TodoPanel, ::Val{:open}, ::Int, chat_id)     = p.open_chat(chat_id)

# One that no longer fits what the ones before it changed is left for the user.
function act!(p::TodoPanel, ::Val{:accept_all}, ::Int, _)
    update!(p.app) do l
        for s in copy(l.suggestions)
            try
                after = copy(l)
                decide!(after, s.todo, s.action, true)
                l.todos, l.suggestions = after.todos, after.suggestions
            catch e
                e isa AppError || rethrow()
                @info "suggestion skipped" todo = s.todo action = s.action reason = e.msg
            end
        end
    end
end

# Asking is the user's own message to the app chat's agent: it shows in the
# transcript as theirs, and the agent does the rest with its tools.
function act!(p::TodoPanel, ::Val{:start}, id::Int, _)
    l = p.app.list[]
    t = item(l, id)
    project = findfirst(a -> entry_project(a) !== nothing, ancestors(l, id))
    where_ = project === nothing ? "Find the project it belongs to (`todo_projects`)" :
        "It belongs to the project in $(entry_project(ancestors(l, id)[project]).path) (`todo_projects` names its worker)"
    p.ask("Start a chat for to-do #$(t.id): \"$(t.text)\". $where_, then start the chat there (`todo_start_chat`)." *
          (isempty(t.details) ? "" : "\n\nIts details:\n$(t.details)"))
end

# Spelled out, not only in the briefing: a chat from before the app had
# suggestions still runs on the old one.
act!(p::TodoPanel, ::Val{:triage}, ::Int, _) =
    p.ask("Triage my to-do list. Read all of it (`todo_list` with `all`), then propose changes with " *
          "`todo_suggest`: a priority for items without one, duplicates to merge, items that look done or are " *
          "no longer needed, and vague texts. Only propose, I decide under Triage.")

# ── its look ────────────────────────────────────────────────────────────────

const TodoStyles = Styles(
    CSS(".bt-todo-split", "flex" => "1 1 0", "min-height" => "0", "display" => "flex"),
    CSS(".bt-todo-chat-side",
        "flex" => "1 1 0", "min-height" => "0", "min-width" => "0",
        "display" => "flex", "flex-direction" => "column", "background" => "var(--bw-bg)"),
    CSS(".bt-todo-wrap", "flex" => "1 1 0", "min-height" => "0", "display" => "flex",
        "background" => "var(--bw-bg-panel)", "container-type" => "inline-size"),
    CSS(".bt-todo", "flex" => "1 1 0", "min-width" => "0", "display" => "flex", "flex-direction" => "column",
        "font-size" => "var(--bw-font-size)", "color" => "var(--bw-text)"),

    # ── the bar: which view, the filter ──────────────────────────────────────
    CSS(".bt-todo-bar",
        "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-2)",
        "padding" => "var(--bw-space-3) calc(var(--bw-space-4) + var(--bt-corner, 0px)) var(--bw-space-2) var(--bw-space-4)"),
    CSS(".bt-todo-tabs", "display" => "flex", "gap" => "2px", "padding" => "2px",
        "background" => "var(--bw-bg-hover)", "border-radius" => "var(--bw-radius)"),
    CSS(".bt-todo-tab",
        "appearance" => "none", "border" => "0", "background" => "transparent", "font" => "inherit",
        "font-size" => "var(--bw-font-size-ui)", "color" => "var(--bw-text-muted)", "cursor" => "pointer",
        "padding" => "4px 12px", "border-radius" => "var(--bw-radius-sm)", "white-space" => "nowrap"),
    CSS(".bt-todo-tab[aria-pressed='true']",
        "background" => "var(--bw-bg-panel)", "color" => "var(--bw-text)", "font-weight" => "600",
        "box-shadow" => "var(--bw-shadow-sm)"),
    CSS(".bt-todo-count", "margin-left" => "6px", "font-size" => "var(--bw-font-size-xs)",
        "font-weight" => "500", "color" => "var(--bw-text-muted)", "font-variant-numeric" => "tabular-nums"),
    CSS(".bt-todo-count-due", "color" => "var(--bw-accent-fg)", "background" => "var(--bw-accent)",
        "border-radius" => "999px", "padding" => "1px 6px"),
    CSS(".bt-todo-input",
        "box-sizing" => "border-box", "min-width" => "0", "font" => "inherit",
        "padding" => "6px 10px", "color" => "var(--bw-text)", "background" => "var(--bw-bg)",
        "border" => "1px solid var(--bw-border)", "border-radius" => "var(--bw-radius-sm)"),
    CSS(".bt-todo-input:focus", "outline" => "none", "border-color" => "var(--bw-accent)",
        "box-shadow" => "0 0 0 3px var(--bw-accent-bg)"),
    CSS(".bt-todo-filter", "flex" => "1 1 120px", "max-width" => "260px", "margin-left" => "auto",
        "padding" => "4px 10px", "font-size" => "var(--bw-font-size-ui)"),
    # Too narrow for one line: the filter gets its own.
    CSS("@container (max-width: 470px)",
        CSS(".bt-todo-bar", "padding-right" => "var(--bw-space-4)"),
        CSS(".bt-todo-filter", "flex-basis" => "100%", "max-width" => "none")),
    CSS(".bt-todo-toggle", "display" => "inline-flex", "align-items" => "center", "gap" => "5px",
        "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)", "cursor" => "pointer",
        "user-select" => "none", "white-space" => "nowrap"),

    # ── adding ───────────────────────────────────────────────────────────────
    CSS(".bt-todo-add", "display" => "flex", "gap" => "var(--bw-space-2)", "margin" => "0",
        "padding" => "0 var(--bw-space-4) var(--bw-space-2)"),
    CSS(".bt-todo-add .bt-todo-input", "flex" => "1 1 auto"),
    CSS(".bt-todo-list .bt-todo-add", "padding" => "2px 0 2px calc(var(--depth) * 22px + 44px)"),

    CSS(".bt-todo-list", "flex" => "1 1 0", "min-height" => "0", "overflow-y" => "auto",
        "padding" => "0 var(--bw-space-3) var(--bw-space-4)"),
    CSS(".bt-todo-empty", "padding" => "40px var(--bw-space-4)", "text-align" => "center",
        "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)"),

    # ── a row ────────────────────────────────────────────────────────────────
    CSS(".bt-todo-row",
        "position" => "relative", "display" => "flex", "align-items" => "flex-start", "gap" => "6px",
        "padding" => "5px 6px 5px calc(var(--depth) * 22px + 4px)",
        "border-radius" => "var(--bw-radius-sm)"),
    CSS(".bt-todo-row:hover", "background" => "var(--bw-bg-hover)"),
    CSS(".bt-todo-fold",
        "appearance" => "none", "border" => "0", "background" => "transparent", "padding" => "0",
        "width" => "18px", "height" => "21px", "flex" => "0 0 auto", "cursor" => "pointer",
        "display" => "grid", "place-items" => "center", "color" => "var(--bw-text-faint)",
        "transition" => "transform 120ms ease"),
    CSS(".bt-todo-fold:hover", "color" => "var(--bw-text)"),
    CSS(".bt-todo-fold[aria-expanded='false']", "transform" => "rotate(-90deg)"),
    CSS(".bt-todo-fold[hidden]", "display" => "grid", "visibility" => "hidden"),
    # The checkbox, ringed in the color of its priority; dashed while nobody decided.
    CSS(".bt-todo-check",
        "appearance" => "none", "margin" => "2px 2px 0 0", "flex" => "0 0 auto", "width" => "17px", "height" => "17px",
        "box-sizing" => "border-box", "border-radius" => "50%", "cursor" => "pointer",
        "border" => "1.5px dashed var(--bw-text-faint)", "background" => "center / 11px no-repeat",
        "transition" => "background-color 120ms ease"),
    CSS(".bt-todo-check[data-priority='high']", "border" => "2px solid var(--bw-error)",
        "background-color" => "color-mix(in srgb, var(--bw-error) 10%, transparent)"),
    CSS(".bt-todo-check[data-priority='normal']", "border" => "2px solid var(--bw-accent)",
        "background-color" => "var(--bw-accent-bg)"),
    CSS(".bt-todo-check[data-priority='low']", "border" => "2px solid var(--bw-text-faint)"),
    CSS(".bt-todo-check:hover", "background-color" => "var(--bw-border-strong)"),
    CSS(".bt-todo-check:checked", "border" => "0", "background-color" => "var(--bw-success)",
        "background-image" => "url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 12' fill='none' stroke='white' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M2 6.5 5 9.2 10 3.2'/%3E%3C/svg%3E\")"),
    CSS(".bt-todo-check:focus-visible, .bt-todo-fold:focus-visible, .bt-todo-body:focus-visible",
        "outline" => "2px solid var(--bw-accent)", "outline-offset" => "2px"),
    CSS(".bt-todo-body", "flex" => "1 1 auto", "min-width" => "0", "border-radius" => "3px"),
    CSS(".bt-todo-item .bt-todo-body", "cursor" => "text"),
    CSS(".bt-todo-text", "overflow-wrap" => "anywhere"),
    CSS(".bt-todo-id", "margin-left" => "6px", "color" => "var(--bw-text-faint)",
        "font-size" => "var(--bw-font-size-xs)", "font-variant-numeric" => "tabular-nums"),
    CSS(".bt-todo-details", "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)",
        "white-space" => "pre-wrap", "overflow-wrap" => "anywhere", "display" => "-webkit-box",
        "-webkit-line-clamp" => "2", "-webkit-box-orient" => "vertical", "overflow" => "hidden"),
    CSS(".bt-todo-item-done .bt-todo-text", "text-decoration" => "line-through", "color" => "var(--bw-text-muted)"),
    CSS(".bt-todo-meta", "display" => "flex", "flex-wrap" => "wrap", "align-items" => "center", "gap" => "6px",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-todo-meta:not(:empty)", "margin-top" => "2px"),
    CSS(".bt-todo-parts", "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-xs)",
        "font-variant-numeric" => "tabular-nums", "white-space" => "nowrap", "line-height" => "21px"),
    # A chat started for the item: a link to it.
    CSS(".bt-todo-chat",
        "appearance" => "none", "border" => "1px solid var(--bw-border)", "border-radius" => "999px",
        "background" => "var(--bw-bg-subtle)", "color" => "var(--bw-text)", "font" => "inherit", "cursor" => "pointer",
        "padding" => "0 8px", "max-width" => "240px", "overflow" => "hidden", "text-overflow" => "ellipsis",
        "white-space" => "nowrap"),
    CSS(".bt-todo-chat:hover", "border-color" => "var(--bw-accent)"),
    # What a row offers, on hover. They float over its end, so that a row is as
    # wide with them as without. A touch screen has them in the editor.
    CSS(".bt-todo-actions",
        "position" => "absolute", "right" => "4px", "top" => "2px", "display" => "flex", "gap" => "2px",
        "background" => "var(--bw-bg-panel)", "border-radius" => "var(--bw-radius-sm)",
        "box-shadow" => "0 0 0 1px var(--bw-border)", "opacity" => "0", "pointer-events" => "none"),
    CSS(".bt-todo-row:hover .bt-todo-actions, .bt-todo-row:focus-within .bt-todo-actions",
        "opacity" => "1", "pointer-events" => "auto"),
    CSS("@media (hover: none)", CSS(".bt-todo-item .bt-todo-actions", "display" => "none")),
    CSS(".bt-todo-grip", "cursor" => "grab", "touch-action" => "none"),

    # ── a project's and a chat's entry ───────────────────────────────────────
    CSS(".bt-todo-entry", "align-items" => "center"),
    CSS(".bt-todo-entry .bt-todo-body", "display" => "flex", "align-items" => "baseline", "gap" => "8px"),
    CSS(".bt-todo-entry .bt-todo-text", "overflow" => "hidden", "text-overflow" => "ellipsis",
        "white-space" => "nowrap", "min-width" => "0"),
    CSS(".bt-todo-project", "margin-top" => "10px", "border-bottom" => "1px solid var(--bw-border)",
        "border-radius" => "0"),
    CSS(".bt-todo-project .bt-todo-text", "font-weight" => "600"),
    CSS(".bt-todo-chatentry .bt-todo-text", "font-weight" => "500", "color" => "var(--bw-text-muted)"),
    CSS(".bt-todo-icon", "flex" => "0 0 auto", "display" => "grid", "place-items" => "center",
        "color" => "var(--bw-text-muted)"),
    CSS(".bt-todo-sub", "color" => "var(--bw-text-faint)", "font-size" => "var(--bw-font-size-xs)",
        "white-space" => "nowrap"),

    # ── the editor, in place of the row ──────────────────────────────────────
    CSS(".bt-todo-editor",
        "margin" => "4px 0 8px calc(var(--depth) * 22px + 22px)", "padding" => "var(--bw-space-3)",
        "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-2)",
        "background" => "var(--bw-bg-panel)", "border" => "1px solid var(--bw-border-strong)",
        "border-radius" => "var(--bw-radius)", "box-shadow" => "var(--bw-shadow-md)"),
    CSS(".bt-todo-editor textarea", "width" => "100%", "resize" => "none", "field-sizing" => "content", "line-height" => "1.45"),
    CSS(".bt-todo-edit-text", "font-weight" => "500"),
    CSS(".bt-todo-edit-details", "font-size" => "var(--bw-font-size-ui)", "min-height" => "58px", "max-height" => "40vh"),
    CSS(".bt-todo-editor-row", "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-2)"),
    CSS(".bt-todo-spacer", "flex" => "1 1 auto"),
    CSS(".bt-todo-priority", "display" => "inline-flex", "gap" => "2px", "padding" => "2px",
        "background" => "var(--bw-bg-hover)", "border-radius" => "var(--bw-radius)"),
    CSS(".bt-todo-dot", "display" => "inline-block", "width" => "8px", "height" => "8px", "border-radius" => "50%",
        "margin-right" => "6px", "background" => "var(--bw-text-faint)"),
    CSS(".bt-todo-dot[data-priority='high']", "background" => "var(--bw-error)"),
    CSS(".bt-todo-dot[data-priority='normal']", "background" => "var(--bw-accent)"),

    # ── dragging: a line where it goes, a frame around what it goes below ────
    CSS(".bt-todo-dragged", "opacity" => "0.4"),
    CSS(".bt-todo-drop-before", "box-shadow" => "inset 0 2px 0 var(--bw-accent)", "border-radius" => "0"),
    CSS(".bt-todo-drop-after", "box-shadow" => "inset 0 -2px 0 var(--bw-accent)", "border-radius" => "0"),
    CSS(".bt-todo-drop-inside", "box-shadow" => "inset 0 0 0 2px var(--bw-accent)", "background" => "var(--bw-accent-bg)"),

    # ── triage and the archive ───────────────────────────────────────────────
    CSS(".bt-todo-head", "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-2)",
        "padding" => "0 var(--bw-space-4) var(--bw-space-3)", "color" => "var(--bw-text-muted)",
        "font-size" => "var(--bw-font-size-ui)"),
    CSS(".bt-todo-head > span", "flex" => "1 1 200px"),
    CSS(".bt-todo-card",
        "margin" => "0 var(--bw-space-1) var(--bw-space-2)", "padding" => "10px 12px",
        "border" => "1px solid var(--bw-border)", "border-radius" => "var(--bw-radius)",
        "display" => "flex", "flex-direction" => "column", "gap" => "6px"),
    CSS(".bt-todo-crumb", "color" => "var(--bw-text-faint)", "font-size" => "var(--bw-font-size-xs)"),
    CSS(".bt-todo-reason",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)", "background" => "var(--bw-bg-hover)",
        "border-radius" => "999px", "padding" => "1px 8px"),
    CSS(".bt-todo-suggestion",
        "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-2)",
        "padding" => "6px 8px", "background" => "var(--bw-accent-bg)", "border-radius" => "var(--bw-radius-sm)",
        "font-size" => "var(--bw-font-size-ui)"),
    CSS(".bt-todo-suggestion > div", "flex" => "1 1 200px", "min-width" => "0", "overflow-wrap" => "anywhere"),
    CSS(".bt-todo-suggestion .bt-todo-why", "color" => "var(--bw-text-muted)"),
)
