# The list as plain data: a tree of to-dos, and everything that changes it. No
# app, server or browser in here, so all of it can be tested on its own.
#
# The tree has two kinds of nodes. An ITEM is something to do. An ENTRY stands
# for a project folder or for a chat (`Todo.place`) and only holds items: the
# chats write below theirs, never at the top, and a project's entry holds its
# chats'. Entries show up while something open is below them, and are never
# checked off themselves.

# How urgent an item is; "" until someone decided.
const PRIORITIES = ("high", "normal", "low")

JSON.@kwarg struct Todo
    id::Int
    text::String
    created::DateTime
    # The to-do or entry it is below; 0 at the top.
    parent::Int = 0
    # Longer notes, plain text.
    details::String = ""
    priority::String = ""
    # "" for an item; an entry names what it stands for (`chat_place`, `project_place`).
    place::String = ""
    # Its last change by a person or an agent; `nothing` is `created`.
    changed::Union{DateTime,Nothing} = nothing
    # Who added it: "" for the user, else the chat whose agent did (its id).
    added_by::String = ""
    done_at::Union{DateTime,Nothing} = nothing
    # Who checked it off, the same way.
    done_by::String = ""
    # What was said when it was checked off, merged or dropped.
    note::String = ""
    # The chats started for it, oldest first (their ids).
    chats::Vector{String} = String[]
    archived_at::Union{DateTime,Nothing} = nothing
    # Its children are folded away in the pane.
    folded::Bool = false
end

"""
What the To-do chat's agent proposes for an item, until the user accepts or
dismisses it: `action` is one of `SUGGESTIONS`, `value` its argument.
"""
struct Suggestion
    todo::Int
    action::String
    value::String
    reason::String
end

const SUGGESTIONS = ("priority", "merge", "move", "text", "done", "drop")

# What todos.json holds. Ids are never reused: a chat that was told about #5
# must not check off a different #5 after the first was removed.
JSON.@kwarg mutable struct TodoList
    next_id::Int = 1
    todos::Vector{Todo} = Todo[]
    suggestions::Vector{Suggestion} = Suggestion[]
    # 1: a flat list, before there were entries (see `adopt_flat_items!`).
    version::Int = 1
end

Base.copy(l::TodoList) = TodoList(l.next_id, copy(l.todos), copy(l.suggestions), l.version)

isdone(t::Todo) = t.done_at !== nothing
isarchived(t::Todo) = t.archived_at !== nothing
isentry(t::Todo) = !isempty(t.place)
isopenitem(t::Todo) = !isentry(t) && !isdone(t) && !isarchived(t)
last_change(t::Todo) = something(t.changed, t.created)

# `t` with some fields replaced. A to-do is never changed in place: a render
# holds the list it was given.
change(t::Todo; kw...) = Todo((get(kw, f, getfield(t, f)) for f in fieldnames(Todo))...)

chat_place(chat_id::AbstractString) = "chat:" * chat_id
project_place(worker_id::AbstractString, path::AbstractString) = "project:" * worker_id * ":" * path
# The chat an entry stands for, "" for any other node.
entry_chat(t::Todo) = startswith(t.place, "chat:") ? t.place[6:end] : ""
# The worker and folder a project's entry stands for.
function entry_project(t::Todo)
    startswith(t.place, "project:") || return nothing
    _, worker_id, path = split(t.place, ':'; limit = 3)
    return (worker_id = String(worker_id), path = String(path))
end

# ── reading the tree ────────────────────────────────────────────────────────

function index_of(l::TodoList, id::Int)
    i = findfirst(t -> t.id == id, l.todos)
    i === nothing && throw(AppError("there is no to-do #$id"))
    return i
end
Base.getindex(l::TodoList, id::Int) = l.todos[index_of(l, id)]
Base.haskey(l::TodoList, id::Int) = any(t -> t.id == id, l.todos)

function Base.setindex!(l::TodoList, t::Todo, id::Int)
    l.todos[index_of(l, id)] = t
    return l
end

find_entry(l::TodoList, place::AbstractString) =
    (i = findfirst(t -> t.place == place, l.todos); i === nothing ? nothing : l.todos[i])

# An item, for a change that makes no sense on a project's or a chat's entry.
function item(l::TodoList, id::Int)
    t = l[id]
    isentry(t) && throw(AppError("#$id stands for \"$(t.text)\" and is not a to-do itself"))
    return t
