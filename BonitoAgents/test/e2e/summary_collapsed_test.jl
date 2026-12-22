# A context compaction shows as one separator line that says how it went
# ("Earlier conversation summarized"), with the summary collapsed under it.
# Open, the summary was a wall of centered italic text that made scrolling jump
# and that nobody read. The compaction comes as claude-agent-acp's
# `compaction_update` (the chat announces `session.compaction`), never as user
# text, so the user message after it stays a message of its own.
#
# Real server + worker + MockACP: the chat imports a session whose scripted
# `session/load` replay starts with a compaction, the same import
# `e2e:session_sync` drives; then live compactions in a turn. Everything after
# the import is the browser's DOM. Our own notes share the separator's look and
# stay open (`e2e:session_sync` checks the sync's note).
@testitem "e2e:summary_collapsed" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TestKit
    BA = TK.BT

    TK.REPLAY_FN[] = sid -> Any[
        TK.compaction("Summary:\n\n1. The user asked for the summary to stay out of the way."; id = "replayed"),
        TK.user("after the summary"), TK.text("the reply")]
    agent = function (prompt)
        occursin("compact now", prompt) && return [
            TK.compaction(; id = "live", status = "in_progress"), TK.delay(1500),
            TK.compaction("The live summary."; id = "live"),
            # claude-agent-acp repeats the end without the summary.
            TK.compaction(; id = "live"),
            TK.text("compacted"), TK.end_turn()]
        occursin("fail now", prompt) && return [
            TK.compaction(; id = "broken", status = "in_progress"),
            TK.compaction(; id = "broken", status = "failed", error = "the summary did not fit"),
            TK.text("could not compact"), TK.end_turn()]
        # What codex-acp sends: no summary at all.
        occursin("compact quietly", prompt) && return [
            TK.compaction(; id = "quiet", status = "in_progress"),
            TK.compaction(; id = "quiet"),
            TK.text("compacted quietly"), TK.end_turn()]
        return [TK.text("live reply"), TK.end_turn()]
    end
    server = TK.dev_server(; agent)
    try
        state = server.h.state
        @test timedwait(() -> !isempty(state.workers[]), 30) === :ok
        wid = first(keys(state.workers[]))
        p = BA.create_project_from_worker!(state, wid, mktempdir();
                name = "summarychat", resume_session_id = "s", start_session = true)

        TK.open_browser(server)
        TK.open_chat(server, p.id)
        lines = "[...document.querySelectorAll('.bt-summary-msg:not(.bt-summary-note)')]"
        node = "$(lines)[0]"
        body = "$(node).querySelector('.bt-summary-body')"
        @test TK.wait_for(server, "the summary line", "$(lines).length === 1"; timeout = 60) == true
        @test TK.wait_for(server, "the reply after it",
            "document.body.innerText.includes('the reply')"; timeout = 30) == true

        # Collapsed: one line, the text in the page but not shown.
        @test TK.eval_js(server, "$(node).querySelector('.bt-summary-head').textContent") ==
              "Earlier conversation summarized"
        @test TK.eval_js(server, "$(node).querySelector('details').open") == false
        @test TK.eval_js(server, "$(body).checkVisibility()") == false
        @test TK.eval_js(server, "$(body).textContent.includes('stay out of the way')") == true
        @test TK.eval_js(server, "$(node).getBoundingClientRect().height") < 60
        # The user message after the compaction is its own bubble, not part of
        # the summary.
        @test TK.eval_js(server, "$(body).textContent.includes('after the summary')") == false
        @test TK.eval_js(server, "[...document.querySelectorAll('.bt-user-msg')]" *
                                 ".some(u => u.innerText.includes('after the summary'))") == true

        # A click opens it, as normal left-aligned text.
        TK.click(server, ".bt-summary-head")
        @test TK.wait_for(server, "the opened summary", "$(body).checkVisibility()") == true
        @test TK.eval_js(server, "getComputedStyle($(body)).textAlign") in ("left", "start")
        @test TK.eval_js(server, "$(node).getBoundingClientRect().height") > 60

        # Live: the line says the compaction is running, then that it is done.
        head(i) = "($(lines)[$i] || {querySelector: () => null}).querySelector('.bt-summary-head')?.textContent"
        TK.send_message(server, "compact now")
        @test TK.wait_for(server, "the running compaction",
            "$(head(1)) === 'Compacting the conversation…'"; timeout = 30) == true
        @test TK.wait_for(server, "the finished compaction",
            "$(head(1)) === 'Earlier conversation summarized'"; timeout = 30) == true
        @test TK.eval_js(server, "$(lines)[1].querySelector('.bt-summary-body').textContent.includes('The live summary.')") == true
        @test TK.wait_for(server, "the reply after it",
            "document.body.innerText.includes('compacted')"; timeout = 30) == true
        # The repeated end opened no second line.
        @test TK.eval_js(server, "$(lines).length") == 2

        # A failed one says so, with the error under it.
        TK.send_message(server, "fail now")
        @test TK.wait_for(server, "the failed compaction",
            "$(head(2)) === 'Compaction failed'"; timeout = 30) == true
        @test TK.eval_js(server, "$(lines)[2].querySelector('.bt-summary-body').textContent.includes('the summary did not fit')") == true
        @test TK.wait_for(server, "the reply after it",
            "document.body.innerText.includes('could not compact')"; timeout = 30) == true

        # Without a summary the line opens nothing: no arrow, a click does not open it.
        quiet = "$(lines)[3]"
        quiet_ok = "($(quiet) || null)?.hasAttribute('data-empty') === true"
        TK.send_message(server, "compact quietly")
        @test TK.wait_for(server, "the reply after the quiet compaction",
            "document.body.innerText.includes('compacted quietly')"; timeout = 30) == true
        @test TK.eval_js(server, quiet_ok) == true
        @test TK.eval_js(server, "$(head(3))") == "Earlier conversation summarized"
        @test TK.eval_js(server, "getComputedStyle($(quiet).querySelector('.bt-summary-head'), '::before').display") == "none"
        TK.eval_js(server, "$(quiet).querySelector('.bt-summary-head').click()")
        @test TK.eval_js(server, "$(quiet).querySelector('details').open") == false
        # The first one, with a summary, still opens (it was opened above).
        @test TK.eval_js(server, "$(node).hasAttribute('data-empty')") == false

        # A reloaded page builds the lines from the server's messages, with the
        # state they ended in.
        TK.navigate(server, "/")
        TK.open_chat(server, p.id)
        @test TK.wait_for(server, "the reloaded chat",
            "document.body.innerText.includes('could not compact')"; timeout = 30) == true
        @test TK.eval_js(server, "$(lines).map(l => l.querySelector('.bt-summary-head').textContent)") ==
              ["Earlier conversation summarized", "Earlier conversation summarized", "Compaction failed",
               "Earlier conversation summarized"]
        @test TK.eval_js(server, "$(lines).map(l => l.hasAttribute('data-empty'))") ==
              [false, false, false, true]

        @test isempty(TK.js_errors(server))
    finally
        TK.REPLAY_FN[] = sid -> Any[]
        close(server)
    end
end
