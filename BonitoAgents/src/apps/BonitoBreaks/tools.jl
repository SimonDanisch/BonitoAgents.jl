# What the app chat's agent can do: read the plan and change it. Only that chat,
# so no other one carries these tools in its context.

const DAYS = Param(String, "Weekdays as \"mon,wed\", \"mon-fri\" or \"all\".", "")
const RULE_ID = Param(Int, "The break's number (`#3` is 3).")

BonitoAgents.app_tools(::BreaksApp) = [
    AppTool(:breaks_plan,
        "The user's break plan: work hours, every break with its number, how each of the next " *
        "days looks, and how the last breaks went.", (;); scope = AppChat()),
    AppTool(:breaks_hours,
        "Set the work hours of weekdays, or of one `date` only. Empty `from` and `to` make it a day off.",
        (days = DAYS,
         date = Param(String, "Only this day, as 2027-01-31, instead of `days`.", ""),
         from = Param(String, "Work starts, as 09:00.", ""),
         to = Param(String, "Work ends, as 18:00.", ""));
        scope = AppChat()),
    AppTool(:breaks_set,
        "Add a break to the plan, or change one (`id`; only the arguments you give change). It " *
        "comes `at` a time of the day, or `every` so many minutes of work: work counts while the user is " *
        "active in BonitoAgents, and starts anew after any rest of at least the break's length.",
        (id = Param(Int, "The break to change; leave it out to add one.", 0),
         title = Param(String, "What it is called, e.g. Lunch.", ""),
         minutes = Param(Int, "How long it takes.", 0),
         at = Param(String, "The time it starts, as 12:30.", ""),
         every = Param(Int, "Minutes of work before it, at least 5.", 0),
         long_nth = Param(Int, "Every n-th one is longer (with `every`), 0: none.", -1),
         long_minutes = Param(Int, "How long that one takes.", 0),
         days = DAYS,
         after = Param(String, "Only after this time of the day (with `every`).", ""),
         before = Param(String, "Only before this time of the day (with `every`).", ""),
         first_day = Param(String, "The first date it counts, as 2027-01-31; \"none\" for no limit.", ""),
         last_day = Param(String, "The last date it counts; the same as `first_day` for a single day.", ""),
         message = Param(String, "What the user reads during it, e.g. something to do.", ""),
         enabled = Param(Bool, "Off keeps it in the plan without effect.", true));
        scope = AppChat()),
    AppTool(:breaks_remove,
        "Remove a break from the plan, or only leave it out on one `date`.",
        (id = RULE_ID, date = Param(String, "Only on this day, as 2027-01-31.", "")); scope = AppChat()),
    AppTool(:breaks_quiet,
        "No breaks for the next `minutes`, e.g. for a meeting. 0 ends that.",
        (minutes = Param(Int, "How long."),); scope = AppChat()),
    AppTool(:breaks_screensaver,
        "The screensaver shown during a break once the mouse rests: aurora, stars, cat, or none.",
        (name = Param(String, "Which one."),); scope = AppChat()),
]

BonitoAgents.app_briefing(::BreaksApp) = """
# The Breaks app

This chat is the BonitoAgents Breaks app. Next to this conversation the user
sees their plan on a timeline of the day; during a break a screen blocks all of
BonitoAgents for them, while agents go on working. Help them plan: read the plan
with `breaks_plan`, change it with `breaks_hours`, `breaks_set` and
`breaks_remove`, and read it again to check how the days look now.

Rules can be combined: a short break every 25 minutes of work with every 4th one
longer, lunch at another time on Fridays, a walk only in the afternoon, a long
break at 18:00 that ends the day, something for a single date. When a wish has
no direct rule, say so and offer the closest one. Ask when a wish is unclear,
for example whether something is for today or for every week.
Keep your answers short: the timeline shows the outcome.
"""

# ── reading what an agent writes ────────────────────────────────────────────

const WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")

function weekday(s::AbstractString)
    i = findfirst(==(first(lowercase(strip(s)), 3)), WEEKDAYS)
    i === nothing && throw(AppError("\"$s\" is not a weekday like mon"))
    return i
end

