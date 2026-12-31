# ── Pinned apps ──────────────────────────────────────────────────────────────
# The app a Julia file makes, kept running on its worker for as long as somebody
# has it pinned and a page shows it.
#
# It runs where a shared app does (shares.jl), but in a host of its own
# (`PINS_PROJECT`, one per worker): the files of a share host's apps pass the
# login gate, a pinned app is only for the person who pinned it. The first page
# that shows the widget starts it. All pages share the one app, each with its
# own render of it.
#
# The server follows what can end it: its worker going offline (`AppAway`, and
# started again when the worker is back) and its Julia process ending. A start
# that fails, or an app that does not last a minute, is tried again after longer
# and longer pauses, and then waits for somebody to press Try again.

const PINS_PROJECT = "__pins__"

"The hosts that evaluate files for the server instead of for a chat."
const SERVER_HOSTS = (SHARES_PROJECT, PINS_PROJECT)

"Its file is being evaluated: Julia may have to start first, then load packages."
struct AppStarting <: AppRun end

"It runs; `ref` mounts it on a page."
struct AppRunning <: AppRun
    ref::RemoteRef
end

"Its worker is not connected."
struct AppAway <: AppRun end

"It did not start, or it ended. Tried again at `retry_at` (unix time), or never by itself (0)."
struct AppFailed <: AppRun
    message::String
    retry_at::Float64
end

PinnedApp(source::OnWorker) = PinnedApp(source, Observable{AppRun}(AppStarting()), ReentrantLock(), false, 0, 0, 0.0)

pinned_app(state::ServerState, source::OnWorker) =
    @lock state.widgets.lock get!(() -> PinnedApp(source), state.widgets.apps, source)

pinned_apps(state::ServerState) = @lock state.widgets.lock collect(values(state.widgets.apps))

"""
    show_app!(session, state, app; keep = 600)

A page shows `app` until its `session` closes. Starts it, or checks that it still
runs. What nobody has pinned (a folder in a chat) ends `keep` seconds after the
last page that shows it.
"""
function show_app!(session::Bonito.Session, state::ServerState, app::PinnedApp; keep::Real = 600)
    @lock app.lock (app.viewers += 1)
    on(session, session.on_close) do _
        left = @lock app.lock (app.viewers -= 1)
        left == 0 && Timer(_ -> release_unused!(state, app), keep)
    end
    start_app!(state, app)
    return nothing
end

is_shown(app::PinnedApp) = @lock app.lock app.viewers > 0

"""
    start_app!(state, app; fresh = false)

Start `app` unless it is starting already. One that runs stays as it is, except
that its file is evaluated again when it changed; `fresh` evaluates it anyway.
"""
function start_app!(state::ServerState, app::PinnedApp; fresh::Bool = false)
    @lock app.lock begin
        app.starting && return nothing
        app.starting = true
    end
    Base.errormonitor(@async begin
        try
            run_app!(root_state(state), app; fresh)
        finally
            @lock app.lock (app.starting = false)
        end
        # Its worker came back while this was finding out that it had gone.
        app.run[] isa AppAway && worker_online(state, app) && is_shown(app) && start_app!(state, app)
    end)
    return nothing
end

function worker_online(state::ServerState, app::PinnedApp)
    w = get(state.workers[], app.source.worker_id, nothing)
    return w !== nothing && isopen(w)
end

function run_app!(state::ServerState, app::PinnedApp; fresh::Bool = false)
    worker_online(state, app) || return set_run!(app, AppAway())
    before = app.run[]
    (before isa AppRunning && !fresh) || set_run!(app, AppStarting())
    ref = try
        fresh && free_app(before)
        w = state.workers[][app.source.worker_id]
        open_app_file!(state, PINS_PROJECT, "pinned apps", w, app.source.path, source_env(state, w, app.source))
    catch e
        e isa InterruptException && rethrow()
        worker_online(state, app) || return set_run!(app, AppAway())
        @warn "pinned app did not start" path = app.source.path worker = app.source.worker_id exception = (e, catch_backtrace())
        return app_failed!(state, app, app_error(sprint(showerror, e)))
    end
    @lock state.widgets.lock (state.widgets.bridges[ref.bridge.prefix] = app.source.worker_id)
    app.since = time()
    now_running = app.run[]
    # The value that ran before: the pages keep what they show of it.
    now_running isa AppRunning && now_running.ref.session_id == ref.session_id ||
        set_run!(app, AppRunning(ref))
    return nothing
end

# The environment it runs in.
source_env(::ServerState, ::WorkerInfo, s::AppFile) = s.env_path

# What went wrong in the app's file, without who passed it on.
app_error(message::AbstractString) =
    replace(message, r"^(eval host '\w+': )?(Remote exception from Malt\.Worker[^\n]*\n\s*)?" => ""; count = 1)

set_run!(app::PinnedApp, run::AppRun) = (safe_set!(app.run, run); nothing)

