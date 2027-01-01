# ── The dashboard's top card ─────────────────────────────────────────────────
# One slim card for what the machines are for: who is online, a new project on
# one of them, and the commands that make another machine a worker. Everything
# about a single worker (rename, update, share, remove, its found sessions) is on
# its card in Settings (worker_widget.jl).

"""
    ProjectOpener(state, busy, current_view, problem)

Opens chats on a worker's folders for one window: a folder (`import!`) or a
GitHub repository (`clone!`). The window goes to the new chat (`current_view`),
long work reports into `busy`, the window's progress card, and what the person
has to correct goes into `problem`.
"""
struct ProjectOpener
    state::ServerState
    busy::Observable
    current_view::Union{Observable{String},Nothing}
    problem::Observable{String}
    # The double-click latch (T16): two imports of one folder at once would make
    # two chats. Set synchronously, before anything yields.
    importing::Threads.Atomic{Bool}
end
ProjectOpener(state::ServerState, busy::Observable, current_view, problem::Observable{String} = Observable("")) =
    ProjectOpener(state, busy, current_view, problem, Threads.Atomic{Bool}(false))

show_project!(o::ProjectOpener, p::ProjectInfo) = (o.current_view === nothing || (o.current_view[] = p.id); nothing)

# What the person has to correct, for failures with no form on screen.
problem_line(session::Bonito.Session, o::ProjectOpener) =
    DOM.div(o.problem; class = map(m -> isempty(m) ? "bt-hidden" : "bt-error", session, o.problem))

"""
    import!(done, opener, worker_id, path; name, resume_session_id, provider, title)

A chat on folder `path` of a worker; `done()` runs once it exists.

Creating a chat is opening a chat: no progress card of its own. The view moves to
the new chat as soon as the worker has confirmed the folder, and the chat's
loading spinner is the one thing on screen, the same as for a chat that already
existed. A failure lands in the progress card: it is the one place an error can
be read and copied.
"""
function import!(done::Function, o::ProjectOpener, worker_id::AbstractString, path::AbstractString; kwargs...)
    Threads.atomic_cas!(o.importing, false, true) && return nothing
    Base.errormonitor(@async try
        p = import_chat!(o.state, worker_id, path; kwargs...)
        o.problem[] = ""
        done()
        show_project!(o, p)
    catch e
        e isa InterruptException && rethrow()
        bt = catch_backtrace()
        @warn "creating a chat failed" worker = worker_id path exception = (e, bt)
        busy_fail!(o.busy, "Failed to create the chat", error_detail(e, bt))
    finally
        o.importing[] = false
    end)
    return nothing
end
import!(o::ProjectOpener, worker_id::AbstractString, path::AbstractString; kwargs...) =
    import!(() -> nothing, o, worker_id, path; kwargs...)

"A chat on a clone of the GitHub repository, issue or pull request `url`; `done()` runs once it exists."
function clone!(done::Function, o::ProjectOpener, worker_id::AbstractString, url::AbstractString)
    refuse_if_busy(o.busy, o.problem, "Can't clone right now") && return nothing
    busy_start!(o.busy, "Opening from GitHub")
    Base.errormonitor(@async try
        p = create_project_from_github!(o.state, url; worker_name = String(worker_id),
                                        progress = (stage, info) -> busy_event!(o.busy, stage, info))
        o.problem[] = ""
        done()
        # The clone needed the card (it takes a while, and no chat exists yet to
        # show a spinner in). The chat opening is its result: the card goes, and
        # the chat's own spinner takes over.
        busy_clear!(o.busy)
        show_project!(o, p)
    catch e
        e isa InterruptException && rethrow()
        bt = catch_backtrace()
        @warn "opening from GitHub failed" worker = worker_id url exception = (e, bt)
        busy_fail!(o.busy, "Failed to open from GitHub", error_detail(e, bt))
    end)
    return nothing
end

# The person's workers, by name.
own_workers(state::ServerState, workers::AbstractDict) =
    sort!([w for w in values(workers) if visible(state, w)]; by = w -> lowercase(w.name))