end

function todo_text(text::AbstractString)
    t = strip(text)
    isempty(t) && throw(AppError("a to-do needs a text"))
    return String(t)
end

function check_priority(p::AbstractString)
    p = lowercase(strip(p))
    (isempty(p) || p in PRIORITIES) ||
        throw(AppError("a priority is one of " * join(PRIORITIES, ", ") * ", not \"$p\""))
    return String(p)
end

# Everything directly below `id`, archived or not, in the order of the list.
below(l::TodoList, id::Int) = [t for t in l.todos if t.parent == id]

# `id` and everything below it.
function subtree(l::TodoList, id::Int)
    out = [l[id]]
    i = 1
    while i <= length(out)
        append!(out, below(l, out[i].id))
        i += 1
    end
    return out
end

# What `id` is below, the nearest first.
function ancestors(l::TodoList, id::Int)
    out = Todo[]
    parent = l[id].parent
    while parent != 0
        t = l[parent]
        push!(out, t)
        parent = t.parent
    end
    return out
end

# Where something sorts among its siblings: items before entries, open ones
# before done ones, then by priority. An item nobody has triaged goes above the
# low ones, so it isn't lost. Equal ones keep the order of the list.
function sort_rank(t::Todo)
    urgency = isempty(t.priority) ? 3 : t.priority == "low" ? 4 : findfirst(==(t.priority), PRIORITIES)
    return (isentry(t), isdone(t), urgency)
end

"""
    outline(l; root = 0, done = true) -> Vector{Pair{Int,Todo}}

The list from top to bottom as `depth => to-do`, without the archive and
without entries that hold nothing. `root` limits it to what is at and below one
to-do, `done = false` to the open items.
"""
function outline(l::TodoList; root::Int = 0, done::Bool = true)
    children = Dict{Int,Vector{Todo}}()
    for t in l.todos
        isarchived(t) || push!(get!(Vector{Todo}, children, t.parent), t)
    end
    out = Pair{Int,Todo}[]
    function visit(t, depth)
        isdone(t) && !done && return
        push!(out, depth => t)
        before = length(out)
        for c in sort(get(children, t.id, Todo[]); by = sort_rank)
            visit(c, depth + 1)
        end
        isentry(t) && length(out) == before && pop!(out)
        return
    end
    if root == 0
        foreach(t -> visit(t, 0), sort(get(children, 0, Todo[]); by = sort_rank))
    else
        visit(l[root], 0)
    end
    return out
end

# ── changing it ─────────────────────────────────────────────────────────────

# An open to-do below a finished one means that one is not finished after all.
function reopen_above!(l::TodoList, id::Int)
    for a in ancestors(l, id)
        isdone(a) && (l[a.id] = change(a; done_at = nothing, done_by = "", note = ""))
    end
    return l
end

"Add an item below `parent` (0: at the top). `by` is the chat whose agent added it, \"\" for the user."
function add!(l::TodoList, text::AbstractString; parent::Int = 0, details::AbstractString = "",
              priority::AbstractString = "", by::AbstractString = "", place::AbstractString = "")
    parent == 0 || !isarchived(l[parent]) || throw(AppError("#$parent is in the archive"))
    t = Todo(; id = l.next_id, text = todo_text(text), created = now(UTC), parent,
             details = strip(details), priority = check_priority(priority), place, added_by = by)
    l.next_id += 1
    push!(l.todos, t)
    reopen_above!(l, t.id)
    return t
end

# The entry for `place`, made (or taken out of the archive) if needed.
function entry!(l::TodoList, place::AbstractString, text::AbstractString; parent::Int = 0)
    t = find_entry(l, place)
    t === nothing && return add!(l, text; parent, place)
    for a in vcat(t, ancestors(l, t.id))
        isarchived(a) && (l[a.id] = change(a; archived_at = nothing))
    end
    return l[t.id]
end

"Change an item's text, details or priority."
function edit!(l::TodoList, id::Int; text = nothing, details = nothing, priority = nothing)
    t = item(l, id)
    l[id] = change(t; text = text === nothing ? t.text : todo_text(text),
                   details = details === nothing ? t.details : String(strip(details)),
                   priority = priority === nothing ? t.priority : check_priority(priority),
                   changed = now(UTC))
    return l[id]
