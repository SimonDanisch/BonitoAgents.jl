# One person: their plan, and what their day is doing right now. How long they
# have worked, which break runs or comes next, and how the ones before went.
# `tick!` moves it along, with the time (UTC) as its argument.

"A break that runs, or that was put off. `date` is the day the plan had it on."
struct Break
    rule::Int                # 0: one the user started
    title::String
    message::String
    date::Date
    from::DateTime
    to::DateTime
end

"How a break went: `outcome` is taken, skipped or postponed."
struct Entry
    rule::Int
    title::String
    date::Date
    from::DateTime
    to::DateTime
    outcome::String
end

JSON.@kwarg mutable struct Person
    plan::Plan = Plan()
    log::Vector{Entry} = Entry[]
    current::Union{Break,Nothing} = nothing
    # A break that was put off: it starts at its `from`.
    postponed::Union{Break,Nothing} = nothing
    # No breaks before this moment.
    quiet_until::DateTime = DateTime(0)
    # Their time zone, as their browser reports it: minutes ahead of UTC.
    offset::Int = 0
    # The work each rule has counted since the last rest that was long enough for
    # it, up to `counted_to`. Whole milliseconds, so that ticks add up exactly.
    clocks::Dict{Int,Int} = Dict{Int,Int}()
    counted_to::DateTime = DateTime(0)
    # The last time they touched one of their windows.
    last_active::DateTime = DateTime(0)
end

# Still at work this long after the last touch: they are reading.
const READING = Minute(5)

minutes_between(a::DateTime, b::DateTime) = Dates.value(b - a) / 60_000

today(p::Person, now::DateTime) = Date(local_time(now, p.offset))
to_utc(p::Person, date::Date, time::Int) = DateTime(date) + Minute(time - p.offset)
is_quiet(p::Person, now::DateTime) = now < p.quiet_until

# ── what happens ────────────────────────────────────────────────────────────

touch!(p::Person, now::DateTime) = (tick!(p, now); p.last_active = now; p)

"""
    tick!(p, now) -> p

Bring `p` up to `now`: count the work since the last tick, end a break that is
over, start one that is due.
"""
function tick!(p::Person, now::DateTime)
    count_work!(p, now)
    if p.current !== nothing
        now < p.current.to && return p
        finish!(p, "taken", p.current.to)
    end
    p.current = due_break(p, now)
    p.current === nothing || (p.postponed = nothing)
    return p
end

function count_work!(p::Person, now::DateTime)
    worked = p.current === nothing ? max(0, Dates.value(min(now, p.last_active + READING) - p.counted_to)) : 0
    away = minutes_between(p.last_active, now)
    for r in p.plan.rules
        is_at(r) && continue
        # Away for as long as the break takes: that was one.
        p.clocks[r.id] = away >= r.minutes ? 0 : get(p.clocks, r.id, 0) + worked
    end
    p.counted_to = now
    return p
end

# The minutes of work a rule has counted.
counted(p::Person, r::Rule) = get(p.clocks, r.id, 0) / 60_000

handled(p::Person, rule::Int, date::Date) = any(e -> e.rule == rule && e.date == date, p.log)

# How many of a rule's breaks were due on `date`; a postponed one comes again.
earlier(p::Person, rule::Int, date::Date) =
    count(e -> e.rule == rule && e.date == date && e.outcome != "postponed", p.log)

# The break at a fixed time that `now` is in, the longest if there are several.
function fixed_break(p::Person, now::DateTime)
    found = nothing
    day = today(p, now)
    for date in (day, day - Day(1)), r in p.plan.rules       # yesterday's may go past midnight
        is_at(r) && applies(r, p.plan, date) && !handled(p, r.id, date) || continue
        from = to_utc(p, date, r.when.time)
        b = Break(r.id, r.title, r.message, date, from, from + Minute(r.minutes))
        b.from <= now < b.to || continue
        (found === nothing || b.to > found.to) && (found = b)
    end
    return found
end

# Minutes until the next break at a fixed time starts, `Inf` if none does today.
function until_fixed(p::Person, now::DateTime)
    date, time = today(p, now), minute_of(local_time(now, p.offset))
    return minimum((minutes_between(now, to_utc(p, date, r.when.time)) for r in p.plan.rules
                    if is_at(r) && r.when.time > time && applies(r, p.plan, date) && !handled(p, r.id, date)); init = Inf)
end

counts_now(p::Person, r::Rule, now::DateTime) = (at = local_time(now, p.offset);
    !is_at(r) && applies(r, p.plan, Date(at)) && in_hours(r, p.plan, Date(at), minute_of(at)))

function due_break(p::Person, now::DateTime)
    is_quiet(p, now) && return nothing
    b = p.postponed
    b === nothing || return now < b.from ? nothing : Break(b.rule, b.title, b.message, b.date, now, now + (b.to - b.from))
    b = fixed_break(p, now)
    b === nothing || return b
    until_fixed(p, now) <= NEAR_MINUTES && return nothing
    due = [r for r in p.plan.rules if counts_now(p, r, now) && counted(p, r) >= r.when.work]
    isempty(due) && return nothing
    date = today(p, now)
    minutes, i = findmax(r -> length_of(r, earlier(p, r.id, date)), due)
    return Break(due[i].id, due[i].title, due[i].message, date, now, now + Minute(minutes))
