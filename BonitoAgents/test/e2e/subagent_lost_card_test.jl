# A subagent revived with SendMessage after its chat had been closed (2026-12-09).
# The cap on live agents closed the chat while the subagent ran; its card was
# still in the bar, and a card becomes history only as it leaves the bar, so the
# reopened chat had none. Claude's adapter holds the answer to the prompt that
# revived the subagent until the subagent ends, and with no card in the bar the
# chat waited on that answer: busy for as long as the subagent ran. Its Stop did
# nothing at all, because it reached only open turns and the held prompt is none.
#
# The mock sends the frames the real adapter sends (TestKit `bg_agent_launch`,
# `send_message_resume`, `reply_result`) and holds the answer (`hold`); like the
# adapter, it answers a held prompt `cancelled` on `session/cancel`.

# The Stop of a chat waiting on a held answer ends the wait. The subagent here is
# one the chat never saw, so no card can follow it.
#
# Its own server: the held turn outlives the item's assertions.
@testitem "e2e:subagent_held_stop" setup = [SharedServer] tags = [:e2e] begin
    const TK = SharedServer.TestKit
    released = joinpath(mktempdir(), "released")
    agent(p) = occursin("wake the stranger", p) ? [
            TK.text("Sending the stranger more work."),
            TK.send_message_resume("toolu_resume_stranger", "f0e1d2c3")...,
            TK.text("It runs again."),
            TK.reply_result(),
            TK.hold(released),
            TK.text("The stranger finished."),
            TK.reply_result(origin = "task-notification"),
            TK.end_turn()] :
        [TK.text("echo: " * p), TK.reply_result(), TK.end_turn()]

    s = TK.dev_server(agent = agent)
    try
        TK.open_browser(s)
        pid = TK.new_chat(s; title = "HeldStop")
        P = ".bt-chatpane[data-pane-pid=\"$(pid)\"] "
        busy = "!!document.querySelector('$(P).bt-busy.bt-busy-active')"
        said(t) = "(document.querySelector('$(P)')?.textContent || '').includes($(TK.json(t)))"

        TK.send_message(s, "wake the stranger")
        @test TK.wait_for(s, "the reply", said("It runs again."); timeout = 60) == true
        # Nothing in the bar follows the subagent: the chat waits on the answer.
        @test TK.wait_for(s, "the chat busy on the held answer", busy; timeout = 30) == true
        sleep(2)
        @test TK.eval_js(s, busy) == true

        TK.click(s, "$(P).bt-stop-btn")
        @test TK.wait_for(s, "the chat free after Stop", "!($(busy))"; timeout = 30) == true
        @test TK.eval_js(s, said("The stranger finished.")) == false

        TK.send_message(s, "are you there")
        @test TK.wait_for(s, "the next answer", said("echo: are you there"); timeout = 60) == true
        @test TK.wait_for(s, "the chat free at the end", "!($(busy))"; timeout = 30) == true
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end

