@testitem "unit:agent_workflow" tags = [:unit] begin
    using BonitoAgents, BonitoMCP, JSON
    const BT = BonitoAgents
    const MCP = BonitoMCP

    state = BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    p = BT.ProjectInfo("workflow", "project", "worker", "/server/project", "/worker/project", BT.now(BT.UTC))
    state.projects[][p.id] = p
    BT.store_rule_doc!(state.db, "user", BT.chat_owner(state, p), "Keep render outputs in ./renders."; by = "test")
    briefing = BT.agents_prompt_appendix(state, p.id)
    @test startswith(briefing, MCP.AGENT_CORE)
    @test occursin("Keep render outputs in ./renders.", briefing)
    @test occursin("Project folder: `/worker/project`", briefing)
    @test occursin("bt_julia_wait", briefing)
    @test occursin("bt_help", briefing)

    # Outside BonitoAgents (no relay grant, so no server to ask) the handshake
    # and `bt_help(topic="chat")` carry the core. A chat's MCP asks the server
    # (mcp_ctrl_test.jl).
    @test MCP.relay_grant() === nothing
    out = IOBuffer()
    MCP.dispatch!(out, Dict("id" => 1, "method" => "initialize"))
    reply = JSON.parse(String(take!(out)))
    @test reply["result"]["instructions"] == MCP.AGENT_CORE
    MCP.dispatch!(out, Dict("id" => 2, "method" => "tools/call",
        "params" => Dict("name" => "bt_help", "arguments" => Dict("topic" => "chat"))))
    reply = JSON.parse(String(take!(out)))
    @test reply["result"]["content"][1]["text"] == MCP.AGENT_CORE
    @test any(t -> t.name == "bt_help", MCP.available_tools())

    # What only some turns need is the manual, behind `bt_help(topic)`.
    workflow = MCP.help_text("workflow")
    for detail in ("[source](./src/app.jl)", "BonitoProgress.progress", "bt_sync_folder",
                   "direction=\"pull\"", "bt_sudo", "bt_chat")
        @test occursin(detail, workflow)
    end
    @test occursin("nohup", MCP.help_text("background"))
    @test occursin("Revise", MCP.help_text("julia"))
    index = MCP.help_text("")
    @test startswith(index, MCP.AGENT_CORE)
    @test occursin("bt_julia_eval", index)
    @test startswith(MCP.help_text("no such topic"), "There is no topic \"no such topic\".")

    # The tool list: every tool says in a few lines what it does, its manual is
    # one `bt_help` away, and the everyday tools are loaded up front.
    specs = Dict(s["name"] => s for s in (MCP.tool_spec(t) for t in MCP.TOOLS))
    for t in MCP.TOOLS
        @test length(t.summary) <= 400
        isempty(t.details) || @test occursin("bt_help(topic=\"$(t.name)\")", specs[t.name]["description"])
    end
    # Every manual, with the dev tools switched on; a tool switched off has none,
    # as absent from the manual as from the tool list.
    MCP.SERVER.control.session = Dict{String,Any}("dev_tools" => true)
    try
        for t in MCP.available_tools()
            isempty(t.details) || @test MCP.help_text(t.name) == "# $(t.name)\n" * t.details
        end
        @test startswith(MCP.help_text("bt_dev_logs"), "# bt_dev_logs\n")
    finally
        MCP.SERVER.control.session = nothing
    end
    @test startswith(MCP.help_text("bt_dev_logs"), "There is no topic")
    # 48k characters of descriptions before (2026-12-14).
    @test sum(s -> length(s["description"]), values(specs)) < 6_000
    always = Set(n for (n, s) in specs if get(get(s, "_meta", Dict()), "anthropic/alwaysLoad", false) === true)
    @test always == Set(["bt_help", "bt_julia_eval", "bt_julia_wait", "bt_show", "bt_wait", "bt_process"])
    @test haskey(MCP.TOOL_SUMMARIES, "bt_dev_logs")
    @test_throws ErrorException MCP.register!("bt_unlisted", "", Dict{String,Any}(), identity)

    # A later session receives edited instructions, rather than a stale copy.
    BT.store_rule_doc!(state.db, "user", BT.chat_owner(state, p), "Keep render outputs in ./new-renders."; by = "test")
    @test occursin("./new-renders", BT.agents_prompt_appendix(state, p.id))
end
