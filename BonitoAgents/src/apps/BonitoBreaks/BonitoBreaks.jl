"""
    BonitoBreaks

The Breaks app: a plan for each day with work hours, lunch and the breaks in
between, and a screen over all of BonitoAgents while one runs.

A plan has two kinds of breaks: at a time of the day, and after so many minutes
of work. Work is what someone does in their windows (`Person`): the app counts
from the last break, and being away for as long as a break takes is one. Each
person has their own plan. It is made on the app's page, on a timeline of the
day, or by its chat's agent (`breaks_*` tools).

During a break every window of that person shows the break screen, a modal
dialog, so nothing behind it can be used. Agents go on working. Who has to go on
too gets past the cat that lies on the keyboard: petted often enough it leaves
(the break is skipped), and for a few fish it comes back later (postponed).

Everything is decided here, once a second while someone has a window open; the
windows draw what they are told. The plan and the last weeks' breaks are saved
to `<state_dir>/apps/breaks/people.json`.
"""
module BonitoBreaks

import ..BonitoAgents
using ..BonitoAgents: AgentApp, AppContext, AppTool, Param, AppChat, AppCall, AppError,
    ChatHeader, ChatNotice, ChatTranscript, ChatComposer, ChatToolbar, ServerState,
    AppUIStyles, AppButton, AppWidget, WidgetWindow, app_chat, show_chat!, caller_user, viewing_user,
    atomic_write_json, load_json_tolerant
using Bonito
using Bonito: SVG
using Dates
import BonitoWidgets
import JSON
import JSON: StructUtils     # `JSON.@choosetype` expands to its name

export BreaksApp

include("plan.jl")
include("person.jl")

"What the windows of one person share: who they are, and how many are open."
mutable struct Presence
    const person::Person
    windows::Int
    # What the break screens show; changes when a break starts, ends or is near.
    const screen::Observable{Dict{String,Any}}
    # Counts the changes the planner shows.
    const changed::Observable{Int}
end
Presence(p::Person) = Presence(p, 0, Observable(Dict{String,Any}()), Observable(0))

mutable struct BreaksApp <: AgentApp
    # Guards everything below, and each person in it.
    const lock::ReentrantLock
    const ctx::AppContext
    const file::String
    const people::Dict{String,Presence}       # by user name
    # Runs while someone has a window open (`watch!`).
    watching::Bool
    # The time, UTC; a test sets its own.
    const now::Function
end

function BreaksApp(ctx::AppContext; clock::Function = () -> now(UTC))
    file = joinpath(ctx.dir, "people.json")
    saved = something(load_json_tolerant(file, "people.json", Dict{String,Person}), Dict{String,Person}())
    return BreaksApp(ReentrantLock(), ctx, file, Dict(name => Presence(p) for (name, p) in saved), false, clock)
end

BonitoAgents.app_id(::Type{BreaksApp}) = "breaks"
BonitoAgents.app_title(::BreaksApp) = "Breaks"
BonitoAgents.app_description(::BreaksApp) =
    "Plan your day with lunch and regular breaks. During a break BonitoAgents is blocked by a cat, " *
    "while your agents go on working."
BonitoAgents.app_icon(::BreaksApp) =
    joinpath(pkgdir(@__MODULE__)::String, "src", "apps", "BonitoBreaks", "breaks.svg")

presence!(app::BreaksApp, name::AbstractString) =
    @lock app.lock get!(() -> Presence(Person()), app.people, String(name))

save(app::BreaksApp) = atomic_write_json(app.file, Dict(name => x.person for (name, x) in app.people))

"""
    update!(f, app, who) -> f's value

Change a person's day or plan: `f(person, now)` runs with the day brought up to
now, and what it did is saved and shown. When `f` throws, `tick!` is all that
happened.
"""
function update!(f, app::BreaksApp, who::Presence)
    result = @lock app.lock begin
        at = app.now()
        tick!(who.person, at)
        r = f(who.person, at)
        save(app)
        r
    end
    show_screen!(app, who)
    notify!(who.changed)
    return result
end

notify!(counter::Observable{Int}) = counter[] += 1

# ── while someone is there ──────────────────────────────────────────────────

"""
Tick once a second for everyone with a window open, until the last one closes.
Nobody there means nobody to stop, and `tick!` catches up when they return.
"""
function watch!(app::BreaksApp)
    @lock app.lock begin
        app.watching && return
        app.watching = true
    end
    Base.errormonitor(@async try
        minute = 0
        while true
            sleep(1)
            here = @lock app.lock begin
                found = [x for x in values(app.people) if x.windows > 0]
                isempty(found) && (app.watching = false)
                found
            end
            isempty(here) && break
            minute = mod1(minute + 1, 60)
            for who in here
                step!(app, who) || minute == 60 || continue
                notify!(who.changed)
            end
        end
    catch
        @lock app.lock app.watching = false       # the next window starts it again
        rethrow()
    end)
    return nothing
end

# One tick for one person. Returns whether a break started or ended.
function step!(app::BreaksApp, who::Presence)
    changed = @lock app.lock begin
        p = who.person
        before = (p.current, length(p.log))
        tick!(p, app.now())
        changed = before != (p.current, length(p.log))
        changed && save(app)
        changed
    end
    show_screen!(app, who)
    return changed
end

include("tools.jl")
include("screen.jl")
include("pane.jl")
include("widget.jl")

end # module BonitoBreaks