# The worker a new project is for unless the person picks another: the one their
# last chat ran on, or the first one online.
function usual_worker(state::ServerState)
    online = filter(isopen, own_workers(state, state.workers[]))
    isempty(online) && return ""
    ids = Set(w.worker_id for w in online)
    chats = [p for p in values(state.projects[]) if visible(state, p) && p.worker_id in ids]
    return isempty(chats) ? first(online).worker_id : argmax(p -> last_active(state, p), chats).worker_id
end

"""
    worker_strip(session, state, opener, add_widget) -> DOM

The dashboard's top card: the workers, New project and From GitHub with their
form, the install commands, and a new worker's token behind a disclosure.
`add_widget` is the button at the end of its row.
"""
function worker_strip(session::Bonito.Session, state::ServerState, opener::ProjectOpener, add_widget)
    form = Observable("")          # "", "folder" or "github"
    chosen = Observable("")        # the worker the form is for
    picker = RemoteFolderPicker(state, "", "")
    function show_form!(kind::AbstractString, worker_id::AbstractString)
        opener.problem[] = ""
        id = isempty(worker_id) ? (isempty(chosen[]) ? usual_worker(state) : chosen[]) : String(worker_id)
        isempty(id) && return (opener.problem[] = "No worker is online.")
        # Every open starts at the worker's working directory, not just the
        # first: the picker is one per window, so without this it would reopen
        # wherever the last create left it.
        reset_to_worker!(picker, id, worker_start_dir(state, id))
        chosen[] = id
        form[] = kind
    end
    # A button of the row opens its form, and closes it again.
    toggle = Observable("")
    on(session, toggle) do kind
        form[] == kind ? (form[] = "") : show_form!(kind, "")
    end
    # A worker is picked for the open form, or for a new project.
    pick = Observable("")
    on(session, pick) do id
        show_form!(isempty(form[]) ? "folder" : form[], id)
    end

    chips = map(session, state.workers, chosen, form) do workers, id, kind
        all = own_workers(state, workers)
        online, away = filter(isopen, all), filter(!isopen, all)
        DOM.div(
            isempty(all) ? DOM.span("No worker connected yet"; class = "bt-strip-none") : (),
            [worker_chip(w, pick, !isempty(kind) && w.worker_id == id) for w in online],
            isempty(away) ? () : DOM.span("$(length(away)) offline"; class = "bt-strip-away",
                                          title = join((w.name for w in away), ", "));
            class = "bt-strip-workers")
    end
    top = DOM.div(chips,
        DOM.div(AppButton("+ New project"; class = "bt-new-project", title = "A chat on a folder of a worker",
                          onclick = js"event => $(toggle).notify('folder')"),
                AppButton("From GitHub"; variant = :secondary, class = "bt-from-github",
                          title = "Clone a repository, or start on an issue or pull request",
                          onclick = js"event => $(toggle).notify('github')"),
                add_widget; class = "bt-strip-actions");
        class = "bt-strip-top")

    shown(kind) = map(k -> k == kind ? "bt-form-wrapper" : "bt-form-wrapper bt-hidden", session, form)
    folder = DOM.div(folder_form(session, opener, chosen, picker, form); class = shown("folder"))
    github = DOM.div(github_form(session, opener, chosen, form); class = shown("github"))
    return DOM.div(WorkerStripStyles, top, folder, github, worker_install(state.auth, session, state);
                   class = "bt-card bt-worker-strip")
end

function worker_chip(w::WorkerInfo, pick::Observable, chosen::Bool)
    update = w.update_state === :current ? () : DOM.span(; class = "bt-dot bt-dot-update", title = "An update is waiting")
    return DOM.button(status_dot(:online), DOM.span(w.name), update; type = "button",
        class = chosen ? "bt-worker-chip bt-on" : "bt-worker-chip", dataWorkerId = w.worker_id,
        title = "$(worker_subtitle(w))\nClick for a new project here",
        onclick = js"event => $(pick).notify($(w.worker_id))")
