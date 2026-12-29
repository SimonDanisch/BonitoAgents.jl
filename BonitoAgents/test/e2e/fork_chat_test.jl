# "Fork chat" (⋯ menu): a new chat in the same folder that shows the whole
# conversation, whose agent starts with an empty context and is told with the
# first message where the conversation is. Also while the original is working,
# which goes on undisturbed.
#
# What reached the agent is read from the chat's raw agent log, the server's own
# record of every message on that connection; the rest is the browser's DOM.
@testitem "e2e:fork_chat" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    BA = TK.BT
    import JSON

    release = tempname()             # the original's turn runs until this file exists
    function agent(prompt)
        prompt == "work on it" || return [TK.text("Noted: $prompt"), TK.end_turn()]
        return [TK.text("working on it"), TK.bash("make", "built"), TK.hold(release),
                TK.text("finished the work"), TK.end_turn()]
    end
    s = TK.dev_server(; agent)
    pane = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    shows(text) = "$pane.innerText.includes($(repr(text)))"
    title = "$pane.querySelector('.bt-header-title-edit').value"
    fork!() = TK.eval_js(s, "(() => { $pane.querySelector('.bt-header-menu .bw-menu-trigger').click(); " *
                            "$pane.querySelector('.bt-header-fork').click(); return true; })()")
    # The prompts a chat's agent got, and how often a session was started or loaded.
    function sent(pid)
        io = IOBuffer()
        BA.write_frames(io, BA.ChatHistory(s.h.state.db, pid))
        out = [JSON.parse(l)["msg"] for l in eachline(seekstart(io)) if occursin("\"dir\":\"out\"", l)]
        return (prompts = [join(b["text"] for b in m["params"]["prompt"] if b["type"] == "text")
                           for m in out if get(m, "method", "") == "session/prompt"],
                new = count(m -> get(m, "method", "") == "session/new", out),
                loaded = count(m -> get(m, "method", "") == "session/load", out))
    end
    try
        TK.open_browser(s)
        original = TK.new_chat(s)
        TK.send_message(s, "the orchid is blue")
        @test TK.wait_for(s, "the first answer", shows("Noted: the orchid is blue"); timeout = 60) == true
        name = TK.eval_js(s, title)
        TK.send_message(s, "work on it")
        @test TK.wait_for(s, "the turn runs", shows("working on it"); timeout = 60) == true

        # Forked while the original works: the new chat opens, with what was said.
        fork!()
        @test TK.wait_for(s, "the fork is open", "$title === $(repr(name * " 2"))"; timeout = 60) == true
        fork = TK.current_chat_id(s)
        @test fork != original
        @test TK.wait_for(s, "the history in the fork", shows("Noted: the orchid is blue"); timeout = 30) == true
        note = "$pane.querySelector('.bt-summary-note')"
        @test TK.wait_for(s, "the fork note", "$note?.innerText.includes('Forked from')"; timeout = 30) == true
        @test TK.eval_js(s, "$note.checkVisibility()") == true
        # Its session comes up before the first message, so its settings can be picked.
        @test timedwait(() -> sent(fork).new == 1, 60) === :ok
        # A restart before the first message resumes that session, still empty.
        # (A click while the session still comes up does nothing.)
        @test timedwait(60; pollint = 3) do
            sent(fork).loaded > 0 && return true
            TK.eval_js(s, "$pane.querySelector('.bt-header-restart').click()")
            return false
        end === :ok

        TK.send_message(s, "what colour is it?")
        @test TK.wait_for(s, "the fork answers", shows("Noted: what colour is it?"); timeout = 60) == true
        TK.send_message(s, "and the pot?")
        @test TK.wait_for(s, "the fork answers again", shows("Noted: and the pot?"); timeout = 60) == true
        # A new session, whose first prompt says where the conversation is; the
        # bubble shows the user's words alone.
        log = sent(fork)
        @test log.new == 1
        @test log.prompts == [BA.FORK_PRELUDE * "what colour is it?", "and the pot?"]
        @test TK.eval_js(s, shows("My new message")) == false

        # The original went on by itself and has nothing of the fork.
        TK.open_chat(s, original)
        @test TK.eval_js(s, shows("finished the work")) == false
        touch(release)
        @test TK.wait_for(s, "the original finishes", shows("finished the work"); timeout = 60) == true
        @test TK.eval_js(s, shows("what colour is it?")) == false
        @test TK.eval_js(s, shows("Forked from")) == false

        # The fork is a chat like any other after a reload.
        TK.reload!(s)
        TK.open_chat(s, fork)
        @test TK.wait_for(s, "the fork after a reload", shows("Noted: and the pot?"); timeout = 60) == true
        @test TK.eval_js(s, shows("Noted: the orchid is blue")) == true
        @test isempty(TK.js_errors(s))
    finally
        touch(release)
        close(s)
    end
end