function parse_days(s::AbstractString)
    lowercase(strip(s)) == "all" && return collect(1:7)
    days = Int[]
    for part in split(s, ','; keepempty = false)
        ends = weekday.(split(part, '-'))
        length(ends) <= 2 || throw(AppError("\"$part\" is not a range of days like mon-fri"))
        a, b = first(ends), last(ends)
        append!(days, a <= b ? (a:b) : [a:7; 1:b])
    end
    isempty(days) && throw(AppError("name the days, like mon-fri"))
    return sort!(unique!(days))
end

function parse_date(s::AbstractString)
    d = tryparse(Date, strip(s), dateformat"yyyy-mm-dd")
    d === nothing && throw(AppError("\"$s\" is not a date like 2027-01-31"))
    return d
end

# ── the plan as text ────────────────────────────────────────────────────────

days_label(days::Vector{Int}) = isempty(days) || length(days) == 7 ? "every day" :
    days == 1:5 ? "Mon to Fri" : days == 6:7 ? "Sat and Sun" : join((titlecase(WEEKDAYS[d]) for d in days), ", ")

duration_label(m::Int) = m < 60 ? "$m min" : m % 60 == 0 ? "$(m ÷ 60) h" : "$(m ÷ 60) h $(m % 60) min"

when_label(r::Rule) = when_label(r, r.when)
when_label(r::Rule, w::At) = "at $(clock_label(w.time)) for $(duration_label(r.minutes))"
when_label(r::Rule, w::Every) = "$(duration_label(r.minutes)) after every $(duration_label(w.work)) of work" *
    (w.long_nth == 0 ? "" : ", every $(w.long_nth). one $(duration_label(w.long_minutes))")

# The limits a rule has on top of its days, "" without any.
function limits_label(r::Rule)
    parts = String[]
    r.after > 0 && r.before < 1440 ? push!(parts, "only $(clock_label(r.after)) to $(clock_label(r.before))") :
        r.after > 0 ? push!(parts, "only after $(clock_label(r.after))") :
        r.before < 1440 && push!(parts, "only before $(clock_label(r.before))")
    r.from !== nothing && r.from == r.until ? push!(parts, "only on $(r.from)") :
        append!(parts, filter(!isempty, [r.from === nothing ? "" : "from $(r.from)", r.until === nothing ? "" : "until $(r.until)"]))
    return join(parts, ", ")
end

rule_line(r::Rule) = "#$(r.id) $(r.title): " * join(filter(!isempty,
    [when_label(r), days_label(r.days), limits_label(r), r.enabled ? "" : "switched off",
     isempty(r.message) ? "" : "message: \"$(r.message)\""]), "; ")

function day_line(p::Person, date::Date)
    h = hours_on(p.plan, date)
    blocks = ["$(clock_label(b.from))$(b.fixed ? "" : "*") $(b.title) ($(duration_label(b.to - b.from)))" for b in day_blocks(p.plan, date)]
    return Dates.format(date, "e yyyy-mm-dd") * ": " * (h === nothing ? "no work" : "work $(clock_label(h.from)) to $(clock_label(h.to))") *
           (isempty(blocks) ? ", no breaks" : "; " * join(blocks, ", "))
end

function plan_text(p::Person, now::DateTime; days::Int = 7)
    plan, date = p.plan, today(p, now)
    hours = [(d, plan.hours[d]) for d in 1:7]
    lines = ["Now: " * Dates.format(local_time(now, p.offset), "e yyyy-mm-dd HH:MM") * " (the user's time)",
             "Work hours: " * join(("$(titlecase(WEEKDAYS[d])) " * (h === nothing ? "off" : "$(clock_label(h.from))-$(clock_label(h.to))") for (d, h) in hours), ", "),
             "Breaks after so much work also come outside the work hours: " * (plan.always ? "yes" : "no")]
    push!(lines, "Screensaver: " * (isempty(plan.screensaver) ? "none" : plan.screensaver))
    push!(lines, isempty(plan.rules) ? "No breaks planned." : "Breaks:")
    append!(lines, ("  " * rule_line(r) for r in plan.rules))
    push!(lines, "The next days (* where it falls when they work without a pause):")
    append!(lines, ("  " * day_line(p, date + Day(i)) for i in 0:(days - 1)))
    is_quiet(p, now) && push!(lines, "No breaks until " * Dates.format(local_time(p.quiet_until, p.offset), "e HH:MM"))
    t = tally(p, now)
    push!(lines, "Last 7 days: $(t.taken) taken, $(t.skipped) skipped")
    return join(lines, "\n")