# Free the value an app parked on its worker, so its file is evaluated again.
free_app(::AppRun) = nothing
function free_app(run::AppRunning)
    eb = run.ref.bridge
    eb.ws === nothing || send_ctrl(eb, Dict{String,Any}("op" => "evict", "sub" => run.ref.session_id))
    return nothing
end

"""
    app_failed!(state, app, message; pauses = (2, 15, 60, 300, 900))

`app` did not start or did not last. It is tried again after the next of the
`pauses` (seconds), if a page shows it then.
"""
function app_failed!(state::ServerState, app::PinnedApp, message::AbstractString;
                     pauses = (2, 15, 60, 300, 900))
    app.failures += 1
    pause = get(pauses, app.failures, nothing)
    set_run!(app, AppFailed(String(message), pause === nothing ? 0.0 : time() + pause))
    pause === nothing || Timer(pause) do _
        app.run[] isa AppFailed && is_shown(app) && start_app!(state, app)
    end
    return nothing
end

"""
    pinned_bridge_closed!(state, prefix; grace = 5.0, lasting = 60.0)

The live connection `prefix` closed. When it is still down `grace` seconds later
while the worker is there, the Julia process behind it ended, and the pinned
apps it ran are started again: at once if they lasted `lasting` seconds.
"""
function pinned_bridge_closed!(state::ServerState, prefix::AbstractString;
                               grace::Real = 5.0, lasting::Real = 60.0)
    @lock(state.widgets.lock, haskey(state.widgets.bridges, prefix)) || return nothing
    Base.errormonitor(@async begin
        sleep(grace)
        eb = eval_bridge_for(state, app_bridge_key(prefix))
        eb === nothing || eb.ws === nothing || return
        for app in pinned_apps(state)
            run = app.run[]
            run isa AppRunning && run.ref.bridge.prefix == prefix || continue
            if !worker_online(state, app)
                set_run!(app, AppAway())
            elseif time() - app.since >= lasting
                app.failures = 0
                set_run!(app, AppStarting())
                is_shown(app) && start_app!(state, app)
            else
                app_failed!(state, app, "Its Julia process ended.")
            end
        end
    end)
    return nothing
end

pinned_bridge_keys(state::ServerState, worker_id::AbstractString) =
    @lock state.widgets.lock [app_bridge_key(p) for (p, w) in state.widgets.bridges if w == worker_id]

# Pinned apps follow their workers, from the server's start on.
function watch_pinned_apps!(state::ServerState)
    on(state.workers) do _
        for app in pinned_apps(state)
            if !worker_online(state, app)
                app.run[] isa AppAway || set_run!(app, AppAway())
            elseif app.run[] isa AppAway && is_shown(app)
                start_app!(state, app)
            end
        end
    end
    return nothing
end

"End the Julia process `app` runs in, with every pinned app of that project, and start again."
function restart_julia!(state::ServerState, app::PinnedApp)
    worker_online(state, app) || return set_run!(app, AppAway())
    set_run!(app, AppStarting())
    Base.errormonitor(@async try
        w = state.workers[][app.source.worker_id]
        ws = ensure_eval_host!(state, PINS_PROJECT, "pinned apps", w)
        host_rpc(state, ws, "restart", Dict{String,Any}("env_path" => source_env(state, w, app.source)); timeout = 120.0)
        app.failures = 0
        start_app!(state, app)
    catch e
        e isa InterruptException && rethrow()
        @warn "restarting a pinned app's Julia failed" path = app.source.path exception = (e, catch_backtrace())
        app_failed!(state, app, sprint(showerror, e))
    end)
    return nothing
end

is_pinned(state::ServerState, source::OnWorker) =
    any(b -> any(w -> w.source == source, b.widgets), values(state.widgets.boards[]))

function release_unused!(state::ServerState, app::PinnedApp)
    is_shown(app) || is_pinned(state, app.source) || release_app!(state, app.source)
    return nothing
end

# Nobody has `source` pinned any more: free its value, and end the worker's host
# with the last one.
function release_app!(state::ServerState, source::OnWorker)
    app, last = @lock state.widgets.lock let
        app = pop!(state.widgets.apps, source, nothing)
        app, !any(s -> s.worker_id == source.worker_id, keys(state.widgets.apps))
    end
    app === nothing && return nothing
    Base.errormonitor(@async begin
        worker_online(state, app) && free_app(app.run[])
        if last
            ws = eval_host_ws(state, PINS_PROJECT, source.worker_id)
            ws === nothing || close_eval_host!(state, PINS_PROJECT, source.worker_id, ws)
        end
    end)
    return nothing
end

# ── on a page ───────────────────────────────────────────────────────────────

"""
    PinnedAppView(state, app, where_)

A pinned app on one page: the app, and over it what it is doing while it does
not run. `where_` is the worker it runs on, for that note.
"""
struct PinnedAppView
    state::ServerState
    app::PinnedApp
    where_::String
end

