# The app chat's pane: the planner and the conversation side by side, on a phone
# as two tabs.
function BonitoAgents.chat_pane(app::BreaksApp, view)
    chat = DOM.div(ChatNotice(view), ChatTranscript(view), ChatComposer(view), ChatToolbar(); class = "bt-plan-chat")
    panes = BonitoWidgets.Workspace(
        [BonitoWidgets.Panel("plan", Planner(app, viewing_user(view).name); label = "Plan"),
         BonitoWidgets.Panel("chat", chat; label = "Chat")];
        layout = BonitoWidgets.workspacelayout(BonitoWidgets.hsplit(
            BonitoWidgets.tabgroup("plan"), BonitoWidgets.tabgroup("chat"); fractions = [0.64, 0.36])))
    return (ChatHeader(view), DOM.div(panes; class = "bt-plan-split"))
end

"""
    Planner(app, user)

`user`'s plan, for one tab: the next seven days on a timeline, the breaks, and
what comes next. `planner.js` draws it and sends back what the user changes.
"""
struct Planner
    app::BreaksApp
    user::String
end

const PlannerLib = Bonito.ES6Module(joinpath(@__DIR__, "planner.js"))

function Bonito.jsrender(session::Bonito.Session, planner::Planner)
    app, who = planner.app, presence!(planner.app, planner.user)
    # The user's changes, as `[action, id, value]`; `refused` says why one can't be.
    act = Observable{Any}(nothing)
    refused = Observable("")
    on(session, act) do a
        a isa AbstractVector && length(a) == 3 || return
        try
            plan_action!(app, who, Val(Symbol(a[1])), Int(a[2]), a[3])
            refused[] = ""
        catch e
            e isa AppError || rethrow()
            refused[] = e.msg
            notify!(who.changed)        # the page shows the plan as it is again
        end
    end
    fresh() = @lock app.lock planner_data(who.person, app.now())
    data = Observable(fresh())
    on(session, who.changed) do _
        data[] = fresh()
    end
    root = DOM.div(; class = "bt-plan")
    connect = js"""$(PlannerLib).then(lib => new lib.Planner($(root), $(data), $(refused), $(act)))"""
    return Bonito.jsrender(session, DOM.div(AppUIStyles, PlannerStyles, root, connect; class = "bt-plan-wrap"))
end

# ── what the page is sent ───────────────────────────────────────────────────

hours_data(::Nothing) = nothing
hours_data(h::Hours) = Dict{String,Any}("from" => h.from, "to" => h.to)

block_data(b::Block) = Dict{String,Any}("rule" => b.rule, "title" => b.title, "from" => b.from, "to" => b.to, "fixed" => b.fixed)

function rule_data(r::Rule)
    d = Dict{String,Any}("id" => r.id, "title" => r.title, "minutes" => r.minutes, "message" => r.message,
                         "days" => r.days, "limits" => limits_label(r), "enabled" => r.enabled)
    return merge!(d, when_data(r.when))
end
when_data(w::At) = Dict{String,Any}("kind" => "at", "time" => w.time)
when_data(w::Every) = Dict{String,Any}("kind" => "every", "work" => w.work, "long_nth" => w.long_nth, "long_minutes" => w.long_minutes)

function day_data(p::Person, date::Date, now::DateTime)
    is_today = date == today(p, now)
    blocks = is_today ? remaining_blocks(p, now) : day_blocks(p.plan, date)
    at(t) = clamp(round(Int, minutes_between(to_utc(p, date, 0), t)), 0, 1440)
    past = [Dict{String,Any}("title" => e.title, "from" => at(e.from), "to" => at(e.to), "outcome" => e.outcome)
            for e in p.log if e.date == date && e.outcome in ("taken", "skipped")]
    c = day_change(p.plan, date)
    own = any(r -> r.from == r.until == date, p.plan.rules)
    return Dict{String,Any}("date" => string(date), "weekday" => dayofweek(date), "short" => is_today ? "Today" : dayabbr(date),
                            "number" => day(date), "name" => dayname(date), "long" => Dates.format(date, "E, u d"),
                            "today" => is_today, "hours" => hours_data(hours_on(p.plan, date)),
                            "changed" => c !== nothing || own, "blocks" => block_data.(blocks), "past" => past)
