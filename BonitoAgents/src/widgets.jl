# ── Widgets ──────────────────────────────────────────────────────────────────
# The dashboard's widget card, the widgets with an entry in the sidebar, and the
# ones next to a chat (the data is in widget_board.jl). Everyone has a board of
# their own; a change shows in all their windows. How a card is arranged is kept
# too, each window writing what it was last arranged to.

widgets_file(s::ServerState) = joinpath(s.state_dir, "widgets.json")

function load_widgets!(s::ServerState)
    boards = load_json_tolerant(widgets_file(s), "widgets.json") do path
        Dict{String,WidgetBoard}(name => WidgetBoard(b) for (name, b) in JSON.parsefile(path))
    end
    boards === nothing || (s.widgets.boards[] = boards)
    return nothing
end

"The board of the person `state` serves."
widget_board(state::ServerState) = widget_board(state, acting_owner(state))
widget_board(state::ServerState, owner::AbstractString) =
    @lock state.widgets.lock get(default_board, state.widgets.boards[], String(owner))

"""
    change_board!(change, state, owner; tell = true) -> WidgetBoard

Replace `owner`'s board by `change(board)`, save it, and tell their windows
(`tell = false` for what only the window that did it shows). An app file nobody
has pinned any more is released.
"""
function change_board!(change::Function, state::ServerState, owner::AbstractString; tell::Bool = true)
    reg = state.widgets
    old, new = @lock reg.lock let
        old = widget_board(state, owner)
        new = change(old)::WidgetBoard
        reg.boards[][String(owner)] = new
        atomic_write_json(widgets_file(state), Dict(k => Dict(b) for (k, b) in reg.boards[]))
        old, new
    end
    pinned = Set(w.source for b in values(reg.boards[]) for w in b.widgets)
    for w in old.widgets
        w.source isa OnWorker && !(w.source in pinned) && release_app!(state, w.source)
    end
    tell && safe_notify!(reg.boards)
    return new
end

"""
    add_widget!(state, source, place = OnDashboard(); title = "") -> Widget

Pin a widget that shows `source` for the person `state` serves.
"""
function add_widget!(state::ServerState, source::WidgetSource, place::WidgetPlace = OnDashboard();
                     title::AbstractString = "")
    w = Widget(string(uuid4())[1:8], source, String(strip(title)), place)
    change_board!(b -> put_widget(b, w), state, acting_owner(state))
    return w
end

# Change the widget `id`, if it is still there.
function change_widget!(change::Function, state::ServerState, id::AbstractString)
    change_board!(state, acting_owner(state)) do b
        w = widget(b, id)
        w === nothing ? b : put_widget(b, change(w))
    end
    return nothing
end

move_widget!(state::ServerState, id::AbstractString, place::WidgetPlace) =
    change_widget!(w -> Widget(w.id, w.source, w.title, place), state, id)
rename_widget!(state::ServerState, id::AbstractString, title::AbstractString) =
    change_widget!(w -> Widget(w.id, w.source, String(strip(title)), w.place), state, id)
remove_widget!(state::ServerState, id::AbstractString) =
    (change_board!(b -> without_widget(b, id), state, acting_owner(state)); nothing)

# A deleted chat takes along what was pinned next to it.
function forget_chat_widgets!(state::ServerState, chat::AbstractString)
    for (owner, b) in collect(state.widgets.boards[])
        isempty(widgets_at(b, BesideChat(chat))) || change_board!(b -> without_chat(b, chat), state, owner)
    end
    return nothing
end

"""
    pin_file!(state, worker_id, path, place; env_path = "", title = "") -> Widget

Pin what is at `path` on a worker: a folder, or the app a Julia file makes. That
runs in `env_path`, by default the nearest folder above the file with a
Project.toml.
"""
function pin_file!(state::ServerState, worker_id::AbstractString, path::AbstractString, place::WidgetPlace;
                   env_path::AbstractString = "", title::AbstractString = "")
    w = get(state.workers[], String(worker_id), nothing)
    (w === nothing || !visible(state, w)) && error("there is no such worker")
    isopen(w) || error("$(w.name) is offline")
    path = normalize_worker_path(path)
    found = stat_worker_path(state, w.worker_id, path)
    found.isdir && return add_widget!(state, WorkerFolder(w.worker_id, path), place; title)
    found.isfile || error("there is no $path on $(w.name)")
    share_kind(path) isa AppShare || error("$(basename(path)) is not a Julia file (.jl)")
    env = isempty(env_path) ? project_env_of(state, w.worker_id, path) : String(env_path)
    return add_widget!(state, AppFile(w.worker_id, path, env), place; title)
