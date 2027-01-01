# Widgets: what a person has put on their dashboard, in their sidebar and next to
# their chats. This file is the data: a widget, a person's board of them, and the
# arithmetic of a card's layout. `widgets.jl` keeps the boards and shows them,
# `pinned_apps.jl` runs the apps behind the ones made from a Julia file.

# ── what a widget shows ─────────────────────────────────────────────────────

"What a widget shows. A new kind has a `source_dict`, a `widget_source(Val(kind), d)` and a `widget_body`."
abstract type WidgetSource end

"The chats used last (overview.jl)."
struct RecentChats <: WidgetSource end

"The server's apps, a tile each (apps.jl)."
struct AppTiles <: WidgetSource end

"A widget an app offers (`app_widgets`)."
struct AppPart <: WidgetSource
    app::String
    name::String
end

"Something that runs on a worker, in a Julia process of the server's (pinned_apps.jl)."
abstract type OnWorker <: WidgetSource end

"The app a Julia file makes."
struct AppFile <: OnWorker
    worker_id::String
    path::String
    env_path::String
end

"A folder, in a file explorer (folders.jl)."
struct WorkerFolder <: OnWorker
    worker_id::String
    path::String
end

source_dict(::RecentChats) = Dict{String,Any}("kind" => "chats")
source_dict(::AppTiles) = Dict{String,Any}("kind" => "apps")
source_dict(s::AppPart) = Dict{String,Any}("kind" => "app", "app" => s.app, "name" => s.name)
source_dict(s::AppFile) = Dict{String,Any}("kind" => "file", "worker_id" => s.worker_id,
                                           "path" => s.path, "env_path" => s.env_path)

source_dict(s::WorkerFolder) = Dict{String,Any}("kind" => "folder", "worker_id" => s.worker_id, "path" => s.path)

widget_source(d::AbstractDict) = widget_source(Val(Symbol(d["kind"])), d)
widget_source(::Val{:chats}, ::AbstractDict) = RecentChats()
widget_source(::Val{:apps}, ::AbstractDict) = AppTiles()
widget_source(::Val{:app}, d::AbstractDict) = AppPart(d["app"], d["name"])
widget_source(::Val{:file}, d::AbstractDict) = AppFile(d["worker_id"], d["path"], d["env_path"])
widget_source(::Val{:folder}, d::AbstractDict) = WorkerFolder(d["worker_id"], d["path"])

# ── where it is ─────────────────────────────────────────────────────────────

"Where a widget is pinned."
abstract type WidgetPlace end

"In the dashboard's widget card."
struct OnDashboard <: WidgetPlace end

"An entry of its own in the sidebar, which opens it full size."
struct InSidebar <: WidgetPlace end

"Next to one chat, there whenever the chat is open."
struct BesideChat <: WidgetPlace
    chat::String
end

# A place as its name; next to a chat, with the chat.
place_name(::OnDashboard) = "dashboard"
place_name(::InSidebar) = "sidebar"
place_name(p::BesideChat) = "chat:" * p.chat

function widget_place(name::AbstractString)
    name == "dashboard" && return OnDashboard()
    name == "sidebar" && return InSidebar()
    startswith(name, "chat:") && return BesideChat(name[6:end])
    throw(ArgumentError("no such place for a widget: $name"))
end

# ── a widget, and a person's board ──────────────────────────────────────────

"A pinned widget. An empty `title` stands for what its source is called."
struct Widget
    id::String
    source::WidgetSource
    title::String
    place::WidgetPlace
end

Base.Dict(w::Widget) = Dict{String,Any}("id" => w.id, "source" => source_dict(w.source),
                                        "title" => w.title, "place" => place_name(w.place))
Widget(d::AbstractDict) = Widget(d["id"], widget_source(d["source"]), d["title"], widget_place(d["place"]))

"""
    WidgetBoard

One person's widgets, and how each card of them is arranged (BonitoWidgets
`Workspace` layouts, by the place's name). A board is never changed, only
replaced, so a page can compare the old one with the new one.
"""
struct WidgetBoard
    widgets::Vector{Widget}
    layouts::Dict{String,Dict{String,Any}}
end

"The board of someone who has not changed theirs: the recent chats next to the apps."
default_board() = WidgetBoard(
    [Widget("chats", RecentChats(), "", OnDashboard()), Widget("apps", AppTiles(), "", OnDashboard())],
    Dict("dashboard" => BonitoWidgets.workspacelayout(BonitoWidgets.hsplit(
        BonitoWidgets.tabgroup("chats"), BonitoWidgets.tabgroup("apps"); fractions = [0.66, 0.34]))))

Base.Dict(b::WidgetBoard) = Dict{String,Any}("widgets" => map(Dict, b.widgets), "layouts" => b.layouts)
WidgetBoard(d::AbstractDict) = WidgetBoard([Widget(w) for w in d["widgets"]],
    Dict{String,Dict{String,Any}}(k => plain_layout(l) for (k, l) in d["layouts"]))

# A layout as `Workspace` takes it: plain `Dict`s and `Vector`s all the way down,
# whatever a browser or a JSON parser made of them.
plain_layout(x) = x
plain_layout(x::AbstractString) = String(x)
plain_layout(x::AbstractVector) = Any[plain_layout(v) for v in x]
plain_layout(x::AbstractDict) = Dict{String,Any}(String(k) => plain_layout(v) for (k, v) in x)