end

"""
Check an item off, with everything open below it, or open it again. `by` is the
chat that did it, "" for the user. Checking off a checked item keeps who did it
first.
"""
function check!(l::TodoList, id::Int, done::Bool; by::AbstractString = "", note::AbstractString = "")
    t = item(l, id)
    if done
        at = now(UTC)
        for x in subtree(l, id)
            isopenitem(x) || continue
            l[x.id] = change(x; done_at = at, changed = at, done_by = by, note = x.id == id ? strip(note) : "")
        end
    elseif isdone(t)
        l[id] = change(t; done_at = nothing, changed = now(UTC), done_by = "", note = "")
        reopen_above!(l, id)
    end
    return l[id]
end

"""
Move a to-do (with what is below it) below `parent`, 0 for the top. With
`beside`, one of its new siblings, it goes right before or `after` that one and
takes over its priority, since the priority decides the order.
"""
function move!(l::TodoList, id::Int, parent::Int; beside::Int = 0, after::Bool = true)
    t = l[id]
    any(x -> x.id == parent, subtree(l, id)) && throw(AppError("#$id can't go below itself"))
    parent == 0 || !isarchived(l[parent]) || throw(AppError("#$parent is in the archive"))
    priority = t.priority
    if beside != 0
        s = l[beside]
        s.parent == parent || throw(AppError("#$beside is not below #$parent"))
        isentry(t) || isentry(s) || isempty(s.priority) || (priority = s.priority)
    end
    deleteat!(l.todos, index_of(l, id))
    t = change(t; parent, priority, changed = now(UTC))
    beside == 0 ? push!(l.todos, t) : insert!(l.todos, index_of(l, beside) + after, t)
    isdone(t) || reopen_above!(l, id)
    return t
end

"Put a to-do and everything below it into the archive."
function archive!(l::TodoList, id::Int; note = nothing, at::DateTime = now(UTC))
    note === nothing || (l[id] = change(l[id]; note = String(strip(note))))
    for x in subtree(l, id)
        isarchived(x) || (l[x.id] = change(x; archived_at = at))
    end
    return l[id]
end

"""
Take an item out of the archive, open again, with what is below it. When the
to-do it was below is archived itself, it goes to that one's project or chat.
"""
function restore!(l::TodoList, id::Int)
    t = item(l, id)
    isarchived(t) || return t
    up = ancestors(l, id)
    i = findfirst(a -> isentry(a) || !isarchived(a), up)
    for x in subtree(l, id)
        l[x.id] = change(x; archived_at = nothing)
    end
    if i !== nothing
        for a in up[i:end]
            isarchived(a) && (l[a.id] = change(a; archived_at = nothing))
        end
    end
    l[id] = change(l[id]; parent = i === nothing ? 0 : up[i].id, changed = now(UTC),
                   done_at = nothing, done_by = "", note = "")
    reopen_above!(l, id)
    return l[id]
end

"Delete a to-do and everything below it for good."
function Base.delete!(l::TodoList, id::Int)
    ids = Set(t.id for t in subtree(l, id))
    filter!(t -> !(t.id in ids), l.todos)
    return l
end

"Make `id` part of `into`: what is below it moves over, and `into` keeps its words and chats."
function Base.merge!(l::TodoList, id::Int, into::Int)
    t, target = item(l, id), item(l, into)
    any(x -> x.id == into, subtree(l, id)) && throw(AppError("#$into is below #$id: merge that one into #$id instead"))
    isarchived(target) && throw(AppError("#$into is in the archive"))
    words = isempty(t.details) ? t.text : t.text * "\n" * t.details
    details = isempty(target.details) ? words : target.details * "\n\n" * words
    l[into] = change(target; details, chats = union(target.chats, t.chats), changed = now(UTC))
    foreach(c -> isarchived(c) || move!(l, c.id, into), below(l, id))
    return archive!(l, id; note = "Merged into #$into")
end

# ── suggestions ─────────────────────────────────────────────────────────────

