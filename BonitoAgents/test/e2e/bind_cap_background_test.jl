# The cap on live agents closed a chat whose subagent was half way through a
# refactor (2026-12-09). The chat was idle and the oldest with messages, so the
# cap took it, and its agent ended with the subagent inside it. A chat with work
# in its task bar is not closed by the cap; the next idle chat is.
#
# Its own server: it opens nine chats, which would sit in every later item's
# sidebar.
@testitem "e2e:bind_cap_background" setup = [SharedServer] tags = [:e2e] begin
    const TK = SharedServer.TestKit
    dir = mktempdir()
    transcript = joinpath(dir, "agent-a1b2c3.output")
    done_file = joinpath(dir, "helper.done")
    entry(stop) = """{"type":"assistant","message":{"role":"assistant","stop_reason":"$(stop)","content":[{"type":"text","text":"working"}]}}\n"""
    write(transcript, entry("tool_use"))
    agent(p) = occursin("start the helper", p) ? [
            TK.text("Starting the helper."),
            TK.bg_agent_launch("toolu_launch1", "a1b2c3", transcript; description = "helper")...,
            TK.text("It works in the background."),
            TK.reply_result(),
            TK.hold(done_file),
            TK.text("The helper finished."),
            TK.reply_result(origin = "task-notification"),
            TK.end_turn()] :
        [TK.text("reply to: $(p)"), TK.reply_result(), TK.end_turn()]

    s = TK.dev_server(agent = agent)
    PANE(pid) = "document.querySelector('.bt-chatpane[data-pane-pid=\"$(pid)\"]')"
    said(pid, t) = "($(PANE(pid))?.textContent || '').includes($(TK.json(t)))"
    row = "[...document.querySelectorAll('.bt-taskbar-slot')].find(r => (r.textContent || '').includes('helper'))"
    try
        TK.open_browser(s)
        helper = TK.new_chat(s; title = "Helper")
        TK.send_message(s, "start the helper")
        @test TK.wait_for(s, "the helper in the bar", "!!($row)"; timeout = 60) == true
        @test TK.wait_for(s, "the reply", said(helper, "It works in the background."); timeout = 60) == true
        @test TK.wait_for(s, "the helper chat free",
            "!document.querySelector('.bt-chatpane[data-pane-pid=\"$(helper)\"] .bt-busy.bt-busy-active')";
            timeout = 30) == true

        # Chats with messages until one more agent than the cap is live: the
        # last one's bind makes the cap close one chat.
        for i in 1:TK.BT.BIND_CAP
            pid = TK.new_chat(s; title = "Fill$(i)")
            TK.send_message(s, "fill $(i)")
            @test TK.wait_for(s, "the reply to fill $(i)", said(pid, "reply to: fill $(i)"); timeout = 60) == true
        end

        # The helper chat still runs its agent: the helper's end reaches it, and
        # so does the agent's report on it.
        TK.open_chat(s, helper)
        @test TK.wait_for(s, "the helper still in the bar", "!!($row)"; timeout = 30) == true
        open(io -> write(io, entry("end_turn")), transcript, "a")
        @test TK.wait_for(s, "the helper's end seen",
            "(($row)?.textContent || '').includes('waiting for the agent')"; timeout = 30) == true
        write(done_file, "")
        @test TK.wait_for(s, "the agent's report", said(helper, "The helper finished."); timeout = 60) == true
        @test TK.wait_for(s, "the helper out of the bar", "!($row)"; timeout = 60) == true
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
