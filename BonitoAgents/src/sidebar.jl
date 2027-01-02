# Left-edge nav strip shared by the unified app's main panel — one entry
# per project plus a "home" icon. Each entry click flips `current_view`
# (Observable{String}); the App's main panel reactively swaps to either
# the dashboard (current_view == "") or that project's chat.
#
# Icons are auto-generated: initials from the project name, background
# colour deterministically derived from the project id (so the same
# project always gets the same colour across reloads).

"""
    project_initials(name) → String

Two uppercase characters that sum up `name` for a 32-px icon. Splits on
whitespace / dash / dot / underscore / slash; if there are two or more
"words", takes the first letter of each of the first two; otherwise
takes the first two letters of the only word.
"""
function project_initials(name::AbstractString)
    s = strip(name)
    isempty(s) && return "?"
    parts = split(s, r"[\s\-_/.]+"; keepempty = false)
    isempty(parts) && return "?"
    if length(parts) >= 2
        return uppercase(string(first(parts[1]), first(parts[2])))
    end
    word = parts[1]
    return uppercase(length(word) >= 2 ? String(word[1:2]) : String(word))
end

"""
    project_color(id) → String

A CSS `hsl(...)` value seeded by `id`. Saturation/lightness are fixed so
every icon looks balanced; only hue varies. Same id → same colour.
"""
function project_color(id::AbstractString)
    hue = abs(hash(id) % 360)
    return "hsl($(hue), 60%, 48%)"
end

# Several chats commonly live in ONE folder, and telling them apart by identicon
# alone is hard past a handful. Keying the hue on the folder makes same-folder
# chats read as a family (the pattern still differs per chat). Falls back to the
# id when a project has no path yet, so the colour is never blank.
folder_hue_key(p::ProjectInfo) =
    isempty(p.worker_path) ? p.id : rstrip(normalize_worker_path(p.worker_path), '/')

"""
    identicon_svg(id) → String

A GitHub-style 5×5 identicon as an inline SVG string, deterministically
seeded by `id`. The left half of the grid comes from the id's hash bits and
is mirrored, so every icon is symmetric (symmetric shapes read as "a thing"
rather than noise). Pattern cells are a darker shade of the same hue as
`project_color(id)`, so the icon stays one coherent tile that the worker
initials remain legible on. Single-quoted attributes so the result embeds
directly into a CSS `url("data:image/svg+xml;utf8,…")` (the same trick the
model-picker arrow uses in styles.jl).
"""
function identicon_svg(id::AbstractString, hue_key::AbstractString = id)
    h   = hash(id)                      # pattern: unique per chat
    hue = abs(hash(hue_key) % 360)      # colour: shared by chats in one folder
    cells = IOBuffer()
    for row in 0:4, col in 0:2
        ((h >> (row * 3 + col)) & 1) == 1 || continue
        for c in (col == 2 ? (2,) : (col, 4 - col))
            print(cells, "<rect x='", c * 2, "' y='", row * 2, "' width='2' height='2'/>")
        end
    end
    return string(
        "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'>",
        "<rect width='10' height='10' fill='hsl(", hue, ", 60%, 48%)'/>",
        "<g fill='hsl(", hue, ", 65%, 38%)'>", String(take!(cells)), "</g></svg>")
end

# Renders one icon: a picture with the worker's initials (`[DT]`-style —
# Desktop/HP Laptop/…) as a badge in its corner, so the user reads which machine
# hosts the chat on EVERY icon. The picture is either the chat's own (a plot or a
# screenshot it showed, far easier to pick out of a list than two letters on a
# tile) or, until it has one, an identicon generated from `id` (pattern) and
# `hue_key` (colour, shared by chats in one folder). One code path: the identicon
# is just an image too. The badge is the worker's and nothing else's: callers
# pass the worker's tag and full name (`worker_label`), never a stand-in, and
# hovering the icon reads "<worker> · <folder>". `size_px` lets the sidebar
# reuse this at 32 px and the project_card at e.g. 24 px.
# `nothing` for both says there is no worker: the server shows it itself (a to-do
# list pinned to the sidebar), and the icon has no badge.
# Value-only form: everything the icon needs, and nothing that can change under
# it. `SidebarChat` holds these three strings rather than a `ProjectInfo`,
# because a row outlives any single render and a `ProjectInfo` is mutable shared
# state — reading it later would give whatever the last writer left behind.
function project_icon_for(id::AbstractString, name::AbstractString,
                          hue_key::AbstractString, worker_tag::Union{AbstractString,Nothing},
                          worker_name::Union{AbstractString,Nothing};
                          size_px::Int = 32, image = nothing, color::AbstractString)
    worker_tag == "" && throw(ArgumentError("a chat icon needs its worker's tag"))
    worker_name == "" && throw(ArgumentError("a chat icon needs its worker's name"))
    badge = worker_tag === nothing ? () : (DOM.span(String(worker_tag); class = "bt-proj-tag"),)
    tip   = worker_name === nothing ? String(name) : "$(worker_name) · $(name)"
    src   = image === nothing ?
        "data:image/svg+xml;base64," * base64encode(identicon_svg(id, hue_key)) : image
    # `bt-proj-icon-img` only marks an icon that wears the chat's OWN picture
    # (tests and the overview key on it); the markup is the same either way.
    return DOM.div(
        DOM.img(; src, alt = "", class = "bt-proj-thumb", loading = "lazy"),
        badge;
        class = image === nothing ? "bt-proj-icon" : "bt-proj-icon bt-proj-icon-img",
        style = Styles("width" => "$(size_px)px", "height" => "$(size_px)px", "--bt-worker" => color),
        title = tip)
end

# The worker a chat lives on, as the two strings its icon shows: the short tag
# for the badge and the full name for the tooltip. A worker the server has no
# record of (a stale id) is named by that id rather than by a guess.
function worker_label(workers::AbstractDict, worker_id::AbstractString)
    w = get(workers, worker_id, nothing)
    w === nothing && return (derive_initials(worker_id), String(worker_id))
    return (worker_initials(w), w.name)
end
worker_label(::AbstractDict, ::Nothing) = (nothing, nothing)
worker_label(workers::AbstractDict, p::ProjectInfo) = worker_label(workers, p.worker_id)
worker_label(state::ServerState, p::ProjectInfo) = worker_label(state.workers[], p)

function project_icon(state::ServerState, p::ProjectInfo; size_px::Int = 32)
    tag, wname = worker_label(state, p)
    return project_icon_for(p.id, p.name, folder_hue_key(p), tag, wname; size_px = size_px, color = worker_color(state, p.worker_id))
end

# Home or Settings: an icon in the sidebar's top row, named by its `aria-label`
# and tooltip. A `.bt-side-item` like a chat row, so the aside's one click
# handler opens it and the active highlight follows it, with no Observable in
# here. `data-project-id` is the view it opens: "" for Home (the dashboard) or
# `SETTINGS_VIEW`.
function sidebar_nav(file::AbstractString, label::AbstractString, view::AbstractString,
                     tooltip::AbstractString; active::Bool)
    icon = DOM.img(src = bonito_asset("icons", file), alt = "", draggable = "false")
    return DOM.div(icon; class = "bt-side-item bt-side-nav" * (active ? " bt-side-active" : ""),
                   title = tooltip, role = "button", var"aria-label" = label, dataProjectId = view)
end

# ── What the sidebar lists ───────────────────────────────────────────────────
# The open chats and the widgets pinned there, in one list: the same row, ✕, glow,
# groups and order for both. What differs is in here and nowhere else: a new kind
# of row needs these methods (`Widget`'s are in widgets.jl).
#
#   item_view(item)             the view its row opens, which is also the row's id
#   SidebarEntry(state, item)   what its row shows
#   close_item!(state, item)    its ✕

struct SidebarEntry
    id      :: String
    name    :: String      # stable, unlike the label: the icon's tooltip, and the order
    hue_key :: String
    label   :: String
    about   :: String      # for the tooltip
    worker  :: Union{String,Nothing}   # `nothing`: the server shows it itself
    status  :: Symbol
    group   :: Symbol
    image   :: Any
    files   :: Bool        # has a tree of its files
end

sidebar_items(state::ServerState, projects::AbstractDict{<:AbstractString,ProjectInfo}) =
    Union{ProjectInfo,Widget}[widgets_at(widget_board(state), InSidebar()); open_chat_projects(state, projects)]

item_view(p::ProjectInfo) = p.id

function SidebarEntry(state::ServerState, p::ProjectInfo)
    status = chat_status(state, p)
    return SidebarEntry(item_view(p), p.name, folder_hue_key(p), p.title[], "folder: $(p.name)", p.worker_id,
                        status, sidebar_group(p, status), chat_icon_image(state, p), true)
end

function close_item!(state::ServerState, p::ProjectInfo)
    # Mark the chat closed FIRST so it drops out of the "Open chats" list the
    # moment `notify_chats!` / `state.projects` fans out — `dismissed` is what
    # makes the ✕ actually remove the entry (a titled / session-bound chat is
    # otherwise persistently "open"). Persisted so the close survives a
    # restart; reopening from the dashboard clears it (bring_up_project_session!).
    p.dismissed = true
    @lock state.lock begin; save_projects!(state); end
    notify_projects!(state)
    # Off the event task (T21): `stop_session!` closes the transport (network
    # I/O) and the ChatModel, which can block for seconds — running it inline
    # froze the tab's UI.
    @async begin
        try
            stop_session!(state, p)
        catch e
            @warn "sidebar: closing chat failed" project = p.name exception = (e, catch_backtrace())
        end
    end
    return nothing
end

# ── One sidebar row, built ONCE and kept ─────────────────────────────────────
# The list used to be a single reactive `map` returning every row, so any
# structural notify — a chat opened or closed, a title backfilled, ANY worker
# reconnecting — tore the whole subtree down and re-mounted it. Bonito does not
# diff observable content (AGENTS.md §5), so the cost was O(open chats) per
# notify and everything stateful inside a row went with it; the per-chat file
# trees only survived because they were cached in a `Dict` outside the map and
# had their open state re-applied on every render.
#
# Now each row is a stable instance, keyed by project id, and `KeyedList` diffs
# the ORDER — survivors keep their DOM, their JS bindings and their open file
# tree, because nothing tears them down. Same pattern as the chat panes further
# down this file.
#
# Only `label` and `icon` can change for a row that stays; both are Observables
# updated in place. Everything else is already updated in place by JS and must
# NOT be recomputed here: `.bt-side-active` is toggled from `data-project-id`
# on navigation, the status glow follows the row's own `status` Observable, and `.bt-tree-open`
# is toggled by the row's own hint — a re-render is what used to lose them.
struct SidebarChat
    pid     :: String      # `SidebarEntry.id`: a chat's, or a widget's view
    name    :: String      # folder name and hue key: stable for a project's life
    hue_key :: String
    label   :: Observable{String}
    tooltip :: Observable{String}
    # The worker's initials, NOT the rendered icon: the icon is derived from
    # them in `jsrender`. Holding the Node instead meant every structural
    # notify assigned a freshly-built (never `==`) Node and re-rendered every
    # icon in the list — the churn this refactor exists to remove, moved down
    # one level.
    tag     :: Observable{Union{String,Nothing}}
    wname   :: Observable{Union{String,Nothing}}   # the worker's full name, for the icon's tooltip
    # The machine's fixed colour, drawn as a ring around the icon. Follows the
    # worker id, which only changes when the project is moved.
    color   :: Observable{String}
    # ONE source of truth, owned by the row. `chat_status` computes it and
    # `refresh!` writes it HERE; the DOM binds to it and nothing else touches
    # the glow. It replaces a `Dict` of every pid shipped to JS on four
    # separate signals, which then found each row by a DOM lookup —
    # a global re-broadcast plus a DOM lookup to undo it.
    status  :: Observable{Symbol}
    # The label of the group this row opens ("Pinned", "Other chats"), or ""
    # for every row but the first of a group (`sidebar_groups`).
    group   :: Observable{String}
    # Persistent image identity, shared with the dashboard.
    image   :: Observable{Any}
    progress::JobBook
    tree    :: Union{Nothing,WorkerFileTree}
    active0 :: Bool        # first paint only; the nav handler owns it afterwards
end

# A row for `e`, empty until its first `refresh!`.
SidebarChat(state::ServerState, e::SidebarEntry, pane::Union{Nothing,PlotPane}, active::Bool) =
    SidebarChat(e.id, e.name, e.hue_key, Observable(""), Observable(""),
                Observable{Union{String,Nothing}}(nothing), Observable{Union{String,Nothing}}(nothing),
                Observable(""), Observable(e.status), Observable(""), Observable{Any}(nothing),
                job_book(state, e.id), e.files && pane !== nothing ? WorkerFileTree(state, e.id, pane) : nothing,
                active)

