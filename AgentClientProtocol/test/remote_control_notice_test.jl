# ── An adapter's notice, driven by a REAL recording ─────────────────────────
#
# claude-agent-acp 0.113 connects Remote Control once a session is set up, new
# or loaded, when Claude Code's settings ask for it (`remoteControlAtStartup`,
# or a rollout), and says so 0.6 s after the setup's answer, with no prompt
# open. A client that does not announce `session.notices` gets that as an
# `agent_message_chunk`: under `agent_turns`, the start of a turn of the agent's
# own, which nothing on the wire ends. Every Claude chat was busy as soon as it
# was opened, a Stop reached an agent with nothing to stop, and only a forced
# close got out (2026-11-30).
#
# fixtures/claude_remote_control_notice_wire.jsonl was captured from the real
# adapter (0.113.0): `initialize` announcing `session.notices`, `session/new`,
# and the 3 s after its answer. Edits: the account frames (an email address) are
# dropped, the setup's answer is cut to its session id, the command list to
# three, and the cwd and the Remote Control link are replaced. Its tail:
#
#   4  in  RESPONSE session/new
#   5  in  available_commands_update
#   6  in  notice "Remote Control connected"
#
# A notice is the adapter speaking: it shows, and it opens no turn.
@testset "an adapter's notice opens no turn (real captured wire)" begin
    frames = [JSON.parse(l) for l in
              eachline(joinpath(@__DIR__, "fixtures", "claude_remote_control_notice_wire.jsonl"))]
    outbound = [f["msg"] for f in frames if f["dir"] == "out"]
    method_of_id = Dict{Any,String}(m["id"] => m["method"]
                                    for m in outbound if haskey(m, "method") && haskey(m, "id"))
    answer_to(f) = f["dir"] == "in" && haskey(f["msg"], "result") ?
        get(method_of_id, get(f["msg"], "id", nothing), nothing) : nothing
    replies = Dict{String,Any}(answer_to(f) => f["msg"]["result"] for f in frames if answer_to(f) !== nothing)
    answered = findfirst(f -> answer_to(f) == "session/new", frames)
    tail = [f["msg"] for f in frames[(answered + 1):end] if f["dir"] == "in" && haskey(f["msg"], "method")]

    # Guard the FIXTURE: the capability that got a notice, and the notice last.
    update(m) = get(get(m, "params", Dict()), "update", Dict())
    @test haskey(first(outbound)["params"]["clientCapabilities"]["session"], "notices")
    @test [update(m)["sessionUpdate"] for m in tail] == ["available_commands_update", "notice"]
    @test update(last(tail))["title"] == "Remote Control connected"

    port  = freeport()
    ws_ch = Channel{Any}(1); hold = Channel{Nothing}(0)
    server = HTTP.WebSockets.listen!("127.0.0.1", port) do ws
        put!(ws_ch, ws); try take!(hold) catch e; e isa InvalidStateException || rethrow() end   # closed at teardown
    end
    agent = @async try
        HTTP.WebSockets.open("ws://127.0.0.1:$port") do cws
            while true
                line = recv_frame(cws); line === nothing && return
                isempty(line) && continue
                id = req_id(line); m = req_method(line)
                (id === nothing || m === nothing) && continue
                emit(cws, result_frame(id, JSON.json(get(replies, m, Dict{String,Any}()))))
                # Where it was live: after the setup's answer, no prompt open.
                if m == "session/new"
                    for n in tail
                        sleep(0.05)
                        emit(cws, JSON.json(n))
                    end
                end
            end
        end
    catch e
        e isa HTTP.WebSockets.WebSocketError ||
            @warn "real-wire agent failed" exception = (e, catch_backtrace())
    end

    server_ws = take!(ws_ch)
    conn = ACP.Connection(ACP.WorkerTransport(Ref{Any}(server_ws)), ACP.DiscardHandler();
                          agent_turns = true)
    rendered = Channel{Any}(256)
    try
        session_id = do_setup(conn)
        client = ACP.Client(conn, session_id, pwd(), Dict{String,Any}())
        collect_main!(rendered, client)
        seen = Any[]
        notice() = findfirst(m -> m isa ACP.AgentMessage && occursin("Remote Control connected", ACP.text(m)), seen)
        shown() = (while isready(rendered); push!(seen, take!(rendered)); end; notice() !== nothing)
        @test timedwait(shown, 10.0; pollint = 0.05) === :ok
        # It reads as the adapter writes it for a client without the capability.
        @test ACP.text(seen[notice()]) == "\n\n> **Remote Control connected:** Continue this session " *
            "from claude.ai/code or the Claude mobile app: https://claude.ai/code/session_REDACTED\n" *
            "> Run /remote-control off to disconnect.\n\n"
        # ...and the session is idle: no turn opened, none left open.
        @test !any(m -> m isa ACP.TurnStarted, seen)
        @test isempty(ACP.open_turns(conn))
    finally
        close(rendered); close(conn)
        close(hold); close(server)
        timedwait(() -> istaskdone(agent), 5.0)
    end
end

@testset "a notice parses as the adapter speaking" begin
    u = ACP.parse_session_update(Dict{String,Any}("sessionUpdate" => "notice",
        "severity" => "warning", "title" => "Could not start Remote Control"))
    @test u isa ACP.NoticeNotif
    @test (u.severity, u.title, u.description) == ("warning", "Could not start Remote Control", "")
    @test !ACP.is_agent_work(u)
    # Without a title it is nothing we can show.
    @test ACP.parse_session_update(Dict{String,Any}("sessionUpdate" => "notice", "severity" => "info")) isa
          ACP.UnknownUpdate
end