end

# ── what a widget is called, and what it shows ──────────────────────────────

viewing_user(window::WidgetWindow) = viewing_user(window.server)

show_chat!(window::WidgetWindow, pid::AbstractString) = (window.current_view[] = String(pid); nothing)

"""
    ask_app!(window, app, text)

Send `text` to the app's own chat as the user's message, and show that chat.
Throws [`AppError`](@ref) before the app is set up: it has no chat then.
"""
function ask_app!(window::WidgetWindow, app::AgentApp, text::AbstractString)
    server = window.server
    p = app_chat(server, app)
    p === nothing && throw(AppError("$(app_title(app)) is not set up yet. Open it from its tile first."))
    ensure_project_session!(server, p)
    send_message!(server.chat_models[p.id], text)
    show_chat!(window, p.id)
    return nothing
end

widget_title(state::ServerState, w::Widget) = isempty(w.title) ? source_title(state, w.source) : w.title

source_title(::ServerState, ::RecentChats) = "Recent chats"
source_title(::ServerState, ::AppTiles) = "Apps"
source_title(::ServerState, s::AppFile) = splitext(basename(s.path))[1]
source_title(::ServerState, s::WorkerFolder) = folder_title(s.path)
function source_title(state::ServerState, s::AppPart)
    offer = offered_widget(state, s)
    return offer === nothing ? s.name : offer.title
end

# The app's own record of the widget, or `nothing` for one it does not offer
# (any more), or not to this person.
function offered_widget(state::ServerState, s::AppPart)
    app = get(state.apps, s.app, nothing)
    (app === nothing || !may_use(state, app)) && return nothing
    i = findfirst(o -> String(o.name) == s.name, app_widgets(app))
    return i === nothing ? nothing : app_widgets(app)[i]
end

# The server's own view (no user, tests' standalone dashboards) is an admin's.
may_use(state::ServerState, app::AgentApp) = state.user === nothing || app_allowed(app, state.user)

# The picture in front of the widget's name in the sidebar.
widget_icon(state::ServerState, w::Widget) = source_icon(state, w.source, widget_title(state, w))
source_icon(::ServerState, ::WidgetSource, title::AbstractString) =
    "data:image/svg+xml;base64," * base64encode(letter_icon_svg(title, title))
function source_icon(state::ServerState, s::AppPart, title::AbstractString)
    app = get(state.apps, s.app, nothing)
    return app === nothing ? invoke(source_icon, Tuple{ServerState,WidgetSource,AbstractString}, state, s, title) :
                             app_icon_src(app)
end

widget_body(session::Bonito.Session, window::WidgetWindow, ::RecentChats) =
    recent_chats_dom(session, window.server, window.current_view; progress = window.progress)
widget_body(session::Bonito.Session, window::WidgetWindow, ::AppTiles) =
    apps_section(session, window.server, window.current_view, window.progress)

function widget_body(::Bonito.Session, window::WidgetWindow, s::AppPart)
    offer = offered_widget(window.server, s)
    offer === nothing && return widget_note("The app of this widget is not on this server.")
    return app_widget(get(window.server.apps, s.app, nothing), Val(offer.name), window)
end

function widget_body(::Bonito.Session, window::WidgetWindow, s::OnWorker)
    state = window.server
    w = get(state.workers[], s.worker_id, nothing)
    (w === nothing || !visible(state, w)) && return widget_note("The worker this was on is gone.")
    return PinnedAppView(state, pinned_app(state, s), w.name)
end

# What brings a layout of its own gets the whole area, up to its edges.
body_class(::WidgetSource) = "bt-widget-body"
body_class(::Union{AppPart,OnWorker}) = "bt-widget-body bt-widget-edge"

