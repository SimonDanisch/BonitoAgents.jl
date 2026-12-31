# What agents see: the tools, and the briefing of the app's own chat.

const TODO_ID = Param(Int, "The to-do's number (`#3` is 3).")
const PRIORITY = "high, normal or low"

BonitoAgents.app_tools(::TodoApp) = [
    AppTool(:todo_list,
        "The user's BonitoAgents to-do list, a tree. Lists this chat's open to-dos with their " *
        "numbers; `all` the whole list, `todo_id` one item with everything below it.",
        (all = Param(Bool, "The whole list, every project and chat.", false),
         include_done = Param(Bool, "Also the checked-off ones.", false),
         todo_id = Param(Int, "Only this one and what is below it.", 0))),
    AppTool(:todo_add,
        "Add a to-do below this chat's entry in the user's to-do list, or below one of its items " *
        "(`parent`). For work worth remembering after this chat, not for the steps of what you are doing.",
        (text = Param(String, "What there is to do, one line."),
         parent = Param(Int, "The to-do it is a part of.", 0),
         priority = Param(String, "$PRIORITY. Leave it out when you can't tell.", ""),
         details = Param(String, "What one needs to know to do it, plain text.", ""))),
    AppTool(:todo_update,
        "Change a to-do of this chat: only the arguments you give change. `drop` moves one that " *
        "is no longer wanted to the archive.",
        (todo_id = TODO_ID,
         text = Param(String, "The new one-line text.", ""),
         priority = Param(String, PRIORITY * ".", ""),
         details = Param(String, "The new details, replacing the old ones.", ""),
         parent = Param(Int, "Move it below this to-do.", 0),
         drop = Param(Bool, "No longer wanted.", false))),
    AppTool(:todo_done,
        "Check off a to-do of this chat once its work is done. `note` says in a sentence what was done.",
        (todo_id = TODO_ID, note = Param(String, "What was done, one sentence.", ""))),
    AppTool(:todo_suggest,
        "Propose a change to the user, who accepts or dismisses it under Triage. `action` and `value`: " *
        "`priority` ($PRIORITY), `merge` (the number of the to-do that stays), `move` (the number of the " *
        "one it goes below), `text` (the new text), `done` or `drop` (no value).",
        (todo_id = TODO_ID,
         action = Param(String, "One of " * join(SUGGESTIONS, ", ") * "."),
         value = Param(String, "The action's argument.", ""),
         reason = Param(String, "Why, in a few words.")); scope = AppChat()),
    AppTool(:todo_projects,
        "The folders the user's chats run in, newest activity first: worker, path, and the " *
        "titles of the chats there. Use it to find the project a to-do belongs to.",
        (limit = Param(Int, "At most this many folders.", 40),); scope = AppChat()),
    AppTool(:todo_start_chat,
        "Start a new chat for a to-do, in a folder from `todo_projects`, and send it `prompt` as " *
        "its first message. The new chat is told which to-do it works on, so it can check it off.",
        (todo_id = TODO_ID,
         worker = Param(String, "The worker, as `todo_projects` names it."),
         path = Param(String, "The folder on that worker, as `todo_projects` lists it."),
         prompt = Param(String, "The new chat's first message: the task, with what its agent needs to know."),
         title = Param(String, "The chat's title (default: the to-do's text).", ""));
        scope = AppChat()),
]

BonitoAgents.app_briefing(::TodoApp) = """
# The To-do app

This chat is the BonitoAgents To-do app. Its pane shows the server-wide to-do
list, a tree, next to this conversation; the user edits it there. Other chats
only write below their own entry; here you can change every to-do, and
`todo_list` with `all` shows them all.

When the user asks you to triage: read the whole list, then propose changes with
`todo_suggest`, one call per change, and don't make them yourself. Worth
proposing: a priority for items without one, duplicates to merge, items that
look done or are no longer wanted, vague texts, items that belong below another.
The user decides under Triage. A change the user asks for directly you make
with `todo_update` and `todo_done`.

To start a chat for a to-do (the user's "Start chat" button asks you to):
1. find the folder it belongs to with `todo_projects`: the folders the user's
   chats run in, with their chats' titles. When none clearly fits, ask.
2. call `todo_start_chat` with the worker and path exactly as listed, and a
   prompt that gives the new chat's agent the task and what it needs to know.
Keep your answers short: the list shows the outcome.

Your working directory is an empty folder for this app. The projects are in
their own folders, on their workers.
"""