end

function planner_data(p::Person, now::DateTime)
    date, t = today(p, now), local_time(now, p.offset)
    time = minute_of(t)
    # What comes next, however it comes about.
    next = p.postponed !== nothing ? (title = p.postponed.title, from = minute_of(local_time(p.postponed.from, p.offset))) :
        (b = remaining_blocks(p, now); isempty(b) ? nothing : (title = first(b).title, from = first(b).from))
    counted = tally(p, now)
    return Dict{String,Any}(
        "days" => [day_data(p, date + Day(i), now) for i in 0:6], "now" => time,
        "rules" => rule_data.(p.plan.rules), "always" => p.plan.always, "saver" => p.plan.screensaver,
        "next" => next === nothing ? nothing : Dict{String,Any}("title" => next.title, "from" => next.from, "minutes" => max(0, next.from - time)),
        "quiet" => is_quiet(p, now) ? Dates.format(local_time(p.quiet_until, p.offset), Date(local_time(p.quiet_until, p.offset)) == date ? "HH:MM" : "E HH:MM") : "",
        "taken" => counted.taken, "skipped" => counted.skipped)
end

# ── what the page sends ─────────────────────────────────────────────────────

replan!(f, app::BreaksApp, who::Presence) = update!((p, now) -> replan!(p, f(p.plan), now), app, who)

# The day a change is for, or every week's with "".
only_day(value) = isempty(value["day"]) ? nothing : parse_date(value["day"])

const PRESETS = (
    lunch = plan -> Rule(; id = 0, title = "Lunch", minutes = 45, when = At(750), message = "Eat something good, away from the screen."),
    regular = plan -> Rule(; id = 0, title = "Stretch", minutes = 10, when = Every(50)),
    pomodoro = plan -> Rule(; id = 0, title = "Pomodoro", minutes = 5, when = Every(25, 4, 20)),
    evening = plan -> (h = something(plan.hours..., Hours(540, 1080)); Rule(; id = 0, title = "Done for today", minutes = max(60, 1440 - h.to),
                              when = At(min(h.to, 1380)), days = [d for d in 1:7 if plan.hours[d] !== nothing], message = "That's it for today. See you tomorrow.")),
    other = plan -> Rule(; id = 0, title = "Break", minutes = 5, when = Every(60)))

plan_action!(app::BreaksApp, who::Presence, ::Val{:add}, ::Int, preset) =
    replan!(plan -> put_rule(plan, PRESETS[Symbol(preset)](plan)), app, who)

# One field of a rule, as its input has it.
plan_action!(app::BreaksApp, who::Presence, ::Val{:set}, id::Int, (field, value)) =
    replan!(plan -> put_rule(plan, with_field(find_rule(plan, id), Val(Symbol(field)), value)), app, who)

with_field(r::Rule, ::Val{:title}, v)   = change(r; title = String(v))
with_field(r::Rule, ::Val{:message}, v) = change(r; message = String(strip(v)))
with_field(r::Rule, ::Val{:minutes}, v) = change(r; minutes = Int(v))
with_field(r::Rule, ::Val{:enabled}, v) = change(r; enabled = v)
with_field(r::Rule, ::Val{:days}, v)    = change(r; days = length(v) == 7 ? Int[] : Int.(v))
with_field(r::Rule, ::Val{:time}, v)    = change(r; when = At(clock_minutes(v)))
with_field(r::Rule, ::Val{:work}, v)    = change(r; when = Every(Int(v), r.when.long_nth, r.when.long_minutes))
with_field(r::Rule, ::Val{:long_nth}, v) =
    change(r; when = Every(r.when.work, Int(v), v == 0 ? 0 : max(r.when.long_minutes, 2 * r.minutes)))