widget_note(text::AbstractString) = DOM.div(text; class = "bt-widget-note")

# ── a widget on the page ────────────────────────────────────────────────────

"""
    WidgetBox(window, id; full = false)

Widget `id` in a window: what it shows, under a menu (⋯) to move, rename or
remove it. `full` is the whole page a sidebar entry opens, with room for a
heading.
"""
struct WidgetBox
    window::WidgetWindow
    id::String
    full::Bool
end
WidgetBox(window::WidgetWindow, id::AbstractString; full::Bool = false) = WidgetBox(window, String(id), full)

function Bonito.jsrender(session::Bonito.Session, box::WidgetBox)
    window, state = box.window, box.window.server
    w = widget(widget_board(state), box.id)
    # Removed in another window while this one was about to show it.
    w === nothing && return Bonito.jsrender(session, DOM.div())
    act = Observable("")
    renaming, choosing = Observable(false), Observable(false)
    on(session, act) do action
        action == "rename" ? (renaming[] = true) :
        action == "beside" ? (choosing[] = true) :
        widget_action!(window, box.id, action)
    end
    menu = BonitoWidgets.Menu(menu_items(w, act); title = "Move, rename or remove this widget",
                              class = "bt-widget-menu", trigger_class = "bw-btn-ghost bw-btn-sm")
    title = map(_ -> live_title(state, box.id), session, state.widgets.boards)
    head = box.full ?
        DOM.div(DOM.span(title; class = "bt-widget-title"), DOM.span(source_place(state, w.source); class = "bt-widget-where"),
                menu; class = "bt-widget-head") :
        DOM.div(menu; class = "bt-widget-corner")
    return Bonito.jsrender(session, DOM.div(
        head,
        DOM.div(widget_body(session, window, w.source); class = body_class(w.source)),
        AppModal(() -> rename_form(live_title(state, box.id), act, renaming), renaming; title = "Rename widget"),
        AppModal(() -> chat_choice(state, act, choosing), choosing; title = "Pin next to a chat");
        class = box.full ? "bt-widget bt-widget-full" : "bt-widget", dataWidget = box.id))
end

function live_title(state::ServerState, id::AbstractString)
    w = widget(widget_board(state), id)
    return w === nothing ? "" : widget_title(state, w)
end

# Where it is, for its heading.
source_place(::ServerState, ::WidgetSource) = ""
function source_place(state::ServerState, s::OnWorker)
    w = get(state.workers[], s.worker_id, nothing)
    return (w === nothing ? "" : w.name * ": ") * s.path
end

menu_button(label::AbstractString, action::AbstractString, act::Observable; danger::Bool = false) =
    DOM.button(label; type = "button", class = danger ? "bw-menu-item bw-menu-danger" : "bw-menu-item",
               dataWidgetAct = action, onclick = js"event => $(act).notify($(action))")

function menu_items(w::Widget, act::Observable)
    move(label, place) = place == w.place ? () : (menu_button(label, "move:" * place_name(place), act),)
    return Any[move("Move to the dashboard", OnDashboard())..., move("Move to the sidebar", InSidebar())...,
               menu_button("Pin next to a chat…", "beside", act),
               DOM.div(; class = "bw-menu-sep"), source_items(w.source, act)...,
               menu_button("Rename…", "rename", act),
               menu_button("Remove", "remove", act; danger = true)]
end

source_items(::WidgetSource, ::Observable) = ()
source_items(::AppFile, act::Observable) =
    (menu_button("Reload the app", "reload", act), menu_button("Restart its Julia", "restart", act),
     DOM.div(; class = "bw-menu-sep"))
source_items(::WorkerFolder, act::Observable) =
    (menu_button("Restart its Julia", "restart", act), DOM.div(; class = "bw-menu-sep"))