function render_part(session::Bonito.Session, c::SidebarChat)   # timed: diagnostics.jl
    # Liveness is the icon's glow. Its state rides the wrapper's CLASS, not
    # `data-status`: Bonito attribute updates assign a JS property, so `data-*`
    # freezes at its initial value — which is exactly why the old code had to
    # poke it from JS.
    icon_node = DOM.div(
        map(session, c.tag, c.wname, c.image, c.color) do t, wn, img, col
            project_icon_for(c.pid, c.name, c.hue_key, t, wn; image = img, color = col)
        end,
        job_progress_view(session,c.progress;icon=true);
        class = map(session, c.status) do st; "bt-side-icon-wrap bt-glow-$(st)" end,
        # The ring colour rides `style`, which does track: a string assigned to
        # `el.style` is forwarded to `cssText`.
        style = map(session, c.color) do col; "--bt-worker:$(col)" end,
        title = map(session, c.status) do st; string(st) end)
    Bonito.onload(session,icon_node,js"""el => {
        el.addEventListener('click',()=>{
            if (!el.closest('.bt-side-item')?.classList.contains('bt-side-active')) return;
            const pane=document.querySelector('.bt-chatpane[data-pane-pid="'+$(c.pid)+'"]');
            const details=pane?.querySelector('.bt-job-progress');
            if (details && !details.hidden) details.open=!details.open;
        });
    }""")
    item = DOM.div(
        icon_node,
        DOM.span(c.label; class = "bt-side-name"),
        DOM.span("✕"; class = "bt-side-close", title = "Close");
        class = "bt-side-item" * (c.active0 ? " bt-side-active" : ""),
        title = c.tooltip,
        dataProjectId = c.pid)
    group = DOM.div(c.group;
        class = map(session, c.group) do g; isempty(g) ? "bt-side-group bt-hidden" : "bt-side-group" end)
    c.tree === nothing && return Bonito.jsrender(session, DOM.div(group, item; class = "bt-side-chat"))
    # The hint toggles `.bt-tree-open` on the row in JS and flips the tree's
    # `active` on first open (the lazy worker scan). Pure JS, so it survives
    # every list update — which is the whole point of the row being stable.
    hint = DOM.div("▾ files";
        class = "bt-side-tree-hint",
        title = "Show project files",
        onclick = js"""event => {
            event.stopPropagation();
            const chat = event.currentTarget.closest('.bt-side-chat');
            if (!chat) return;
            const open = chat.classList.toggle('bt-tree-open');
            event.currentTarget.textContent = open ? '▴ hide files' : '▾ files';
            event.currentTarget.title = open ? 'Hide project files' : 'Show project files';
            if (open) $(c.tree.active).notify(true);
        }""")
    return Bonito.jsrender(session, DOM.div(
        group,
        DOM.div(item, hint; class = "bt-side-chat-row"),
        DOM.div(c.tree; class = "bt-side-tree-wrap");
        class = "bt-side-chat"))
end

# An Observable fires on ASSIGNMENT, not on change, so an unguarded write
# re-renders whatever is bound to it on every notify. Every row field goes
# through here, and the guard is the only thing this function is.
function set_row!(obs::Observable, value)
    obs[] == value || (obs[] = value)
    return obs
end

# `chat_icon_image` hands back a FRESH `Bonito.Asset` for the same file on every
# call, and an Asset compares by identity — so the generic method above would
# see the same picture as a change and swap the icon node every turn. Two
# assets are the same picture iff they point at the same file. Every OTHER
# transition (no image ⇄ an image, url ⇄ asset) still takes the generic method
# and still fires, because those really are changes.
function set_row!(obs::Observable, value::Bonito.Asset)
    old = obs[]
    old isa Bonito.Asset && old.local_path == value.local_path && return obs
    obs[] = value
    return obs
end

"""
    refresh!(c, e, workers, group)

Bring an existing row up to date WITHOUT rebuilding it — THE writer for
everything a row derives from server state, called from exactly one place (the
list derivation below).

It is one function with one call site on purpose. The fields used to be written
by three functions from two call sites, which is the shape where a sixth field
gets wired into one of them and silently never updates in the other. Adding a
field now means adding a line here and nowhere else.
"""
function refresh!(c::SidebarChat, e::SidebarEntry, workers::AbstractDict, group::AbstractString)
    tag, wname = worker_label(workers, e.worker)
    machine = wname === nothing ? "" : "$(wname) [$(tag)]"
    set_row!(c.label,   e.label)
    set_row!(c.tooltip, join(filter(!isempty, [machine, e.label, e.about, string(e.status)]), " · "))
    set_row!(c.tag,     tag)
    set_row!(c.wname,   wname)
    set_row!(c.color,   worker_color(workers, e.worker))
    set_row!(c.status,  e.status)
    set_row!(c.group,   String(group))
    set_row!(c.image,   e.image)
    return c
end

"""
    open_chat_projects(projects) -> Vector{ProjectInfo}

The persistent half of the sidebar's "Open chats" list. A project counts as
"open" iff the user has interacted with it at least once — i.e. it has
either a backfilled `title` (set on the first user message) or a
`resume_session_id` (imported from claude-agent-acp). This is the
persistent definition: surviving a server OR worker restart, because both
markers live on disk in `projects.json` and are restored on boot. The
`discovered.json` scan cache is deliberately NOT consulted (stale by
definition between rescans).
"""
function open_chat_projects(projects::AbstractDict{<:AbstractString,ProjectInfo})
    out = ProjectInfo[]
    for (_, p) in projects
        chat_in_sidebar(p) || continue
        push!(out, p)
    end
    return out
end

"""
    open_chat_projects(state, projects) -> Vector{ProjectInfo}

What the sidebar actually renders: the persisted-interacted projects PLUS
every project with a LIVE `ChatModel`. A running chat deserves a sidebar
entry from the moment it's brought up — before its first message backfills
a title, a fresh thread was otherwise reachable only through the dashboard.
"""
function open_chat_projects(state::ServerState,
                            projects::AbstractDict{<:AbstractString,ProjectInfo})
    out  = filter!(p -> visible(state, p), open_chat_projects(projects))
    have = Set(p.id for p in out)
    live = @lock state.lock begin
        collect(keys(state.chat_models))
    end
    for id in live
        id in have && continue
        p = get(projects, id, nothing)
        # A dismissed chat that still has a live model (the ✕ tears the model
        # down, so this is only a brief race) must not be re-added by the
        # live-model path — honour the close.
        (p === nothing || p.dismissed || !visible(state, p)) && continue
        push!(out, p)
    end
    return out
end

"""
    chat_status(state, p) -> Symbol

One of `:active`, `:online`, `:offline` — the sidebar icon's glow.

  * `:offline`  — worker entry is missing OR its status isn't `:online`.
                  Nothing the agent can do until the worker reconnects.
  * `:online`   — worker is up but no agent turn is in flight. Covers both
                  "ChatModel exists, sitting idle" and "no ChatModel yet,
                  needs a session/load resume on click".
  * `:active`   — ChatModel exists AND `busy_active` is true (a prompt is
                  in flight: claude is thinking or streaming).
"""
function chat_status(state::ServerState, p::ProjectInfo)
    worker_online(state, p.worker_id) || return :offline
    m = @lock state.lock begin; get(state.chat_models, p.id, nothing); end
    m === nothing && return :online
    return m.busy_active[] ? :active : :online
end

worker_online(state::ServerState, worker_id::AbstractString) =
    (w = get(state.workers[], worker_id, nothing); w !== nothing && isopen(w))
worker_online(::ServerState, ::Nothing) = true      # on no worker: the server's own

"""
    sidebar_groups(order) -> Dict{String,String}

The group labels of a sidebar order, `id => group` per row in the order shown:
`:pinned` (widgets), `:app` (the apps' chats), `:active` (a turn in flight), then
`:other`. The first row of each group gets its label, unless every row is an
other chat: one group needs no name.
"""
function sidebar_groups(order::AbstractVector{Pair{String,Symbol}})
    labels = Dict{String,String}()
    all(e -> last(e) === :other, order) && return labels
    for (group, label) in ((:pinned, "Pinned"), (:app, "Apps"), (:active, "Active"), (:other, "Other chats"))
        i = findfirst(e -> last(e) === group, order)
        i === nothing || (labels[first(order[i])] = label)
    end
    return labels
end

"Where a chat goes in the sidebar (see `sidebar_groups`). An app's own chat is pinned under Apps; the chats it started (with a key) are working chats like any other."
sidebar_group(p::ProjectInfo, status::Symbol) =
    !isempty(p.app) && isempty(p.app_key) ? :app : status === :active ? :active : :other

const SIDEBAR_GROUP_RANK = Dict(:pinned => 0, :app => 1, :active => 2, :other => 3)

# A chat's place in the sidebar: by group, then the chats whose turn ended most
# recently (a chat that just went quiet stays next to the active ones it left),
# then the rest by name. `ended` is persisted, so reloading or restarting keeps
# the hot list. It is 0.0 for a chat without a recorded turn, and for a widget.
sidebar_rank(group::Symbol, ended::Float64, p::Union{ProjectInfo,SidebarEntry}) =
    (SIDEBAR_GROUP_RANK[group], -ended, lowercase(p.name))

# ── Search ───────────────────────────────────────────────────────────────────
# The sidebar's search box finds chats by their title or folder: the open chats
# first, in the sidebar's order, then every other one, the most recently used
# first: closed chats, chats never used, and the sessions the workers' scans
# found that no chat resumes yet (what the dashboard lists per worker). It reads
# only what is persisted (projects.json, discovered.json, the turn times), so it
# finds the same chats under the same titles after a restart.

# One chat the search found: a chat of this server, or a session on a worker.
struct SearchHit
    pid        :: String    # the chat; "" for a found session
    title      :: String
    folder     :: String    # the folder's name
    worker_id  :: String
    path       :: String    # the folder on the worker
    session_id :: String    # a found session's id; "" for a chat
    provider   :: String    # the agent a found session belongs to; "" if unknown
    when       :: Float64   # last used, unix time; 0.0 if unknown
end
SearchHit(p::ProjectInfo, when::Float64) =
    SearchHit(p.id, p.title[], p.name, p.worker_id, p.worker_path, "", "", when)
SearchHit(h::SearchHit, when::Float64) =
    SearchHit(h.pid, h.title, h.folder, h.worker_id, h.path, h.session_id, h.provider, when)

# Every word of `q` is in the title or the folder's name, in any case.
function search_match(q::AbstractString, h::SearchHit)
    hay = lowercase(h.title * " " * h.folder)
    return all(w -> occursin(w, hay), split(lowercase(q)))
end

# A session a worker's scan found, as a hit: its first prompt is its title, as
# on the dashboard. `nothing` for what is no chat (a subagent, a scan error, a
# folder without a session).
function SearchHit(worker_id::AbstractString, r::AbstractDict)
    (haskey(r, "error") || get(r, "kind", "session") == "subagent") && return nothing
    sid = get(r, "session_id", nothing)
    (sid isa AbstractString && !isempty(sid)) || return nothing
    path = String(get(r, "path", ""))
    preview, provider, used = get(r, "first_prompt", nothing), get(r, "provider", nothing), get(r, "last_used", 0.0)
    return SearchHit("", session_preview_title(preview isa AbstractString ? preview : ""), basename(path),
                     String(worker_id), path, String(sid), provider isa AbstractString ? String(provider) : "",
                     used isa Number ? Float64(used) : 0.0)
end

"""
    sidebar_search(state, q; limit = 30) -> (open, other, more)

The chats whose title or folder has every word of `q`. `open`: those in the
sidebar, in its order. `other`: the rest the user may see, the most recently
used first, at most `limit` of them; `more` counts the ones past that. A session
some chat resumes is found as that chat; a session on a worker that is offline
is left out, since nothing can open it now.
"""
function sidebar_search(state::ServerState, q::AbstractString; limit::Int = 30)
    projects = state.projects[]
    ended = lock(() -> copy(state.turns_ended), state.lock)
    open = open_chat_projects(state, projects)
    status = Dict(p.id => chat_status(state, p) for p in open)
    sort!(open; by = p -> sidebar_rank(sidebar_group(p, status[p.id]), get(ended, p.id, 0.0), p))
    open_hits = filter(h -> search_match(q, h), [SearchHit(p, get(ended, p.id, 0.0)) for p in open])
    open_ids = Set(p.id for p in open)
    other = SearchHit[]
    resumed = Set{String}()
    for p in values(projects)
        p.resume_session_id === nothing || push!(resumed, p.resume_session_id)
        (p.id in open_ids || !visible(state, p)) && continue
        h = SearchHit(p, 0.0)
        search_match(q, h) && push!(other, SearchHit(h, max(get(ended, p.id, 0.0), last_active(state, p))))
    end
    workers = state.workers[]
    for (wid, sessions) in state.discovered[]
        w = get(workers, wid, nothing)
        (w === nothing || !isopen(w) || !visible(state, w)) && continue
        for r in sessions
            h = SearchHit(wid, r)
            (h === nothing || h.session_id in resumed) && continue
            search_match(q, h) && push!(other, h)
        end
    end
    sort!(other; by = h -> -h.when)
    return (open = open_hits, other = first(other, limit), more = max(0, length(other) - limit))
end