end

"""
End the running break: `outcome` is \"taken\", \"skipped\" or \"postponed\". The
rules it was long enough for count from zero again.
"""
function finish!(p::Person, outcome::AbstractString, at::DateTime)
    b = p.current
    b === nothing && return p
    p.current = nothing
    p.counted_to = max(p.counted_to, at)         # none of it was work
    push!(p.log, Entry(b.rule, b.title, b.date, b.from, at, outcome))
    rested = outcome == "taken" ? minutes_between(b.from, at) : 0.0
    for r in p.plan.rules
        is_at(r) || (r.id != b.rule && r.minutes > rested) || (p.clocks[r.id] = 0)
    end
    filter!(e -> e.date >= today(p, at) - Day(30), p.log)
    return p
end

"The user skips the running break."
skip!(p::Person, now::DateTime) = finish!(p, "skipped", now)

"The running break ends now and starts anew in `delay`."
function postpone!(p::Person, now::DateTime; delay::Period = Minute(5))
    b = p.current
    b === nothing && return p
    finish!(p, "postponed", now)
    from = now + delay
    p.postponed = Break(b.rule, b.title, b.message, b.date, from, from + (b.to - b.from))
    return p
end

"A break the user starts by hand."
function rest!(p::Person, now::DateTime, minutes::Int; title::AbstractString = "Break")
    1 <= minutes <= 1440 || throw(AppError("a break takes 1 minute to 24 hours"))
    p.current === nothing || return p
    p.postponed = nothing
    p.current = Break(0, title, "", today(p, now), now, now + Minute(minutes))
    return p
end

"No breaks until `until`; one that was put off is dropped."
quiet!(p::Person, until::DateTime) = (p.quiet_until = until; p.postponed = nothing; p)

"""
Give `p` another plan. A break the new plan has at just this time is left out
once: planning lunch at 12:40 for 12:30 must not lock the planner. Moved to
later the same day, it comes.
"""
function replan!(p::Person, plan::Plan, now::DateTime)
    tick!(p, now)
    before = fixed_break(p, now)
    # What was left out before is decided anew, by the times it has now.
    filter!(e -> e.outcome != "left out", p.log)
    p.plan = forget_past(plan, today(p, now))
    b = fixed_break(p, now)
    while b !== nothing && before === nothing
        push!(p.log, Entry(b.rule, b.title, b.date, now, now, "left out"))
        b = fixed_break(p, now)
    end
    return p
end

# ── what comes next ─────────────────────────────────────────────────────────

is_active(p::Person, now::DateTime) = now < p.last_active + READING

"""
    soon(p, now; within = 1) -> (; title, at) | nothing

The break that starts within so many minutes.
"""
function soon(p::Person, now::DateTime; within::Real = 1)
    p.current === nothing || return nothing
    if p.postponed !== nothing
        return minutes_between(now, p.postponed.from) <= within ? (title = p.postponed.title, at = p.postponed.from) : nothing
    end
    found = nothing
    consider(title, minutes) = if 0 <= minutes <= within && (found === nothing || minutes < found.minutes)
        found = (; title, minutes)
    end
    date = today(p, now)
    for r in p.plan.rules
        if is_at(r)
            applies(r, p.plan, date) && !handled(p, r.id, date) &&
                consider(r.title, minutes_between(now, to_utc(p, date, r.when.time)))
        elseif counts_now(p, r, now) && is_active(p, now) && until_fixed(p, now) > NEAR_MINUTES
            consider(r.title, r.when.work - counted(p, r))
        end
    end
    found === nothing && return nothing
    at = now + Millisecond(round(Int, 60_000 * found.minutes))
    return at < p.quiet_until ? nothing : (title = found.title, at = at)
end

"The breaks still to come today; those after so much work as if it went on from now without a pause."
function remaining_blocks(p::Person, now::DateTime)
    date, time = today(p, now), minute_of(local_time(now, p.offset))
    h = p.plan.always ? Hours(0, 1440) : hours_on(p.plan, date)
    work = h === nothing || h.to <= time ? nothing : Hours(max(time, h.from), h.to)
    seen = Dict(r.id => earlier(p, r.id, date) for r in p.plan.rules)
    blocks = day_blocks(p.plan, date; work, clocks = Dict(r.id => counted(p, r) for r in p.plan.rules), earlier = seen)
    quiet = is_quiet(p, now) ? minutes_between(to_utc(p, date, 0), p.quiet_until) : 0.0
    return [b for b in blocks if b.from >= max(time, quiet) && !(b.fixed && handled(p, b.rule, date))]
end

"Taken and skipped breaks of the last `days` days."
function tally(p::Person, now::DateTime; days::Int = 7)
    since = today(p, now) - Day(days - 1)
    n(outcome) = count(e -> e.outcome == outcome && e.date >= since, p.log)
    return (taken = n("taken"), skipped = n("skipped"))
end
