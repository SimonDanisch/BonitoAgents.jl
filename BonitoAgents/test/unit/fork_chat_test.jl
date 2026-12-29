# "Fork chat": a new chat in the same folder with a copy of the history, whose
# agent starts with an empty context and is told so once.
@testitem "unit:fork_chat" tags = [:unit] begin
    import BonitoAgents as BA
    import BonitoWorker
    using Dates

    state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    p = BA.ProjectInfo("orig", "Proj", "wid", joinpath(state.working_dir, "Proj"), "/w/Proj", now(UTC))
    BA.add_project!(state, p)
    p.title[] = "Review"
    p.provider = "ClaudeCode"
    p.resume_session_id = "the-old-session"
    p.desired_config["model"] = "opus"
    p.last_sync_at = DateTime(2026, 12, 1)
    p.backup_status = :synced
    for switch in (:dev_mode, :remote_eval, :chat_messaging, :history_search, :history_private)
        setfield!(p, switch, true)
    end
    history = BA.ChatHistory(state.db, p.id)
    BA.store_chat_row!(history, BA.ChatRow("the-old-session", "/w/Proj", BA.history_time()))
    for i in 1:5
        BA.append_message!(history, BA.MessageRow("user", "question $i"); ts = "2026-12-0$(i)T10:00:00.000Z")
        BA.append_message!(history, BA.MessageRow("tool", ""; ref = "t$i", title = "ls $i", tool_status = "completed"))
        BA.store_tool!(history, "t$i", Dict("content" => Any[], "rawInput" => Dict("n" => i)))
        # Another chat's messages in between are not part of it.
        BA.append_message!(BA.ChatHistory(state.db, "other"), BA.MessageRow("user", "elsewhere $i"))
    end
    BA.store_tool!(history, "t5", Dict("content" => Any[]); part = "run")
    BA.log_frame!(history, :in, Dict("a" => 1))
    stored(id) = [(m.ts, m.row) for m in BA.read_messages(BA.ChatHistory(state.db, id); newest = 100)]
    model_of(id) = BA.ChatModel(state, mktempdir(); project_id = id,
                                agent = BA.WorkerAgent(state, "offline", "/w/Proj"))

    @testset "the copy, in batches of any size" begin
        for (i, batch) in enumerate((1, 3, 10, 1000))
            to = BA.ChatHistory(state.db, "copy$i")
            BA.copy_chat!(history, to; batch)
            @test stored(to.chat) == stored(p.id)
            @test [BA.tool_body(to, "t$i")["rawInput"]["n"] for i in 1:5] == 1:5
            @test BA.tool_body(to, "t5"; part = "run") !== nothing
        end
        empty_copy = BA.ChatHistory(state.db, "empty-copy")
        BA.copy_chat!(BA.ChatHistory(state.db, "nobody"), empty_copy)
        @test isempty(BA.message_rows(empty_copy))
    end

    icon = joinpath(BA.chat_icon_dir(state, p), "selected")
    mkpath(dirname(icon)); write(icon, "a.png"); write(joinpath(dirname(icon), "a.png"), "png")
    fork = BA.fork_chat!(state, p)

    @testset "the same chat, but for the agent's session" begin
        @test state.projects[][fork.id] === fork
        @test (fork.worker_id, fork.worker_path, fork.server_path) == (p.worker_id, p.worker_path, p.server_path)
        @test fork.provider == "ClaudeCode" && fork.desired_config == p.desired_config
        @test fork.desired_config !== p.desired_config
        @test (fork.backup_status, fork.last_sync_at) == (:synced, p.last_sync_at)
        @test fork.resume_session_id === nothing
        @test stored(fork.id)[1:(end - 1)] == stored(p.id)
        note = last(BA.message_rows(BA.ChatHistory(state.db, fork.id)))
        @test note.kind == "note" && occursin("Forked from “Review”", note.text)
        @test BA.chat_icon_state(state, fork).path == joinpath(BA.chat_icon_dir(state, fork), "a.png")
        @test !(fork.id in BA.chats_with_frames(state.db))
        @test isempty(BA.message_rows(BA.ChatHistory(state.db, p.id))) == false
        @test p.resume_session_id == "the-old-session"
    end

    @testset "what the user granted the original's agent is not granted, private stays private" begin
        @test !any(s -> getfield(fork, s), (:dev_mode, :remote_eval, :chat_messaging, :history_search))
        @test fork.history_private
    end

    @testset "numbered titles, also for a fork of a fork" begin
        @test fork.title[] == "Review 2"
        @test BA.fork_chat!(state, fork).title[] == "Review 3"
        # A number that is part of the title stays.
        q = BA.ProjectInfo("pr", "Proj", "wid", p.server_path, "/w/Proj", now(UTC))
        BA.add_project!(state, q)
        q.title[] = "Issue 36"
        @test BA.fork_chat!(state, q).title[] == "Issue 36 2"
    end

    @testset "the first message says where the conversation is, once" begin
        m = model_of(fork.id)
        @test BA.unstarted_fork(m)
        @test !BA.unstarted_fork(model_of(p.id))
        BA.arm_history_replay!(m, BA.FORK_PRELUDE)
        sent = BA.with_prelude(m, "my question")
        @test occursin("`bt_history`", sent) && endswith(sent, "\n\nmy question") && length(sent) < 300
        @test BA.with_prelude(m, "next") == "next"
        # A note the bring-up posted doesn't count as a start, a message does.
        push!(m.msgs_store, BA.NoteMsg("settings"))
        @test BA.unstarted_fork(m)
        push!(m.msgs_store, BA.UserMsg("my question"))
        @test !BA.unstarted_fork(m)
        # The history import and the session list show the user's message alone.
        frame = Dict("params" => Dict("prompt" => Any[Dict("type" => "text", "text" => sent)]))
        @test BA.prompt_text(frame) == "my question"
        @test BonitoWorker.acp_title(sent) == "my question"
        @test BonitoWorker.acp_title(first(sent, 90)) == ""
    end

    @testset "either chat goes without the other" begin
        before = stored(fork.id)
        BA.forget_chat!(BA.ChatHistory(state.db, p.id))
        @test stored(fork.id) == before
        @test BA.tool_body(BA.ChatHistory(state.db, fork.id), "t3")["rawInput"]["n"] == 3
        # The full-text index has the copy as well.
        hits, _ = BA.search_messages(state.db, "question", [fork.id])
        @test length(hits) == 5
    end

    @testset "a server restart keeps the fork unstarted" begin
        again = BA.ServerState(; state_dir = state.state_dir, working_dir = state.working_dir)
        @test again.projects[][fork.id].title[] == "Review 2"
        @test last(BA.load_history(BA.ChatHistory(again.db, fork.id))).fork
        close(again.db)
    end
end