# What the menu and the dialogs ask for: a name, or `name:argument`.
function widget_action!(window::WidgetWindow, id::AbstractString, action::AbstractString)
    state = window.server
    name, rest = [split(action, ':'; limit = 2); ""]
    w = widget(widget_board(state), id)
    w === nothing && return nothing
    if name == "move"
        place = widget_place(rest)
        move_widget!(state, id, place)
        follow_widget!(window, w, place)
    elseif name == "title"
        rename_widget!(state, id, rest)
    elseif name == "remove"
        remove_widget!(state, id)
        window.current_view[] == widget_view(id) && (window.current_view[] = "")
    elseif name == "reload" && w.source isa OnWorker
        start_app!(state, pinned_app(state, w.source); fresh = true)
    elseif name == "restart" && w.source isa OnWorker
        restart_julia!(state, pinned_app(state, w.source))
    end
    return nothing
end

# Show the widget where it went, when its page was the one on screen.
function follow_widget!(window::WidgetWindow, w::Widget, place::WidgetPlace)
    window.current_view[] == widget_view(w.id) && (window.current_view[] = place_view(w.id, place))
    return nothing
end
place_view(::AbstractString, ::OnDashboard) = ""
place_view(id::AbstractString, ::InSidebar) = widget_view(id)
place_view(::AbstractString, p::BesideChat) = p.chat

function rename_form(title::AbstractString, act::Observable, open::Observable{Bool})
    field = DOM.input(; type = "text", value = title, class = "bt-widget-name", autofocus = true, maxlength = "80")
    save = js"""event => {
        $(act).notify('title:' + $(field).value);
        $(open).notify(false);
    }"""
    return DOM.div(
        DOM.label("Name (leave it empty for the widget's own)"), field,
        DOM.div(AppButton("Cancel"; variant = :secondary, onclick = js"event => $(open).notify(false)"),
                AppButton("Save"; onclick = save); class = "bt-form-actions");
        class = "bt-form", onkeydown = js"event => { if (event.key === 'Enter') { ($(save))(event); } }")
end

# The chats a widget can be pinned next to: the open ones, the last used first.
function chat_choice(state::ServerState, act::Observable, open::Observable{Bool})
    chats = sort!(open_chat_projects(state, state.projects[]); by = p -> last_active(state, p), rev = true)
    isempty(chats) && return widget_note("There is no open chat.")
    rows = [DOM.button(DOM.span(p.title[]; class = "bt-app-choice-name"),
                       DOM.span(last(worker_label(state, p)) * " · " * p.worker_path; class = "bt-app-choice-host");
                       type = "button", class = "bt-app-choice", dataChat = p.id,
                       onclick = js"""event => {
                           $(act).notify($("move:" * place_name(BesideChat(p.id))));
                           $(open).notify(false);
                       }""") for p in chats]
    return DOM.div(AppsStyles, DOM.div(rows; class = "bt-app-choices bt-widget-chats"))
end

# ── a card of widgets ───────────────────────────────────────────────────────

"""
    widget_workspace(session, window, place, fixed = Panel[]; empty) -> Workspace

The widgets at `place` as tabs, splits and floating windows, next to the panels
that are always there (`fixed`: a chat). It follows the person's board and keeps
how it is arranged. `empty` is what a card without a panel shows.
"""
function widget_workspace(session::Bonito.Session, window::WidgetWindow, place::WidgetPlace,
                          fixed::Vector{Panel} = Panel[]; empty = "")
    state = window.server
    owner = acting_owner(state)
    labels = Dict{String,Observable{String}}()
    panel(w::Widget) = Panel(w.id, WidgetBox(window, w.id);
                             label = get!(() -> Observable(widget_title(state, w)), labels, w.id))
    # A workspace has at least one panel.
    filler() = Panel("empty", DOM.div(empty; class = "bt-widgets-empty"); label = "Widgets")
    function wanted()
        here = [fixed; Panel[panel(w) for w in widgets_at(widget_board(state), place)]]
        return isempty(here) ? [filler()] : here
    end
    saved() = get(widget_board(state).layouts, place_name(place), nothing)
    first_ones = wanted()
    ws = Workspace(first_ones; layout = fit_layout(saved(), [p.id for p in first_ones]),
                   hide_single_tab = true, style = Styles("min-height" => "0"))
    on(session, ws.layout) do layout
        plain = plain_layout(layout)
        plain == saved() || change_board!(b -> with_layout(b, place, plain), state, owner; tell = false)
    end
    on(session, state.widgets.boards) do _
        now = wanted()
        ids = [p.id for p in now]
        shown = [p.id for p in ws.panels[]]
        for w in widgets_at(widget_board(state), place)
            title = widget_title(state, w)
            labels[w.id][] == title || (labels[w.id][] = title)
        end
        issetequal(ids, shown) && return
        # The new ones first: a workspace is never without a panel.
        before = plain_layout(ws.layout[])
        foreach(p -> p.id in shown || BonitoWidgets.add_panel!(ws, p; active = false), now)
        foreach(id -> id in ids || BonitoWidgets.remove_panel!(ws, id), shown)
        ws.layout[] = fit_layout(before, ids)
    end
    return ws