# A hit as a row. A chat's row is a `.bt-side-item` like the sidebar's own, so
# the sidebar's click handler opens it; a found session's carries what opening
# it needs (`import_chat!`).
function search_hit_dom(state::ServerState, workers::AbstractDict, h::SearchHit)
    tag, wname = worker_label(workers, h.worker_id)
    color = worker_color(workers, h.worker_id)
    p = isempty(h.pid) ? nothing : get(state.projects[], h.pid, nothing)
    icon = p === nothing ?
        project_icon_for(h.session_id, h.folder, rstrip(normalize_worker_path(h.path), '/'), tag, wname; color) :
        project_icon_for(p.id, p.name, folder_hue_key(p), tag, wname; image = chat_icon_image(state, p), color)
    # The machine is the icon's badge (and in the tooltip): the line has room for
    # the folder and when it was last used.
    about = join(filter(!isempty, [h.title == h.folder ? "" : h.folder,
                                   h.when > 0 ? relative_time_label(h.when) : ""]), " · ")
    text = DOM.div(DOM.span(h.title; class = "bt-side-name"), DOM.span(about; class = "bt-side-about");
                   class = "bt-side-text")
    tip = "$(h.title) · folder: $(h.path) · $(wname)"
    p === nothing && return DOM.div(DOM.div(icon; class = "bt-side-icon-wrap"), text;
        class = "bt-side-hit bt-side-session", title = tip, dataWorkerId = h.worker_id,
        dataSessionPath = js_path(h.path), dataSessionId = h.session_id, dataProvider = h.provider,
        # The title it was found by, for the chat it becomes ("" for the fallback).
        dataSessionTitle = h.title == session_preview_title("") ? "" : h.title)
    return DOM.div(DOM.div(icon; class = "bt-side-icon-wrap"), text;
        class = "bt-side-item bt-side-hit", title = tip, dataProjectId = h.pid)
end

# The search's results for `q`: its two sections, or a line saying there is none.
function search_results_dom(state::ServerState, workers::AbstractDict, q::AbstractString)
    found = sidebar_search(state, q)
    isempty(found.open) && isempty(found.other) &&
        return DOM.div("No chat matches “$(strip(q))”."; class = "bt-side-empty")
    rows = Any[]
    for (label, hits) in (("Open", found.open), ("Not open", found.other))
        isempty(hits) && continue
        push!(rows, DOM.div(label; class = "bt-side-group"))
        append!(rows, (search_hit_dom(state, workers, h) for h in hits))
    end
    found.more > 0 && push!(rows, DOM.div("$(found.more) more: add a word to narrow it down."; class = "bt-side-empty"))
    return DOM.div(rows; class = "bt-side-results-list")
end

# Per-PROCESS boot id scoping the sidebar's localStorage last-route memory:
# a route saved by one server process must not navigate a fresh one. Lazy
# (Ref filled on first use) — a `const x = uuid4()` would be baked into the
# precompile image and shared by every process.
const SERVER_BOOT_ID = Ref("")
function server_boot_id()
    isempty(SERVER_BOOT_ID[]) && (SERVER_BOOT_ID[] = string(uuid4())[1:8])
    return SERVER_BOOT_ID[]
end

"""
    project_sidebar(session, state, current_view) → DOM

Always-visible vertical nav. Top entry is "Home" (dashboard view); below
it, one entry per registered project.

Project, worker and chat signals update the keyed row list and its observable
fields. Surviving rows retain their DOM and file-tree state. Navigation uses
a delegated click handler on the outer `<aside>` and an `onjs` class swap,
so it does not rebuild rows or re-register `current_view` in row subsessions.
"""
function project_sidebar(session::Bonito.Session, state::ServerState,
                          current_view::Observable{String},
                          pane::Union{Nothing,PlotPane} = nothing)
    # A row's ✕: what it stands for goes (`close_item!`) and, if it was on
    # screen, the dashboard is back. The view first: that is what the user sees
    # immediately. Interpolated once on the aside's onload (below), never into
    # the recyclable body.
    close_trigger = Observable("")
    on(session, close_trigger) do id
        items = sidebar_items(state, state.projects[])
        i = findfirst(item -> item_view(item) == id, items)
        i === nothing && return
        current_view[] == id && (current_view[] = "")
        close_item!(state, items[i])
    end

    # ONE unified "Open chats" list. A project is "open" iff the user has
    # touched it before — distinct `title` or `resume_session_id` set
    # (both persist in projects.json, so the list survives a server OR
    # worker restart). The per-entry glow encodes liveness:
    #   green pulse — agent turn in flight (busy_active true) = "working"
    #   green       — worker online, idle (live ChatModel OR resumable)
    #   red         — worker offline / missing
    # ONE derivation for the list, off EVERY signal that can change what a row
    # shows: `chat_signal` (a chat opened/closed), `projects` (added/removed or
    # retitled), `workers` (online/offline), `turn_signal` (a turn started or
    # ended — which flips the glow and can leave a new picture in the chat),
    # `boards` (a widget pinned, renamed or removed).
    #
    # `turn_signal` used to be excluded here, because re-running this map once
    # meant re-rendering the whole list and an open file tree was swapped out
    # mid-interaction. That is no longer what happens: rows are memoized by
    # project id below and the map returns only the ORDER, which `KeyedList`
    # diffs into inserts/removes/moves. A row that stays put is not re-rendered,
    # so its tree (and that tree's expanded folders) simply keeps existing.
    # `e2e:sidebar` pins this with "a turn does not rebuild the list".
    #
    # So there is no second per-row update pass hanging off these same signals,
    # and no way for the two to disagree about a row.
    #
    # The pinned widgets come first, then the apps' chats, under "Apps". Then the chats with a turn in
    # flight, under "Active": those are the ones you switch between, and they
    # used to be scattered through a list sorted by name. The rest follow, the
    # ones whose turn ended most recently first (`sidebar_rank`): a chat that
    # just went quiet stays near the top instead of dropping to its name's
    # place. While the mouse is over the
    # sidebar (`hovering`) the rows keep their places: a chat whose turn starts
    # or ends moves once the pointer leaves, never out from under a click.
    rows = Dict{String,SidebarChat}()
    hovering = Observable(false)
    shown = Ref(Pair{String,Symbol}[])   # the order on screen: id => its group
    entries_obs = map(session, state.chat_signal, state.turn_signal, state.projects, state.workers,
                      state.widgets.boards, hovering) do _, _, projects, workers, _, hover
        entries = [SidebarEntry(state, item) for item in sidebar_items(state, projects)]
        ids = Set(e.id for e in entries)
        if hover && Set(first.(shown[])) == ids
            place = Dict(first(e) => i for (i, e) in enumerate(shown[]))
            sort!(entries; by = e -> place[e.id])
        else
            ended = lock(() -> copy(state.turns_ended), state.lock)
            sort!(entries; by = e -> sidebar_rank(e.group, get(ended, e.id, 0.0), e))
            shown[] = [e.id => e.group for e in entries]
        end
        groups = sidebar_groups(shown[])
        filter!(kv -> kv.first in ids, rows)

        # New defaults are numbered at creation. Show the saved title verbatim,
        # including duplicates the user chose by editing it.
        map(entries) do e
            row = get!(() -> SidebarChat(state, e, pane, current_view[] == e.id), rows, e.id)
            refresh!(row, e, workers, get(groups, e.id, ""))
        end
    end

    # Empty state is its own tiny reactive node: no state inside it, so
    # re-rendering it costs nothing and it cannot take a row down with it.
    empty_note = map(session, entries_obs) do rs
        isempty(rs) ? DOM.div("No open chats yet. Open one from the dashboard.";
                              class = "bt-side-empty") : DOM.span(; class = "bt-hidden")
    end

    # The search (see `sidebar_search`). While it has words, its results stand
    # in for the chat rows, which stay as they are underneath (file trees and
    # all) and come back when it is cleared: by Escape, the box's ✕, or opening
    # a result.
    query = Observable("")
    searching = map(q -> !isempty(strip(q)), session, query)
    results = map(session, query, state.projects, state.discovered, state.workers, state.chat_signal) do q, _, _, workers, _
        isempty(strip(q)) ? DOM.span(; class = "bt-hidden") : search_results_dom(state, workers, q)
    end
    search_box = DOM.input(; type = "search", class = "bt-side-search", placeholder = "Search chats",
        value = query, spellcheck = "false", autocomplete = "off",
        oninput = js"event => $(query).notify(event.target.value)",
        onkeydown = js"""event => {
            if (event.key !== 'Escape') return;
            event.preventDefault();
            $(query).notify('');
            event.target.blur();
        }""")
    # Opening a found session makes it a chat, as its Resume on the dashboard
    # does. One at a time: a double click must not make two chats.
    open_session = Observable(Dict{String,Any}())
    opening = Ref(false)
    on(session, open_session) do d
        (isempty(d) || opening[]) && return
        opening[] = true
        @async try
            provider = String(d["provider"])
            p = import_chat!(state, String(d["worker"]), String(d["path"]);
                             resume_session_id = String(d["session_id"]),
                             provider = isempty(provider) ? nothing : provider,
                             title = String(d["title"]))
            current_view[] = p.id
        catch e
            bt = catch_backtrace()
            @warn "sidebar: opening a found session failed" session = d["session_id"] exception = (e, bt)
            pane === nothing || busy_fail!(pane.progress, "Couldn't open the chat", error_detail(e, bt))
        finally
            opening[] = false
        end
    end

    chats = DOM.div(KeyedList(entries_obs; key = c -> c.pid), empty_note;
        class = map(s -> s ? "bt-side-chats bt-side-searching" : "bt-side-chats", session, searching))
    body = DOM.div(chats, DOM.div(results; class = "bt-side-results"); class = "bt-side-list")


    # VSCode-style collapse toggle: shrinks the sidebar to an icons-only rail
    # (more room for the workspace). State persists in localStorage and is
    # restored on the aside's onload below. Pure-JS toggle — no server hop.
    panel_icon = Bonito.SVG.svg(
        Bonito.SVG.rect(x = "2.5", y = "3", width = "11", height = "10", rx = "1.5"),
        Bonito.SVG.line(x1 = "6.5", y1 = "3", x2 = "6.5", y2 = "13");
        viewBox = "0 0 16 16", width = "16", height = "16", fill = "none",
        stroke = "currentColor", var"stroke-width" = "1.4",
        var"stroke-linecap" = "round", var"stroke-linejoin" = "round",
        var"aria-hidden" = "true")
    collapse_btn = DOM.button(
        panel_icon;
        class = "bt-side-collapse", title = "Toggle sidebar (Ctrl/⌘+B)",
        onclick = js"""event => {
            const aside = event.currentTarget.closest('.bt-sidebar');
            // A phone has no room for the full sidebar beside the page: there
            // it opens OVER the page (`bt-side-open`), for one visit, and the
            // icon rail stays what it is.
            if (matchMedia($(PHONE_MEDIA)).matches) { aside.classList.toggle('bt-side-open'); return; }
            const collapsed = aside.classList.toggle('bt-collapsed');
            ($(STORAGE_JS)).set('bt-sidebar-collapsed', collapsed ? '1' : '0');
        }""")
    # The top row: Home and Settings as icons, the toggle at the end. Below it
    # the search, right above what it searches.
    nav = DOM.div(
        sidebar_nav("home.svg", "Home", "", "Home: workers and recent chats";
                    active = current_view[] == ""),
        sidebar_nav("settings.svg", "Settings", SETTINGS_VIEW, "Settings: defaults, agent instructions, accounts";
                    active = current_view[] == SETTINGS_VIEW);
        class = "bt-side-navs")
    header = DOM.div(nav, collapse_btn; class = "bt-side-header")
    search_row = DOM.div(search_box; class = "bt-side-search-row")

    aside = DOM.aside(header, search_row, body; class = "bt-sidebar", dataBootId = server_boot_id())

    # Delegated click handler: one listener on the aside. A click on a
    # `.bt-side-close` ✕ routes to `close_trigger`; anything else on a
    # `.bt-side-item` switches `current_view`. Both Observables enter the JS
    # object cache here exactly once and never get re-tracked by a recycling
    # subsession.
    #
    # Last-route memory: complements Bonito's soft_close session reconnect
    # (which preserves Observable state for an hour, set in `serve()`). When
    # that timeout DOES lapse, or the user opens a fresh tab, this onload
    # restores `current_view` from localStorage so you still land on your last
    # chat instead of getting bounced to home. We only restore IF the entry
    # for that pid exists (worker still has the project) — otherwise fall
    # back to home so a deleted project doesn't strand the user on an empty view.
    #
    # The saved value is SCOPED to this server boot ("<boot>|<pid>"): a value
    # written by a previous server process must not navigate a fresh one (its
    # chats need a fresh bring-up anyway, and on a shared origin — test runs,
    # dev servers reusing a port — the stale pid could coincidentally match an
    # unrelated project of the same name).
    Bonito.onload(session, aside, js"""(el) => {
        const LAST_PID_KEY = 'bt-last-pid';
        const boot = el.dataset.bootId || '';
        // The rows hold still under the mouse (see `hovering`). A mouse only:
        // a tap has no "leave", and it lands before anything could move.
        let over = false;
        const hover = (on) => { if (on !== over) { over = on; $(hovering).notify(on); } };
        el.addEventListener('pointerenter', e => { if (e.pointerType === 'mouse') hover(true); });
        el.addEventListener('pointerleave', e => { if (e.pointerType === 'mouse') hover(false); });
        el.addEventListener('click', e => {
            const close = e.target.closest('.bt-side-close');
            if (close) {
                e.stopPropagation();
                const item = close.closest('.bt-side-item');
                if (item) $(close_trigger).notify(item.dataset.projectId || '');
                return;
            }
            // A search result: the search is done. A found session becomes a
            // chat on the server first; a chat opens like any row below.
            const hit = e.target.closest('.bt-side-hit');
            if (hit) $(query).notify('');
            if (hit && hit.dataset.sessionId) {
                $(open_session).notify({worker: hit.dataset.workerId, path: hit.dataset.sessionPath,
                                        session_id: hit.dataset.sessionId, provider: hit.dataset.provider || '',
                                        title: hit.dataset.sessionTitle || ''});
                el.classList.remove('bt-side-open');
                return;
            }
            const item = e.target.closest('.bt-side-item');
            if (!item) return;
            $(current_view).notify(item.dataset.projectId || '');
            el.classList.remove('bt-side-open');   // the drawer was for picking it
        });
        // Restore the collapsed/expanded sidebar state from a previous visit.
        const store = $(STORAGE_JS);
        if ((store.get('bt-sidebar-collapsed') || '0') === '1') el.classList.add('bt-collapsed');
        // ...and the width the user dragged it to (see `.bt-side-resize`). Out
        // of range or unparseable ⇒ leave the per-breakpoint default alone.
        const w = parseFloat(store.get('bt-sidebar-width') || '');
        if (w >= 150 && w <= 560) el.style.setProperty('--bt-side-w', Math.round(w) + 'px');
        // Restore last route on fresh sessions (when soft_close didn't catch us).
        const saved = store.get(LAST_PID_KEY) || '';
        const sep = saved.indexOf('|');
        if (sep > 0 && saved.slice(0, sep) === boot) {
            const pid = saved.slice(sep + 1);
            // Only restore once that sidebar entry exists — projects can be
            // deleted while you're away, and navigating to a dangling pid puts
            // the user on an error view.
            //
            // OBSERVED rather than checked once. `Bonito.onload` fires at
            // document load, but the rows are inserted by `KeyedList`'s diff,
            // which can land after it — and a `querySelector` that runs one
            // tick too early finds nothing and skips the restore silently,
            // dropping you on the dashboard with your chat still open. Waiting
            // for the node costs nothing when it is already there.
            //
            // Reuse the caller-owned navigation Observable, shared with the
            // delegated click handler above.
            const sel = '.bt-side-item[data-project-id="' + pid.replace(/"/g, '') + '"]';
            const tryRestore = () => {
                if (!el.querySelector(sel)) return false;
                $(current_view).notify(pid);
                return true;
            };
            if (!tryRestore()) {
                const obs = new MutationObserver(() => { if (tryRestore()) obs.disconnect(); });
                obs.observe(el, { childList: true, subtree: true });
                // Give up eventually so a deleted project doesn't leave an
                // observer watching the sidebar for the rest of the session.
                setTimeout(() => obs.disconnect(), 30000);
            }
        }
    }""")

    # Active-highlight swap: when current_view changes, find every
    # sidebar item, toggle .bt-side-active based on data-project-id
    # match. No DOM replacement, no subsession recycling. Also persists the
    # current pid to localStorage (boot-scoped, see above) so a hard
    # reconnect (past soft_close window OR a fresh tab) can restore it via
    # the onload above.
    Bonito.onjs(session, current_view, js"""(pid) => {
        document.querySelectorAll('.bt-sidebar .bt-side-item').forEach(el => {
            el.classList.toggle('bt-side-active', el.dataset.projectId === pid);
        });
        const aside = document.querySelector('.bt-sidebar');
        const boot = aside ? (aside.dataset.bootId || '') : '';
        ($(STORAGE_JS)).set('bt-last-pid', boot + '|' + (pid || ''));
    }""")

    return aside
