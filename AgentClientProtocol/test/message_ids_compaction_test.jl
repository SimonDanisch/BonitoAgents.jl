# ── Message boundaries and compactions ───────────────────────────────────────
#
# Two user messages in a row used to become one: the stream parser only started
# a new message when the KIND changed. After a compaction the summary arrived as
# user text, so the prompt after it was glued into the summary. claude-agent-acp
# (0.117) names the message every chunk belongs to (`messageId`, live and on
# replay), and to a client announcing `session.compaction` it reports a
# compaction as `compaction_update`s instead of user text and a `compact` tool
# call. The frame shapes are the adapter's (`applyMessageId` in sdk-to-acp.js,
# `ContextCompactionLifecycle` in context-compaction.js).

chunk(kind, text, id) = Dict{String,Any}("sessionUpdate" => kind, "messageId" => id,
                                         "content" => Dict("type" => "text", "text" => text))
chunk(kind, text) = Dict{String,Any}("sessionUpdate" => kind,
                                     "content" => Dict("type" => "text", "text" => text))

function parse_all(frames)
    out = Channel{Any}(256)
    st  = ACP.TurnState()
    for f in frames
        ACP.parse_update!(out, st, ACP.parse_session_update(f))
    end
    ACP.close_turn!(out, st); close(out)
    msgs = collect(out)
    foreach(wait, (m for m in msgs if m isa ACP.StreamingMessage))
    return msgs
end

@testset "a chunk's messageId ends the message before it" begin
    @test ACP.parse_session_update(chunk("user_message_chunk", "a", "u1")).message_id == "u1"
    @test ACP.parse_session_update(chunk("agent_message_chunk", "a")).message_id == ""

    # Two user messages in a row stay two.
    msgs = parse_all([chunk("user_message_chunk", "first", "u1"),
                      chunk("user_message_chunk", "second", "u2")])
    @test [ACP.text(m) for m in msgs] == ["first", "second"]
    @test all(m -> m isa ACP.UserMessage, msgs)

    # The pieces of one message stay one, and so do two agent pieces in a row.
    msgs = parse_all([chunk("agent_message_chunk", "Hel", "a1"),
                      chunk("agent_message_chunk", "lo", "a1"),
                      chunk("agent_message_chunk", "Next.", "a2")])
    @test [ACP.text(m) for m in msgs] == ["Hello", "Next."]

    # An agent that names no messages keeps the old behaviour: same kind, same message.
    msgs = parse_all([chunk("user_message_chunk", "one"), chunk("user_message_chunk", " two")])
    @test [ACP.text(m) for m in msgs] == ["one two"]
end

compaction(id, status; summary = nothing, error = nothing) = begin
    d = Dict{String,Any}("sessionUpdate" => "compaction_update", "compactionId" => id, "status" => status)
    summary === nothing || (d["summary"] = [Dict("type" => "text", "text" => summary)])
    error === nothing || (d["error"] = error)
    d
end

@testset "a compaction is one message, live and replayed" begin
    @test haskey(ACP.session_capability(), "compaction")

    u = ACP.parse_session_update(compaction("c1", "completed"; summary = "the summary"))
    @test u isa ACP.CompactionUpdateNotif
    @test (u.compaction_id, u.status, u.summary, u.error) == ("c1", "completed", "the summary", "")
    @test !ACP.is_agent_work(u)

    # Live: in progress, the summary streams, then completed; the text before
    # ends with it, the prompt after it is a message of its own.
    msgs = parse_all([
        chunk("agent_message_chunk", "Working.", "a1"),
        compaction("c1", "in_progress"),
        Dict{String,Any}("sessionUpdate" => "compaction_summary_chunk", "compactionId" => "c1",
                         "content" => Dict("type" => "text", "text" => "streamed ")),
        Dict{String,Any}("sessionUpdate" => "compaction_summary_chunk", "compactionId" => "c1",
                         "content" => Dict("type" => "text", "text" => "summary")),
        compaction("c1", "completed"),
        chunk("user_message_chunk", "the next prompt", "u1")])
    @test map(typeof, msgs) == [ACP.AgentMessage, ACP.Compaction, ACP.UserMessage]
    c = msgs[2]
    @test (c.id, c.status, c.summary) == ("c1", "completed", "streamed summary")
    @test ACP.isdone(c)
    @test ACP.text(msgs[3]) == "the next prompt"

    # The terminal update's summary replaces a streamed one.
    c = only(parse_all([compaction("c2", "in_progress"),
                        compaction("c2", "completed"; summary = "the final summary")]))
    @test c.summary == "the final summary"

    # Replayed: completed only, opens and finishes at once.
    msgs = parse_all([compaction("uuid-1", "completed"; summary = "old summary"),
                      chunk("user_message_chunk", "after it", "u2")])
    @test map(typeof, msgs) == [ACP.Compaction, ACP.UserMessage]
    @test msgs[1].status == "completed"

    # A failed one keeps its error.
    c = only(parse_all([compaction("c3", "in_progress"),
                        compaction("c3", "failed"; error = "prompt too long")]))
    @test (c.status, c.error) == ("failed", "prompt too long")

    # The stream ending under a running one cancels it.
    c = only(parse_all([compaction("c4", "in_progress")]))
    @test c.status == "cancelled"
    @test ACP.isdone(c)
end

@testset "a repeated end of a compaction is dropped" begin
    # What claude-agent-acp 0.117.1 sent for a live `/compact`: the summary
    # rides on the first `completed`, then the same status comes again without it.
    msgs = parse_all([compaction("c5", "in_progress"),
                      compaction("c5", "completed"; summary = "the summary"),
                      compaction("c5", "completed"),
                      chunk("agent_message_chunk", "after compact", "a2")])
    @test map(typeof, msgs) == [ACP.Compaction, ACP.AgentMessage]
    @test (msgs[1].status, msgs[1].summary) == ("completed", "the summary")

    # A cancel ends a running one; the adapter's own `cancelled` after it is a repeat.
    out = Channel{Any}(16)
    st  = ACP.TurnState()
    ACP.parse_update!(out, st, ACP.parse_session_update(compaction("c6", "in_progress")))
    ACP.close_turn!(out, st)
    ACP.parse_update!(out, st, ACP.parse_session_update(compaction("c6", "cancelled")))
    close(out)
    c = only(collect(out))
    wait(c)
    @test c.status == "cancelled"
end