"Propose a change to an item. A newer proposal of the same kind replaces the older one."
function suggest!(l::TodoList, s::Suggestion)
    s.action in SUGGESTIONS || throw(AppError("an action is one of " * join(SUGGESTIONS, ", ")))
    isopenitem(item(l, s.todo)) || throw(AppError("#$(s.todo) is not open"))
    # On a copy: a proposal that can't be carried out is the agent's to fix now,
    # not the user's to find out with a click.
    carry_out!(copy(l), s)
    filter!(x -> (x.todo, x.action) != (s.todo, s.action), l.suggestions)
    push!(l.suggestions, s)
    return s
end

carry_out!(l::TodoList, s::Suggestion) = carry_out!(l, Val(Symbol(s.action)), s)
function carry_out!(l::TodoList, ::Val{:priority}, s::Suggestion)
    isempty(strip(s.value)) && throw(AppError("which priority? One of " * join(PRIORITIES, ", ")))
    return edit!(l, s.todo; priority = s.value)
end
carry_out!(l::TodoList, ::Val{:merge}, s::Suggestion) = merge!(l, s.todo, todo_number(s.value))
carry_out!(l::TodoList, ::Val{:move}, s::Suggestion)  = move!(l, s.todo, todo_number(s.value))
carry_out!(l::TodoList, ::Val{:text}, s::Suggestion)  = edit!(l, s.todo; text = s.value)
carry_out!(l::TodoList, ::Val{:done}, s::Suggestion)  = check!(l, s.todo, true; note = s.reason)
carry_out!(l::TodoList, ::Val{:drop}, s::Suggestion)  = archive!(l, s.todo; note = s.reason)

function todo_number(value::AbstractString)
    n = tryparse(Int, lstrip(strip(value), '#'))
    n === nothing && throw(AppError("\"$value\" is not a to-do's number"))
    return n
end

"Accept (carry out) or dismiss the proposal of kind `action` for item `id`."
function decide!(l::TodoList, id::Int, action::AbstractString, accept::Bool)
    i = findfirst(s -> s.todo == id && s.action == action, l.suggestions)
    i === nothing && throw(AppError("that suggestion is gone"))
    s = popat!(l.suggestions, i)
    accept && carry_out!(l, s)
    return s
end

# ── keeping it tidy ─────────────────────────────────────────────────────────

"""
    tidy!(l; at = now(UTC), keep_done = Day(7))

After every change: finished items go to the archive once they have been done
for `keep_done`, with everything below them (finished before them, see
`reopen_above!`), and proposals for items that are no longer open are dropped.
"""
function tidy!(l::TodoList; at::DateTime = now(UTC), keep_done::Period = Day(7))
    for id in [t.id for t in l.todos if isdone(t) && at - t.done_at >= keep_done]
        isarchived(l[id]) || archive!(l, id; at)
    end
    filter!(s -> haskey(l, s.todo) && isopenitem(l[s.todo]), l.suggestions)
    return l
end

"""
    triage_reasons(l, t, gone; at = now(UTC), stale = Day(30)) -> Vector{String}

Why the user should look at item `t`: nobody gave it a priority (one above it
counts for what is below), the chat it belonged to was deleted (`gone(chat_id)`),
or nothing has happened with it for `stale`.
"""
function triage_reasons(l::TodoList, t::Todo, gone::Function; at::DateTime = now(UTC), stale::Period = Day(30))
    reasons = String[]
    isopenitem(t) || return reasons
    up = ancestors(l, t.id)
    head = isempty(up) || isentry(first(up))       # not a part of another item
    head || return reasons
    isempty(t.priority) && push!(reasons, "no priority")
    chat = isempty(up) ? "" : entry_chat(first(up))
    isempty(chat) || !gone(chat) || push!(reasons, "its chat was deleted")
    latest = maximum(last_change, subtree(l, t.id))
    at - latest >= stale && push!(reasons, "untouched for $(Dates.value(Day(floor(at - latest, Day)))) days")
    return reasons
end

"""
The user wants to keep item `id`: the clock for "untouched" starts again, and an
item of a deleted chat moves up to the chat's project.
"""
function keep!(l::TodoList, id::Int, gone::Function)
    t = item(l, id)
    parent = t.parent == 0 ? nothing : l[t.parent]
    if parent !== nothing && !isempty(entry_chat(parent)) && gone(entry_chat(parent))
        return move!(l, id, parent.parent)
    end
    l[id] = change(t; changed = now(UTC))
    return l[id]
end
