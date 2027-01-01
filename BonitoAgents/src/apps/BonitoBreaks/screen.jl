# The break screen: what a window shows while a break runs, and a small note a
# minute before one. Part of every BonitoAgents window (`app_overlay`).

BonitoAgents.app_overlay(app::BreaksApp, view::ServerState) = BreakScreen(app, viewing_user(view).name)

struct BreakScreen
    app::BreaksApp
    user::String
end

const ScreenLib = Bonito.ES6Module(joinpath(@__DIR__, "screen.js"))

function Bonito.jsrender(session::Bonito.Session, s::BreakScreen)
    app, who = s.app, presence!(s.app, s.user)
    @lock app.lock who.windows += 1
    on(session.on_close) do _
        @lock app.lock who.windows -= 1
    end
    watch!(app)
    # What the window tells, as `[action, value]`.
    act = Observable{Any}(nothing)
    on(session, act) do a
        a isa AbstractVector && length(a) == 2 && screen_action!(app, who, Val(Symbol(a[1])), a[2])
    end
    # Its own observable, set anew whenever the shared one changes: the times in
    # it are relative to the moment it is sent.
    state = Observable(@lock app.lock screen_data(who.person, app.now()))
    on(session, who.screen) do _
        state[] = @lock app.lock screen_data(who.person, app.now())
    end
    root = DOM.div(; class = "bt-break-host")
    connect = js"""$(ScreenLib).then(lib => new lib.BreakScreen($(root), $(state), $(act)))"""
    return Bonito.jsrender(session, DOM.div(AppUIStyles, ScreenStyles, root, connect))
end

# What the page draws, with times as seconds from now: its clock may be off.
function screen_data(p::Person, now::DateTime)
    seconds(t) = 60 * minutes_between(now, t)
    b = p.current
    if b !== nothing
        return Dict{String,Any}("phase" => "break", "key" => string(b.from), "title" => b.title, "message" => b.message,
                                "left" => seconds(b.to), "saver" => p.plan.screensaver,
                                "until" => clock_label(minute_of(local_time(b.to, p.offset))))
    end
    s = soon(p, now)
    s === nothing && return Dict{String,Any}("phase" => "none", "key" => "")
    return Dict{String,Any}("phase" => "soon", "key" => s.title, "title" => s.title, "left" => seconds(s.at))
end

# Tell the windows when they have to show something else, not every second.
function show_screen!(app::BreaksApp, who::Presence)
    data = @lock app.lock screen_data(who.person, app.now())
    same(k) = get(who.screen[], k, nothing) == data[k]
    same("phase") && same("key") || (who.screen[] = data)
    return nothing
end

# The window is used, and in which time zone.
function screen_action!(app::BreaksApp, who::Presence, ::Val{:active}, offset)
    @lock app.lock begin
        who.person.offset = Int(offset)
        touch!(who.person, app.now())
    end
    show_screen!(app, who)
end
screen_action!(app::BreaksApp, who::Presence, ::Val{:skip}, _)     = update!(skip!, app, who)
screen_action!(app::BreaksApp, who::Presence, ::Val{:postpone}, _) = update!(postpone!, app, who)
screen_action!(::BreaksApp, ::Presence, action::Val, value) = @info "break screen action not understood" action value

