# A person's break plan as plain data, and what follows from it: the breaks of a
# day, and which one is due. No app, server or browser in here, and the time is
# always an argument, so all of it can be tested on its own.
#
# Times of the day are minutes after midnight, in the person's time zone.
# Moments (`DateTime`) are UTC; `local_time` turns one into the other.

"When someone works on a day."
struct Hours
    from::Int
    to::Int
end

"What makes a break due."
abstract type When end

"At this time of the day."
struct At <: When
    time::Int
end

"After `work` minutes of work. Every `long_nth`-th one takes `long_minutes` instead (0: none does)."
struct Every <: When
    work::Int
    long_nth::Int
    long_minutes::Int
end
Every(work::Int) = Every(work, 0, 0)

JSON.@choosetype When x -> :time in propertynames(x) ? At : Every

JSON.@kwarg struct Rule
    id::Int
    title::String
    minutes::Int
    when::When
    # Shown during the break; "" picks one of the screen's own.
    message::String = ""
    # Weekdays, 1 is Monday; empty is every day.
    days::Vector{Int} = Int[]
    # The first and last day it counts on.
    from::Union{Date,Nothing} = nothing
    until::Union{Date,Nothing} = nothing
    # The part of the day it counts in.
    after::Int = 0
    before::Int = 1440
    enabled::Bool = true
end

"What is different on one day: other hours (`nothing`: no work), and the rules that don't count."
struct DayChange
    date::Date
    changed_hours::Bool
    hours::Union{Hours,Nothing}
    without::Vector{Int}
end

JSON.@kwarg struct Plan
    next_id::Int = 1
    # Monday to Sunday, `nothing` for a day off.
    hours::Vector{Union{Hours,Nothing}} = Union{Hours,Nothing}[d <= 5 ? Hours(540, 1080) : nothing for d in 1:7]
    rules::Vector{Rule} = Rule[]
    changes::Vector{DayChange} = DayChange[]
    # Breaks after so much work also come outside the work hours.
    always::Bool = false
    # Drawn during a break once the mouse rests: one of `SCREENSAVERS`, "" for none.
    screensaver::String = ""
end

const SCREENSAVERS = ("aurora", "stars", "cat")

# `x` with some fields replaced; nothing here is changed in place.
change(x::T; kw...) where {T<:Union{Rule,Plan,DayChange}} = T((get(kw, f, getfield(x, f)) for f in fieldnames(T))...)

local_time(at::DateTime, offset::Int) = at + Minute(offset)
minute_of(at::DateTime) = 60 * hour(at) + minute(at)

clock_label(m::Int) = lpad(div(m, 60) % 24, 2, '0') * ":" * lpad(m % 60, 2, '0')

"\"12:30\" as minutes after midnight."
function clock_minutes(s::AbstractString)
    m = match(r"^\s*(\d{1,2}):(\d{2})\s*$", s)
    t = m === nothing ? -1 : 60 * parse(Int, m[1]) + parse(Int, m[2])
    (0 <= t <= 1440 && parse(Int, m[2]) < 60) || throw(AppError("\"$s\" is not a time of the day like 12:30"))
    return t
end

# ── one day of it ───────────────────────────────────────────────────────────

day_change(plan::Plan, date::Date) =
    (i = findfirst(c -> c.date == date, plan.changes); i === nothing ? nothing : plan.changes[i])

function hours_on(plan::Plan, date::Date)
    c = day_change(plan, date)
    return c !== nothing && c.changed_hours ? c.hours : plan.hours[dayofweek(date)]
end

function applies(r::Rule, plan::Plan, date::Date)
    r.enabled || return false
    isempty(r.days) || dayofweek(date) in r.days || return false
    (r.from === nothing || date >= r.from) && (r.until === nothing || date <= r.until) || return false
    c = day_change(plan, date)
    return c === nothing || !(r.id in c.without)
end

# Does a break after so much work come at this time of the day?
function in_hours(r::Rule, plan::Plan, date::Date, time::Int)
    r.after <= time < r.before || return false
    h = hours_on(plan, date)
    return plan.always || (h !== nothing && h.from <= time < h.to)
end

is_at(r::Rule) = r.when isa At

# How long its next break is, when `earlier` of its breaks were already due that day.
length_of(r::Rule, earlier::Int) = length_of(r, r.when, earlier)
length_of(r::Rule, ::At, ::Int) = r.minutes
length_of(r::Rule, w::Every, earlier::Int) =
    w.long_nth > 0 && (earlier + 1) % w.long_nth == 0 ? w.long_minutes : r.minutes

"A break on a day's timeline, `from` and `to` in minutes after midnight."
struct Block
    rule::Int
    title::String
    from::Int
    to::Int
    fixed::Bool
end

# With one at a fixed time this close, a break after so much work waits for it.
const NEAR_MINUTES = 15