with_field(r::Rule, ::Val{:long_minutes}, v) = change(r; when = Every(r.when.work, r.when.long_nth, Int(v)))
with_field(::Rule, ::Val{F}, _) where {F} = throw(AppError("a break has no $F"))

plan_action!(app::BreaksApp, who::Presence, ::Val{:remove}, id::Int, _) = replan!(plan -> remove_rule(plan, id), app, who)
plan_action!(app::BreaksApp, who::Presence, ::Val{:leave_out}, id::Int, day) =
    replan!(plan -> without_rule(plan, id, parse_date(day)), app, who)
plan_action!(app::BreaksApp, who::Presence, ::Val{:reset_day}, ::Int, day) =
    replan!(plan -> reset_day(plan, parse_date(day)), app, who)
plan_action!(app::BreaksApp, who::Presence, ::Val{:move}, id::Int, value) =
    replan!(plan -> move_rule(plan, id, Int(value["time"]), Int(value["minutes"]), only_day(value)), app, who)

function plan_action!(app::BreaksApp, who::Presence, ::Val{:hours}, ::Int, value)
    h = value["from"] === nothing ? nothing : Hours(Int(value["from"]), Int(value["to"]))
    on = only_day(value)
    replan!(plan -> set_hours(plan, on === nothing ? Int.(value["days"]) : on, h), app, who)
end

plan_action!(app::BreaksApp, who::Presence, ::Val{:always}, ::Int, on) = replan!(plan -> change(plan; always = on), app, who)
plan_action!(app::BreaksApp, who::Presence, ::Val{:saver}, ::Int, name) = replan!(plan -> set_screensaver(plan, name), app, who)

plan_action!(app::BreaksApp, who::Presence, ::Val{:rest}, ::Int, minutes) = update!((p, now) -> rest!(p, now, Int(minutes)), app, who)
# For so many minutes, 0 for not any more, or -1 for the rest of the day.
plan_action!(app::BreaksApp, who::Presence, ::Val{:quiet}, ::Int, minutes) = update!(app, who) do p, now
    quiet!(p, minutes == 0 ? DateTime(0) : minutes < 0 ? to_utc(p, today(p, now) + Day(1), 0) : now + Minute(Int(minutes)))
end
plan_action!(::BreaksApp, ::Presence, ::Val{A}, id::Int, _) where {A} = throw(AppError("the planner has no \"$A\""))

# ── its look ────────────────────────────────────────────────────────────────