end

"""
    widget_card(session, window) -> DOM

The dashboard's widgets.
"""
function widget_card(session::Bonito.Session, window::WidgetWindow)
    empty = DOM.div(DOM.strong("No widgets here."), DOM.div("Add one with + Widget, or press Pin on an app in a chat."))
    return DOM.div(WidgetStyles, widget_workspace(session, window, OnDashboard(); empty); class = "bt-widget-card")
end

# ── adding one ──────────────────────────────────────────────────────────────

"""
    widget_gallery(session, window) -> DOM

"+ Widget" and the dialog it opens: what the server and its apps offer, the
apps this person shared, and any folder or other Julia file on a worker.
"""
function widget_gallery(session::Bonito.Session, window::WidgetWindow)
    state = window.server
    open = Observable(false)
    add = Observable{Any}(nothing)
    problem = Observable("")
    on(session, add) do source
        source isa AbstractDict || return
        problem[] = ""
        @async try
            pin_source!(state, plain_layout(source))
            safe_set!(open, false)
        catch e
            e isa InterruptException && rethrow()
            @warn "adding a widget failed" source exception = (e, catch_backtrace())
            safe_set!(problem, sprint(showerror, e))
        end
    end
    dialog = AppModal(() -> gallery_dom(state, add, problem), open; title = "Add a widget")
    button = AppButton("+ Widget"; variant = :secondary, class = "bt-add-widget",
                       title = "Add a widget to the dashboard", onclick = js"event => $(open).notify(true)")
    return DOM.div(button, dialog)
end

# A source as the dialog sends it. A file still needs its project looked up.
function pin_source!(state::ServerState, d::AbstractDict)
    source = widget_source(d)
    return source isa AppFile ?
        pin_file!(state, source.worker_id, source.path, OnDashboard(); source.env_path, title = get(d, "title", "")) :
        add_widget!(state, source)
end

function gallery_dom(state::ServerState, add::Observable, problem::Observable{String})
    row(icon, title, about, source) = DOM.button(
        DOM.img(; src = icon, alt = "", class = "bt-gallery-icon"),
        DOM.span(DOM.span(title; class = "bt-app-choice-name"), DOM.span(about; class = "bt-gallery-about"); class = "bt-gallery-text"),
        DOM.span("Add"; class = "bt-gallery-add");
        type = "button", class = "bt-app-choice bt-gallery-row", dataTitle = title,
        onclick = js"event => $(add).notify($(source))")
    own(source, about) = (t = source_title(state, source); row(source_icon(state, source, t), t, about, source_dict(source)))
    offered = [own(RecentChats(), "The chats you used last."), own(AppTiles(), "Every app on this server.")]
    for app in sorted_apps(state.apps), o in app_widgets(app)
        may_use(state, app) && push!(offered, own(AppPart(app_id(app), String(o.name)), o.description))
    end
    files = map(shared_apps(state)) do l
        source = AppFile(l.worker_id, l.path, l.env_path)
        row(source_icon(state, source, l.title), l.title, source_place(state, source), merge(source_dict(source), Dict("title" => l.title)))
    end
    online = sort([w for w in values(state.workers[]) if isopen(w) && visible(state, w)]; by = w -> w.name)
    path = DOM.input(; type = "text", class = "bt-gallery-path", placeholder = "/path/to/folder or /path/to/app.jl", spellcheck = "false")
    # Which worker it is on: a choice only where there is one.
    on_worker = Observable(isempty(online) ? "" : first(online).worker_id)
    workers = map(on_worker) do id
        DOM.div((DOM.button(w.name; type = "button", class = w.worker_id == id ? "bt-worker-chip bt-on" : "bt-worker-chip",
                            var"aria-pressed" = string(w.worker_id == id),
                            onclick = js"event => $(on_worker).notify($(w.worker_id))") for w in online);
                class = length(online) > 1 ? "bt-gallery-workers" : "bt-hidden", role = "group", var"aria-label" = "Worker")
    end
    pin = js"""event => $(add).notify({kind: 'file', worker_id: $(on_worker).value, path: $(path).value.trim(), env_path: ''})"""
    return DOM.div(
        AppsStyles,
        DOM.div(offered; class = "bt-app-choices"),
        isempty(files) ? () : (DOM.div("Apps you shared"; class = "bt-gallery-label"), DOM.div(files; class = "bt-app-choices")),
        isempty(online) ? () : (
            DOM.div("A folder, or a Julia file whose last value is a Bonito app or a plot"; class = "bt-gallery-label"),
            workers, DOM.div(path, AppButton("Pin"; onclick = pin); class = "bt-gallery-file")),
        DOM.div(problem; class = "bt-gallery-problem", role = "status");
        class = "bt-gallery")