end

worker_name(state::ServerState, id::AbstractString) =
    (w = get(state.workers[], String(id), nothing); w === nothing ? id : w.name)

form_buttons(session, form, label, submit) = begin
    DOM.div(AppButton("Cancel"; variant = :secondary, onclick = js"event => $(form).notify('')"),
            AppButton(label; onclick = js"event => $(submit).notify(true)"); class = "bt-form-actions")
end

function folder_form(session::Bonito.Session, o::ProjectOpener, chosen::Observable{String},
                     picker::RemoteFolderPicker, form::Observable{String})
    create = Observable(false)
    on(session, create) do _
        path, id = picker_path(picker), chosen[]
        isempty(path) && return (o.problem[] = "Enter a folder path first.")
        # A second click while this one runs is dropped by `import!`'s latch, and
        # a later import of the same folder reuses its chat. A path that doesn't
        # exist yet ("type a name to create it") is created on the WORKER here.
        @async try
            import!(() -> form[] = "", o, id, ensure_worker_dir(o.state, id, path))
        catch e
            e isa InterruptException && rethrow()
            o.problem[] = "Failed to create folder: $(sprint(showerror, e))"
        end
    end
    label = map(id -> "Folder on $(worker_name(o.state, id))", session, chosen)
    return DOM.div(DOM.label(label), DOM.div(remote_folder_picker_render(session, picker)),
                   form_buttons(session, form, "Create", create); class = "bt-form")
end

function github_form(session::Bonito.Session, o::ProjectOpener, chosen::Observable{String}, form::Observable{String})
    url, open = Observable(""), Observable(false)
    on(session, open) do _
        u = String(strip(url[]))
        isempty(u) ? (o.problem[] = "GitHub URL required.") : clone!(() -> form[] = "", o, chosen[], u)
    end
    label = map(id -> "Clone into $(worker_name(o.state, id))", session, chosen)
    return DOM.div(DOM.label(label),
        DOM.input(type = "text", placeholder = "https://github.com/<owner>/<repo>", value = url, class = "bt-gh-url",
                  oninput = js"event => $(url).notify(event.target.value)"),
        DOM.div("A repository is cloned. An issue or pull request is cloned, and its chat starts on it.";
                class = "bt-form-note"),
        form_buttons(session, form, "Open", open); class = "bt-form")
end

# ── the install commands ────────────────────────────────────────────────────

# The two commands that make a machine a worker, or bring one up to date.
# OS-explicit routes: /install.sh and /install.ps1 directly, instead of relying on
# /install's User-Agent sniff. This matches the worker-install hint the server
# banner and install_server.sh print verbatim.
install_commands(base::AbstractString) =
    ("Linux / macOS" => "curl -fsSL $base/install.sh | sh", "Windows (PowerShell)" => "irm $base/install.ps1 | iex")
install_commands(base::AbstractString, credential::AbstractString) =
    ("Linux / macOS" => "curl -fsSL $base/install.sh | sh -s $credential",
     "Windows (PowerShell)" => "& ([scriptblock]::Create((irm $base/install.ps1))) $credential")

install_rows(commands) = DOM.div((install_command_row(os, cmd) for (os, cmd) in commands); class = "bt-install-rows")

"""
    worker_install(auth, session, state) -> DOM

The install commands under the workers. On one machine's server only this machine
reaches it, so they are the whole story; on a network or behind a login a new
worker needs a credential first, made by an admin behind the disclosure, and the
plain commands update or reinstall a machine that has one.
"""
worker_install(::LocalAuth, session::Bonito.Session, state::ServerState) =
    DOM.div(DOM.div("Add or update a worker: run this on its machine"; class = "bt-install-what"),
            install_rows(install_commands(install_base_url(state))); class = "bt-install-block")

