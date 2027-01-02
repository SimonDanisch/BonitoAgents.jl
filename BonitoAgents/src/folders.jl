# ── Folders ──────────────────────────────────────────────────────────────────
# A folder of a worker, shown with BonitoFiles' explorer: in a chat (`bt_show` of
# a folder), as a tab, or as a widget. It runs like a pinned app (pinned_apps.jl),
# in an environment the worker installs for it (BonitoWorker's files_env.jl).
#
# The explorer can change files, as whoever can use the worker can. It is never
# part of a shared link: those have a host of their own (shares.jl).

# The longest a first folder waits: the worker may still be installing.
const FILES_ENV_TIMEOUT_S = 900.0

"""
    files_env(state, w) -> String

The environment of worker `w` that has BonitoFiles. The worker installs it first
if it has to.
"""
function files_env(state::ServerState, w::WorkerInfo)
    can(w, "files_env") || error("update the worker $(w.name) to look into its folders")
    rid, ch = register_rpc!(state)
    resp = try
        send_command(state, w.worker_id, Dict{String,Any}("type" => "files_env", "request_id" => rid))
        take_pending!(state, ch, rid, FILES_ENV_TIMEOUT_S, "the file explorer of $(w.name)"; worker_id = w.worker_id)
    finally
        unregister_rpc!(state, rid)
    end
    haskey(resp, "error") && error(resp["error"])
    return String(resp["env_path"])
end

source_env(state::ServerState, w::WorkerInfo, ::WorkerFolder) = files_env(state, w)

starting_text(::WorkerFolder, where_::AbstractString) = "Opening the folder on $where_…"
away_text(::WorkerFolder) = " The folder is back when it is."
failed_text(::WorkerFolder) = "The folder can't be shown."

function folder_title(path::AbstractString)
    name = basename(rstrip(normalize_worker_path(path), '/'))
    return isempty(name) ? String(path) : name
end

# ── as a tab ────────────────────────────────────────────────────────────────

folder_tab_id(f::WorkerFolder) = "folder:$(f.worker_id):$(f.path)"

"""
    open_folder!(pane, state, worker_id, path)

Show the folder `path` of a worker as a tab of the window, or go to the tab that
shows it already.
"""
function open_folder!(pane::PlotPane, state::ServerState, worker_id::AbstractString, path::AbstractString)
    ws = pane.workspace[]
    ws === nothing && return nothing
    w = get(state.workers[], worker_id, nothing)
    (w === nothing || !visible(state, w)) && return show_problem!(pane, "Can't open $(folder_title(path)): no such worker")
    folder = WorkerFolder(w.worker_id, normalize_worker_path(path))
    id = folder_tab_id(folder)
    if any(p -> p.id == id, ws.panels[])
        BonitoWidgets.activate_panel!(ws, id)
    else
        view = DOM.div(PinnedAppStyles, FolderStyles, PinnedAppView(state, pinned_app(state, folder), w.name); class = "bt-folder-tab")
        BonitoWidgets.add_panel!(ws, BonitoWidgets.Panel(id, view; label = folder_title(path), closable = true))
    end
    return nothing
end

# ── opening a file from it ──────────────────────────────────────────────────

# The kinds BonitoFiles leaves to BonitoAgents' own editor and viewers (its
# "bonitofiles:open" event): what can be read as text. The others it shows itself.
const EDITED_KINDS = ["text", "markdown", "table", "notebook", "html", "other"]

projects_on(state::ServerState, worker_id::AbstractString) =
    [p for p in values(state.projects[]) if p.worker_id == worker_id && visible(state, p)]

# A file is opened for a project. The one that has the file in its folder, the
# innermost if several do, else any on that worker. `nothing`: there is none.
function project_for_file(state::ServerState, worker_id::AbstractString, path::AbstractString)
    here = projects_on(state, worker_id)
    isempty(here) && return nothing
    # Windows finds a folder in any case, so a project's may be typed differently.
    text(p) = windows_path(p) ? lowercase(normalize_worker_path(p)) : String(p)
    holds(p) = startswith(text(path), rstrip(text(p.worker_path), '/') * "/")
    return argmax(p -> (holds(p) ? length(p.worker_path) : 0, last_active(state, p)), here)
