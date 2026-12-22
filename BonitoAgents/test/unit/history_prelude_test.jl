# A session that lacks the chat's conversation (another provider, or one that
# can't be loaded any more) is told where to read it, once. The conversation
# itself is never pasted into the prompt.
@testitem "unit:history_prelude" tags = [:unit] begin
    import BonitoAgents as BA
    import BonitoWorker

    state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    m = BA.ChatModel(state, mktempdir(); project_id = "prelude",
                     agent = BA.WorkerAgent(state, "offline", "/project"))
    append!(m.msgs_store, [BA.UserMsg("OLD QUESTION"), BA.AgentMsg("a1", "OLD ANSWER")])
    @test BA.with_prelude(m, "hello") == "hello"
    BA.arm_history_replay!(m)
    sent = BA.with_prelude(m, "my next question")
    @test occursin("`bt_history`", sent) && endswith(sent, "\n\nmy next question")
    @test !occursin("OLD", sent) && length(sent) < 300
    @test BA.with_prelude(m, "and another") == "and another"

    # The history import and the worker's session list show the user's message alone.
    frame(text) = Dict("params" => Dict("prompt" => Any[Dict("type" => "text", "text" => text)]))
    @test BA.prompt_text(frame(sent)) == "my next question"
    @test BonitoWorker.acp_title(sent) == "my next question"
    # A message that quotes the divider is kept whole.
    BA.arm_history_replay!(m)
    @test BA.prompt_text(frame(BA.with_prelude(m, "My new message: x"))) == "My new message: x"
end