function Bonito.jsrender(session::Bonito.Session, v::PinnedAppView)
    app = v.app
    # What the page has mounted: replaced only when there is another value to
    # show, so a worker's short absence leaves the app as it was.
    mounted = Observable{Any}(DOM.div())
    shown = Ref("")
    follow(run) = if run isa AppRunning && run.ref.session_id != shown[]
        shown[] = run.ref.session_id
        mounted[] = DOM.div(run.ref; class = "bt-pinned-content")
    end
    # Started by the first look at it: a widget in a tab nobody opens, or on a
    # dashboard behind a chat, costs nothing.
    seen = Observable(false)
    on(session, seen) do _
        shown[] == "" || return
        follow(app.run[])
        on(follow, session, app.run)
        show_app!(session, v.state, app)
    end
    again = Observable(false)
    on(session, again) do _
        app.failures = 0
        start_app!(v.state, app)
    end
    note = map(run -> run_note(run, app.source, v.where_, again), session, app.run)
    over = map(run -> run isa AppRunning ? "bt-pinned-over bt-hidden" : "bt-pinned-over", session, app.run)
    node = DOM.div(mounted, DOM.div(note; class = over); class = "bt-pinned-app", app_marks(v.state, app.source)...)
    Bonito.onload(session, node, js"""node => {
        const look = new IntersectionObserver(entries => {
            if (!entries.some(e => e.isIntersecting)) return;
            look.disconnect();
            $(seen).notify(true);
        });
        look.observe(node);
    }""")
    return Bonito.jsrender(session, node)
end

# What the page's scripts have to know about it: a folder, and the worker whose
# files open in the editor from there (none without a project to open them for).
app_marks(::ServerState, ::AppFile) = (;)
app_marks(state::ServerState, s::WorkerFolder) =
    isempty(projects_on(state, s.worker_id)) ? (; dataFolder = s.path) :
        (; dataFolder = s.path, dataEdits = s.worker_id)

starting_text(::AppFile, where_::AbstractString) = "Starting on $where_…"
away_text(::AppFile) = " The app starts again when it is back."
failed_text(::AppFile) = "The app does not run."

run_note(::AppRunning, ::OnWorker, where_::AbstractString, again::Observable) = DOM.span()
run_note(::AppStarting, source::OnWorker, where_::AbstractString, again::Observable) =
    DOM.div(DOM.div(; class = "bt-spinner"), DOM.span(starting_text(source, where_)); class = "bt-pinned-note")
run_note(::AppAway, source::OnWorker, where_::AbstractString, again::Observable) =
    DOM.div(DOM.div(DOM.strong("$(where_) is offline."), away_text(source)); class = "bt-pinned-note")
run_note(run::AppFailed, source::OnWorker, where_::AbstractString, again::Observable) = DOM.div(
    DOM.strong(failed_text(source)),
    DOM.pre(run.message; class = "bt-pinned-error"),
    DOM.div(AppButton("Try again"; size = :small, onclick = js"event => $(again).notify(true)"),
            DOM.span(run.retry_at == 0 ? "" : "It is also tried again by itself."; class = "bt-pinned-hint");
            class = "bt-pinned-again");
    class = "bt-pinned-note bt-pinned-failed")

const PinnedAppStyles = Styles(
    CSS(".bt-pinned-app", "position" => "relative", "flex" => "1 1 auto", "min-height" => "0",
        "display" => "flex", "flex-direction" => "column"),
    # The app fills its widget, and scrolls in it when it is larger.
    CSS(".bt-pinned-content", "flex" => "1 1 auto", "min-height" => "0", "height" => "100%", "overflow" => "auto",
        "box-sizing" => "border-box", "padding" => "var(--bw-space-2)"),
    CSS(".bt-pinned-content > .bt-remote-ref, .bt-pinned-content .bt-remote-content",
        "height" => "100%"),
    CSS(".bt-pinned-over:not(.bt-hidden)", "position" => "absolute", "inset" => "0", "display" => "flex",
        "align-items" => "center", "justify-content" => "center", "padding" => "var(--bw-space-4)",
        "background" => "color-mix(in srgb, var(--bw-bg-panel) 82%, transparent)"),
    CSS(".bt-pinned-note", "display" => "flex", "align-items" => "center", "gap" => "var(--bw-space-2)",
        "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)", "text-align" => "center",
        "max-width" => "100%"),
    CSS(".bt-pinned-failed", "flex-direction" => "column", "max-height" => "100%", "color" => "var(--bw-text)"),
    CSS(".bt-pinned-error", "max-width" => "100%", "max-height" => "220px", "overflow" => "auto", "margin" => "0",
        "box-sizing" => "border-box", "padding" => "var(--bw-space-2) var(--bw-space-3)", "text-align" => "left",
        "font-size" => "var(--bw-font-size-xs)", "white-space" => "pre-wrap", "overflow-wrap" => "anywhere",
        "background" => "var(--bw-bg-subtle)", "border-radius" => "var(--bw-radius-sm)"),
    CSS(".bt-pinned-again", "display" => "flex", "align-items" => "center", "gap" => "var(--bw-space-2)"),
    CSS(".bt-pinned-hint", "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-sm)"),
)