end

function open_from_folder!(pane::PlotPane, state::ServerState, worker_id::AbstractString, path::AbstractString)
    path = normalize_worker_path(path)
    p = project_for_file(state, worker_id, path)
    p === nothing && return show_problem!(pane, "Can't open $(basename(path)): there is no project on its worker")
    open_project_file!(pane, state, p.id, p.server_path, path)
    return nothing
end

"""
    folder_events(session, state, pane) -> JSCode

What a window does for the folders in it, wherever they are: opens the text files
clicked there in the editor, and a folder as a tab (the `bt:open-folder` event of
a folder's card). A function of the element around all of them.
"""
function folder_events(session::Bonito.Session, state::ServerState, pane::PlotPane)
    file, folder = Observable(["", ""]), Observable(["", ""])
    on(((worker_id, path),) -> open_from_folder!(pane, state, worker_id, path), session, file)
    on(((worker_id, path),) -> open_folder!(pane, state, worker_id, path), session, folder)
    return js"""shell => {
        const edited = new Set($(EDITED_KINDS));
        shell.addEventListener('bonitofiles:open', event => {
            const at = event.target.closest('.bt-pinned-app[data-edits]');
            if (!at || !edited.has(event.detail.kind)) return;
            event.preventDefault();
            $(file).notify([at.dataset.edits, event.detail.path]);
        });
        shell.addEventListener('bt:open-folder', event => $(folder).notify([event.detail.worker, event.detail.path]));
    }"""
end

# ── in a chat ───────────────────────────────────────────────────────────────

"The card of a folder an agent showed (`bt_show`)."
struct ShownFolder
    state::ServerState
    chat::String
    path::String
end

# No picture to hold the place of: the card's height is its own (`FolderStyles`).
media_size(::ShownFolder) = nothing

function Bonito.jsrender(session::Bonito.Session, c::ShownFolder)
    p = get(c.state.projects[], c.chat, nothing)
    w = p === nothing ? nothing : get(c.state.workers[], p.worker_id, nothing)
    w === nothing && return Bonito.jsrender(session, DOM.div("The worker of this folder is gone."; class = "bt-tool-empty"))
    folder = WorkerFolder(w.worker_id, normalize_worker_path(c.path))
    tab = DOM.button("Open in a tab"; type = "button", class = "bw-btn bw-btn-sm bw-btn-secondary bt-folder-open",
        onclick = js"""event => event.currentTarget.dispatchEvent(new CustomEvent('bt:open-folder', {
            bubbles: true, detail: {worker: $(w.worker_id), path: $(c.path)}}))""")
    return Bonito.jsrender(session, DOM.div(
        PinnedAppStyles, FolderStyles,
        FileToolbar(folder_title(c.path); metadata = c.path, caption = true,
                    actions = (PinMenu(c.state, c.chat, w.worker_id, c.path), tab)),
        DOM.div(PinnedAppView(c.state, pinned_app(c.state, folder), w.name); class = "bt-folder-view");
        class = "bt-output-card bt-folder-card"))
end

const FolderStyles = Styles(
    CSS(".bt-folder-tab", "position" => "absolute", "inset" => "0", "display" => "flex", "background" => "var(--bw-bg-panel)"),
    CSS(".bt-folder-view", "width" => "860px", "max-width" => "100%", "height" => "min(460px, 70vh)",
        "display" => "flex", "position" => "relative"),
    # The explorer brings its own edges.
    CSS(".bt-pinned-app[data-folder] .bt-pinned-content", "padding" => "0", "--bf-min-height" => "0px"),
    CSS(".bt-pinned-app[data-folder] .bt-remote-content > *", "height" => "100%"),
)