# ── which part of the tree a chat may write to ──────────────────────────────

is_app_chat(chat::ProjectInfo) = chat.app == BonitoAgents.app_id(TodoApp) && isempty(chat.app_key)

# What a chat may write below: its own entry, and the to-dos it was started for.
chat_roots(l::TodoList, chat::ProjectInfo) =
    [t.id for t in l.todos if !isarchived(t) && (t.place == chat_place(chat.id) || chat.id in t.chats)]

function check_writable(l::TodoList, chat::ProjectInfo, id::Int)
    haskey(l, id) || throw(AppError("there is no to-do #$id"))
    is_app_chat(chat) && return nothing
    roots = chat_roots(l, chat)
    (id in roots || any(a -> a.id in roots, ancestors(l, id))) && return nothing
    throw(AppError("#$id is not this chat's: a chat changes only the to-dos below its own entry. " *
                   "The user can change it in the To-do app, or ask the To-do app's chat to."))
end

# Where an item goes that names no parent: below the to-do the chat was started
# for, else below its entry. The app's own chat writes at the top.
function chat_parent!(l::TodoList, chat::ProjectInfo)
    is_app_chat(chat) && return 0
    i = findfirst(t -> isopenitem(t) && chat.id in t.chats, l.todos)
    return i === nothing ? chat_entry!(l, chat).id : l.todos[i].id
end

# ── as text ─────────────────────────────────────────────────────────────────

# Who checked `t` off: the user (`you` names them) or a chat, by its title.
done_by(app::TodoApp, t::Todo; you::AbstractString) =
    isempty(t.done_by) ? you : something(chat_title(app.ctx.server, t.done_by), "a deleted chat")

function todo_line(app::TodoApp, t::Todo)
    isentry(t) && return (isempty(entry_chat(t)) ? "Project " : "Chat ") * "\"$(t.text)\" (#$(t.id)):"
    line = "#$(t.id) [$(isdone(t) ? "x" : " ")] $(t.text)"
    isempty(t.priority) || (line *= " ($(t.priority))")
    isempty(t.chats) || (line *= " (chats: " * join(t.chats, ", ") * ")")
    if isdone(t)
        by = done_by(app, t; you = "the user")
        isempty(t.done_by) || (by = "chat \"$by\"")
        line *= " (done $(Dates.format(t.done_at, "yyyy-mm-dd")) by $by" * (isempty(t.note) ? ")" : ": $(t.note))")
    end
    return line
end

function outline_text(app::TodoApp, rows; details::Bool)
    lines = String[]
    for (depth, t) in rows
        pad = "  "^depth
        push!(lines, pad * todo_line(app, t))
        details && !isempty(t.details) &&
            append!(lines, (pad * "    " * l for l in split(t.details, '\n')))
    end
    return join(lines, "\n")
end

# ── the calls ───────────────────────────────────────────────────────────────

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_list}, call::AppCall)
    (; include_done, todo_id) = call.args
    l = app.list[]
    if todo_id != 0
        return outline_text(app, outline(l; root = todo_id); details = true)
    elseif call.args.all || is_app_chat(call.caller)
        rows = outline(l; done = include_done)
        return isempty(rows) ? "The to-do list is empty." : outline_text(app, rows; details = false)
    end
    rows = reduce(vcat, (outline(l; root, done = include_done) for root in chat_roots(l, call.caller)); init = Pair{Int,Todo}[])
    isempty(rows) && return "This chat has no $(include_done ? "" : "open ")to-dos. `all` lists the user's whole list."
    return outline_text(app, rows; details = true)