end

# The apps this person shared from a file, the latest first, each file once.
function shared_apps(state::ServerState)
    links = [l for l in values(state.shares.links[])
             if isempty(l.result_ref) && share_kind(l) isa AppShare && may_manage(state.user, l)]
    return unique(l -> (l.worker_id, l.path), sort!(links; by = l -> l.created, rev = true))
end

# ── Pin, on an app in a chat ────────────────────────────────────────────────

"""
    PinMenu(state, chat, worker_id, path; env_path = "", title = "")

"Pin" for a folder, or the app a Julia file makes, where a chat shows it or its link:
on the dashboard, in the sidebar, or next to that chat.
"""
struct PinMenu
    state::ServerState
    chat::String
    worker_id::String
    path::String
    env_path::String
    title::String
end
PinMenu(state, chat, worker_id, path; env_path = "", title = "") =
    PinMenu(state, chat, worker_id, path, env_path, title)

function Bonito.jsrender(session::Bonito.Session, m::PinMenu)
    pin, outcome = Observable(""), Observable("")
    on(session, pin) do name
        place = widget_place(name)
        @async try
            pin_file!(m.state, m.worker_id, m.path, place; m.env_path, m.title)
            safe_set!(outcome, "Pinned " * place_phrase(place))
        catch e
            e isa InterruptException && rethrow()
            @warn "pinning an app failed" path = m.path exception = (e, catch_backtrace())
            safe_set!(outcome, "Not pinned: " * sprint(showerror, e))
        end
    end
    item(label, place) = DOM.button(label; type = "button", class = "bw-menu-item", dataPin = place_name(place),
                                    onclick = js"event => $(pin).notify($(place_name(place)))")
    menu = BonitoWidgets.Menu(
        [item("On the dashboard", OnDashboard()), item("In the sidebar", InSidebar()), item("Next to this chat", BesideChat(m.chat))];
        label = "Pin", title = "Keep it: it starts again when its worker was away")
    return Bonito.jsrender(session, DOM.div(PinStyles, DOM.span(outcome; class = "bt-pin-outcome", role = "status"), menu; class = "bt-pin"))
end

place_phrase(::OnDashboard) = "on the dashboard"
place_phrase(::InSidebar) = "in the sidebar"
place_phrase(::BesideChat) = "next to this chat"

# ── in the sidebar, and its page ────────────────────────────────────────────

# The `current_view` of a widget's page. A chat's is its id, eight hex digits.
widget_view(id::AbstractString) = "widget:" * id
is_widget_view(view::AbstractString) = startswith(view, "widget:")

