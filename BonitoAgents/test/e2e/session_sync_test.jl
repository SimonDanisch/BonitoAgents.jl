# A chat keeps its own record of the conversation. What the agent replays when
# its session resumes (`session/load`) is the agent's record, and the chat never
# takes it in place of its own: doing that whenever the two did not line up
# rebuilt chats from much shorter records under a "History reloaded" note, and
# their older messages were gone. Only a chat without history starts from the
# replay (a session brought in from outside), and "Sync with outside work" (⋯
# menu) adds what the agent has after the chat's newest messages, nothing else.
#
# Real server + worker + MockACP with scripted `session/load` replays
# (TK.REPLAY_FN); what the user sees is the browser's DOM. How much of each
# replay crossed the worker's connection is read from the chat's raw agent log,
# the server's own record of every message on that connection.
@testitem "e2e:session_sync" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TestKit
    BA = TK.BT
    import JSON

    turns(r) = reduce(vcat, ([TK.user("q$i"), TK.text("a$i")] for i in r); init = Any[])

    # The replayed messages of each answered `session/load` (one chunk each
    # here), in the order the loads happened.
    function replays(state, pid)
        io = IOBuffer()
        BA.write_frames(io, BA.ChatHistory(state.db, pid))
        counts = Int[]
        loading = nothing
        n = 0
        for l in eachline(seekstart(io))
            f = JSON.parse(l); m = f["msg"]
            if f["dir"] == "out" && get(m, "method", "") == "session/load"
                loading = m["id"]; n = 0
            elseif loading !== nothing && f["dir"] == "in"
                if get(m, "method", "") == "session/update" &&
                   m["params"]["update"]["sessionUpdate"] in ("user_message_chunk", "agent_message_chunk")
                    n += 1
                elseif get(m, "id", nothing) == loading
                    push!(counts, n)
                    loading = nothing
                end
            end
        end
        return counts
    end

    # The session's history as the agent has it; changed in place, the mock
    # agent reads it on every `session/load`.
    history = turns(1:3)
    set_history!(msgs) = (empty!(history); append!(history, msgs))
    TK.REPLAY_FN[] = sid -> history
    server = TK.dev_server(agent = p -> [TK.text("live reply"), TK.end_turn()])
    try
        state = server.h.state
        @test timedwait(() -> !isempty(state.workers[]), 30) === :ok
        wid = first(keys(state.workers[]))
        p = BA.create_project_from_worker!(state, wid, mktempdir();
                name = "syncchat", resume_session_id = "s", start_session = true)
        TK.open_browser(server)
        TK.open_chat(server, p.id)

        page = "document.querySelector('.bt-messages')?.innerText ?? ''"
        shows(text) = "($(page)).includes($(repr(text)))"
        times(text) = TK.eval_js(server, "($(page)).split($(repr(text))).length - 1")
        loads_done(n) = timedwait(() -> length(replays(state, p.id)) == n, 60) === :ok

        # Brought in from outside: the chat starts from the whole replay.
        @test TK.wait_for(server, "the imported history", shows("a3"); timeout = 60) == true
        @test TK.eval_js(server, shows("q1")) == true
        @test replays(state, p.id) == [6]

        # A restart keeps the chat as it is, however different the agent's record
        # is, and only one message of the replay crosses the connection.
        set_history!([TK.user("a different start"), TK.text("a different answer")])
        TK.click(server, ".bt-header-restart")
        @test loads_done(2)
        @test replays(state, p.id) == [6, 1]
        sleep(1)
        @test TK.eval_js(server, shows("q1")) && TK.eval_js(server, shows("a3"))
        @test TK.eval_js(server, shows("a different answer")) == false
        @test TK.eval_js(server, shows("History reloaded")) == false

        # Work on the session outside BonitoAgents comes in with the sync: what
        # follows our newest messages, after a note that says so, once.
        set_history!(vcat(turns(1:3), Any[TK.user("outside question"), TK.text("outside reply")]))
        TK.click(server, ".bt-header-sync")
        @test TK.wait_for(server, "the outside work", shows("outside reply"); timeout = 60) == true
        @test replays(state, p.id) == [6, 1, 8]
        note = "document.querySelector('.bt-summary-note')"
        @test TK.eval_js(server, "$(note)?.innerText.includes('Added 2 messages')") == true
        # The note is a plain line, readable without a click.
        @test TK.eval_js(server, "$(note).querySelector('details') === null") == true
        @test TK.eval_js(server, "$(note).checkVisibility()") == true
        @test times("a3") == 1
        @test times("outside question") == 1

        # Compacted outside: the agent's record now opens with the summary, then
        # repeats our newest messages. Only what follows them is added.
        set_history!([TK.compaction("Summary of everything so far."),
                      TK.user("outside question"), TK.text("outside reply"),
                      TK.user("post-compact question"), TK.text("post-compact answer")])
        TK.click(server, ".bt-header-sync")
        @test TK.wait_for(server, "the work after the compaction",
            shows("post-compact answer"); timeout = 60) == true
        @test times("outside reply") == 1
        @test times("post-compact question") == 1

        # Nothing new: says so, adds nothing.
        TK.click(server, ".bt-header-sync")
        @test TK.wait_for(server, "nothing new",
            "(document.querySelector('.bt-prog')?.innerText ?? '').includes('Nothing new outside BonitoAgents')";
            timeout = 60) == true
        @test times("post-compact answer") == 1

        # A record that shares nothing with ours: nothing is added, and the user
        # is told why.
        set_history!([TK.user("unrelated"), TK.text("unrelated answer")])
        TK.click(server, ".bt-header-sync")
        @test TK.wait_for(server, "the refusal",
            "(document.querySelector('.bt-prog-err')?.innerText ?? '').includes('Nothing was added')";
            timeout = 60) == true
        @test TK.eval_js(server, shows("unrelated answer")) == false
        @test TK.eval_js(server, shows("q1")) && TK.eval_js(server, shows("post-compact answer"))
        @test isempty(TK.js_errors(server))
    finally
        TK.REPLAY_FN[] = sid -> Any[]
        close(server)
    end
