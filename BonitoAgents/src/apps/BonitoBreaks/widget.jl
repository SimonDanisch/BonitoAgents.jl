# Today's breaks, small: what comes next and when, and the day as a line.

BonitoAgents.app_widgets(::BreaksApp) =
    [AppWidget(:today, "Today's breaks", "What comes next, and the day on a line.")]

"Today for one page: `window` is where it is shown."
struct TodayWidget
    app::BreaksApp
    window::WidgetWindow
end
BonitoAgents.app_widget(app::BreaksApp, ::Val{:today}, window::WidgetWindow) = TodayWidget(app, window)

function Bonito.jsrender(session::Bonito.Session, w::TodayWidget)
    app, who = w.app, presence!(w.app, viewing_user(w.window).name)
    pause, plan = Observable(false), Observable(false)
    on(session, pause) do _
        update!((p, now) -> rest!(p, now, 5), app, who)
    end
    chat = app_chat(w.window.server, app)
    on(session, plan) do _
        show_chat!(w.window, chat.id)
    end
    today_now() = @lock app.lock today_dom(who.person, app.now())
    shown = map(_ -> today_now(), session, who.changed)
    return Bonito.jsrender(session, DOM.div(
        AppUIStyles, TodayStyles, shown,
        DOM.div(AppButton("Break now"; variant = :secondary, size = :small, title = "Five minutes, from now",
                          onclick = js"event => $(pause).notify(true)"),
                chat === nothing ? () : AppButton("Open the plan"; variant = :ghost, size = :small,
                                                  onclick = js"event => $(plan).notify(true)");
                class = "bt-today-actions");
        class = "bt-today"))
end

function today_dom(p::Person, now::DateTime)
    time = minute_of(local_time(now, p.offset))
    blocks = remaining_blocks(p, now)
    return DOM.div(DOM.div(headline(p, now, time, blocks); class = "bt-today-next"),
                   day_line(p, now, time, blocks),
                   DOM.div((DOM.div(DOM.span(clock_label(b.from); class = "bt-today-time"), DOM.span(b.title),
                                    DOM.span("$(b.to - b.from) min"; class = "bt-today-length"); class = "bt-today-row")
                            for b in first(blocks, 4)); class = "bt-today-list");
                   class = "bt-today-day")
end

function headline(p::Person, now::DateTime, time::Int, blocks::Vector{Block})
    p.current === nothing || return "$(p.current.title) until $(clock_label(minute_of(local_time(p.current.to, p.offset))))"
    p.postponed === nothing || return "$(p.postponed.title) " * wait_text(minute_of(local_time(p.postponed.from, p.offset)) - time)
    isempty(blocks) && return is_quiet(p, now) ? "No breaks for now" : "No more breaks today"
    return "$(first(blocks).title) " * wait_text(first(blocks).from - time)
end

wait_text(minutes::Int) = minutes <= 0 ? "now" : minutes < 60 ? "in $minutes min" :
    "in $(minutes ÷ 60) h" * (minutes % 60 == 0 ? "" : " $(minutes % 60) min")

# The work hours as a line, with the breaks that were and those to come, and now.
function day_line(p::Person, now::DateTime, time::Int, blocks::Vector{Block})
    date = today(p, now)
    hours = something(hours_on(p.plan, date), Hours(540, 1080))
    from, to = min(hours.from, time), max(hours.to, time)
    at(t) = minute_of(local_time(t, p.offset))
    # `data-kind` and not a class: up to Bonito 5.4, an SVG element with a class
    # can only come with the page, not as an update.
    mark(a, b, kind) = SVG.rect(; x = a, y = 6, width = max(b - a, 4), height = 20, rx = 3, var"data-kind" = kind)
    past = [mark(at(e.from), at(e.to), e.outcome) for e in p.log
            if e.date == date && e.outcome in ("taken", "skipped") && at(e.to) >= at(e.from)]
    return DOM.div(
        DOM.div(SVG.svg(SVG.rect(; x = hours.from, y = 13, width = hours.to - hours.from, height = 6, rx = 3, var"data-kind" = "hours"),
                past, [mark(b.from, b.to, "coming") for b in blocks],
                SVG.rect(; x = time - 1, y = 0, width = 3, height = 32, var"data-kind" = "now");
                viewBox = "$(from - 4) 0 $(to - from + 8) 32", preserveAspectRatio = "none"); class = "bt-today-line"),
        DOM.div(DOM.span(clock_label(from)), DOM.span(clock_label(to)); class = "bt-today-ends"))
end

const TodayStyles = Styles(
    CSS(".bt-today", "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-3)",
        "padding" => "var(--bw-space-4)", "font-size" => "var(--bw-font-size-ui)", "color" => "var(--bw-text)"),
    CSS(".bt-today-day", "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-3)"),
    CSS(".bt-today-next", "font-size" => "var(--bw-font-size-lg)", "font-weight" => "600"),
    CSS(".bt-today-line svg", "display" => "block", "width" => "100%", "height" => "32px"),
    CSS(".bt-today-line [data-kind=hours]", "fill" => "var(--bw-border-strong)"),
    CSS(".bt-today-line [data-kind=coming]", "fill" => "var(--bw-accent)"),
    CSS(".bt-today-line [data-kind=taken]", "fill" => "var(--bw-success)"),
    CSS(".bt-today-line [data-kind=skipped]", "fill" => "var(--bw-text-faint)"),
    CSS(".bt-today-line [data-kind=now]", "fill" => "var(--bw-text)"),
    CSS(".bt-today-ends", "display" => "flex", "justify-content" => "space-between",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-today-list", "display" => "flex", "flex-direction" => "column", "gap" => "2px"),
    CSS(".bt-today-row", "display" => "flex", "gap" => "var(--bw-space-3)"),
    CSS(".bt-today-time", "font-variant-numeric" => "tabular-nums", "color" => "var(--bw-text-muted)"),
    CSS(".bt-today-length", "margin-left" => "auto", "color" => "var(--bw-text-muted)"),
    CSS(".bt-today-actions", "display" => "flex", "gap" => "var(--bw-space-2)"),
)
