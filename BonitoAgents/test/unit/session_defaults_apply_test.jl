# The home "Session defaults" reach the agent as they are (2026-12-14). Only
# defaults the agent listed verbatim used to be sent: once claude-agent-acp stopped
# listing `[1m]` forms, the dashboard's `opus[1m]` was skipped without a word, and
# every chat without a model pick of its own ran on fable from
# ~/.claude/settings.json. The agent resolves such a preference itself, or
# refuses it; a refusal is said in the chat and the session goes on.
@testitem "unit:session_defaults_apply" tags = [:unit] begin
    using BonitoAgents, JSON
    const BT = BonitoAgents
    const ACP = BT.AgentClientProtocol
    mutable struct DefaultsTransport <: ACP.Transport
        requests::Channel{Any}
        incoming::Channel{String}
    end
    DefaultsTransport() = DefaultsTransport(Channel{Any}(8), Channel{String}(8))
    ACP.send(t::DefaultsTransport, line::AbstractString) = put!(t.requests, JSON.parse(line))
    ACP.recv(t::DefaultsTransport) = take!(t.incoming)
    ACP.transport_eof(t::DefaultsTransport) = !isopen(t.incoming)
    Base.close(t::DefaultsTransport) = close(t.incoming)
    # Claude's model option as claude-agent-acp 0.117 lists it: no `[1m]` forms.
    option(current) = Dict("id" => "model", "name" => "Model", "category" => "model", "type" => "select",
        "currentValue" => current,
        "options" => [Dict("value" => v, "name" => v) for v in ("default", "opus", "fable", "sonnet")])
    reply(t, req, body) = put!(t.incoming, JSON.json(merge(Dict("jsonrpc" => "2.0", "id" => req["id"]), body)))
    function next_request(t)
        @test timedwait(() -> isready(t.requests), 5) === :ok
        return take!(t.requests)
    end

    st = BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    model = BT.ChatModel(st, mktempdir(); project_id = "defaults",
        agent = BT.WorkerAgent(st, "offline", "/project"; provider = BT.AgentProviders.ClaudeCodeAgent()))
    cli = ACP.Client(ACP.Connection(DefaultsTransport(), ACP.DiscardHandler()), "s", "/project")
    t = cli.conn.transport
    try
        model.agent.client = cli
        model.session_meta[] = Any[ACP.parse_config_options(Dict("configOptions" => [option("default")]))...]

        st.default_session_config[] = Dict("ClaudeCode" => Dict("model" => "opus[1m]"))
        applying = @async BT.apply_session_config!(model; wait = true)
        req = next_request(t)
        @test req["method"] == "session/set_config_option"
        @test req["params"]["configId"] == "model"
        @test req["params"]["value"] == "opus[1m]"
        reply(t, req, Dict("result" => Dict("configOptions" => [option("opus")])))
        @test fetch(applying) === true
        @test only(model.session_meta[]).current_value == "opus"
        @test isempty(model.last_error[])

        # A value the agent refuses: the chat says which in its transcript (it
        # used to go to `last_error`, which only the reconnect chip's tooltip
        # shows), and the prompt still goes.
        notes() = [m.text for m in model.msgs_store if m isa BT.NoteMsg]
        st.default_session_config[] = Dict("ClaudeCode" => Dict("model" => "gpt-6-astra"))
        applying = @async BT.apply_session_config!(model; wait = true)
        req = next_request(t)
        @test req["params"]["value"] == "gpt-6-astra"
        reply(t, req, Dict("error" => Dict("code" => -32602, "message" => "Model 'gpt-6-astra' not found")))
        @test fetch(applying) === true
        @test notes() == ["This chat's saved model “gpt-6-astra” was refused by Claude Code (Model 'gpt-6-astra' not found), " *
                          "so it uses “opus”. Pick another in the chat header, or set one for Claude Code under Session defaults."]
        @test isempty(model.last_error[])
        @test only(model.session_meta[]).current_value == "opus"

        # A chat's own pick that the agent does not list (another agent's, kept
        # across a switch: Claude's `bypassPermissions` in a Codex chat ran it in
        # Auto review without a word, 2026-12-21) falls back to this agent's
        # default. The chat says so once and forgets the pick.
        proj = BT.ProjectInfo("defaults", "proj", "offline", mktempdir(), "/project", BT.now(BT.UTC))
        proj.desired_config["model"] = "gpt-6.3-astra"
        lock(() -> (st.projects[] = Dict("defaults" => proj)), st.lock)
        st.default_session_config[] = Dict("ClaudeCode" => Dict("model" => "fable"))
        applying = @async BT.apply_session_config!(model; wait = true)
        req = next_request(t)
        @test req["params"]["value"] == "fable"
        reply(t, req, Dict("result" => Dict("configOptions" => [option("fable")])))
        @test fetch(applying) === true
        @test last(notes()) == "This chat's saved model “gpt-6.3-astra” is not one Claude Code offers, so it uses “fable”. " *
                               "Pick another in the chat header, or set one for Claude Code under Session defaults."
        @test !haskey(proj.desired_config, "model")
        # The note is in the chat's history too, so a reload shows it.
        @test any(m -> m isa BT.NoteMsg && occursin("gpt-6.3-astra", m.text), BT.load_history(model.history))
        # Said once: the next bring-up has nothing to say.
        applying = @async BT.apply_session_config!(model; wait = true)
        @test fetch(applying) === true
        @test length(notes()) == 2
        # A pick it lists comes first.
        proj.desired_config["model"] = "sonnet"
        applying = @async BT.apply_session_config!(model; wait = true)
        req = next_request(t)
        @test req["params"]["value"] == "sonnet"
        reply(t, req, Dict("result" => Dict("configOptions" => [option("sonnet")])))
        @test fetch(applying) === true

        # The built-in effort goes only where the agent lists it: this one has no
        # effort option, and Codex has no "xhigh".
        @test !isready(t.requests)
    finally
        close(cli)
        close(model)
    end
end