end

# A chat that began here (`session/new`) resumes its session on a restart, as one
# opened from a stored session does. The new session's id was kept on the project
# only, not on the running agent: Restart then opened an empty session, the
# agent lost everything (its compacted context included), and the chat's last 60
# messages were pasted into the next prompt instead (2026-12-22).
@testitem "e2e:restart_keeps_session" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TestKit
    BA = TK.BT
    import JSON

    # What the chat sent its agent: every message with this method.
    function sent(state, pid, method)
        io = IOBuffer()
        BA.write_frames(io, BA.ChatHistory(state.db, pid))
        frames = [JSON.parse(l) for l in eachline(seekstart(io))]
        return [f["msg"] for f in frames if f["dir"] == "out" && get(f["msg"], "method", "") == method]
    end

    # The agent's record of the session: this chat's turn, then work done outside.
    TK.REPLAY_FN[] = sid -> Any[TK.user("first question"), TK.text("live reply"),
                                TK.user("outside question"), TK.text("outside reply")]
    server = TK.dev_server(agent = p -> [TK.text(p == "first question" ? "live reply" : "second reply"), TK.end_turn()])
    try
        state = server.h.state
        TK.open_browser(server)
        pid = TK.new_chat(server; title = "restarted")
        shows(text) = "(document.querySelector('.bt-messages')?.innerText ?? '').includes($(repr(text)))"
        TK.send_message(server, "first question")
        @test TK.wait_for(server, "the first reply", shows("live reply"); timeout = 60) == true

        TK.click(server, ".bt-header-restart")
        @test timedwait(() -> length(sent(state, pid, "session/load")) == 1, 60) === :ok
        @test length(sent(state, pid, "session/new")) == 1
        # The agent has the conversation: the next prompt is the user's message alone.
        TK.send_message(server, "second question")
        @test TK.wait_for(server, "the second reply", shows("second reply"); timeout = 60) == true
        prompt = last(sent(state, pid, "session/prompt"))["params"]["prompt"]
        @test join(get(b, "text", "") for b in prompt) == "second question"
        @test isempty(TK.js_errors(server))
    finally
        TK.REPLAY_FN[] = sid -> Any[]
        close(server)
    end
end