widget(b::WidgetBoard, id::AbstractString) =
    (i = findfirst(w -> w.id == id, b.widgets); i === nothing ? nothing : b.widgets[i])
widgets_at(b::WidgetBoard, place::WidgetPlace) = filter(w -> w.place == place, b.widgets)

with_widgets(b::WidgetBoard, widgets::Vector{Widget}) = WidgetBoard(widgets, b.layouts)

"`b` with `w` on it: in place of the widget with its id, or last."
function put_widget(b::WidgetBoard, w::Widget)
    i = findfirst(x -> x.id == w.id, b.widgets)
    i === nothing && return with_widgets(b, [b.widgets; w])
    widgets = copy(b.widgets)
    widgets[i] = w
    return with_widgets(b, widgets)
end

without_widget(b::WidgetBoard, id::AbstractString) = with_widgets(b, filter(w -> w.id != id, b.widgets))

# Without a chat, and what was pinned next to it.
function without_chat(b::WidgetBoard, chat::AbstractString)
    place = BesideChat(chat)
    layouts = filter(kv -> first(kv) != place_name(place), b.layouts)
    return WidgetBoard(filter(w -> w.place != place, b.widgets), layouts)
end

with_layout(b::WidgetBoard, place::WidgetPlace, layout::AbstractDict) =
    WidgetBoard(b.widgets, merge(b.layouts, Dict(place_name(place) => plain_layout(layout))))

# ── a card's layout ─────────────────────────────────────────────────────────

is_tabs(node) = node["type"] == "tabs"
node_panels(node) = is_tabs(node) ? String.(node["panels"]) : reduce(vcat, map(node_panels, node["children"]))

"""
    fit_layout(layout, ids) -> Dict

`layout` showing exactly the panels `ids`: without the ones that are gone, and
with each new one in a place of its own (`tile`). `layout` is `nothing` for a
card nobody arranged yet.
"""
function fit_layout(layout::Union{AbstractDict,Nothing}, ids::AbstractVector{<:AbstractString})
    root, floating = layout === nothing ? (nothing, Any[]) : (layout["root"], layout["floating"])
    floating = Any[f for f in floating if f["panel"] in ids]
    if root !== nothing
        for id in setdiff(node_panels(root), ids)
            root === nothing && break
            root = BonitoWidgets.node_drop_panel(root, id)
        end
    end
    docked = root === nothing ? String[] : node_panels(root)
    for id in ids
        (id in docked || any(f -> f["panel"] == id, floating)) && continue
        root = tile(root, id)
    end
    root === nothing && (root = Dict{String,Any}("type" => "tabs", "panels" => String[], "active" => ""))
    return Dict{String,Any}("root" => root, "floating" => floating)
end

"""
    tile(root, id; width = 16, height = 9, least = 0.3) -> node

The layout `root` with panel `id` added: next to the panels with the most room,
in half of it, along the longer side. Where nobody has `least` of the card
left to share, it becomes a tab there. `width` and `height` are the card's shape.
"""
tile(::Nothing, id::AbstractString; kwargs...) = BonitoWidgets.tabgroup(id)
function tile(root::AbstractDict, id::AbstractString; width::Real = 16, height::Real = 9, least::Real = 0.3)
    isempty(node_panels(root)) && return BonitoWidgets.tabgroup(id)
    leaf, w, h = roomiest(root, width, height)
    added = w * h < least * width * height ?
        BonitoWidgets.tabgroup(String.(leaf["panels"])..., id; active = id) :
        w >= h ? BonitoWidgets.hsplit(leaf, BonitoWidgets.tabgroup(id)) :
                 BonitoWidgets.vsplit(leaf, BonitoWidgets.tabgroup(id))
    return replace_node(root, leaf, added)
end

# The group of tabs with the most area, and its size.
function roomiest(node, w::Real, h::Real)
    is_tabs(node) && return (node, w, h)
    row = node["type"] == "row"
    groups = [roomiest(c, row ? w * f : w, row ? h : h * f) for (c, f) in zip(node["children"], node["fractions"])]
    return argmax(g -> g[2] * g[3], groups)
end

function replace_node(node, old, new)
    node === old && return new
    is_tabs(node) && return node
    return merge(node, Dict{String,Any}("children" => Any[replace_node(c, old, new) for c in node["children"]]))
end

# ── every board, and the apps behind them ───────────────────────────────────

"What a pinned app is doing (pinned_apps.jl)."
abstract type AppRun end

"""
    PinnedApp

The app of a Julia file someone pinned, or a folder, one for all pages that show it. `run`
is what it is doing; the pages follow it. `viewers` counts them: an app is only
brought back while one is looking. `failures` counts the starts in a row that
did not last.
"""
mutable struct PinnedApp
    const source::OnWorker
    const run::Observable{AppRun}
    const lock::ReentrantLock
    starting::Bool
    viewers::Int
    failures::Int
    since::Float64          # when the last start was done
end

"""
    WidgetRegistry

Every person's board, by name, saved to widgets.json; the running apps behind
their widgets, by what they show; and the live connections those run over, bridge prefix
=> worker. `lock` guards all of it.
"""
struct WidgetRegistry
    lock::ReentrantLock
    boards::Observable{Dict{String,WidgetBoard}}
    apps::Dict{OnWorker,PinnedApp}
    bridges::Dict{String,String}
end
WidgetRegistry() = WidgetRegistry(ReentrantLock(), Observable(Dict{String,WidgetBoard}()),
                                  Dict{OnWorker,PinnedApp}(), Dict{String,String}())