const ScreenStyles = Styles(
    CSS(".bt-break",
        # A modal <dialog>: on top of everything, and nothing outside it can be
        # used. Opaque, so that there is nothing to read either.
        "position" => "fixed", "inset" => "0", "width" => "100vw", "height" => "100dvh",
        "max-width" => "none", "max-height" => "none", "margin" => "0", "padding" => "0", "border" => "0",
        "box-sizing" => "border-box", "overflow" => "hidden", "outline" => "none",
        "font-family" => "var(--bw-font)", "color" => "#1f3a4d",
        "background" => "linear-gradient(#cfe8f5 0%, #eaf5ee 55%, #cfe5c4 78%, #b8d8a8 100%)"),
    CSS(".bt-break-stage", "position" => "relative", "width" => "100%", "height" => "100%", "display" => "flex",
        "flex-direction" => "column", "align-items" => "center", "background" => "inherit"),
    CSS(".bt-break::backdrop", "background" => "#cfe8f5"),
    CSS(".bt-break-text", "margin-top" => "max(7vh, 24px)", "padding" => "0 20px", "text-align" => "center",
        "display" => "flex", "flex-direction" => "column", "gap" => "6px"),
    CSS(".bt-break-title", "font-size" => "clamp(26px, 5vw, 40px)", "font-weight" => "600", "letter-spacing" => "-0.02em"),
    CSS(".bt-break-left", "font-size" => "clamp(44px, 10vw, 84px)", "font-weight" => "300", "line-height" => "1.1",
        "font-variant-numeric" => "tabular-nums"),
    CSS(".bt-break-until", "opacity" => "0.7"),
    CSS(".bt-break-message", "font-size" => "clamp(16px, 2.6vw, 20px)", "margin-top" => "10px", "max-width" => "34em",
        "overflow-wrap" => "anywhere"),

    # ── the cat ──────────────────────────────────────────────────────────────
    # It moves inside this field; `--at` is how far from the left, 0 to 1.
    CSS(".bt-break-field", "position" => "relative", "flex" => "1 1 0", "min-height" => "150px",
        "width" => "min(720px, 100vw - 32px)"),
    CSS(".bt-break-cat",
        "appearance" => "none", "border" => "0", "background" => "transparent", "padding" => "0", "cursor" => "pointer",
        "position" => "absolute", "bottom" => "26px", "left" => "calc(var(--at) * (100% - 110px))",
        "width" => "110px", "height" => "110px", "font-size" => "84px", "line-height" => "110px", "text-align" => "center",
        "user-select" => "none", "touch-action" => "manipulation", "transition" => "left 420ms ease-in-out"),
    CSS(".bt-break-cat > span", "display" => "block", "animation" => "bt-break-breathe 3.2s steps(24) infinite",
        "transform-origin" => "50% 90%"),
    CSS(".bt-break-cat.bt-break-hop > span", "animation" => "bt-break-hop 420ms ease-in-out"),
    CSS(".bt-break-cat:focus-visible", "outline" => "3px solid #3b82f6", "border-radius" => "24px"),
    CSS(".bt-break-keyboard", "position" => "absolute", "bottom" => "0", "left" => "50%", "transform" => "translateX(-50%)",
        "width" => "100%", "height" => "34px", "border-radius" => "8px", "opacity" => "0.85",
        "background" => "repeating-linear-gradient(90deg, #f8fafc 0 26px, #94a3b8 26px 30px) padding-box",
        "border" => "4px solid #94a3b8", "box-sizing" => "border-box"),
    # A heart or a fish over the cat after each click.
    CSS(".bt-break-float", "position" => "absolute", "bottom" => "120px", "left" => "calc(var(--at) * (100% - 110px) + 42px)",
        "font-size" => "28px", "pointer-events" => "none", "animation" => "bt-break-float 900ms ease-out forwards"),
    CSS("@keyframes bt-break-breathe", CSS("0%, 100%", "transform" => "scale(1)"), CSS("50%", "transform" => "scale(1.05, 0.96)")),
    CSS("@keyframes bt-break-hop", CSS("0%, 100%", "transform" => "translateY(0)"), CSS("50%", "transform" => "translateY(-34px) rotate(-6deg)")),
    CSS("@keyframes bt-break-float", CSS("0%", "opacity" => "1", "transform" => "translateY(0)"),
        CSS("100%", "opacity" => "0", "transform" => "translateY(-60px)")),
    CSS("@media (prefers-reduced-motion: reduce)",
        CSS(".bt-break-cat > span, .bt-break-cat.bt-break-hop > span, .bt-break-float", "animation-duration" => "1ms", "animation-iteration-count" => "1")),

    CSS(".bt-break-foot", "padding" => "14px 20px max(4vh, 20px)", "text-align" => "center", "display" => "flex",
        "flex-direction" => "column", "align-items" => "center", "gap" => "10px"),
    CSS(".bt-break-says", "min-height" => "1.5em", "font-size" => "16px"),
    CSS(".bt-break-buttons", "display" => "flex", "gap" => "10px", "flex-wrap" => "wrap", "justify-content" => "center"),
    CSS(".bt-break-buttons button, .bt-break-full",
        "appearance" => "none", "font" => "inherit", "color" => "inherit", "cursor" => "pointer", "padding" => "10px 18px",
        "background" => "rgba(255,255,255,0.75)", "border" => "1px solid rgba(31,58,77,0.25)", "border-radius" => "999px"),
    CSS(".bt-break-buttons button:hover, .bt-break-full:hover", "background" => "#ffffff"),

    # ── the screensaver: only what is left of the break stays, small ─────────
    CSS(".bt-break-canvas", "position" => "absolute", "inset" => "0", "width" => "100%", "height" => "100%",
        "animation" => "bt-break-appear 1.6s ease-out"),
    CSS("@keyframes bt-break-appear", CSS("from", "opacity" => "0"), CSS("to", "opacity" => "1")),
    CSS(".bt-break-saving", "cursor" => "none"),
    CSS(".bt-break-saving .bt-break-field, .bt-break-saving .bt-break-foot, .bt-break-saving .bt-break-full, " *
        ".bt-break-saving .bt-break-message, .bt-break-saving .bt-break-until", "visibility" => "hidden"),
    CSS(".bt-break-saving .bt-break-text", "position" => "absolute", "right" => "28px", "bottom" => "22px", "margin" => "0",
        "padding" => "0", "color" => "rgba(255,255,255,0.75)", "text-align" => "right", "gap" => "0"),
    CSS(".bt-break-saving .bt-break-title", "font-size" => "16px", "letter-spacing" => "0"),
    CSS(".bt-break-saving .bt-break-left", "font-size" => "30px"),
    CSS(".bt-break-full", "position" => "absolute", "top" => "16px", "right" => "16px"),

    # ── the note before a break ──────────────────────────────────────────────
    CSS(".bt-break-soon",
        "position" => "fixed", "left" => "50%", "bottom" => "84px", "transform" => "translateX(-50%)", "z-index" => "9997",
        "display" => "flex", "align-items" => "center", "gap" => "10px", "padding" => "8px 16px", "white-space" => "nowrap",
        "background" => "var(--bw-bg-panel)", "color" => "var(--bw-text)", "border" => "1px solid var(--bw-border-strong)",
        "border-radius" => "999px", "box-shadow" => "var(--bw-shadow-md)", "font-family" => "var(--bw-font)",
        "font-size" => "var(--bw-font-size-ui)", "pointer-events" => "none", "font-variant-numeric" => "tabular-nums"),
    CSS(".bt-break-soon[hidden]", "display" => "none"),
)