# The sidebar's entries, above the chats. They look and click like a chat's row.
function widget_rows(session::Bonito.Session, state::ServerState, current_view::Observable{String})
    return map(session, state.widgets.boards, state.workers) do _, workers
        rows = map(widgets_at(widget_board(state), InSidebar())) do w
            title, view = widget_title(state, w), widget_view(w.id)
            off = w.source isa OnWorker && !(haskey(workers, w.source.worker_id) && isopen(workers[w.source.worker_id]))
            DOM.div(DOM.img(; src = widget_icon(state, w), alt = "", class = "bt-side-widget-icon"),
                    DOM.span(title; class = "bt-side-name");
                    class = "bt-side-item bt-side-widget" * (current_view[] == view ? " bt-side-active" : "") *
                            (off ? " bt-side-off" : ""),
                    dataProjectId = view, title = off ? "$title (its worker is offline)" : title)
        end
        isempty(rows) ? DOM.div() :
            DOM.div(DOM.div("Pinned"; class = "bt-side-group"), rows; class = "bt-side-widgets")
    end
end

# A widget's page. Mounted when it is first opened and kept, like a chat's pane.
struct WidgetPage
    window::WidgetWindow
    id::String
end

function Bonito.jsrender(session::Bonito.Session, page::WidgetPage)
    pane = DOM.div(WidgetBox(page.window, page.id; full = true); class = "bt-widgetpane", dataPanePid = widget_view(page.id))
    Bonito.onload(session, pane, js"""el => {
        const view = el.closest('.bt-main-views')?.dataset.activeView || '';
        el.style.display = el.dataset.panePid === view ? 'flex' : 'none';
    }""")
    return Bonito.jsrender(session, pane)
end

function widget_pages(session::Bonito.Session, window::WidgetWindow)
    current_view, state = window.current_view, window.server
    opened = Observable(WidgetPage[])
    exists(id) = (w = widget(widget_board(state), id); w !== nothing && w.place == InSidebar())
    on(session, current_view) do view
        is_widget_view(view) || return
        id = String(split(view, ':'; limit = 2)[2])
        exists(id) || return (current_view[] = "")
        any(p -> p.id == id, opened[]) || (opened[] = [opened[]; WidgetPage(window, id)])
    end
    on(session, state.widgets.boards) do _
        kept = filter(p -> exists(p.id), opened[])
        length(kept) == length(opened[]) || (opened[] = kept)
    end
    return DOM.div(KeyedList(opened; key = p -> p.id); class = "bt-view bt-view-widgets")
end

const PinStyles = Styles(
    CSS(".bt-pin", "display" => "inline-flex", "align-items" => "center", "gap" => "var(--bw-space-2)"),
    CSS(".bt-pin-outcome", "font-size" => "var(--bw-font-size-sm)", "color" => "var(--bw-text-muted)"),
)