function worker_install(::Union{LoginAuth,NetworkAuth}, session::Bonito.Session, state::ServerState)
    # An admin adds workers: each machine gets its own credential.
    is_admin(state) || return DOM.div()
    base = install_base_url(state)
    issued = Observable{Any}(DOM.div())
    status = Observable("")
    add = Observable(false)
    on(session, add) do _
        admin_action!(status, () -> begin
            cred = add_worker_credential!(state, state.user.name)
            issued[] = DOM.div(
                DOM.div("Run this on the new machine. It carries the worker's token, shown only now. " *
                        "Settings → Workers lists the tokens and revokes them."; class = "bt-admin-muted"),
                install_rows(install_commands(base, cred)); class = "bt-install-issued")
            "token $(first(split(cred, ':'))) issued"
        end)
    end
    summary = DOM.summary(DOM.span("Add a worker with a new token"; class = "bt-discover-title"); class = "bt-discover-header")
    body = DOM.div(AdminStyles, AppButton("Add worker"; size = :small, onclick = js"event => $(add).notify(true)"),
                   issued, admin_line(status, "bt-admin-status"); class = "bt-install-new")
    # `open` is a boolean attribute: present means open, whatever its value.
    details = isempty(state.workers[]) ? DOM.details(summary, body; class = "bt-install-details", open = true) :
                                         DOM.details(summary, body; class = "bt-install-details")
    return DOM.div(DOM.div("Update or reinstall a worker: run this on its machine"; class = "bt-install-what"),
                   install_rows(install_commands(base)), details; class = "bt-install-block")
end

const WorkerStripStyles = Styles(
    CSS(".bt-worker-strip", "padding" => "10px 14px", "gap" => "8px", "margin-bottom" => "0", "flex-shrink" => "0"),
    CSS(".bt-strip-top", "display" => "flex", "align-items" => "center", "justify-content" => "space-between",
        "gap" => "8px 16px", "flex-wrap" => "wrap"),
    CSS(".bt-strip-workers", "display" => "flex", "align-items" => "center", "gap" => "6px", "flex-wrap" => "wrap"),
    CSS(".bt-strip-actions", "display" => "flex", "align-items" => "center", "gap" => "6px", "flex-wrap" => "wrap"),
    CSS(".bt-worker-chip",
        "appearance" => "none", "font" => "inherit", "font-size" => "var(--bw-font-size-ui)", "font-weight" => "500",
        "color" => "var(--bw-text)", "background" => "var(--bw-bg)",
        "display" => "inline-flex", "align-items" => "center", "gap" => "8px", "padding" => "4px 11px",
        "border" => "1px solid var(--bw-border)", "border-radius" => "999px", "cursor" => "pointer"),
    CSS(".bt-worker-chip:hover", "border-color" => "var(--bw-border-strong)", "background" => "var(--bw-bg-subtle)"),
    CSS(".bt-worker-chip:focus-visible", "outline" => "2px solid var(--bw-accent)", "outline-offset" => "2px"),
    CSS(".bt-worker-chip.bt-on", "border-color" => "var(--bw-accent)", "box-shadow" => "0 0 0 1px var(--bw-accent)"),
    CSS(".bt-worker-chip .bt-dot-online", "box-shadow" => "none"),
    CSS(".bt-dot-update", "background" => "#eab308"),
    CSS(".bt-strip-away, .bt-strip-none", "font-size" => "var(--bw-font-size-sm)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-worker-strip .bt-form", "margin-top" => "0"),
    # The install commands: small print, side by side while there is room.
    CSS(".bt-worker-strip .bt-install-block", "display" => "flex", "flex-direction" => "column", "gap" => "4px"),
    CSS(".bt-install-what", "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-install-rows", "display" => "grid", "gap" => "4px 12px",
        "grid-template-columns" => "repeat(auto-fit, minmax(min(100%, 360px), 1fr))"),
    CSS(".bt-install-new", "display" => "flex", "flex-direction" => "column", "gap" => "8px", "align-items" => "flex-start"),
    CSS(".bt-install-issued", "display" => "flex", "flex-direction" => "column", "gap" => "6px", "width" => "100%"),
    CSS(".bt-install-new > *", "max-width" => "100%", "font-size" => "var(--bw-font-size-ui)"),
)
