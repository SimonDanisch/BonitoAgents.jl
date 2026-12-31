"""
    BonitoTodo

The To-do app: one to-do list for the whole server, as a tree.

Any to-do can have to-dos of its own. The user's go anywhere. A chat's agent
writes below the chat's own entry, which sits below its project's, or below a
to-do the chat was started for, and nowhere else (`todo_add`, `todo_update`,
`todo_done`; `todo_list` reads everything). So the top level stays the user's,
and the whole tree is still one list.

What needs a decision collects under Triage: items without a priority, those of
deleted chats, those nothing happened with for a month, and what the app chat's
agent proposes (`todo_suggest`) when the user asks it to go through the list.
Finished items move to an archive after a week. Nothing is deleted by itself.

The app's chat shows the list next to its conversation. Its agent also starts
chats for items: it picks the folder an item belongs to from the ones the user's
chats run in (`todo_projects`) and opens a new chat there with a prompt for it
(`todo_start_chat`). Such a chat is told which item it works on, so it can check
it off when it is done.

The list is saved to `<state_dir>/apps/todo/todos.json` on every change.

Written the way an app package is, against BonitoAgents' public app interface
only: as a package of its own, `import ..BonitoAgents` becomes
`import BonitoAgents` and nothing else changes.
"""
module BonitoTodo

import ..BonitoAgents
using ..BonitoAgents: AgentApp, AppContext, AppTool, Param, AppChat, AppCall, AppError,
    ChatHeader, ChatNotice, ChatTranscript, ChatComposer, ChatToolbar, ProjectInfo,
    AppUIStyles, AppWidget, WidgetWindow, ask_app!, caller_user, chat_title, chat_folders, find_worker,
    start_chat!, show_chat!, send_message!, atomic_write_json, load_json_tolerant, relative_time_label
using Bonito
using Dates
import BonitoWidgets
import JSON

export TodoApp

include("list.jl")

# Shared by every tab and every chat's tool calls: the lock guards the list.
struct TodoApp <: AgentApp
    lock::ReentrantLock
    ctx::AppContext
    file::String
    # Replaced on every change, never changed in place: a render keeps the one it got.
    list::Observable{TodoList}
end

function TodoApp(ctx::AppContext)
    file = joinpath(ctx.dir, "todos.json")
    list = something(load_json_tolerant(file, "todos.json", TodoList), TodoList(; version = 2))
    # A hand-edited file may have added items without counting.
    list.next_id = max(list.next_id, maximum((t.id for t in list.todos); init = 0) + 1)
    app = TodoApp(ReentrantLock(), ctx, file, Observable(list))
    list.version == 1 && update!(l -> adopt_flat_items!(app, l), app)
    return app
end

BonitoAgents.app_id(::Type{TodoApp}) = "todo"
BonitoAgents.app_title(::TodoApp) = "To-do"
BonitoAgents.app_description(::TodoApp) =
    "One to-do list for you and every chat. Chats keep their to-dos below their own entry, " *
    "the To-do chat helps to triage them, and it starts a chat for an item in the right project."
# At runtime via pkgdir, NOT @__DIR__: that bakes the build machine's path into a
# relocated app bundle, and the server refuses to start with an icon that isn't a file.
BonitoAgents.app_icon(::TodoApp) =
    joinpath(pkgdir(@__MODULE__)::String, "src", "apps", "BonitoTodo", "todo.svg")

"""
    update!(f, app) -> f's value

Every change goes through here: `f` changes a copy of the list, which is then
tidied, saved and shown. When `f` throws, nothing has changed.
"""
function update!(f, app::TodoApp)
    result = @lock app.lock begin
        l = copy(app.list[])
        r = f(l)
        rename_entries!(app, l)
        tidy!(l)
        atomic_write_json(app.file, l)
        app.list.val = l
        r
    end
    notify(app.list)
    return result
end

is_gone(app::TodoApp) = chat_id -> chat_title(app.ctx.server, chat_id) === nothing

# An entry is called what its chat is called, and keeps the last name of a
# deleted chat.
function rename_entries!(app::TodoApp, l::TodoList)
    for t in l.todos
        isempty(entry_chat(t)) && continue
        title = chat_title(app.ctx.server, entry_chat(t))
        title === nothing || title == t.text || (l[t.id] = change(t; text = title))
    end
    return l
end

# The entry of a chat, below its project's, made on first use.
function chat_entry!(l::TodoList, chat::ProjectInfo)
    project = entry!(l, project_place(chat.worker_id, chat.worker_path), basename(chat.worker_path))
    return entry!(l, chat_place(chat.id), chat.title[]; parent = project.id)
end

# A list from before there were entries: what chats added goes below theirs. An
# item of a chat that is gone stays at the top, where Triage shows it.
function adopt_flat_items!(app::TodoApp, l::TodoList)
    chats = app.ctx.server.projects[]
    for t in copy(l.todos)
        chat = get(chats, t.added_by, nothing)
        chat === nothing || (l[t.id] = change(l[t.id]; parent = chat_entry!(l, chat).id))
    end
    l.version = 2
    return l
end

include("tools.jl")
include("pane.jl")

end # module BonitoTodo
