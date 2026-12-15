# `plan_adopt`: which messages of the agent's history "Sync with outside work"
# adds after the chat's newest ones. Pure (stored messages × agent history →
# plan), so every rule is pinned here:
#
#   • shared start: our history is a start of the agent's → adopt the rest.
#   • suffix anchor: the agent's history starts differently (it compacted and
#     now opens with a summary), but our LAST messages appear as a run inside
#     it → adopt only what follows that run. No duplicates, ever.
#   • nothing anchors → :diverged, and nothing is added.
@testitem "unit:session_sync_planner" tags = [:unit] begin
    import BonitoAgents as BA
    import AgentClientProtocol as ACP

    u(t)  = BA.UserMsg(t)                     # stored user bubble
    a(t)  = BA.AgentMsg(string(BA.uuid4()), t) # stored agent bubble
    RU(t) = ACP.UserMessage(t)                 # replayed user turn
    RA(t) = ACP.AgentMessage(t)                # replayed agent turn

    @testset "empty store adopts everything" begin
        plan = BA.plan_adopt(BA.ChatMsg[], [RU("hi"), RA("hello")])
        @test plan.mode == :append
        @test length(plan.adopt) == 2
    end

    @testset "prefix fast-path adopts only the tail" begin
        existing = BA.ChatMsg[u("hi"), a("hello")]
        replay   = [RU("hi"), RA("hello"), RU("more"), RA("sure")]
        plan = BA.plan_adopt(existing, replay)
        @test plan.mode == :append
        @test [ACP.text(m) for m in plan.adopt] == ["more", "sure"]
    end

    @testset "identical store and replay is a no-op" begin
        existing = BA.ChatMsg[u("hi"), a("hello")]
        plan = BA.plan_adopt(existing, [RU("hi"), RA("hello")])
        @test plan.mode == :noop
    end

    @testset "compaction: suffix anchor skips the summary, no duplicates" begin
        # Store: the full old conversation. Replay: claude compacted — it now
        # STARTS with a summary we never stored, then repeats our recent tail,
        # then continues with new turns. Prefix matching fails; the suffix
        # anchor (our last messages found as a run in the replay) must adopt
        # exactly the new turns.
        existing = BA.ChatMsg[u("old 1"), a("old reply 1"), u("recent"), a("recent reply")]
        replay = [RU("This session is being continued from a previous conversation. Summary: …"),
                  RU("recent"), RA("recent reply"),
                  RU("new question"), RA("new answer")]
        plan = BA.plan_adopt(existing, replay)
        @test plan.mode == :append
        @test [ACP.text(m) for m in plan.adopt] == ["new question", "new answer"]
    end

    @testset "full divergence is flagged, never merged" begin
        existing = BA.ChatMsg[u("completely"), a("different"), u("history")]
        replay   = [RU("nothing"), RA("in common")]
        plan = BA.plan_adopt(existing, replay)
        @test plan.mode == :diverged
    end

    @testset "replay shorter than store (claude lost history) is not a merge" begin
        # Our store has MORE than the replay and the replay is a strict prefix
        # of it — claude knows less than we do (e.g. session forked). Nothing
        # to adopt; must not truncate or duplicate.
        existing = BA.ChatMsg[u("hi"), a("hello"), u("more"), a("sure")]
        plan = BA.plan_adopt(existing, [RU("hi"), RA("hello")])
        @test plan.mode == :noop
    end
end