const WidgetStyles = Styles(
    PinnedAppStyles, FolderStyles,
    # The card takes what the page has left, and enough to be of use on a small one.
    CSS(".bt-widget-card", "flex" => "1 1 auto", "min-height" => "min(560px, 75vh)", "display" => "flex",
        "flex-direction" => "column", "overflow" => "hidden",
        "background" => "var(--bw-bg-panel)", "border" => "1px solid var(--bw-border)",
        "border-radius" => "var(--bw-radius)", "box-shadow" => "var(--bw-shadow-sm)"),
    CSS(".bt-widget", "position" => "relative", "flex" => "1 1 0", "min-height" => "0", "min-width" => "0",
        "display" => "flex", "flex-direction" => "column",
        "color" => "var(--bw-text)", "background" => "var(--bw-bg-panel)"),
    CSS(".bt-widget-body", "flex" => "1 1 0", "min-height" => "0", "min-width" => "0", "overflow" => "auto",
        "display" => "flex", "flex-direction" => "column", "padding" => "var(--bw-space-3)", "box-sizing" => "border-box"),
    CSS(":where(.bt-widget-body > *)", "flex-shrink" => "0"),
    CSS(".bt-widget-edge", "padding" => "0"),
    CSS(":where(.bt-widget-edge > *)", "flex" => "1 0 auto", "min-width" => "0"),
    CSS(".bt-widget-edge > .bt-pinned-app", "flex" => "1 1 0"),
    # The room its menu takes at the top right, for what has something there.
    CSS(".bt-widget:not(.bt-widget-full)", "--bt-corner" => "30px"),
    # Its menu, in the corner while the pointer is over the widget; always there
    # where there is no pointer to bring over it.
    CSS(".bt-widget-corner", "position" => "absolute", "top" => "4px", "right" => "6px", "z-index" => "20",
        "opacity" => "0", "transition" => "opacity 120ms"),
    CSS(".bt-widget:hover > .bt-widget-corner, .bt-widget-corner:focus-within", "opacity" => "1"),
    CSS("@media (hover: none)", CSS(".bt-widget-corner", "opacity" => "1")),
    CSS(".bt-widget-corner .bw-menu-trigger", "background" => "var(--bw-bg-panel)", "border" => "1px solid var(--bw-border)"),
    CSS(".bt-widget-head", "display" => "flex", "align-items" => "center", "gap" => "var(--bw-space-3)",
        "padding" => "var(--bw-space-2) var(--bw-space-4)", "border-bottom" => "1px solid var(--bw-border)"),
    CSS(".bt-widget-title", "font-weight" => "600", "white-space" => "nowrap", "overflow" => "hidden", "text-overflow" => "ellipsis"),
    CSS(".bt-widget-where", "flex" => "1 1 auto", "min-width" => "0", "color" => "var(--bw-text-muted)",
        "font-size" => "var(--bw-font-size-sm)", "white-space" => "nowrap", "overflow" => "hidden", "text-overflow" => "ellipsis"),
    CSS(".bt-widget-note, .bt-widgets-empty", "margin" => "auto", "padding" => "var(--bw-space-4)", "text-align" => "center",
        "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)", "line-height" => "1.6"),
    CSS(".bt-widget-chats", "max-height" => "50vh", "overflow" => "auto", "margin-top" => "var(--bw-space-3)"),
    CSS(".bt-widgetpane", "position" => "absolute", "inset" => "0", "display" => "none"),
    CSS(".bt-view-widgets", "display" => "none"),
    CSS(".bt-side-widget-icon", "width" => "26px", "height" => "26px", "border-radius" => "7px", "margin" => "0 3px",
        "flex-shrink" => "0", "object-fit" => "contain"),
    CSS(".bt-side-off", "opacity" => "0.55"),
    # Adding one.
    CSS(".bt-gallery", "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-3)",
        "padding-top" => "var(--bw-space-3)"),
    CSS(".bt-gallery .bt-gallery-row", "align-items" => "center", "gap" => "var(--bw-space-3)", "padding" => "8px 12px"),
    CSS(".bt-gallery-icon", "width" => "30px", "height" => "30px", "border-radius" => "8px", "flex-shrink" => "0",
        "object-fit" => "contain"),
    CSS(".bt-gallery-text", "display" => "flex", "flex-direction" => "column", "flex" => "1 1 auto", "min-width" => "0"),
    CSS(".bt-gallery-about", "font-size" => "var(--bw-font-size-sm)", "color" => "var(--bw-text-muted)",
        "overflow" => "hidden", "text-overflow" => "ellipsis", "white-space" => "nowrap"),
    CSS(".bt-gallery-add", "color" => "var(--bw-accent)", "font-weight" => "600", "font-size" => "var(--bw-font-size-ui)"),
    CSS(".bt-gallery-label", "font-size" => "var(--bw-font-size-sm)", "color" => "var(--bw-text-muted)",
        "margin-top" => "var(--bw-space-2)"),
    CSS(".bt-gallery-workers", "display" => "flex", "flex-wrap" => "wrap", "gap" => "6px"),
    CSS(".bt-gallery-file", "display" => "flex", "gap" => "var(--bw-space-2)", "align-items" => "center"),
    CSS(".bt-gallery-path", "flex" => "1 1 auto", "min-width" => "0", "font" => "inherit",
        "font-size" => "var(--bw-font-size-ui)", "padding" => "6px 10px", "color" => "var(--bw-text)",
        "background" => "var(--bw-bg)", "border" => "1px solid var(--bw-border-strong)", "border-radius" => "var(--bw-radius-sm)"),
    CSS(".bt-gallery-problem", "color" => "var(--bw-error)", "font-size" => "var(--bw-font-size-sm)",
        "white-space" => "pre-wrap", "overflow-wrap" => "anywhere"),
    CSS(".bt-gallery-problem:empty", "display" => "none"),
)