const PlannerStyles = Styles(
    CSS(".bt-plan-split", "flex" => "1 1 0", "min-height" => "0", "display" => "flex"),
    CSS(".bt-plan-chat", "flex" => "1 1 0", "min-height" => "0", "min-width" => "0",
        "display" => "flex", "flex-direction" => "column", "background" => "var(--bw-bg)"),
    CSS(".bt-plan-wrap", "flex" => "1 1 0", "min-height" => "0", "overflow-y" => "auto", "background" => "var(--bw-bg-panel)",
        "container-type" => "inline-size"),
    CSS(".bt-plan", "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-4)",
        "padding" => "var(--bw-space-4)", "color" => "var(--bw-text)", "font-size" => "var(--bw-font-size)"),
    CSS(".bt-plan-row", "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-2)"),
    CSS(".bt-plan-spacer", "flex" => "1 1 auto"),
    CSS(".bt-plan-muted", "color" => "var(--bw-text-muted)", "font-size" => "var(--bw-font-size-ui)"),
    CSS(".bt-plan-refused", "color" => "var(--bw-error)", "font-size" => "var(--bw-font-size-ui)"),
    CSS(".bt-plan-refused:empty", "display" => "none"),
    CSS(".bt-plan-heading", "font-weight" => "600", "margin" => "0", "font-size" => "var(--bw-font-size)"),

    # ── what comes next ──────────────────────────────────────────────────────
    CSS(".bt-plan-next", "display" => "flex", "align-items" => "center", "flex-wrap" => "wrap", "gap" => "var(--bw-space-3)",
        "padding" => "var(--bw-space-3) var(--bw-space-4)", "background" => "var(--bw-accent-bg)", "border-radius" => "var(--bw-radius)"),
    CSS(".bt-plan-cat", "font-size" => "30px", "line-height" => "1"),
    CSS(".bt-plan-next-text", "flex" => "1 1 180px"),
    CSS(".bt-plan-next-title", "font-weight" => "600", "font-size" => "var(--bw-font-size-lg)"),

    # ── buttons side by side, one of them on ─────────────────────────────────
    CSS(".bt-plan-choice", "display" => "inline-flex", "gap" => "2px", "padding" => "2px",
        "background" => "var(--bw-bg-hover)", "border-radius" => "var(--bw-radius)"),
    CSS(".bt-plan-choice button",
        "appearance" => "none", "border" => "0", "background" => "transparent", "font" => "inherit", "cursor" => "pointer",
        "font-size" => "var(--bw-font-size-ui)", "color" => "var(--bw-text-muted)", "padding" => "4px 10px",
        "border-radius" => "var(--bw-radius-sm)", "white-space" => "nowrap"),
    CSS(".bt-plan-choice button:hover", "color" => "var(--bw-text)"),
    CSS(".bt-plan-choice button[aria-pressed='true']", "background" => "var(--bw-bg-panel)", "color" => "var(--bw-text)",
        "font-weight" => "600", "box-shadow" => "var(--bw-shadow-sm)"),
    CSS(".bt-plan-days", "display" => "flex", "width" => "100%", "box-sizing" => "border-box"),
    CSS(".bt-plan-days button", "flex" => "1 1 0", "min-width" => "0", "padding" => "5px 2px", "display" => "flex",
        "flex-direction" => "column", "align-items" => "center", "gap" => "0"),
    CSS(".bt-plan-daynumber", "font-size" => "var(--bw-font-size-xs)", "font-weight" => "400", "color" => "var(--bw-text-muted)"),
    # A day that differs from the usual week has a dot.
    CSS(".bt-plan-changed .bt-plan-daynumber::after", "content" => "' •'", "color" => "var(--bw-accent)"),

    # ── the timeline ─────────────────────────────────────────────────────────
    CSS(".bt-plan-line", "position" => "relative", "height" => "92px", "margin" => "2px 8px 0", "user-select" => "none"),
    CSS(".bt-plan-track", "position" => "absolute", "left" => "0", "right" => "0", "top" => "6px", "height" => "58px",
        "border-radius" => "var(--bw-radius-sm)", "background" => "var(--bw-bg-hover)", "overflow" => "hidden"),
    CSS(".bt-plan-work", "position" => "absolute", "top" => "0", "bottom" => "0", "background" => "var(--bw-accent-bg)"),
    CSS(".bt-plan-tick", "position" => "absolute", "top" => "68px", "transform" => "translateX(-50%)",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-faint)", "font-variant-numeric" => "tabular-nums"),
    CSS(".bt-plan-now", "position" => "absolute", "top" => "0", "height" => "70px", "width" => "2px", "margin-left" => "-1px",
        "background" => "var(--bw-error)", "z-index" => "3", "pointer-events" => "none"),
    # A handle on each end of the work hours.
    CSS(".bt-plan-edge", "position" => "absolute", "top" => "2px", "height" => "66px", "width" => "13px", "margin-left" => "-6px",
        "cursor" => "ew-resize", "touch-action" => "none", "z-index" => "2", "display" => "grid", "place-items" => "center"),
    CSS(".bt-plan-edge::before", "content" => "''", "width" => "4px", "height" => "26px", "border-radius" => "2px",
        "background" => "var(--bw-accent)"),
    CSS(".bt-plan-block", "position" => "absolute", "top" => "6px", "height" => "58px", "box-sizing" => "border-box",
        "border-radius" => "4px", "overflow" => "hidden", "font-size" => "var(--bw-font-size-xs)", "line-height" => "1.3",
        "padding" => "4px 5px", "z-index" => "1"),
    CSS(".bt-plan-fixed", "background" => "#e0815a", "color" => "#fff", "cursor" => "grab", "touch-action" => "none"),
    CSS(".bt-plan-regular", "background" => "color-mix(in srgb, #4d9a86 75%, transparent)", "color" => "#fff", "padding" => "4px 0"),
    CSS(".bt-plan-taken", "background" => "var(--bw-success)", "color" => "#fff", "opacity" => "0.55"),
    CSS(".bt-plan-skipped", "border" => "1px dashed var(--bw-text-faint)", "min-width" => "3px"),
    CSS(".bt-plan-block b", "display" => "block", "font-weight" => "600", "white-space" => "nowrap", "overflow" => "hidden",
        "text-overflow" => "ellipsis"),
    CSS(".bt-plan-grip", "position" => "absolute", "right" => "0", "top" => "0", "bottom" => "0", "width" => "7px",
        "cursor" => "ew-resize", "touch-action" => "none"),
    CSS(".bt-plan-dragging", "box-shadow" => "var(--bw-shadow-md)", "z-index" => "4", "overflow" => "visible", "opacity" => "0.92"),

    # ── the breaks ───────────────────────────────────────────────────────────
    CSS(".bt-plan-rules", "display" => "flex", "flex-direction" => "column", "gap" => "var(--bw-space-2)"),
    CSS(".bt-plan-rule", "display" => "flex", "flex-direction" => "column", "gap" => "8px", "padding" => "10px 12px",
        "border" => "1px solid var(--bw-border)", "border-radius" => "var(--bw-radius)"),
    CSS(".bt-plan-rule-off", "opacity" => "0.55"),
    CSS(".bt-plan-input", "box-sizing" => "border-box", "font" => "inherit", "font-size" => "var(--bw-font-size-ui)",
        "color" => "var(--bw-text)", "background" => "var(--bw-bg)", "border" => "1px solid var(--bw-border)",
        "border-radius" => "var(--bw-radius-sm)", "padding" => "4px 8px"),
    CSS(".bt-plan-input:focus", "outline" => "none", "border-color" => "var(--bw-accent)", "box-shadow" => "0 0 0 3px var(--bw-accent-bg)"),
    CSS(".bt-plan-input[type='number']", "width" => "62px", "text-align" => "right"),
    CSS(".bt-plan-title", "flex" => "1 1 130px", "font-weight" => "600", "font-size" => "var(--bw-font-size)"),
    CSS(".bt-plan-message", "flex" => "1 1 200px"),
    CSS(".bt-plan-limits", "font-size" => "var(--bw-font-size-xs)", "background" => "var(--bw-bg-hover)", "border-radius" => "999px",
        "padding" => "1px 8px", "color" => "var(--bw-text-muted)"),
    CSS(".bt-plan-weekdays", "display" => "inline-flex", "gap" => "3px"),
    CSS(".bt-plan-weekdays button", "appearance" => "none", "font" => "inherit", "font-size" => "var(--bw-font-size-xs)",
        "width" => "26px", "height" => "26px", "padding" => "0", "border-radius" => "50%", "cursor" => "pointer",
        "border" => "1px solid var(--bw-border)", "background" => "transparent", "color" => "var(--bw-text-muted)"),
    CSS(".bt-plan-weekdays button[aria-pressed='true']", "background" => "var(--bw-accent)", "border-color" => "var(--bw-accent)",
        "color" => "var(--bw-accent-fg)"),
    CSS(".bt-plan-toggle", "display" => "inline-flex", "align-items" => "center", "gap" => "6px", "cursor" => "pointer",
        "font-size" => "var(--bw-font-size-ui)"),

    # ── a look at a screensaver ──────────────────────────────────────────────
    CSS(".bt-plan-preview", "position" => "fixed", "inset" => "0", "z-index" => "10000", "background" => "#000", "cursor" => "none"),
    CSS(".bt-plan-preview canvas", "width" => "100%", "height" => "100%", "display" => "block"),
)