"""
    day_blocks(plan, date; work = hours_on(plan, date), clocks, earlier) -> Vector{Block}

The breaks of `date`. Those at a time of the day are where the plan has them.
Those after so much work are where they come when one works through all of
`work`, with `clocks` the minutes each rule has counted when it starts and
`earlier` how many of its breaks there were already.
"""
function day_blocks(plan::Plan, date::Date; work::Union{Hours,Nothing} = hours_on(plan, date),
                    clocks::Dict{Int,Float64} = Dict{Int,Float64}(), earlier::Dict{Int,Int} = Dict{Int,Int}())
    rules = [r for r in plan.rules if applies(r, plan, date)]
    blocks = [Block(r.id, r.title, r.when.time, min(r.when.time + r.minutes, 1440), true) for r in rules if is_at(r)]
    regular = filter(!is_at, rules)
    (isempty(regular) || work === nothing) && return sort!(blocks; by = b -> b.from)
    fixed = copy(blocks)
    counted = Dict(r.id => get(clocks, r.id, 0.0) for r in regular)
    seen = Dict(r.id => get(earlier, r.id, 0) for r in regular)
    rest!(minutes) = for r in regular
        r.minutes <= minutes && (counted[r.id] = 0.0)
    end
    t = work.from
    while t < work.to
        i = findfirst(b -> b.from <= t < b.to, fixed)
        if i !== nothing
            rest!(fixed[i].to - fixed[i].from)
            t = fixed[i].to
            continue
        end
        waits = any(b -> 0 <= b.from - t <= NEAR_MINUTES, fixed)
        due = waits ? Rule[] : [r for r in regular if counted[r.id] >= r.when.work && in_hours(r, plan, date, t)]
        if isempty(due)
            foreach(r -> counted[r.id] += 1, regular)
            t += 1
        else
            r = argmax(r -> length_of(r, seen[r.id]), due)
            minutes = length_of(r, seen[r.id])
            seen[r.id] += 1
            push!(blocks, Block(r.id, r.title, t, t + minutes, false))
            foreach(x -> counted[x.id] = 0.0, due)
            rest!(minutes)
            t += minutes
        end
    end
    return sort!(blocks; by = b -> b.from)
end

# ── changing it ─────────────────────────────────────────────────────────────

function find_rule(plan::Plan, id::Int)
    i = findfirst(r -> r.id == id, plan.rules)
    i === nothing && throw(AppError("there is no break #$id in the plan"))
    return plan.rules[i]
end

function check(r::Rule)
    isempty(strip(r.title)) && throw(AppError("a break needs a title"))
    1 <= r.minutes <= 1440 || throw(AppError("a break takes 1 minute to 24 hours, not $(r.minutes) minutes"))
    all(in(1:7), r.days) || throw(AppError("weekdays are 1 (Monday) to 7 (Sunday)"))
    0 <= r.after < r.before <= 1440 || throw(AppError("the part of the day has to end after it starts"))
    r.from === nothing || r.until === nothing || r.from <= r.until || throw(AppError("its last day is before its first"))
    check(r.when)
    return r
end
check(w::At) = 0 <= w.time < 1440 || throw(AppError("a time of the day is 00:00 to 23:59"))
function check(w::Every)
    5 <= w.work <= 1440 || throw(AppError("it can come after 5 minutes to 24 hours of work, not after $(w.work) minutes"))
    w.long_nth == 0 || (w.long_nth >= 2 && 1 <= w.long_minutes <= 1440) ||
        throw(AppError("a longer break is every 2nd or later one, and takes 1 minute to 24 hours"))
end
function check(h::Hours)
    0 <= h.from < h.to <= 1440 || throw(AppError("work has to end after it starts"))
    return h
end
check(::Nothing) = nothing

function set_screensaver(plan::Plan, name::AbstractString)
    name == "" || name in SCREENSAVERS || throw(AppError("a screensaver is one of " * join(SCREENSAVERS, ", ")))
    return change(plan; screensaver = String(name))
end

"Add a rule (`id = 0`) or replace the one with its id."
function put_rule(plan::Plan, r::Rule)
    check(r)
    r.id == 0 && return change(plan; next_id = plan.next_id + 1, rules = vcat(plan.rules, change(r; id = plan.next_id)))
    find_rule(plan, r.id)
    return change(plan; rules = [x.id == r.id ? r : x for x in plan.rules])
end

function remove_rule(plan::Plan, id::Int)
    find_rule(plan, id)
    return change(plan; rules = filter(r -> r.id != id, plan.rules))
end

function change_day(plan::Plan, date::Date; kw...)
    old = something(day_change(plan, date), DayChange(date, false, nothing, Int[]))
    return change(plan; changes = sort!(vcat(filter(c -> c.date != date, plan.changes), change(old; kw...)); by = c -> c.date))
end

set_hours(plan::Plan, days, h::Union{Hours,Nothing}) =
    (check(h); change(plan; hours = Union{Hours,Nothing}[d in days ? h : plan.hours[d] for d in 1:7]))
set_hours(plan::Plan, date::Date, h::Union{Hours,Nothing}) =
    (check(h); change_day(plan, date; changed_hours = true, hours = h))

"The rule doesn't count on `date`."
function without_rule(plan::Plan, id::Int, date::Date)
    find_rule(plan, id)
    c = day_change(plan, date)
    return change_day(plan, date; without = union(c === nothing ? Int[] : c.without, id))
end

"Put a break at another time or length, on every day it is on, or only on `date`."
function move_rule(plan::Plan, id::Int, time::Int, minutes::Int, date::Union{Date,Nothing} = nothing)
    r = change(find_rule(plan, id); when = At(time), minutes)
    date === nothing && return put_rule(plan, r)
    # One that is only for that day anyway is moved itself.
    r.from == r.until == date && return put_rule(plan, r)
    return put_rule(without_rule(plan, id, date), change(r; id = 0, days = Int[], from = date, until = date))
end

"What a day had to itself is gone: it goes by the week again."
reset_day(plan::Plan, date::Date) =
    change(plan; changes = filter(c -> c.date != date, plan.changes),
                 rules = filter(r -> !(r.from == r.until == date), plan.rules))

# Rules and changes for days long past.
forget_past(plan::Plan, today::Date; keep::Period = Day(14)) =
    change(plan; changes = filter(c -> c.date >= today - keep, plan.changes),
                 rules = filter(r -> r.until === nothing || r.until >= today - keep, plan.rules))
