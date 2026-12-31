# The Breaks app without a browser. The plan and a person's day are plain data
# that take the time as an argument, so whole days run here in no time: when a
# break is due, what counts as work and as a rest, and what skipping and
# postponing do. Then the tools, as the app chat's MCP reaches them.
@testitem "unit:breaks" tags = [:unit] begin
    using BonitoAgents
    using Dates
    import JSON
    const BT = BonitoAgents
    const B = BT.BonitoBreaks

    # Wednesday, 30 December 2026, in a time zone an hour ahead of UTC.
    const OFFSET = 60
    at(time, date = Date(2026, 12, 30)) = DateTime(date) + Minute(B.clock_minutes(time) - OFFSET)
    person(rules...) = B.Person(; offset = OFFSET,
        plan = foldl(B.put_rule, rules; init = B.Plan()))
    lunch(; kw...) = B.Rule(; id = 0, title = "Lunch", minutes = 45, when = B.At(750), kw...)
    regular(; every = B.Every(50), kw...) = B.Rule(; id = 0, title = "Stretch", minutes = 10, when = every, kw...)
    # Someone at work: touches a window every minute, a tick every 10 seconds.
    # Returns the breaks that started meanwhile, as (title, "HH:MM"); each is taken.
    function work!(p, from, to; active = Returns(true))
        started, before = Tuple{String,String}[], p.current
        for now in from:Second(10):to
            B.tick!(p, now)
            active(now) && p.current === nothing && second(now) == 0 && B.touch!(p, now)
            p.current === before || p.current === nothing ||
                push!(started, (p.current.title, B.clock_label(B.minute_of(B.local_time(p.current.from, OFFSET)))))
            before = p.current
        end
        return started
    end

    @testset "a day of work with lunch and regular breaks" begin
        p = person(lunch(), regular())
        started = work!(p, at("08:30"), at("13:40"))
        # Counted from the first touch, also before the work hours, in which it can
        # come first. Not at 11:59, when lunch would be near: that is 31 min away.
        @test started == [("Stretch", "09:20"), ("Stretch", "10:20"), ("Stretch", "11:20"), ("Lunch", "12:30")]
        @test [e.outcome for e in p.log] == fill("taken", 4)
        @test B.tally(p, at("13:40")) == (taken = 4, skipped = 0)
        # The outline says the same beforehand, from the start of the work hours.
        plan = person(lunch(), regular()).plan
        @test [(b.title, B.clock_label(b.from)) for b in B.day_blocks(plan, Date(2026, 12, 30))][1:4] ==
              [("Stretch", "09:50"), ("Stretch", "10:50"), ("Stretch", "11:50"), ("Lunch", "12:30")]
        # One that would come just before lunch waits for it.
        @test work!(person(lunch(), regular(; every = B.Every(100))), at("09:00"), at("14:00")) ==
              [("Stretch", "10:40"), ("Lunch", "12:30")]
        @test work!(person(lunch(), regular(; every = B.Every(200))), at("09:00"), at("14:00")) == [("Lunch", "12:30")]
    end

    @testset "being away is a rest" begin
        # Away from 9:20 to 9:35: longer than the break, so the clock starts again.
        away(now) = !(at("09:20") <= now < at("09:35"))
        @test work!(person(regular()), at("09:00"), at("10:30"); active = away) == [("Stretch", "10:25")]
        # Reading for 8 minutes without touching anything: 5 of them count as work.
        reading(now) = !(at("09:20") < now < at("09:28"))
        started = work!(person(regular()), at("09:00"), at("10:30"); active = reading)
        @test only(started)[2] == "09:53"
        # Nobody there: no regular break, but the fixed one has its time.
        p = person(lunch(), regular())
        @test work!(p, at("09:00"), at("12:40"); active = Returns(false)) == [("Lunch", "12:30")]
        # Back in the middle of lunch: the rest of it, not all of it.
        p = person(lunch())
        B.touch!(p, at("12:50"))
        @test p.current.to == at("13:15")
        p = person(lunch())
        B.touch!(p, at("13:20"))
        @test p.current === nothing
    end

    @testset "every n-th one is longer" begin
        p = person(regular(; every = B.Every(25, 3, 20), title = "Pomodoro", minutes = 5))
        work!(p, at("09:00"), at("12:00"))
        @test [B.minutes_between(e.from, e.to) for e in p.log][1:4] == [5, 5, 20, 5]
    end

    @testset "skipping and postponing" begin
        p = person(lunch(), regular())
        work!(p, at("09:00"), at("09:50"))
        @test p.current.title == "Stretch"
        B.skip!(p, at("09:51"))
        @test p.current === nothing && last(p.log).outcome == "skipped"
        @test work!(p, at("09:51"), at("10:45")) == [("Stretch", "10:41")]     # the clock starts again
        # Postponed: free for 5 minutes, then the whole break.
        B.postpone!(p, at("10:42"))
        @test p.current === nothing
        @test B.soon(p, at("10:46")) == (title = "Stretch", at = at("10:47"))
        @test work!(p, at("10:42"), at("10:50")) == [("Stretch", "10:47")]
        @test p.current.to == at("10:57")
        # A skipped lunch doesn't come back that day, but the next.
        work!(p, at("10:51"), at("12:30"))
        @test p.current.title == "Lunch"
        B.skip!(p, at("12:31"))
        @test !any(((title, _),) -> title == "Lunch", work!(p, at("12:31"), at("13:30")))
        @test any(==(("Lunch", "12:30")), work!(p, at("12:20", Date(2026, 12, 31)), at("12:31", Date(2026, 12, 31))))
        @test B.tally(p, at("13:30")).skipped == 2
    end

    @testset "a minute before" begin
        p = person(lunch(), regular())
        work!(p, at("09:00"), at("09:48"))
        @test B.soon(p, at("09:48")) === nothing
        B.touch!(p, at("09:49") + Second(20))
        @test B.soon(p, at("09:49") + Second(20)) == (title = "Stretch", at = at("09:50"))
        @test B.soon(p, at("12:29") + Second(30)) == (title = "Lunch", at = at("12:30"))
        @test B.screen_data(p, at("12:29") + Second(30))["left"] == 30
    end

    @testset "quiet, by hand, and past midnight" begin
        p = person(regular())
        B.quiet!(p, at("10:30"))
        @test work!(p, at("09:00"), at("11:00")) == [("Stretch", "10:30")]
        p = person()
        B.rest!(p, at("15:00"), 20)
        @test p.current.to == at("15:20") && B.tick!(p, at("15:21")).current === nothing
        # "Done for today" from 22:00 for 10 hours holds the next morning too.
        p = person(B.Rule(; id = 0, title = "Done", minutes = 600, when = B.At(1320), days = [3]))
        B.touch!(p, at("07:00", Date(2026, 12, 31)))
        @test p.current.title == "Done" && p.current.to == at("08:00", Date(2026, 12, 31))
        B.skip!(p, at("07:01", Date(2026, 12, 31)))
        @test B.touch!(p, at("07:02", Date(2026, 12, 31))).current === nothing
    end

    @testset "where a rule counts" begin
        on(date; kw...) = !isempty(B.day_blocks(person(lunch(; kw...)).plan, date))
        wed, sat = Date(2026, 12, 30), Date(2027, 1, 2)
        @test on(wed) && on(sat)
        @test on(wed; days = [3]) && !on(sat; days = [3])
        @test on(wed; from = wed, until = wed) && !on(sat; from = wed, until = wed)
        @test !on(wed; enabled = false)
        # Regular breaks only in the work hours, unless the plan says always.
        p = person(regular())
        @test isempty(work!(p, at("19:00"), at("21:00")))
        p = person(regular())
        p.plan = B.change(p.plan; always = true)
        @test length(work!(p, at("19:00"), at("21:00"))) == 2
        p = person(regular(; after = 780, before = 1020))
        @test work!(p, at("09:00"), at("13:30")) == [("Stretch", "13:00")]
    end

    @testset "planning a day" begin
        thu = Date(2026, 12, 31)
        plan = person(lunch(), regular()).plan
        # Lunch later, only on Thursday: a rule for that day, and lunch left out.
        moved = B.move_rule(plan, 1, 780, 30, thu)
        @test [(b.from, b.to) for b in B.day_blocks(moved, thu) if b.fixed] == [(780, 810)]
        @test [(b.from, b.to) for b in B.day_blocks(moved, thu + Day(1)) if b.fixed] == [(750, 795)]
        again = B.move_rule(moved, last(moved.rules).id, 800, 30, thu)
        @test length(again.rules) == 3                         # moved again, not once more
        @test B.reset_day(again, thu).rules == plan.rules && isempty(B.reset_day(again, thu).changes)
        @test isempty(B.day_blocks(B.without_rule(plan, 2, thu), thu)[2:end])
        off = B.set_hours(plan, thu, nothing)
        @test B.hours_on(off, thu) === nothing && B.hours_on(off, thu + Day(1)) == B.Hours(540, 1080)
        @test B.hours_on(B.set_hours(plan, [4], B.Hours(600, 900)), thu) == B.Hours(600, 900)
        @test isempty(B.forget_past(again, thu + Day(20)).changes) && length(B.forget_past(again, thu + Day(20)).rules) == 2
        for bad in (lunch(; minutes = 0), lunch(; title = " "), lunch(; days = [8]), lunch(; when = B.At(1440)),
                    regular(; every = B.Every(1)), regular(; every = B.Every(50, 1, 5)), regular(; after = 900, before = 800),
                    lunch(; from = thu, until = thu - Day(1)))
            @test_throws BT.AppError B.put_rule(plan, bad)
        end
        # Planning lunch for 12:30 at 12:40 doesn't lock the planner.
        p = person()
        B.replan!(p, B.put_rule(p.plan, lunch()), at("12:40"))
        @test B.touch!(p, at("12:41")).current === nothing && B.tally(p, at("12:41")) == (taken = 0, skipped = 0)
        # That was for just then: moved to later the same day, lunch comes.
        later = only(p.plan.rules)
        B.replan!(p, B.put_rule(p.plan, B.change(later; when = B.At(780))), at("12:42"))
        @test B.soon(p, at("12:59")).title == "Lunch"
        @test B.touch!(p, at("13:00")).current.title == "Lunch"
        # Another change while it is left out doesn't bring it back.
        p = person()
        B.replan!(p, B.put_rule(p.plan, lunch()), at("12:40"))
        B.replan!(p, B.put_rule(p.plan, regular()), at("12:42"))
        @test B.touch!(p, at("12:43")).current === nothing
        @test count(e -> e.outcome == "left out", p.log) == 1
        # One that was skipped is done for the day, wherever it moves.
        p = person(lunch())
        B.skip!(B.touch!(p, at("12:31")), at("12:31"))
        B.replan!(p, B.put_rule(p.plan, B.change(only(p.plan.rules); when = B.At(780))), at("12:32"))
        @test B.touch!(p, at("13:01")).current === nothing
    end

    @testset "saved and read back" begin
        p = person(lunch(; from = Date(2026, 12, 1), message = "eat"), regular(; every = B.Every(25, 4, 20)))
        work!(p, at("09:00"), at("09:30"))
        p.plan = B.set_hours(p.plan, Date(2026, 12, 31), nothing)
        back = JSON.parse(JSON.json(p), B.Person)
        same(a, b) = JSON.json(a) == JSON.json(b)
        @test same(p, back) && back.current == p.current
        @test back.plan.rules[1].when isa B.At && back.plan.rules[2].when isa B.Every
    end

    # ── the app ─────────────────────────────────────────────────────────────
    clock = Ref(at("09:00"))
    dir = mktempdir()
    root = BT.ServerState(; state_dir = dir, working_dir = mktempdir())
    root.workers[]["w"] = BT.WorkerInfo("w", "Desk", nothing, "h", "/home/u", "julia", String[], "/home/u/p", :online, now())
    app = B.BreaksApp(BT.AppContext(root, joinpath(dir, "apps", "breaks")); clock = () -> clock[])
    root.apps.apps["breaks"] = app
    chat = BT.add_project!(root, BT.ProjectInfo("b1", "breaks", "w", mktempdir(), "/home/u/p/breaks", now(UTC)))
    chat.app = "breaks"
    plain = BT.add_project!(root, BT.ProjectInfo("c1", "Foo", "w", mktempdir(), "/home/u/p/Foo", now(UTC)))
    tools(caller) = [t["name"] for t in BT.dev_request(root, "app_tools", Dict{String,Any}(), caller)]
    function call(tool; args...)
        r = BT.dev_request(root, "app_call", Dict{String,Any}("tool" => tool,
            "args" => Dict{String,Any}(String(k) => v for (k, v) in args)), "b1")["result"]
        return r["content"][1]["text"]
    end
    me() = B.presence!(app, root.auth.user.name)

    @testset "only the app's chat plans" begin
        @test !any(startswith("breaks_"), tools("c1"))
        @test count(startswith("breaks_"), tools("b1")) == 6
        @test occursin("# The Breaks app", BT.agents_prompt_appendix(root, "b1"))
    end

    @testset "the agent plans" begin
        me().person.offset = OFFSET
        @test occursin("No breaks planned.", call("breaks_plan"))
        @test call("breaks_set"; title = "Lunch", minutes = 45, at = "12:30", days = "mon-thu") ==
              "Set. #1 Lunch: at 12:30 for 45 min; Mon, Tue, Wed, Thu"
        @test call("breaks_set"; title = "Lunch", minutes = 60, at = "13:00", days = "fri") ==
              "Set. #2 Lunch: at 13:00 for 1 h; Fri"
        @test call("breaks_set"; title = "Stretch", minutes = 5, every = 25, long_nth = 4, long_minutes = 20, before = "17:00") ==
              "Set. #3 Stretch: 5 min after every 25 min of work, every 4. one 20 min; every day; only before 17:00"
        # Only what is given changes.
        @test call("breaks_set"; id = 3, minutes = 6, message = "walk") ==
              "Set. #3 Stretch: 6 min after every 25 min of work, every 4. one 20 min; every day; only before 17:00; message: \"walk\""
        @test startswith(call("breaks_hours"; days = "mon-fri", from = "08:00", to = "16:30"), "Set. Wed 2026-12-30: work 08:00 to 16:30")
        @test startswith(call("breaks_hours"; date = "2026-12-31"), "Set. Thu 2026-12-31: no work")
        @test call("breaks_remove"; id = 1, date = "2026-12-30") == "\"Lunch\" is left out on 2026-12-30."
        text = call("breaks_plan")
        @test occursin("Now: Wed 2026-12-30 09:00", text) && occursin("Sat off", text)
        @test occursin("Fri 2027-01-01: work 08:00 to 16:30; 08:25* Stretch (6 min)", text) && occursin("13:00 Lunch (1 h)", text)
        @test call("breaks_screensaver"; name = "Aurora") == "Breaks show the aurora screensaver once the mouse rests."
        @test me().person.plan.screensaver == "aurora"
        @test call("breaks_quiet"; minutes = 90) == "No breaks for 1 h 30 min."
        @test me().person.quiet_until == at("10:30")
        call("breaks_quiet"; minutes = 0)
        for (tool, args, why) in (("breaks_set", (title = "x", minutes = 5), "comes `at` a time or `every`"),
                                  ("breaks_set", (title = "x", minutes = 5, at = "25:00"), "is not a time"),
                                  ("breaks_set", (title = "x", minutes = 5, at = "12:00", every = 20), "not both"),
                                  ("breaks_set", (minutes = 5, every = 20), "needs a `title`"),
                                  ("breaks_set", (id = 9, minutes = 5), "no break #9"),
                                  ("breaks_hours", (days = "mon", from = "09:00"), "give both"),
                                  ("breaks_hours", (days = "someday",), "not a weekday"),
                                  ("breaks_remove", (id = 1, date = "tomorrow"), "is not a date"),
                                  ("breaks_screensaver", (name = "fish",), "one of aurora, stars, cat"))
            before = JSON.json(me().person.plan)
            @test startswith(call(tool; args...), "error: ") && occursin(why, call(tool; args...))
            @test JSON.json(me().person.plan) == before
        end
    end

    @testset "a window is told what to show" begin
        who = me()
        act(a, v = nothing) = B.screen_action!(app, who, Val(a), v)
        act(:active, OFFSET)
        @test who.screen[]["phase"] == "none"
        for m in 1:25
            clock[] = at("09:00") + Minute(m)
            act(:active, OFFSET)
        end
        @test who.screen[]["phase"] == "break" && who.screen[]["title"] == "Stretch"
        @test who.screen[]["left"] == 360 && who.screen[]["until"] == "09:31" && who.screen[]["saver"] == "aurora"
        act(:postpone)
        @test who.screen[]["phase"] == "none"
        clock[] = at("09:30") + Second(1)
        @test B.step!(app, who) && who.screen[]["phase"] == "break"
        act(:skip)
        @test who.screen[]["phase"] == "none" && last(who.person.log).outcome == "skipped"
        # A break goes on over a restart of the server.
        B.plan_action!(app, who, Val(:rest), 0, 20)
        again = B.BreaksApp(app.ctx; clock = () -> clock[] + Minute(1))
        p = B.presence!(again, root.auth.user.name).person
        @test B.tick!(p, again.now()).current == who.person.current
        @test JSON.json(p.plan) == JSON.json(who.person.plan)
    end
end