# A chat closed while its subagent runs keeps the subagent's card: it ends, as
# interrupted, into the history, and a SendMessage after the reopen puts that
# card back in the bar, with the chat free while the subagent runs.
#
# Its own server: the held turn and the subagent outlive the item's assertions.
@testitem "e2e:subagent_card_after_close" setup = [SharedServer] tags = [:e2e] begin
    const TK = SharedServer.TestKit
    dir = mktempdir()
    transcript = joinpath(dir, "agent-a1b2c3.output")
    first_done, second_done = joinpath(dir, "first.done"), joinpath(dir, "second.done")
    entry(stop) = """{"type":"assistant","message":{"role":"assistant","stop_reason":"$(stop)","content":[{"type":"text","text":"working"}]}}\n"""
    write(transcript, entry("tool_use"))

    agent(p) = occursin("start the helper", p) ? [
            TK.text("Starting the helper."),
            TK.bg_agent_launch("toolu_launch1", "a1b2c3", transcript; description = "helper")...,
            TK.text("It works in the background."),
            TK.reply_result(),
            TK.hold(first_done),
            TK.text("The helper finished."),
            TK.reply_result(origin = "task-notification"),
            TK.end_turn()] :
        occursin("more work", p) ? [
            TK.text("Sending the helper more work."),
            TK.send_message_resume("toolu_resume1", "a1b2c3")...,
            TK.text("It runs again."),
            TK.reply_result(),
            TK.hold(second_done),
            TK.text("The helper finished again."),
            TK.reply_result(origin = "task-notification"),
            TK.end_turn()] :
        [TK.text("echo: " * p), TK.reply_result(), TK.end_turn()]

    s = TK.dev_server(agent = agent)
    try
        TK.open_browser(s)
        pid = TK.new_chat(s; title = "LostCard")
        P = ".bt-chatpane[data-pane-pid=\"$(pid)\"] "
        row = "[...document.querySelectorAll('.bt-taskbar-slot')].find(r => (r.textContent || '').includes('helper'))"
        idle = "!document.querySelector('$(P).bt-busy.bt-busy-active')"
        said(t) = "(document.querySelector('$(P)')?.textContent || '').includes($(TK.json(t)))"
        cards = "document.querySelectorAll('$(P).bt-tool-msg[data-msg-id*=\"toolu_launch1\"]').length"
        side_item = "[...document.querySelectorAll('.bt-side-item')].find(e => e.getAttribute('data-project-id') === $(TK.json(pid)))"

        TK.send_message(s, "start the helper")
        @test TK.wait_for(s, "the helper in the bar", "!!($row)"; timeout = 60) == true
        @test TK.wait_for(s, "the reply", said("It works in the background."); timeout = 60) == true
        @test TK.wait_for(s, "the chat free while the helper works", idle; timeout = 30) == true

        # Close the chat while the helper runs (the ✕ of its sidebar entry).
        @test TK.eval_js(s, "(() => { const e = $(side_item); const x = e && e.querySelector('.bt-side-close'); if (!x) return false; x.click(); return true; })()") == true
        @test TK.wait_for(s, "the chat closed", "!($(side_item))"; timeout = 30) == true

        # Reopened from its card on the dashboard, the chat shows the helper's
        # card: the close wrote it to the history.
        TK.to_dashboard(s)
        ov_card = ".bt-ov-card[data-project-id=\"$(pid)\"]"
        @test TK.wait_for(s, "the chat's card on the dashboard", "!!document.querySelector('$(ov_card)')"; timeout = 30) == true
        TK.eval_js(s, "document.querySelector('$(ov_card)').click(); true")
        @test TK.wait_for(s, "the reopened chat with the helper's card", "$(cards) === 1"; timeout = 60) == true
        @test TK.eval_js(s, "!!($row)") == false

        # Revived with SendMessage: the same card is back in the bar while it
        # runs, and the chat is free once the reply is over.
        TK.send_message(s, "more work")
        @test TK.wait_for(s, "the reply to the revival", said("It runs again."); timeout = 60) == true
        @test TK.wait_for(s, "the revived helper in the bar", "!!($row)"; timeout = 30) == true
        @test TK.wait_for(s, "the chat free while the revived helper works", idle; timeout = 30) == true
        sleep(3)                         # the bar's 1 Hz loop: the old run's end must not count
        @test TK.eval_js(s, "!!($row)") == true
        @test TK.eval_js(s, cards) == 1

        # Its run ends: the agent reports in a turn of its own, and the slot goes.
        open(io -> write(io, entry("end_turn")), transcript, "a")
        @test TK.wait_for(s, "the revived helper's end seen",
            "(($row)?.textContent || '').includes('waiting for the agent')"; timeout = 30) == true
        write(second_done, "")
        @test TK.wait_for(s, "the agent's report", said("The helper finished again."); timeout = 60) == true
        @test TK.wait_for(s, "the revived helper out of the bar", "!($row)"; timeout = 60) == true
        @test TK.wait_for(s, "the chat idle at the end", idle; timeout = 30) == true
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