end

# CSS for the sidebar + icons. Mobile (≤640px) collapses to icons-only at
# 56px wide; desktop expands to 200px with the project name to the right
# of each icon.
# Where the sidebar is an icon rail that opens over the page (the CSS below and
# the toggle's JS read the same query).
const PHONE_MEDIA = "(max-width: 640px)"

const SidebarStyles = Bonito.Styles(
    CSS(".bt-sidebar",
        # Normal flex child of `.bt-shell` rather than `position: fixed`. The
        # old fixed positioning was relative to the viewport, so on wide
        # monitors the sidebar pinned to viewport-left while the centered
        # main panel floated far away — visually disconnecting them. Inside
        # the shell flexbox, it sits flush against the main column.
        # `--bt-side-w` is written by the drag handle (`.bt-side-resize`) and
        # restored from localStorage on load; unset, each breakpoint keeps its
        # own default. A custom property, not an inline `width`, so the
        # collapsed and mobile rules below still win outright.
        "width" => "var(--bt-side-w, 200px)", "flex-shrink" => "0",
        "background" => "var(--bw-bg-panel)",
        "border-right" => "1px solid var(--bw-border)",
        "overflow-y" => "auto", "overflow-x" => "hidden",
        "display" => "flex", "flex-direction" => "column",
        # Small top padding so the first item (Home) rides up near the
        # main-panel logo's line instead of sitting ~20px below it. The
        # collapse rail below adds the rest of the offset.
        "padding" => "4px 0 10px"),
    # A fixed 200px rail truncates chat titles to a few words on a big monitor,
    # where the space is free. Widen in two steps; the collapsed rail and the
    # narrow-screen rules below still win (they come later in the sheet).
    CSS("@media (min-width: 1600px)",
        CSS(".bt-sidebar:not(.bt-collapsed)", "width" => "var(--bt-side-w, 260px)")),
    CSS("@media (min-width: 2000px)",
        CSS(".bt-sidebar:not(.bt-collapsed)", "width" => "var(--bt-side-w, 320px)")),
    CSS(".bt-side-list",
        "display" => "flex", "flex-direction" => "column", "gap" => "2px"),
    # The top row: Home and Settings as icons, the VSCode-style sidebar toggle at
    # the end. In the icon rail they stack, the toggle first.
    CSS(".bt-side-header",
        "display" => "flex", "align-items" => "center", "justify-content" => "space-between",
        "gap" => "6px", "padding" => "0 8px 4px", "flex-shrink" => "0"),
    CSS(".bt-side-navs", "display" => "flex", "align-items" => "center", "gap" => "2px"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-header",
        "flex-direction" => "column-reverse", "justify-content" => "center", "padding" => "0 0 6px"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-navs", "flex-direction" => "column"),
    # Home / Settings: a square button around a muted glyph, which turns the
    # accent colour when its page is the one shown. The SVGs ship with white
    # strokes, recoloured by a CSS filter (invert+sepia+rotate, close to
    # --bw-text-muted and --bw-accent), so there is no per-colour SVG variant.
    CSS(".bt-side-item.bt-side-nav",
        "width" => "32px", "height" => "32px", "padding" => "0", "box-sizing" => "border-box",
        "justify-content" => "center", "border-left" => "none", "border-radius" => "var(--bw-radius-sm)"),
    CSS(".bt-side-nav img",
        "width" => "18px", "height" => "18px", "display" => "block", "pointer-events" => "none",
        "filter" => "invert(48%) sepia(13%) saturate(540%) hue-rotate(176deg) brightness(92%) contrast(86%)"),
    CSS(".bt-side-nav.bt-side-active img",
        "filter" => "invert(38%) sepia(86%) saturate(2400%) hue-rotate(212deg) brightness(99%) contrast(95%)"),
    # The search, right above what it searches. Not in the icon rail: no room to type.
    CSS(".bt-side-search-row", "display" => "flex", "padding" => "0 8px 6px", "flex-shrink" => "0"),
    CSS(".bt-side-search",
        "flex" => "1 1 auto", "min-width" => "0", "box-sizing" => "border-box",
        "padding" => "4px 8px", "font-size" => "var(--bw-font-size-sm)",
        "border" => "1px solid var(--bw-border)", "border-radius" => "var(--bw-radius-sm)",
        "background" => "var(--bw-bg)", "color" => "var(--bw-text)", "outline" => "none"),
    CSS(".bt-side-search:focus", "border-color" => "var(--bw-accent)"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-search-row", "display" => "none"),
    # The chat rows, or while searching, the results in their place.
    CSS(".bt-side-chats, .bt-side-results-list",
        "display" => "flex", "flex-direction" => "column", "gap" => "2px"),
    CSS(".bt-sidebar:not(.bt-collapsed) .bt-side-chats.bt-side-searching", "display" => "none"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-results", "display" => "none"),
    # A result: its title over its folder, machine and when it was last used.
    CSS(".bt-side-hit", "display" => "flex", "align-items" => "center", "gap" => "8px",
        "padding" => "6px 10px", "cursor" => "pointer", "border-left" => "3px solid transparent"),
    CSS(".bt-side-hit:hover", "background" => "var(--bw-bg-subtle)"),
    CSS(".bt-side-text", "display" => "flex", "flex-direction" => "column", "min-width" => "0", "flex" => "1 1 auto"),
    CSS(".bt-side-about",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)",
        "white-space" => "nowrap", "overflow" => "hidden", "text-overflow" => "ellipsis"),
    CSS(".bt-side-collapse",
        "display" => "inline-flex", "align-items" => "center", "justify-content" => "center",
        "width" => "28px", "height" => "28px", "padding" => "0",
        "background" => "transparent", "border" => "none",
        "border-radius" => "var(--bw-radius-sm)",
        "color" => "var(--bw-text-muted)", "cursor" => "pointer",
        "transition" => "background 80ms, color 80ms",
        "-webkit-tap-highlight-color" => "transparent"),
    CSS(".bt-side-collapse:hover",
        "background" => "var(--bw-bg-subtle)", "color" => "var(--bw-text)"),
    CSS(".bt-sidebar.bt-collapsed", "width" => "56px"),
    # Drag handle, a flex child of `.bt-shell` between the sidebar and the
    # stage. NOT a child of the aside: the aside is the scroll container, so
    # anything inside it scrolls away from the edge it is supposed to grab.
    CSS(".bt-side-resize",
        "flex" => "0 0 5px", "align-self" => "stretch", "cursor" => "col-resize",
        "background" => "transparent", "transition" => "background 100ms"),
    CSS(".bt-side-resize:hover, .bt-side-resize.bt-side-resize-active",
        "background" => "var(--bw-accent)"),
    # Nothing to resize in the icon rail.
    CSS(".bt-sidebar.bt-collapsed + .bt-side-resize", "display" => "none"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-name", "display" => "none"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-item", "justify-content" => "center"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-section", "display" => "none"),
    # The group labels ("Active", "Other chats") over the first row of each
    # group. In the icon rail a label becomes a hairline between the groups.
    CSS(".bt-side-group",
        "font-size" => "var(--bw-font-size-xs)", "font-weight" => "600", "letter-spacing" => "0.04em",
        "text-transform" => "uppercase", "color" => "var(--bw-text-muted)",
        "padding" => "10px 12px 4px", "user-select" => "none"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-group",
        "font-size" => "0", "padding" => "0", "height" => "1px",
        "margin" => "6px 12px", "background" => "var(--bw-border)"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-empty", "display" => "none"),
    CSS(".bt-side-item",
        # Vertically center the label against the icon — reads as a normal
        # inline `[icon] text` row. For a two-line title the icon centers to
        # the text block, which is what you want too.
        "display" => "flex", "align-items" => "center", "gap" => "8px",
        "padding" => "6px 10px",
        "cursor" => "pointer",
        "border-left" => "3px solid transparent",
        "transition" => "background 80ms"),
    CSS(".bt-side-item:hover",
        "background" => "var(--bw-bg-subtle)"),
    CSS(".bt-side-active",
        "border-left-color" => "var(--bw-accent)",
        "background" => "var(--bw-bg-subtle)"),
    # Machine and liveness live on the icon. The machine's colour is the tile's
    # own BACKGROUND, with the picture inset inside it by 1.5px and rounded a
    # little tighter — so the ring is not a second shape sharing the picture's
    # curved edge, it IS the outer shape.
    #
    # That distinction is the whole point. An opaque fill and a clipped picture
    # that share one curved boundary are each anti-aliased against it
    # separately, so the picture's fringe blends through the fill's fringe and
    # paints a ghost arc of the picture's colour along the corner (measured
    # 2026-09-16: twelve red-into-green pixels on the bottom corners of a green
    # worker's icon). Now the silhouette is one shape against the page, and the
    # picture's own edge meets the machine's colour rather than the page.
    #
    # The badge sits in the padding box, so the 1.5px of tile background below
    # and right of it continues the ring in the same colour: flush, one shape.
    # Liveness is a glow on the tile: an idle chat is plain, a turn in flight
    # pulses green, and a dead worker's PICTURE greys out (its machine colour
    # stays, that is identity, not status).
    CSS(".bt-side-item", "position" => "relative"),
    CSS(".bt-side-icon-wrap",
        "position" => "relative", "flex-shrink" => "0",
        "display" => "flex", "line-height" => "0"),
    # A turn in flight: a steady ring of status green, there in every frame,
    # and around it a glow that breathes between faint and full. The glow is
    # drawn once on a layer of its own and only its opacity animates, which the
    # compositor does without repainting the sidebar. Stepped, as every endless
    # animation must be (e2e:animation_budget: a smooth one keeps the browser at
    # 60 frames a second), but in small steps that never reach zero. It used to
    # go from nothing to full in four steps: that read as a flicker, and its
    # bottom step held "nothing" for a third of a second, an idle-looking icon.
    CSS(".bt-glow-active .bt-proj-icon",
        "box-shadow" => "0 0 0 1.5px var(--bt-status-active)"),
    CSS(".bt-glow-active .bt-proj-icon::after",
        "content" => "\"\"", "position" => "absolute", "inset" => "0",
        "border-radius" => "inherit", "pointer-events" => "none",
        "box-shadow" => "0 0 5px 2px var(--bt-status-active)",
        "animation" => "bt-icon-glow 1.6s steps(6, jump-none) infinite"),
    CSS("@keyframes bt-icon-glow",
        CSS("0%, 100%", "opacity" => "0.3"),
        CSS("50%",      "opacity" => "1")),
    # Worker down: the picture greys out under a steady red edge.
    CSS(".bt-glow-offline .bt-proj-icon",
        "box-shadow" => "0 0 2px 1px var(--bt-status-offline)"),
    CSS(".bt-glow-offline .bt-proj-thumb",
        "filter" => "grayscale(1)", "opacity" => "0.5"),
    # Every icon is a picture: the chat's own, or its generated identicon. `cover`
    # so a wide plot or a tall screenshot both fill the tile without letterboxing.
    # The tile's background IS the machine's ring; the picture rounds itself and
    # sits inside the padding, so no two shapes share an edge.
    CSS(".bt-proj-icon",
        "position" => "relative", "box-sizing" => "border-box",
        "padding" => "1.5px", "background" => "var(--bt-worker, var(--bw-border))",
        "border-radius" => "9.5px",
        "flex-shrink" => "0", "user-select" => "none",
        "display" => "flex", "align-items" => "center", "justify-content" => "center",
        "transition" => "box-shadow 250ms"),
    CSS(".bt-proj-thumb",
        "width" => "100%", "height" => "100%",
        "object-fit" => "cover", "display" => "block",
        "border-radius" => "8px",
        "transition" => "filter 250ms, opacity 250ms"),
    # The worker tag: a pane flush into the tile's bottom-right corner, cut by
    # the tile's own curve. It wears the MACHINE'S colour, the same one as the
    # ring, so badge and ring read as one identity; white letters carry a soft
    # shadow rather than a darker pane, so the colour stays exactly the worker's.
    # Sized for 1 to 4 characters at 32px.
    CSS(".bt-proj-tag",
        "position" => "absolute", "right" => "0", "bottom" => "0",
        "font-size" => "9px", "line-height" => "1", "font-weight" => "700",
        "letter-spacing" => "0.02em", "padding" => "2px 3px 2px 4px",
        "color" => "#fff", "background" => "var(--bt-worker, #0f172a)",
        "text-shadow" => "0 1px 2px rgba(15,23,42,0.55)",
        "border-radius" => "5px 0 8px 0", "pointer-events" => "none",
        "font-family" => "'Inter', system-ui, sans-serif"),
    CSS(".bt-side-name",
        "font-size" => "var(--bw-font-size-sm)",
        "line-height" => "1.3",
        "color" => "var(--bw-text)",
        "min-width" => "0",
        "flex" => "1 1 auto",
        # Two-line clamp so a long auto-inferred title wraps cleanly without
        # blowing up the row height. Newer Chromium / WebKit honour
        # `-webkit-line-clamp`; fallback for the rare browser that doesn't is
        # nowrap-with-ellipsis (so the row stays single-line at worst).
        "display" => "-webkit-box",
        "-webkit-box-orient" => "vertical",
        "-webkit-line-clamp" => "2",
        "overflow" => "hidden",
        "overflow-wrap" => "anywhere",
        "text-overflow" => "ellipsis"),
    # Close (✕) on an active-chat row: reveal on row hover, red on its own hover.
    # Pinned to the row's TOP-RIGHT corner — the two hover affordances split the
    # right edge: ✕ top-right, "▾ files" (.bt-side-tree-hint) bottom-right, so
    # they never compete for the same spot. Anchored to .bt-side-item's own
    # `position: relative`, which works both with and without the chat-row
    # wrapper. Same legibility backdrop trick as the files hint (the glyph can
    # overlay a long two-line title). `pointer-events: none` while hidden — an
    # INVISIBLE close target that tears a chat down on a stray corner click
    # would be a trap.
    CSS(".bt-side-close",
        "position" => "absolute", "top" => "3px", "right" => "6px",
        "color" => "var(--bw-text-faint)",
        "font-size" => "12px", "line-height" => "1",
        "padding" => "2px 4px", "border-radius" => "var(--bw-radius-sm)",
        "background" => "var(--bw-bg-subtle)",
        "opacity" => "0", "pointer-events" => "none",
        "transition" => "opacity 80ms, background 80ms, color 80ms"),
    # Reveal on the row wrapper too: the files hint is a SIBLING overlaying the
    # item, so hovering IT un-hovers the item — without the wrapper selector the
    # ✕ would flicker away while the pointer crosses the hint.
    CSS(".bt-side-item:hover .bt-side-close, .bt-side-chat-row:hover .bt-side-close",
        "opacity" => "1", "pointer-events" => "auto"),
    CSS(".bt-side-close:hover",
        "background" => "rgba(239,68,68,0.14)", "color" => "var(--bw-error)"),
    # The icons-only rail has no titles — a corner ✕ would overlay the icon
    # itself and misclicks would close chats; the rail is for switching only.
    CSS(".bt-sidebar.bt-collapsed .bt-side-close", "display" => "none"),
    # Shown when no chats are open yet.
    CSS(".bt-side-empty",
        "padding" => "10px 12px", "font-size" => "var(--bw-font-size-sm)",
        "color" => "var(--bw-text-muted)", "line-height" => "1.4"),

    # ── Per-chat file tree ──────────────────────────────────────────────────
    # The chat row and its file tree share ONE pill: opening flips
    # `.bt-tree-open`, which tints the whole wrapper so the tree visibly belongs
    # to the chat above it.
    CSS(".bt-side-chat",
        "display" => "flex", "flex-direction" => "column",
        "border-radius" => "var(--bw-radius-sm)",
        "transition" => "background 80ms"),
    CSS(".bt-side-chat.bt-tree-open",
        "background" => "var(--bw-bg-subtle)"),
    # The row wrapper anchors the files affordance: `position: relative` here
    # (NOT on the whole chat box) keeps the hint pinned to the ROW's bottom-right,
    # so it stays in place when the tree expands below.
    CSS(".bt-side-chat-row", "position" => "relative"),
    # Files affordance: a minimal icon+label tucked into the row's bottom-right
    # corner — no chip border / shadow / pill rounding, just text. Hidden until
    # the chat is hovered; ALWAYS shown while open so the collapse control stays
    # obvious.
    CSS(".bt-side-tree-hint",
        "position" => "absolute", "right" => "6px", "bottom" => "3px",
        "display" => "flex", "align-items" => "center", "gap" => "3px",
        "padding" => "0 3px",
        "font-size" => "var(--bw-font-size-2xs)", "font-weight" => "500", "line-height" => "1.3",
        "white-space" => "nowrap",
        "color" => "var(--bw-text-muted)",
        # Subtle backdrop so the floating label stays legible when it overlays
        # the title's text — matches the row's hover/open tint so it blends in.
        "background" => "var(--bw-bg-subtle)",
        "border-radius" => "var(--bw-radius-sm)",
        "cursor" => "pointer", "user-select" => "none",
        "opacity" => "0", "pointer-events" => "none",
        "transition" => "opacity 100ms, color 100ms"),
    CSS(".bt-side-chat:hover .bt-side-tree-hint, .bt-side-chat.bt-tree-open .bt-side-tree-hint",
        "opacity" => "1", "pointer-events" => "auto"),
    # Feedback on the affordance's own hover — just accent the text.
    CSS(".bt-side-tree-hint:hover",
        "color" => "var(--bw-accent)"),
    # The tree itself — hidden until the chat carries `.bt-tree-open`.
    CSS(".bt-side-tree-wrap", "display" => "none"),
    CSS(".bt-side-chat.bt-tree-open > .bt-side-tree-wrap", "display" => "block"),
    CSS(".bt-tree",
        "display" => "flex", "flex-direction" => "column", "padding" => "2px 0 6px 0"),
    CSS(".bt-tree-search",
        "margin" => "2px 8px 6px 8px", "padding" => "4px 8px", "font-size" => "var(--bw-font-size-sm)",
        "border" => "1px solid var(--bw-border)", "border-radius" => "5px",
        "background" => "var(--bw-bg)", "color" => "var(--bw-text, #111827)",
        "outline" => "none"),
    CSS(".bt-tree-search:focus", "border-color" => "var(--bw-accent, #2563eb)"),
    CSS(".bt-tree-scroll",
        "max-height" => "42vh", "overflow-y" => "auto", "overflow-x" => "hidden"),
    CSS(".bt-tree-rows", "display" => "flex", "flex-direction" => "column"),
    CSS(".bt-tree-row",
        "display" => "flex", "align-items" => "center", "gap" => "4px",
        "padding" => "2px 8px 2px 4px", "font-size" => "var(--bw-font-size-sm)", "line-height" => "1.5",
        "cursor" => "pointer", "white-space" => "nowrap",
        "color" => "var(--bw-text, #111827)"),
    CSS(".bt-tree-row:hover", "background" => "var(--bt-hover, rgba(0,0,0,0.05))"),
    CSS(".bt-tree-arrow",
        "flex" => "0 0 auto", "width" => "10px", "font-size" => "8px",
        "color" => "var(--bw-text-muted)", "text-align" => "center"),
    # Shrink weights, and they are the whole fix for "search hits are
    # unreadable". Flexbox shrinks items in PROPORTION to their content width,
    # so a 40-char directory kept most of the row while the 9-char filename next
    # to it collapsed to "z…" — backwards, since the filename is what you
    # searched for. A shrink factor of 1 against 9999 means the path gives up
    # all of its width before the name gives up any.
    CSS(".bt-tree-label",
        "flex" => "0 1 auto", "min-width" => "0",
        "overflow" => "hidden", "text-overflow" => "ellipsis"),
    CSS(".bt-tree-dir > .bt-tree-label", "font-weight" => "500"),
    CSS(".bt-tree-relpath",
        "flex" => "0 9999 auto", "min-width" => "0",
        "margin-left" => "6px", "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)",
        "overflow" => "hidden", "text-overflow" => "ellipsis"),
    # ⤓ download affordance: right-anchored, revealed on row hover.
    CSS(".bt-tree-download, .bt-tree-explore",
        "flex" => "0 0 auto", "margin-left" => "auto",
        "padding" => "0 4px", "font-size" => "var(--bw-font-size-sm)", "line-height" => "1",
        "color" => "var(--bw-text-muted)",
        "opacity" => "0", "transition" => "opacity 80ms, color 80ms"),
    CSS(".bt-tree-row:hover .bt-tree-download, .bt-tree-row:hover .bt-tree-explore", "opacity" => "1"),
    CSS(".bt-tree-download:hover, .bt-tree-explore:hover", "color" => "var(--bw-accent)"),
    CSS(".bt-tree-empty",
        "padding" => "4px 12px", "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    # A folder (or the index) that could not be listed: why, muted, and a Retry.
    CSS(".bt-tree-failed-why",
        "flex" => "0 1 auto", "min-width" => "0", "overflow" => "hidden", "text-overflow" => "ellipsis",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-tree-retry",
        "flex" => "0 0 auto", "margin-left" => "auto", "padding" => "0 4px",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-accent)"),
    # No trees / hint in the collapsed icon rail.
    CSS(".bt-sidebar.bt-collapsed .bt-side-tree-wrap", "display" => "none"),
    CSS(".bt-sidebar.bt-collapsed .bt-side-tree-hint", "display" => "none"),

    # Only for the phone's open sidebar (below).
    CSS(".bt-side-backdrop", "display" => "none"),

    # Phone: the icon rail, for switching chats only. No ✕ on it: a phone keeps
    # `:hover` on what was tapped last, so the ✕ showed on the icon itself, and
    # every few taps closed (and shut down) the chat meant to be opened. The
    # sidebar's toggle opens the whole sidebar over the page instead
    # (`bt-side-open`), where each row has its name and a ✕ of its own.
    CSS("@media $(PHONE_MEDIA)",
        CSS(".bt-sidebar",  "width" => "56px"),
        CSS(".bt-side-resize", "display" => "none"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-name", "display" => "none"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-item", "justify-content" => "center"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-close", "display" => "none"),
        # The group labels as hairlines, as in the collapsed rail.
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-group",
            "font-size" => "0", "padding" => "0", "height" => "1px",
            "margin" => "6px 12px", "background" => "var(--bw-border)"),
        # Same story for the "No open chats yet. Open one from the
        # dashboard" empty state: a 56px column has no room for a sentence.
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-empty", "display" => "none"),
        # No search in the rail either; the open sidebar has it.
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-search-row", "display" => "none"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-header",
            "flex-direction" => "column-reverse", "justify-content" => "center", "padding" => "0 0 6px"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-navs", "flex-direction" => "column"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-results", "display" => "none"),
        CSS(".bt-sidebar:not(.bt-side-open) .bt-side-chats.bt-side-searching", "display" => "flex"),
        # The per-chat "▾ files" affordance is absolutely positioned at the
        # row's bottom-right; in the 56px icon rail it overlays the chat icon.
        # The explicit `.bt-collapsed` path hides it (above) — the responsive
        # 56px path must too, or a narrow window shows the menu over the icon.
        CSS(".bt-side-tree-hint", "display" => "none"),
        CSS(".bt-side-tree-wrap", "display" => "none"),

        # The open sidebar, over the page. The rail's 56px stay in the layout,
        # so nothing behind it moves. These come after the `.bt-collapsed`
        # rules on purpose: a phone that once collapsed the sidebar still gets
        # the whole one here.
        CSS(".bt-sidebar.bt-side-open",
            "position" => "fixed", "top" => "0", "bottom" => "0", "left" => "0",
            "width" => "min(300px, 85vw)", "z-index" => "900",
            "box-shadow" => "var(--bt-shadow-lg, 0 8px 32px rgba(0,0,0,0.25))"),
        # The rail's place: its 56px and its 1px border, kept by the stage
        # beside it.
        CSS(".bt-sidebar.bt-side-open ~ .bt-stage", "margin-left" => "57px"),
        CSS(".bt-sidebar.bt-side-open ~ .bt-side-backdrop",
            "display" => "block", "position" => "fixed", "inset" => "0", "z-index" => "899",
            "background" => "rgba(15,23,42,0.35)"),
        CSS(".bt-sidebar.bt-side-open .bt-side-header",
            "flex-direction" => "row", "justify-content" => "space-between", "padding" => "0 8px 4px"),
        CSS(".bt-sidebar.bt-side-open .bt-side-navs", "flex-direction" => "row"),
        CSS(".bt-sidebar.bt-side-open .bt-side-name", "display" => "-webkit-box"),
        # Room on the right for the ✕, so a long title never runs under it.
        CSS(".bt-sidebar.bt-side-open .bt-side-item",
            "justify-content" => "flex-start", "padding-right" => "44px"),
        CSS(".bt-sidebar.bt-side-open .bt-side-item.bt-side-nav",
            "justify-content" => "center", "padding" => "0"),
        CSS(".bt-sidebar.bt-side-open .bt-side-group",
            "font-size" => "var(--bw-font-size-xs)", "padding" => "10px 12px 4px", "height" => "auto",
            "margin" => "0", "background" => "none"),
        CSS(".bt-sidebar.bt-side-open .bt-side-empty", "display" => "block"),
        # A finger-sized ✕ at the row's right edge, away from the icon.
        CSS(".bt-sidebar.bt-side-open .bt-side-close",
            "display" => "block", "top" => "50%", "right" => "6px", "transform" => "translateY(-50%)",
            "font-size" => "14px", "padding" => "9px 11px")),
    # No hover on a touch screen: in the open sidebar the ✕ is simply there.
    CSS("@media $(PHONE_MEDIA) and (hover: none)",
        CSS(".bt-sidebar.bt-side-open .bt-side-close", "opacity" => "1", "pointer-events" => "auto")),
)

# ── Unified App ────────────────────────────────────────────────────────────
# Single Bonito App that owns the whole site. The sidebar always shows on
# the left; the main area swaps between the dashboard and a project's chat
# based on `current_view::Observable{String}`. "" → dashboard; otherwise →
# the project id (looked up in state.chat_models).

const UnifiedShellStyles = Bonito.Styles(
    CSS("html, body",
        "height" => "100%", "margin" => "0", "padding" => "0",
        "overflow" => "hidden",
        # Light off-white surrounding the centered chat column on wide monitors —
        # subtle, just enough that the app reads as a contained surface
        # instead of dissolving into the page bg. Match the dashboard's bg
        # variable so theming stays in one place.
        "background" => "var(--bw-bg, #fafaf9)"),
    # Width tokens for the chat/dashboard column. `--bt-main-max` is the bounded,
    # centered width when the plotpane is CLOSED — chosen so home / a plotpane-less
    # chat look identical to the old centered 1600px shell (1600 − 200px sidebar =
    # 1400px). `--bt-main-min` is the floor the chat shrinks to once the plotpane
    # has eaten all the surrounding whitespace and reached the "left wall".
    CSS(":root",
        "--bt-main-max" => "1400px",
        "--bt-main-min" => "480px"),
    # Full-viewport shell — NO centered cap. The centering moved down to `.bt-main`
    # so the plotpane (a `.bt-stage` child, sibling of `.bt-main`) can extend past
    # the chat into the right-hand whitespace the old centered shell used to waste.
    CSS(".bt-shell",
        # 100dvh, not 100vh (mobile URL-bar safe).
        "height"    => "100dvh",
        "display"   => "flex", "flex-direction" => "row",
        "background"   => "var(--bw-bg)",
        # Root font for the WHOLE shell. Without this only `.bt-dash` carried a
        # font-family and everything else (sidebar, loading/error cards, chat)
        # fell back to the browser default — i.e. Times serif. A modern system
        # stack renders cleanly on every OS with no web-font fetch.
        "font-family" => "system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', Arial, sans-serif",
        "color"        => "var(--bw-text)",
        "-webkit-font-smoothing" => "antialiased"),
    # Everything to the right of the sidebar: the chat/dashboard column plus the
    # plotpane. Fills the viewport minus the sidebar; `.bt-main` centers within
    # whatever horizontal space the plotpane leaves it.
    CSS(".bt-stage",
        "flex" => "1 1 auto", "min-width" => "0",
        "display" => "flex", "flex-direction" => "row",
        # Positioning context for the narrow-viewport plotpane overlay.
        "position" => "relative",
        "overflow" => "hidden"),
    # The chat / dashboard column. `flex: 0 1 max` + `margin: 0 auto` ⇒ it caps at
    # `--bt-main-max` and sits centered in the free space when the plotpane is
    # closed (identical to the old look). As the plotpane grows, the free space
    # shrinks so the column slides left; once the free space is gone it shrinks
    # down to `--bt-main-min` — the two-stage "slide then shrink at the wall".
    # Side borders give the contained-surface frame the shell used to provide.
    # The side lines are inset shadows, not borders: inside a workspace pane the
    # column takes the pane's full width, and borders on top of it ran 2px past
    # the window's right edge, where the stage clipped the right one away.
    # Shadows take no space, so the column keeps exactly the pane's width.
    CSS(".bt-main",
        "flex" => "0 1 var(--bt-main-max)",
        "min-width" => "var(--bt-main-min)",
        "margin" => "0 auto",
        "position" => "relative",
        "display" => "flex", "flex-direction" => "column",
        "overflow" => "hidden",
        "box-shadow" => "inset 1px 0 var(--bw-border), inset -1px 0 var(--bw-border)"),
    # Mobile: drop the 480px desktop floor that keeps the chat readable on
    # split screens. On a 393px-wide phone the floor forces .bt-main to
    # 480px so the chat pane runs ~143px off the right edge of the viewport
    # — header, messages, input and toolbar all shift right and clip. Let
    # the column shrink to whatever the viewport gives us (sidebar takes
    # 56px, the chat gets the rest).
    CSS("@media (max-width: 640px)",
        CSS(":root", "--bt-main-min" => "0px"),
        CSS(".bt-main", "min-width" => "0")),

    # ── Keep-alive view stack ────────────────────────────────────────────────
    # The dashboard and every opened chat are all mounted at once and stacked on
    # top of each other (absolute inset:0). Hidden chats keep their layout tree
    # behind content-visibility:hidden: display:none discarded it, so returning
    # to an unchanged chat rebuilt thousands of highlighted spans.
    CSS(".bt-main-views",
        "position" => "relative",
        "flex" => "1 1 auto", "min-height" => "0", "min-width" => "0"),
    CSS(".bt-view",
        "position" => "absolute", "inset" => "0",
        "display" => "flex", "flex-direction" => "column", "min-width" => "0"),
    # Hidden until the nav handler shows it (a fresh window opens on Home).
    CSS(".bt-view-settings", "display" => "none"),
    # The chats container is just a positioning context; its panes are the
    # absolutely-positioned, individually-toggled children. It is stacked ON TOP
    # of the dashboard (later in DOM), so it MUST be click-transparent — otherwise
    # the empty container (all panes hidden on home) swallows every click meant
    # for the dashboard beneath it. Only a visible pane re-enables pointer events.
    CSS(".bt-view-chats", "display" => "block", "pointer-events" => "none"),
    CSS(".bt-chatpane",
        "position" => "absolute", "inset" => "0",
        "display" => "none", "flex-direction" => "column", "min-width" => "0",
        "pointer-events" => "auto"),
    CSS(".bt-chatpane[aria-hidden=false]", "display" => "flex"),
    # The error of a chat that failed to render.
    CSS(".bt-chatpane > .backtrace", "margin" => "0", "padding" => "var(--bw-space-4)",
        "overflow" => "auto", "background" => "var(--bw-bg)"),
    # The chat, in a pane it shares with widgets.
    CSS(".bt-chat-beside", "flex" => "1 1 auto", "min-height" => "0", "min-width" => "0",
        "display" => "flex", "flex-direction" => "column", "background" => "var(--bw-bg)"),
    CSS("@supports (content-visibility: hidden)",
        CSS(".bt-chatpane[aria-hidden=true]", "display" => "flex",
            "content-visibility" => "hidden", "pointer-events" => "none")),
    # Overlay sits on top (loading / unknown card). Click-through when empty so
    # it never blocks the chat behind it; its card re-enables pointer events.
    CSS(".bt-view-overlay",
        "position" => "absolute", "inset" => "0",
        "pointer-events" => "none"),
    CSS(".bt-view-overlay .bt-loading-wrap, .bt-view-overlay .bt-empty",
        "pointer-events" => "auto"),
    # The loading card doubles as the chat's mount curtain (phases 2/3, see
    # chat_waiting_view): full height + opaque so the pane's initial geometry
    # churn (estimate→measured heights, image mounts, scrollbar pumping)
    # never shows around or below the card. The wrap stays a PLAIN block, so
    # `.bt-loading`'s flex centering is inert and the card hugs the top —
    # the same spot across all phases.
    CSS(".bt-view-overlay .bt-loading-wrap",
        "height" => "100%",
        "background" => "var(--bw-bg)",
        "transition" => "opacity 200ms ease"),
    # Hidden-until-onload: a card over an already-settled pane (kept-alive
    # revisit) is dismissed before it ever paints.
    CSS(".bt-loading-wrap.bt-loading-pending",
        "visibility" => "hidden"),
    # The settle fade — mirrors the old curtain reveal.
    CSS(".bt-loading-wrap.bt-loading-hide",
        "opacity" => "0", "pointer-events" => "none"),
)

# Per-session bring-up bookkeeping for the loading view. `inflight` holds the
# project ids that currently have a `ensure_project_session!` task running (so
# re-renders don't spawn duplicates); `errors` holds the last bring-up failure
# message per id (gates re-kicking AND drives the error card); `retry` is an
# Observable a "Try again" click notifies with the id to retry.
struct LoadingState
    inflight :: Set{String}
    errors   :: Dict{String,String}
    retry    :: Observable{String}
    # Bumped when a bring-up finishes or is retried: the overlay re-evaluates
    # for the CURRENT view. Never re-notify `current_view` for this: that
    # broadcasts a navigation to the browser, and if the user clicked away
    # while the bring-up ran, the stale pid lands after their (un-echoed)
    # local change and the browser shows the chat while the server says Home.
    settled  :: Observable{Int}
end
LoadingState() = LoadingState(Set{String}(), Dict{String,String}(), Observable(""), Observable(0))
settled!(ls::LoadingState) = safe_set!(ls.settled, ls.settled[] + 1)

# Loading screen for a project whose ChatModel isn't cached yet. Replaces the
# old bare "Starting chat for X…" text, which had two problems: it never
# changed once shown (so a chat that finished bringing up AFTER you navigated
# stayed stuck on the text until you clicked away and back), and it span
# forever for projects whose worker was offline (the model never builds).
#
# This view depends on `state.workers`, so it re-renders on every worker
# status change — giving us, for free, the offline message AND a re-attempt
# when the worker comes (back) online. When a bring-up task finishes it bumps
# `ls.settled`, so `unified_main`'s overlay `map` re-evaluates for whatever the
# current view is by then and swaps to the now-cached chat.
#
# The state machine (per project id, see `LoadingState`):
#   offline worker        → "worker is offline" card (no task, no spinner)
#   last attempt errored  → error card + "Try again" (no auto-retry — that
#                            would be a tight failure loop)
#   a task is in flight   → spinner
#   otherwise             → spawn ONE bring-up task, show spinner
struct ChatLoadingView
    state        :: ServerState
    pid          :: String
    current_view :: Observable{String}
    ls           :: LoadingState
end

# A component, so the card's `map(session, state.workers)` belongs to the
# subsession the overlay renders it in, and ends when the overlay re-renders: a
# plain function's map lived on the tab's session, one more listener on every
# worker change for each render.
function Bonito.jsrender(session::Bonito.Session, v::ChatLoadingView)
    (; state, pid, current_view, ls) = v
    # The spinner is a STABLE sibling, rendered once OUTSIDE the reactive `body`
    # below. If it lived inside the `map`, every `state.workers` notify during
    # bring-up would recreate the element and restart its CSS rotation from 0° —
    # the classic "the spinner doesn't spin". Offline/error branches are a
    # message, which puts `bt-loading-done` on the card to hide the spinner.
    spinner = DOM.div(class = "bt-loading-spinner")
    view = map(session, state.workers) do workers
        p = get(state.projects[], pid, nothing)
        p === nothing && return (DOM.div("Unknown project: $pid";
                                         class = "bt-empty bt-loading-msg",
                                         style = Styles("padding" => "40px")), true)
        w      = get(workers, p.worker_id, nothing)
        wname  = w === nothing ? p.worker_id : w.name
        online = w !== nothing && isopen(w)
        if !online
            return (DOM.div(
                DOM.div("⚠"; class = "bt-loading-glyph"),
                DOM.div("Worker is offline"; class = "bt-loading-title"),
                DOM.div("$(p.name) lives on $(wname), which isn't connected " *
                        "right now. Start that worker to open this chat.";
                        class = "bt-loading-sub");
                class = "bt-loading-msg"), true)
        end
        if haskey(ls.errors, pid)
            return (DOM.div(
                DOM.div("⚠"; class = "bt-loading-glyph"),
                DOM.div("Couldn't open $(p.name)"; class = "bt-loading-title"),
                DOM.div(ls.errors[pid]; class = "bt-loading-sub"),
                DOM.div("Try again";
                        class   = "bw-btn bw-btn-secondary",
                        style   = Styles("margin-top" => "6px"),
                        onclick = js"() => $(ls.retry).notify($(pid))");
                class = "bt-loading-msg"), true)
        end
        # Gate the bring-up on the chat still being the one on screen (T5): a
        # worker change can re-run this after the user navigated away (or closed
        # the chat via ✕), and that re-run must not respawn the claude
        # subprocess for a chat the user already closed. T1's funnel also
        # collapses genuine duplicate bring-ups, but this stops the spurious
        # kick at the source.
        if current_view[] == pid &&
           !(pid in ls.inflight) && !haskey(state.chat_models, pid)
            push!(ls.inflight, pid)
            proj = p
            @async begin
                try
                    ensure_project_session!(state, proj)
                catch e
                    ls.errors[pid] = sprint(showerror, e)
                    @warn "loading: chat bring-up failed" project = proj.name exception = e
                finally
                    delete!(ls.inflight, pid)
                    settled!(ls)   # re-render: show chat, or the error card
                end
            end
        end
        (DOM.div(
            DOM.div("Opening $(p.name)…"; class = "bt-loading-title"),
            DOM.div("Connecting to $(wname) and restoring the conversation…";
                    class = "bt-loading-sub");
            class = "bt-loading-text"), false)
    end
    body = map(first, session, view)
    card_class = map(((_, done),) -> done ? "bt-loading bt-loading-done" : "bt-loading", session, view)
    return Bonito.jsrender(session,
        DOM.div(DOM.div(spinner, body; class = card_class); class = "bt-loading-wrap"))
end

# Phase 2 of the load screen: the card for a chat whose ChatModel IS cached
# but whose pane hasn't shown its first rows yet. ONE card (identical
# classes/geometry to `ChatLoadingView`'s) stays up from click to the
# first rows, and only its sub-text changes:
#
#   "Connecting to <worker>…"   ChatLoadingView, while the model is built
#   "Loading the chat…"         this card, pane DOM shipping + mounting
#
# The chat module ends it: `markReady` (bonitoagents.js) dispatches a
# `bt-chat-settled` window event carrying the pane pid once the transcript
# shows its rows (the pane arrives with them), and mirrors it as a
# `data-bt-settled` flag on the `.bt-chatpane`, so a card that mounts AFTER
# the event (kept-alive revisit, rapid navigation) reads it synchronously.
#
# A struct + jsrender (not a plain function) for the same reason as
# ChatPaneRef below: `Bonito.onload` must register against the SUBSESSION
# that renders this card (the overlay re-renders one per `current_view`
# change) — registered on the parent session, whose document loaded long
# ago, the mount hook would never fire.
struct ChatWaitingView
    state :: ServerState
    pid   :: String
end

function Bonito.jsrender(session::Bonito.Session, v::ChatWaitingView)
    p     = get(v.state.projects[], v.pid, nothing)
    title = p === nothing ? "Opening chat…" : "Opening $(p.name)…"
    wrap  = DOM.div(
        DOM.div(
            DOM.div(class = "bt-loading-spinner"),
            DOM.div(title; class = "bt-loading-title"),
            DOM.div("Loading the chat…"; class = "bt-loading-sub");
            class = "bt-loading");
        # Starts hidden (`bt-loading-pending`): navigating back to an
        # already-settled pane must not flash a loading card. The onload
        # below either keeps it hidden and bails, or reveals it.
        class = "bt-loading-wrap bt-loading-pending",
        dataWaitingFor = v.pid)
    Bonito.onload(session, wrap, js"""(wrap) => {
        const pid = wrap.dataset.waitingFor;
        const pane = document.querySelector(
            '.bt-chatpane[data-pane-pid="' + pid + '"]');
        let cap = null;
        const hide = () => {
            window.removeEventListener('bt-chat-settled', onSettled);
            if (cap) clearTimeout(cap);
            wrap.classList.add('bt-loading-hide');
            setTimeout(() => { wrap.style.display = 'none'; }, 250);
        };
        const onSettled = (e) => { if (e.detail === pid) hide(); };
        if (pane && pane.dataset.btSettled) {       // kept-alive revisit
            wrap.style.display = 'none';
            return;
        }
        wrap.classList.remove('bt-loading-pending');
        window.addEventListener('bt-chat-settled', onSettled);
        // Failsafe: a pane that dies during render must not leave an opaque
        // overlay forever. The chat shows its rows as soon as it mounts, so
        // this only fires when something is genuinely broken.
        cap = setTimeout(hide, 15000);
    }""")
    return Bonito.jsrender(session, wrap)
end

# Max number of chat panes kept mounted (DOM-preserved) at once. Beyond this,
# the least-recently-viewed chat's pane is dropped — its live embeds tear down
# and re-delegate on the next visit. Generous enough that normal back-and-forth
# between a handful of chats never re-renders anything.
const KEEP_ALIVE_CAP = 6

# A stable, per-pid handle the chat-pane KeyedList renders. Memoized per session
# (see `unified_main`) so the SAME object is handed to KeyedList across renders,
# and the pane's DOM — with its live embeds, scroll position, and per-app
# collapse state — is preserved across navigation. That preservation IS the
# "resident per-chat state" requirement: switching chats just hides/shows panes.
struct ChatPaneRef
    state    :: ServerState
    pid      :: String
    # The window's plotpane handle, passed down from unified_app via
    # unified_main. ChatPaneRef is where the per-session ChatModel view is
    # created, so this is where the window-scoped pane attaches to it.
    plotpane :: Union{Nothing,PlotPane}
    # The window, when widgets are pinned next to the chat: the pane is then a
    # workspace of the chat and them. Otherwise `nothing`, and just the chat.
    widgets  :: Union{Nothing,WidgetWindow}
end

# What a chat's pane holds. A chat that fails to render shows its error here, IN
# its pane. Caught further up, the error would replace the pane, and nothing
# hides it then: it covered the dashboard and every other chat of the window.
# A component, so the pane renders it once: a node rendered a second time loses
# its `Styles`.
struct ChatPaneContent
    pane :: ChatPaneRef
end

Bonito.jsrender(session::Bonito.Session, c::ChatPaneContent) =
    Bonito.handle_render_error(() -> Bonito.jsrender(session, chatpane_content(session, c.pane)), session)

# The chat, next to its widgets when it has some.
function chatpane_content(session::Bonito.Session, r::ChatPaneRef)
    model = get(r.state.chat_models, r.pid, nothing)
    # The flex sizing is load-bearing: the chat shell (.bt-app) is height:100%,
    # so the wrapper must be a flex column that fills, or the chat collapses.
    inner = if model === nothing
        DOM.div()
    else
        # Make the per-session view HERE (rather than letting
        # jsrender(::ChatModel) do it) so the window's plotpane can ride
        # along — chat command handlers reach it as `model.plotpane`.
        view = copy(model, session, r.state)
        view.plotpane = r.plotpane
        DOM.div(view; style = Styles("flex" => "1 1 auto", "min-height" => "0",
                                     "display" => "flex", "flex-direction" => "column"))
    end
    r.widgets === nothing && return inner
    return widget_workspace(session, r.widgets, BesideChat(r.pid),
                            [Panel("chat", DOM.div(inner; class = "bt-chat-beside"); label = "Chat")])
end

# Render one kept-alive chat pane. The pane is absolutely positioned to fill the
# view area and toggled visible/hidden by the nav handler (see `unified_main`),
# never re-rendered.
function Bonito.jsrender(session::Bonito.Session, r::ChatPaneRef)
    pane = DOM.div(ChatPaneContent(r); class = "bt-chatpane", dataPanePid = r.pid,
                   var"aria-hidden" = "true", inert = true)
    # Self-initialize visibility on mount: a pane the KeyedList adds while its
    # chat is ALREADY the active view must reveal itself (the nav handler ran
    # before this pane existed). We read the active pid from the container's
    # data attribute rather than interpolating the parent-session `current_view`
    # Observable — interpolating a parent Observable into a KeyedList child's JS
    # triggers "Key not found"/null.notify, because the child renders in a
    # different session (see feedback_keyedlist_child_session_observable).
    Bonito.onload(session, pane, js"""(el) => {
        const root = el.closest('.bt-main-views');
        const active = root ? (root.dataset.activeView || '') : '';
        const visible = el.dataset.panePid === active;
        el.setAttribute('aria-hidden', String(!visible));
        el.inert = !visible;
        const messages = el.querySelector('.bt-messages');
        const chat = messages?.__bt_chat;
        if (chat) visible ? chat.onShown() : chat.onHidden();
        // No transcript (its render failed): no rows for the load card to wait for.
        if (!messages) {
            el.dataset.btSettled = '1';
            window.dispatchEvent(new CustomEvent('bt-chat-settled', {detail: el.dataset.panePid}));
        }
    }""")
    Bonito.jsrender(session, pane)
end

# The `current_view` of the Settings page. Every other value is "" (Home), a
# widget's page (`widget_view`) or a project id, which is 8 hex digits, so they
# cannot collide.
const SETTINGS_VIEW = "settings"

# Render the main panel given the current view + the bonito session. Pulled out
# so unified_app's body stays small.
#
# Keep-alive architecture (replaces the old `map(current_view)` node-swap, which
# tore the whole panel down on every navigation): the dashboard and every opened
# chat are mounted SIMULTANEOUSLY and only their visibility is toggled. This (a)
# preserves per-chat DOM/embeds/collapse state across navigation and (b) stops
# the `null.bonitoKeyedList` flood — the dashboard's KeyedLists are never torn
# down mid-update because the dashboard is never unmounted.
function unified_main(session::Bonito.Session, state::ServerState,
                      current_view::Observable{String}, ls::LoadingState,
                      pane::Union{Nothing,PlotPane} = nothing)
    # ── Dashboard pane: rendered ONCE, mounted forever ──────────────────────
    progress = pane === nothing ? nothing : pane.progress
    dash_pane = DOM.div(
        page_phase(() -> dashboard_dom(session, state; current_view = current_view, progress = progress), :dashboard);
        class = "bt-view bt-view-dash")
    # The Settings page, the same way: rendered once, shown while
    # `current_view == SETTINGS_VIEW`.
    settings_pane = DOM.div(
        page_phase(() -> settings_dom(session, state; current_view = current_view, progress = progress), :settings);
        class = "bt-view bt-view-settings")

    # ── Chat panes: one per opened chat, DOM-preserved via KeyedList ────────
    # `alive` is the LRU-ordered list of pids whose pane stays mounted. Memoized
    # ChatPaneRefs (same object per pid) give KeyedList a stable identity so it
    # preserves rather than rebuilds. A pid that's no longer cached (chat closed)
    # drops out of the list ⇒ KeyedList detaches its pane.
    #
    # A chat gets its pane anew when the first widget is pinned next to it. The
    # pane then stays one with room for widgets until it is closed, so removing
    # the last one does not load the chat again.
    alive = Observable(String[])
    window = WidgetWindow(state, current_view, progress === nothing ? Observable{Any}(BUSY_IDLE) : progress)
    panes = Dict{String,ChatPaneRef}()
    function ref(pid)
        r = get(panes, pid, nothing)
        beside = !isempty(widgets_at(widget_board(state), BesideChat(pid)))
        r === nothing || r.widgets !== nothing || !beside || (r = nothing)
        return panes[pid] = something(r, ChatPaneRef(state, pid, pane, beside ? window : nothing))
    end
    chatpanes_obs = map(session, alive, state.widgets.boards) do pids, _
        filter!(kv -> first(kv) in pids, panes)
        # LRU order chooses what to evict, not where panes sit in the DOM.
        # Reordering these absolutely stacked panes on every navigation moves
        # their fragments, resets scrolling and forces another full layout.
        ChatPaneRef[ref(pid) for pid in sort(pids) if haskey(state.chat_models, pid)]
    end
    chats_host = DOM.div(KeyedList(chatpanes_obs; key = r -> r.widgets === nothing ? r.pid : r.pid * "+widgets");
                         class = "bt-view bt-view-chats")

    # ── Overlay: the single, continuous load screen ──────────────────────────
    # Model not cached yet → `ChatLoadingView` (kicks the bring-up and bumps
    # `ls.settled` when it is done → we re-enter). Model cached →
    # `ChatWaitingView`: cached ≠ pixels ready — the pane still has to
    # ship, mount, and settle, and the overlay must hold the SAME card up
    # until the chat module's settle events dismiss it. (It used to go
    # display:none here, exposing ~1s of bare background before the
    # now-removed per-chat curtain painted.)
    overlay = map(session, current_view, ls.settled) do pid, _
        p = get(state.projects[], pid, nothing)
        if isempty(pid) || pid == SETTINGS_VIEW || is_widget_view(pid)
            DOM.div(; style = Styles("display" => "none"))
        elseif p !== nothing && !visible(state, p)
            # Someone else's chat: a member sees their own only.
            DOM.div("Unknown project: $pid"; class = "bt-empty",
                    style = Styles("padding" => "40px"))
        elseif haskey(state.chat_models, pid)
            # The wrapper div keeps this branch a Node (like the others) so
            # Bonito renders it directly; height:100% hands the overlay's
            # full height down to the card's `.bt-loading-wrap`.
            DOM.div(ChatWaitingView(state, pid);
                    style = Styles("height" => "100%"))
        elseif haskey(state.projects[], pid)
            DOM.div(ChatLoadingView(state, pid, current_view, ls);
                    style = Styles("height" => "100%"))
        else
            DOM.div("Unknown project: $pid"; class = "bt-empty",
                    style = Styles("padding" => "40px"))
        end
    end
    overlay_pane = DOM.div(overlay; class = "bt-view-overlay")

    # ── Navigation → promote to most-recently-used + evict beyond the cap ────
    on(session, current_view) do pid
        (isempty(pid) || !haskey(state.chat_models, pid)) && return
        cur = alive[]
        (!isempty(cur) && cur[end] == pid) && return     # already MRU, no churn
        keep = vcat(filter(!=(pid), cur), pid)
        length(keep) > KEEP_ALIVE_CAP && (keep = keep[(end - KEEP_ALIVE_CAP + 1):end])
        alive[] = keep
    end
    # Closing a chat (✕ → stop_session!) evicts its ChatModel and fires
    # chat_signal — prune the pane NOW so the dead chat's DOM (and its
    # embeds) is dropped immediately, not at the next navigation. The
    # `chatpanes_obs` filter would skip it on the next `alive` change
    # anyway; this makes the change happen.
    on(session, state.chat_signal) do _
        cur = alive[]
        keep = filter(pid -> haskey(state.chat_models, pid), cur)
        # A chat model deleted and RE-ADDED while its chat is on screen (the old
        # worker move did this) is pruned out of `alive` by the delete edge
        # (filter above); the re-add edge must put it back, or its pane never
        # re-materialises: it stays the current view but renders blank.
        # `current_view` is cleared to "" on a real close, so this only revives a
        # chat that's genuinely live again, never an intentionally closed one.
        cv = current_view[]
        (!isempty(cv) && haskey(state.chat_models, cv) && !(cv in keep)) && push!(keep, cv)
        keep == cur || (alive[] = keep)
        # The chat on screen lost its model while this tab showed it: its pane is
        # gone, and the overlay still holds the hidden card of a settled pane, so
        # without this the view stayed blank until the next click. Closed with ✕
        # (in another tab; this one's ✕ already went home): home, like there.
        # Closed by the server (the cap on live agents, `note_bound!`): the
        # overlay again, whose loading card brings it back up.
        if cv in cur && !haskey(state.chat_models, cv)
            p = get(state.projects[], cv, nothing)
            # Deleted is the same as closed here: nothing to bring back up.
            (p === nothing || p.dismissed) ? (current_view[] = "") : settled!(ls)
        end
    end

    container = DOM.div(dash_pane, settings_pane, widget_pages(session, window), chats_host, overlay_pane;
                        class = "bt-main-views")

    # Visibility: pure DOM toggling (no re-render, no teardown). Sets the active
    # pid on the container (so a freshly-added pane can self-init via its onload)
    # and shows the matching chat pane / the dashboard. Interpolating only
    # `current_view` here is safe — this runs in the PARENT session that owns the
    # container; it never crosses into a KeyedList child subsession.
    Bonito.onjs(session, current_view, js"""(pid) => {
        const root = document.querySelector('.bt-main-views');
        if (!root) return;
        root.dataset.activeView = pid || '';
        const dash = root.querySelector('.bt-view-dash');
        if (dash) dash.style.display = (!pid) ? 'flex' : 'none';
        const settings = root.querySelector('.bt-view-settings');
        if (settings) settings.style.display = (pid === $(SETTINGS_VIEW)) ? 'flex' : 'none';
        const widgets = root.querySelector('.bt-view-widgets');
        if (widgets) widgets.style.display = (pid || '').startsWith('widget:') ? 'block' : 'none';
        for (const p of root.querySelectorAll('.bt-widgetpane'))
            p.style.display = p.dataset.panePid === pid ? 'flex' : 'none';
        // Per-pane visibility + an `onShown` ping on the one we just
        // revealed. The ping lets BonitoChat re-anchor to the bottom on
        // each open while followMode is on (user was at the bottom), and
        // preserves the user's scroll position otherwise. Without this,
        // a kept-alive pane keeps the scrollTop the browser had when we
        // hid it — fine when the user had scrolled up to read history,
        // but stale ("missing the latest message") when they had been
        // following the conversation. Brand-new chats use this same
        // path: followMode defaults true on construction, so first open
        // also lands at the bottom even if the initial mount's scroll
        // attempts raced against late image / virtual-scroll measuring.
        const panes = [...root.querySelectorAll('.bt-view-chats .bt-chatpane')];
        // Read the outgoing pane's anchor before changing any layout state.
        for (const p of panes) {
            const wasVisible = p.getAttribute('aria-hidden') !== 'true';
            const visible    = (p.dataset.panePid === pid);
            // Hiding edge: snapshot before skipping the pane's contents.
            if (wasVisible && !visible) {
                const msgs = p.querySelector('.bt-messages');
                const chat = msgs && msgs.__bt_chat;
                if (chat && typeof chat.onHidden === 'function') chat.onHidden();
            }
        }
        for (const p of panes) {
            const visible = p.dataset.panePid === pid;
            const wasVisible = p.getAttribute('aria-hidden') !== 'true';
            p.setAttribute('aria-hidden', String(!visible));
            p.inert = !visible;
            if (visible && !wasVisible) {
                const msgs = p.querySelector('.bt-messages');
                const chat = msgs && msgs.__bt_chat;
                if (chat && typeof chat.onShown === 'function') chat.onShown();
            }
        }
    }""")
    return container
end

# BonitoAgents logo family (see bonito-logos/README.md for the design notes).
# The SVG doubles as the favicon — every evergreen browser accepts
# `<link rel="icon" type="image/svg+xml">`; the 32px PNG is for iOS home screens.
logo_svg()    = bonito_asset("logo", "bonitoagents-light.svg")
favicon_svg() = logo_svg()
favicon_png() = bonito_asset("logo", "bonitoagents-light-32.png")

# The iOS home-screen icon is separate from App's browser tab icon.
function touch_icon_onload(session::Bonito.Session, node)
    png_url = Bonito.url(session, favicon_png())
    Bonito.onload(session, node, js"""(el) => {
        const ensure = (rel, type, href) => {
            let link = document.querySelector(`link[rel="${rel}"]`);
            if (!link) {
                link = document.createElement('link');
                link.rel = rel;
                document.head.appendChild(link);
            }
            if (type) link.type = type;
            link.href = href;
        };
        ensure('apple-touch-icon', '', $(png_url));
    }""")
    return node
end

"""
    side_resizer(session) → DOM

The sidebar's drag handle: a 5px column between the sidebar and the stage that
sets `--bt-side-w` on the aside while you drag, and remembers it. Double-click
resets to the breakpoint default.

It is a sibling of the aside, not a child, because the aside is the scroll
container — a handle inside it scrolls away from the edge it exists to grab.
Pure JS + one custom property: resizing a rail must not cost a server round-trip
per pointermove.
"""
function side_resizer(session::Bonito.Session)
    el = DOM.div(""; class = "bt-side-resize",
                 title = "Drag to resize · double-click to reset")
    Bonito.onload(session, el, js"""(el) => {
        const aside = el.closest('.bt-shell')?.querySelector('.bt-sidebar');
        if (!aside) return;
        const MIN = 150, MAX = 560;
        const store = $(STORAGE_JS);
        let dragging = false;
        const apply = (w) => aside.style.setProperty('--bt-side-w', Math.round(w) + 'px');
        el.addEventListener('pointerdown', (e) => {
            if (aside.classList.contains('bt-collapsed')) return;
            dragging = true;
            // Capture so the drag survives the pointer leaving the 5px strip —
            // which it does immediately, since the strip moves with the edge.
            // A pointer that is not live (a scripted event) can't be captured.
            try { el.setPointerCapture(e.pointerId); }
            catch (error) { if (error.name !== 'NotFoundError') throw error; }
            el.classList.add('bt-side-resize-active');
            document.body.style.cursor = 'col-resize';
            document.body.style.userSelect = 'none';
            e.preventDefault();
        });
        el.addEventListener('pointermove', (e) => {
            if (!dragging) return;
            const left = aside.getBoundingClientRect().left;
            apply(Math.min(MAX, Math.max(MIN, e.clientX - left)));
        });
        const end = (e) => {
            if (!dragging) return;
            dragging = false;
            if (el.hasPointerCapture(e.pointerId)) el.releasePointerCapture(e.pointerId);
            el.classList.remove('bt-side-resize-active');
            document.body.style.cursor = '';
            document.body.style.userSelect = '';
            const w = parseFloat(aside.style.getPropertyValue('--bt-side-w'));
            if (w >= MIN && w <= MAX) store.set('bt-sidebar-width', String(Math.round(w)));
        };
        el.addEventListener('pointerup', end);
        el.addEventListener('pointercancel', end);
        el.addEventListener('dblclick', () => {
            aside.style.removeProperty('--bt-side-w');
            store.remove('bt-sidebar-width');
        });
    }""")
    return el
end

"""
    unified_app(state) → Bonito.App

Single-page app: sidebar on the left, dashboard or chat in the main area
depending on `current_view`. Replaces the old per-project `/p/<id>` routes.
"""
function unified_app(state::ServerState)
    App(; title = "BonitoAgents", favicon = favicon_svg()) do session, request
        page_phase(() -> unified_page(state, session, request), :handler)
    end
end

function unified_page(state::ServerState, session::Bonito.Session, request)
    # Who this tab serves (identity.jl): the local user, or whoever the proxy
    # authenticated. Behind the proxy a request without an identity did not
    # come through Authelia, and gets nothing.
    user = request_user(state.auth, request)
    user === nothing && return DOM.div(
        "This server answers only through its login proxy. Open it at its public address.";
        style = "padding: 2em; font-family: sans-serif")
    current_view = Observable("")
    register_tab!(state, session, user, client_address(request), current_view)
    request.context[:tab] = tab_id(session)     # for the page's timing (`timed_page`)
    # Which device a tab is: the log's slow-command lines name tabs only.
    @info "tab opened" tab = tab_id(session) user = user.name client = client_address(request)
    # Per-session view of the shared state. `copy(state, session, user)`
    # shares the workers/projects/chat_models tables and the lock, but gives
    # this session its OWN connected child of each version Observable (via
    # `map(identity, session, ...)` — auto-deregisters on tab close).
    # `current_view` is per-session (transient navigation state).
    view = copy(state, session, user)
    # Per-session bring-up bookkeeping for the loading view (see
    # LoadingState / ChatLoadingView). The retry handler clears the
    # recorded error and re-renders, which re-spawns the bring-up task.
    ls = LoadingState()
    on(session, ls.retry) do retry_pid
        isempty(retry_pid) && return
        delete!(ls.errors, retry_pid)
        settled!(ls)
    end
    # The window's PlotPane handle wraps a BonitoWidgets.Workspace. Created
    # BEFORE the sidebar + unified_main so it can be passed down to the chat
    # panes (ChatPaneRef sets it on each per-session ChatModel view) AND to
    # the sidebar's per-chat file trees (which open files into it); the
    # Workspace itself is built AFTER, with the chat panel as its first member.
    pane = PlotPane()
    sidebar = page_phase(() -> project_sidebar(session, view, current_view, pane), :sidebar)
    main_panel = unified_main(session, view, current_view, ls, pane)
    # The whole stage is the Workspace: the chat/dashboard is the "chat"
    # panel; opened files and detached `bt_show_app` embeds become more
    # panels the user can tab / split / float (VSCode-style).
    stage, glue_js, _ = page_phase(:workspace) do
        install_workspace!(session, view, current_view, pane, main_panel)
    end
    shell = DOM.div(
        # First, so the console is kept from the page's first line of code on.
        console_capture(session),
        # MarkdownCSS FIRST: it's the base sheet our styles override.
        # Stylesheet order breaks specificity ties — with MarkdownCSS
        # last, its `.markdown-body pre` light-gray background beat the
        # chat's dark code blocks (see ChatStyles' agent-pre comment).
        Bonito.MarkdownCSS,
        UnifiedShellStyles,
        DashboardStyles,
        ChatStyles,
        SidebarStyles,
        WorkspaceStageStyles,
        connection_guard(session),
        login_guard(session, state.auth),
        page_load_report(session),
        sidebar,
        # Adjacent sibling on purpose: `.bt-sidebar.bt-collapsed + .bt-side-resize`
        # hides the handle for the icon rail.
        side_resizer(session),
        # Behind the phone's open sidebar: a tap beside it closes it, and
        # lands on nothing else.
        DOM.div(; class = "bt-side-backdrop",
                onclick = js"() => document.querySelector('.bt-sidebar')?.classList.remove('bt-side-open')"),
        stage,
        # Dashboard operations and window-level notices. Chat jobs report
        # through BonitoProgress and render in the chat's job_progress_view.
        progress_overlay(session, pane.progress),
        # Window-level file-viewer driver: gives every rendered file body its
        # behaviour (image dimensions, table sort, 3D mount) no matter how it
        # was delivered — a chat bubble's bt_show preview, a workspace panel,
        # or a node the workspace moved between them. See `file_view_driver`.
        file_view_driver(session),
        # What apps put over every window (`app_overlay`).
        app_overlays(session, view);
        class = "bt-shell")
    # Wire the bt_show_app detach controller once the shell is in the DOM:
    # the per-tool #bt-slot-<id> / #bt-embed-<id> pairs it moves are all
    # descendants of the shell, guaranteed present by onload.
    Bonito.onload(session, shell, glue_js)
    Bonito.onload(session, shell, folder_events(session, view, pane))
    # iOS home-screen icon.
    touch_icon_onload(session, shell)
    shell
end
