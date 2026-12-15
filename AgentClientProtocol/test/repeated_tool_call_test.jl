# ── A tool announced twice ───────────────────────────────────────────────────
#
# A second `tool_call` for a call that was still open used to open a second
# message and leave the first one's stream open for good. Collecting a replay
# then waited on that stream forever: importing a chat whose raw agent log had
# such a pair hung (seen on a 1 GB log from claude-agent-acp).

@testset "a repeated tool_call updates the open call" begin
    frame(d) = ACP.parse_session_update(Dict{String,Any}(d))
    updates = [
        frame(Dict("sessionUpdate" => "tool_call", "toolCallId" => "t1",
                   "title" => "Read a.jl", "kind" => "read", "status" => "in_progress")),
        frame(Dict("sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Read b.jl")),
        frame(Dict("sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed")),
    ]
    response = Channel{Any}(1); put!(response, Dict{String,Any}())
    task = @async ACP.collect_replayed_updates(updates, response)
    @test timedwait(() -> istaskdone(task), 10) == :ok
    if istaskdone(task)
        msgs, _ = fetch(task)
        @test length(msgs) == 1
        tc = only(msgs)
        @test (tc.id, tc.title, tc.status) == ("t1", "Read b.jl", "completed")
    end

    # Only what the repeat carries changes: no status means no step back to "pending".
    st = ACP.TurnState(); out = Channel{Any}(8)
    ACP.parse_update!(out, st, updates[1])
    ACP.parse_update!(out, st, updates[2])
    tc = take!(out)
    @test !isready(out)
    @test (tc.title, tc.status, tc.kind) == ("Read b.jl", "in_progress", "read")
    ACP.parse_update!(out, st, updates[3])
    @test isempty(st.tools)
end