end

# ── the calls ───────────────────────────────────────────────────────────────

person_of(app::BreaksApp, call::AppCall) = presence!(app, caller_user(call).name)

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_plan}, call::AppCall)
    who = person_of(app, call)
    return @lock app.lock plan_text(who.person, app.now())
end

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_hours}, call::AppCall)
    (; days, date, from, to) = call.args
    isempty(days) == isempty(date) && throw(AppError("give either `days` or a `date`"))
    isempty(from) == isempty(to) || throw(AppError("give both `from` and `to`, or neither for a day off"))
    hours = isempty(from) ? nothing : Hours(clock_minutes(from), clock_minutes(to))
    on = isempty(date) ? parse_days(days) : parse_date(date)
    return update!(app, person_of(app, call)) do p, now
        replan!(p, set_hours(p.plan, on, hours), now)
        "Set. " * day_line(p, on isa Date ? on : first(d for d in today(p, now) .+ Day.(0:6) if dayofweek(d) in on))
    end
end

# One rule as the call wants it: what isn't given stays as it is in `old`.
function edited_rule(old::Rule, a::NamedTuple)
    text(new, was) = isempty(strip(new)) ? was : String(strip(new))
    time(new, was) = isempty(new) ? was : clock_minutes(new)
    day(new, was) = isempty(new) ? was : lowercase(new) == "none" ? nothing : parse_date(new)
    isempty(a.at) || a.every == 0 || throw(AppError("a break comes `at` a time or `every` so many minutes of work, not both"))
    when = if !isempty(a.at)
        At(clock_minutes(a.at))
    elseif a.every > 0 || old.when isa Every
        was = old.when isa Every ? old.when : Every(a.every)
        nth = a.long_nth >= 0 ? a.long_nth : was.long_nth
        Every(a.every > 0 ? a.every : was.work, nth, nth == 0 ? 0 : a.long_minutes > 0 ? a.long_minutes : was.long_minutes)
    else
        old.when
    end
    return change(old; title = text(a.title, old.title), minutes = a.minutes > 0 ? a.minutes : old.minutes, when,
                  message = text(a.message, old.message), days = isempty(a.days) ? old.days : parse_days(a.days),
                  from = day(a.first_day, old.from), until = day(a.last_day, old.until),
                  after = time(a.after, old.after), before = time(a.before, old.before), enabled = a.enabled)
end

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_set}, call::AppCall)
    a = call.args
    if a.id == 0
        isempty(strip(a.title)) && throw(AppError("a new break needs a `title`"))
        a.minutes > 0 || throw(AppError("a new break needs its `minutes`"))
        isempty(a.at) && a.every == 0 && throw(AppError("a new break comes `at` a time or `every` so many minutes of work"))
    end
    return update!(app, person_of(app, call)) do p, now
        old = a.id == 0 ? Rule(; id = 0, title = "", minutes = 1, when = At(0)) : find_rule(p.plan, a.id)
        replan!(p, put_rule(p.plan, edited_rule(old, a)), now)
        "Set. " * rule_line(a.id == 0 ? last(p.plan.rules) : find_rule(p.plan, a.id))
    end
end

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_remove}, call::AppCall)
    (; id, date) = call.args
    return update!(app, person_of(app, call)) do p, now
        title = find_rule(p.plan, id).title
        replan!(p, isempty(date) ? remove_rule(p.plan, id) : without_rule(p.plan, id, parse_date(date)), now)
        isempty(date) ? "Removed \"$title\"." : "\"$title\" is left out on $date."
    end
end

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_quiet}, call::AppCall)
    (; minutes) = call.args
    return update!(app, person_of(app, call)) do p, now
        quiet!(p, minutes <= 0 ? DateTime(0) : now + Minute(minutes))
        minutes <= 0 ? "Breaks come again." : "No breaks for $(duration_label(minutes))."
    end
end

function BonitoAgents.call_tool(app::BreaksApp, ::Val{:breaks_screensaver}, call::AppCall)
    name = lowercase(strip(call.args.name))
    return update!(app, person_of(app, call)) do p, _
        p.plan = set_screensaver(p.plan, name == "none" ? "" : name)
        name == "none" ? "No screensaver." : "Breaks show the $name screensaver once the mouse rests."
    end
end