end

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_add}, call::AppCall)
    (; text, parent, priority, details) = call.args
    return update!(app) do l
        parent == 0 || check_writable(l, call.caller, parent)
        below = parent == 0 ? chat_parent!(l, call.caller) : parent
        t = add!(l, text; parent = below, priority, details, by = call.caller.id)
        below == 0 && return "Added to-do #$(t.id) at the top of the list."
        # The others there, so that a list that has grown stale is noticed here.
        others = ["#$(x.id)" for (_, x) in outline(l; root = below, done = false) if x.id != t.id && x.id != below]
        "Added to-do #$(t.id) below " * (isentry(l[below]) ? "\"$(l[below].text)\"" : "#$below") *
            (isempty(others) ? "." : ". Also open there: " * join(others, ", ") * ".")
    end
end

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_update}, call::AppCall)
    (; todo_id, text, priority, details, parent, drop) = call.args
    given(x) = isempty(x) ? nothing : x
    all(isempty, (text, priority, details)) && parent == 0 && !drop && throw(AppError("nothing to change was given"))
    return update!(app) do l
        check_writable(l, call.caller, todo_id)
        parent == 0 || check_writable(l, call.caller, parent)
        edit!(l, todo_id; text = given(text), priority = given(priority), details = given(details))
        parent == 0 || move!(l, todo_id, parent)
        drop && archive!(l, todo_id; note = "Dropped by \"$(call.caller.title[])\"")
        drop ? "Moved to-do #$todo_id to the archive." : "Changed: " * todo_line(app, l[todo_id])
    end
end

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_done}, call::AppCall)
    (; todo_id, note) = call.args
    return update!(app) do l
        check_writable(l, call.caller, todo_id)
        t = item(l, todo_id)
        isdone(t) && return "To-do #$todo_id was already checked off."
        # An agent says of each part that it is done; the user's click may take them all along.
        left = ["#$(x.id)" for x in subtree(l, todo_id) if x.id != todo_id && isopenitem(x)]
        isempty(left) || throw(AppError("#$todo_id still has open to-dos below it: " * join(left, ", ")))
        check!(l, todo_id, true; by = call.caller.id, note)
        "Checked off to-do #$todo_id."
    end
end

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_suggest}, call::AppCall)
    (; todo_id, action, value, reason) = call.args
    update!(l -> suggest!(l, Suggestion(todo_id, action, strip(value), strip(reason))), app)
    return "Proposed to the user: $action for #$todo_id."
end

function BonitoAgents.call_tool(::TodoApp, ::Val{:todo_projects}, call::AppCall)
    (; limit) = call.args
    folders = chat_folders(call.server, caller_user(call))
    isempty(folders) && return "The user has no chats yet, so no project folders are known."
    lines = map(first(folders, limit)) do f
        w = f.worker
        where_ = w === nothing ? "$(f.worker_id) (gone)" : "$(w.name) ($(isopen(w) ? "online" : "offline"))"
        when = f.last_active == 0 ? "" : " · last active $(relative_time_label(f.last_active))"
        titles = join(("\"$(p.title[])\"" for p in first(f.chats, 6)), ", ")
        "- worker: $where_ · path: $(f.path)$when\n  chats: $titles"
    end
    length(folders) > limit && push!(lines, "($(length(folders) - limit) more folders; raise `limit` to see them)")
    return join(lines, "\n")
end

function BonitoAgents.call_tool(app::TodoApp, ::Val{:todo_start_chat}, call::AppCall)
    (; todo_id, worker, path, prompt, title) = call.args
    t = item(app.list[], todo_id)
    # The chat is its owner's: on a worker they may use, and theirs to see.
    owner = caller_user(call)
    w = find_worker(call.server, owner, worker)
    w === nothing && throw(AppError("there is no worker named '$worker'"))
    chat = start_chat!(call.server, owner, w, path;
                       title = isempty(strip(title)) ? t.text : title,
                       prompt = prompt * "\n\n" * todo_footer(t))
    update!(l -> l[todo_id] = change(l[todo_id]; chats = vcat(l[todo_id].chats, chat.id)), app)
    return "Started chat \"$(chat.title[])\" ($(chat.id)) in $path on $(w.name) for to-do #$(t.id)."
end

todo_footer(t::Todo) = """
(This chat was started for to-do #$(t.id) on the BonitoAgents to-do list:
"$(t.text)". Parts of it that are worth tracking go below it with `todo_add`.
When the work is done, check it off with the `todo_done` tool, todo_id $(t.id).)"""
