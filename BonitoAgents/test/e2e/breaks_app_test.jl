# The Breaks app, the way a user meets it. The day is planned on the app's page:
# breaks added, changed, dragged along the timeline, for every week or for one
# day. During a break every window is blocked by the break screen: nothing
# behind it can be clicked or typed into, Escape doesn't help, and an agent that
# was working goes on. The cat on the keyboard has to be petted five times to
# skip a break, or fed three fish to put it off. The screensaver starts once the
# mouse rests.
#
# Its own server: a break blocks every window of the user.
@testitem "e2e:breaks_app" setup = [SharedServer] tags = [:e2e] begin
    using Dates
    const TK = SharedServer.TestKit
    release = tempname()               # the working agent goes on when this exists
    agent(p) = p == "work on it" ? [TK.text("on it"), TK.hold(release), TK.text("DONE DURING THE BREAK"), TK.end_turn()] :
                                   [TK.text("ok"), TK.end_turn()]
    s = TK.dev_server(; agent)
    VP = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    PLAN = "document.querySelector('.bt-plan')"
    DIALOG = "document.querySelector('dialog.bt-break')"
    js(code) = TK.eval_js(s, code)
    wait(label, code; timeout = 15) = TK.wait_for(s, label, code; timeout) == true
    rule(id) = "$PLAN?.querySelector('.bt-plan-rule[data-rule=\"$id\"]')"
    field(id, name) = "$(rule(id)).querySelector('[data-field=$name]')"
    fill!(id, name, value) = js("(i => { i.value = $(TK.json(value)); i.dispatchEvent(new Event('change', {bubbles: true})); return true; })($(field(id, name)))")
    # The blocks on the timeline, as "HH:MM title" (regular ones by their tooltip).
    BLOCKS = "[...$PLAN.querySelectorAll('.bt-plan-block[data-rule]')].map(b => b.title.split(', ').slice(0, 2).join(' '))"
    blocks() = String.(js(BLOCKS))
    day!(i) = js("(() => { $PLAN.querySelectorAll('.bt-plan-days button')[$i].click(); return true; })()")
    # Drag the middle of `el` by `dx` pixels with the real mouse.
    function drag!(el, dx)
        x, y = js("(() => { const b = $el; b.scrollIntoView({block: 'center'}); const r = b.getBoundingClientRect(); return [Math.round(r.left + Math.min(r.width / 2, 12)), Math.round(r.top + r.height / 2)]; })()")
        input(e) = (TK.ECT.send_input(s.browser[], e); sleep(0.05))
        input("{type: 'mouseMove', x: $x, y: $y}")
        input("{type: 'mouseDown', x: $x, y: $y, button: 'left', clickCount: 1}")
        for i in 1:5
            input("{type: 'mouseMove', x: $(round(Int, x + dx * i / 5)), y: $y, buttons: 1, button: 'left', modifiers: ['leftButtonDown']}")
        end
        input("{type: 'mouseUp', x: $(round(Int, x + dx)), y: $y, button: 'left', clickCount: 1}")
    end
    try
        TK.open_browser(s)
        # A chat whose agent is still working when the break comes.
        working = TK.new_chat(s)
        TK.send_message(s, "work on it")
        @test wait("the agent works", "$VP.innerText.includes('on it')"; timeout = 60)

        TK.to_dashboard(s)
        TK.click(s, ".bt-app-tile[data-app=\"breaks\"] .bt-app-launch")
        @test wait("the setup dialog", "!!document.querySelector('.bt-app-setup .bt-app-choice.bt-on')")
        TK.click(s, ".bt-app-setup .bt-app-start")
        @test wait("the planner next to the chat", """(() => { const t = $PLAN, m = $VP?.querySelector('.bt-messages');
            return !!t && !!m && t.checkVisibility() && t.getBoundingClientRect().right <= m.getBoundingClientRect().left + 1; })()"""; timeout = 60)
        @test js("$PLAN.querySelector('.bt-plan-next-title').textContent") == "No more breaks today"

        # ── planning: the next day with work hours after today ──────────────
        workday = js("[...$PLAN.querySelectorAll('.bt-plan-days button')].findIndex((b, i) => i > 0 && [1, 2, 3, 4, 5].includes(new Date(b.dataset.date + 'T12:00').getDay()))")
        day!(workday)
        TK.click(s, "[data-preset=lunch]")
        @test wait("lunch in the list", "!!$(rule(1))")
        fill!(1, "time", "13:00")
        @test wait("lunch on the timeline", "JSON.stringify($BLOCKS) === '[\"Lunch 13:00 to 13:45\"]'")
        fill!(1, "minutes", "60")
        @test wait("longer", "JSON.stringify($BLOCKS) === '[\"Lunch 13:00 to 14:00\"]'")
        TK.click(s, "[data-preset=pomodoro]")
        @test wait("pomodoro", "$(field(2, "long_nth")).value === '4' && $(field(2, "work")).value === '25'")
        @test wait("on the timeline", "$BLOCKS.some(b => b.startsWith('Pomodoro about 09:25 to 09:30'))")
        # Dragged half an hour to the right: every week.
        perhour = js("(l => { const t = [...l.querySelectorAll('.bt-plan-tick')].map(e => [e.getBoundingClientRect().left + e.getBoundingClientRect().width / 2, Number(e.textContent.split(':')[0])]); return (t[1][0] - t[0][0]) / (t[1][1] - t[0][1]); })($PLAN)")
        drag!("$PLAN.querySelector('.bt-plan-block[data-rule=\"1\"]')", perhour / 2)
        @test wait("lunch dragged", "$(field(1, "time")).value === '13:30'")
        @test wait("and drawn there", "$BLOCKS.includes('Lunch 13:30 to 14:30')")
        # Only on this day: a break of its own, and the usual one left out.
        js("(() => { $PLAN.querySelector('.bt-plan-scope [data-value=once]').click(); return true; })()")
        drag!("$PLAN.querySelector('.bt-plan-block[data-rule=\"1\"]')", -perhour)
        @test wait("lunch of that day", "$BLOCKS.includes('Lunch 12:30 to 13:30') && !!$(rule(3))")
        @test js("$(field(1, "time")).value") == "13:30"
        @test startswith(js("$(rule(3)).querySelector('.bt-plan-limits').textContent"), "only on 20")
        @test js("$PLAN.querySelectorAll('.bt-plan-days button')[$workday].classList.contains('bt-plan-changed')") == true
        TK.screenshot(s, joinpath(tempdir(), "breaks_planner.png"))
        js("(() => { [...$(rule(2)).querySelectorAll('button')].find(b => b.textContent.startsWith('Not on ')).click(); return true; })()")
        @test wait("no pomodoro that day", "JSON.stringify($BLOCKS) === '[\"Lunch 12:30 to 13:30\"]' && !!$(rule(2))")
        js("(() => { [...$PLAN.querySelectorAll('button')].find(b => b.textContent === 'Back to the usual week').click(); return true; })()")
        @test wait("the usual week", "!$(rule(3)) && $BLOCKS.includes('Lunch 13:30 to 14:30')")
        # What can't be is refused, with the reason, and the plan stays.
        fill!(2, "work", "1")
        @test wait("refused", "$PLAN.querySelector('.bt-plan-refused').textContent.includes('5 minutes to 24 hours')")
        @test wait("as it was", "$(field(2, "work")).value === '25'")
        for id in (1, 2)     # no break of the plan may come while the rest is tested
            js("(() => { $(field(id, "enabled")).click(); return true; })()")
            @test wait("#$id off", "$(rule(id)).classList.contains('bt-plan-rule-off')")
        end

        # ── a break blocks every window ─────────────────────────────────────
        other = TK.another_tab(s)
        @test TK.wait_for(other, "the second tab", "!!document.querySelector('.bt-sidebar') && !!$DIALOG"; timeout = 60) == true
        js("(() => { $VP.querySelector('.bt-text-input').focus(); return true; })()")
        js("(() => { $PLAN.querySelector('[data-rest=\"5\"]').click(); return true; })()")
        for tab in (s, other)
            @test TK.wait_for(tab, "the break screen", "$DIALOG.open && $DIALOG.checkVisibility()"; timeout = 15) == true
            # Whatever is where the sidebar and the composer were is the screen.
            @test TK.eval_js(tab, """[[20, 30], [innerWidth / 2, innerHeight / 2], [innerWidth - 60, innerHeight - 40]]
                .every(([x, y]) => $DIALOG.contains(document.elementFromPoint(x, y)))""") == true
        end
        @test js("$DIALOG.querySelector('.bt-break-title').textContent") == "Break"
        @test occursin(r"^(5:00|4:5\d)$", js("$DIALOG.querySelector('.bt-break-left').textContent"))
        TK.screenshot(s, joinpath(tempdir(), "breaks_screen.png"))
        phone = TK.emulate_phone(s) do
            sleep(0.5)
            TK.screenshot(s, joinpath(tempdir(), "breaks_phone.png"))
            js("[...$DIALOG.querySelectorAll('button, .bt-break-text > *, .bt-break-keyboard')].every(e => (r => r.left >= 0 && r.right <= visualViewport.width + 1 && r.top >= 0 && r.bottom <= visualViewport.height + 1)(e.getBoundingClientRect()))")
        end
        @test phone == true
        # Typing on doesn't pet the cat and doesn't reach the page; Escape does nothing, twice.
        for key in ("Space", "Enter", "a", "Escape", "Escape")
            TK.press_key!(s, key)
        end
        sleep(0.5)
        @test js("$DIALOG.open && $DIALOG.contains(document.activeElement) && $VP.querySelector('.bt-text-input').textContent === ''") == true
        more() = js("$DIALOG.querySelector('.bt-break-pet').textContent")
        @test more() == "Pet the cat to skip this break (5 more)"
        # The agent goes on meanwhile.
        touch(release)

        # ── the cat: five times, and it is always there to be hit ───────────
        for left in 4:-1:1
            TK.real_click(s, "dialog.bt-break .bt-break-cat")
            @test wait("$left more", "$DIALOG.querySelector('.bt-break-pet').textContent.includes('($left more)')"; timeout = 5)
            sleep(0.6)                 # it hops aside
            @test js("(r => r.left >= 0 && r.right <= innerWidth && r.width > 80)($DIALOG.querySelector('.bt-break-cat').getBoundingClientRect())") == true
        end
        TK.screenshot(s, joinpath(tempdir(), "breaks_game.png"))
        TK.real_click(s, "dialog.bt-break .bt-break-cat")
        for tab in (s, other)
            @test TK.wait_for(tab, "free again", "!$DIALOG.open"; timeout = 10) == true
        end
        # Back where the user was typing.
        @test js("document.activeElement === $VP.querySelector('.bt-text-input')") == true
        @test wait("counted", "$PLAN.querySelector('.bt-plan-next').textContent.includes('0 taken, 1 skipped')")

        # ── three fish: it comes back in five minutes ───────────────────────
        js("(() => { $PLAN.querySelector('[data-rest=\"10\"]').click(); return true; })()")
        @test wait("another break", "$DIALOG.open")
        for _ in 1:3
            TK.real_click(s, "dialog.bt-break .bt-break-fish")
            sleep(0.2)
        end
        @test wait("postponed", "!$DIALOG.open")
        @test wait("it says when", "['Break in 5 min', 'Break in 4 min'].includes($PLAN.querySelector('.bt-plan-next-title').textContent)")

        # ── the screensaver, once the mouse rests ───────────────────────────
        js("(() => { $PLAN.querySelector('.bt-plan-saver [data-value=stars]').click(); return true; })()")
        @test wait("picked", "$PLAN.querySelector('.bt-plan-saver [data-value=stars]').getAttribute('aria-pressed') === 'true'")
        js("(() => { $PLAN.querySelector('[data-rest=\"20\"]').click(); return true; })()")
        @test wait("a third break", "$DIALOG.open")
        STAGE = "$DIALOG.querySelector('.bt-break-stage')"
        @test wait("the screensaver", "$STAGE.classList.contains('bt-break-saving')"; timeout = 20)
        # It draws: more than one color, and another picture a moment later.
        picture = "$STAGE.querySelector('canvas').toDataURL()"
        first_one = js(picture)
        @test wait("it moves", "$picture !== $(TK.json(first_one))"; timeout = 5)
        TK.screenshot(s, joinpath(tempdir(), "breaks_stars.png"))
        TK.ECT.send_input(s.browser[], "{type: 'mouseMove', x: 300, y: 300}"); sleep(0.1)
        TK.ECT.send_input(s.browser[], "{type: 'mouseMove', x: 340, y: 320}")
        @test wait("the cat is back", "!$STAGE.classList.contains('bt-break-saving') && $DIALOG.querySelector('.bt-break-cat').checkVisibility()"; timeout = 5)
        # The others draw too.
        for name in ("aurora", "cat")
            js("(() => { for (let i = 0; i < 5; i++) $DIALOG.querySelector('.bt-break-pet').click(); return true; })()")
            @test wait("free", "!$DIALOG.open")
            js("(() => { $PLAN.querySelector('.bt-plan-saver [data-value=$name]').click(); return true; })()")
            @test wait("picked $name", "$PLAN.querySelector('.bt-plan-saver [data-value=$name]').getAttribute('aria-pressed') === 'true'")
            js("(() => { $PLAN.querySelector('[data-rest=\"20\"]').click(); return true; })()")
            @test wait("the $name screensaver", "$DIALOG.open && $STAGE.classList.contains('bt-break-saving')"; timeout = 25)
            sleep(2)
            TK.screenshot(s, joinpath(tempdir(), "breaks_$name.png"))
        end
        js("(() => { for (let i = 0; i < 5; i++) $DIALOG.querySelector('.bt-break-pet').click(); return true; })()")
        @test wait("free at last", "!$DIALOG.open")

        # ── one of the plan, at its time, with a note before it ─────────────
        soon = now() + Second(75)
        fill!(1, "time", Dates.format(soon, "HH:MM"))
        js("(() => { $(field(1, "enabled")).click(); return true; })()")
        NOTE = "document.querySelector('.bt-break-soon')"
        @test wait("the note", "!$NOTE.hidden && $NOTE.textContent.startsWith('🐈 Lunch in 0:')"; timeout = 70)
        @test wait("lunch", "$DIALOG.open && $DIALOG.querySelector('.bt-break-title').textContent === 'Lunch' && $NOTE.hidden"; timeout = 70)
        @test js("$DIALOG.querySelector('.bt-break-message').textContent") == "Eat something good, away from the screen."
        # A window opened during the break is blocked from the start.
        TK.close_browser!(other)
        late = TK.another_tab(s)
        @test TK.wait_for(late, "blocked too", "!!$DIALOG?.open"; timeout = 60) == true
        TK.close_browser!(late)
        js("(() => { for (let i = 0; i < 5; i++) $DIALOG.querySelector('.bt-break-pet').click(); return true; })()")
        @test wait("free after lunch", "!$DIALOG.open")

        # What the agent did meanwhile is there.
        TK.open_chat(s, working)
        @test wait("the agent went on", "$VP.innerText.includes('DONE DURING THE BREAK')"; timeout = 30)

        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
