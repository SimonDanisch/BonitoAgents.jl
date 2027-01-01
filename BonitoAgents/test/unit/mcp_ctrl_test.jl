@testitem "unit:mcp_ctrl" tags = [:unit] setup = [LinkPair] begin

# The MCP control channel, plus the instructions → system-prompt `_meta` plumbing.
# More relay coverage (a real MCP subprocess, grants, replacement) is in
# mcp_relay_test.jl and e2e/remote_eval_test.jl.
#
#   1. Real round-trip: a BonitoMCP `start_ctrl_dialback!` in THIS process,
#      armed with a worker relay's grant the way production arms it, reaches
#      the server over a real link; `interrupt_project_eval!` sends
#      `interrupt_eval` and gets the `interrupt_result` reply (0 interrupted —
#      no eval in flight, but the whole path server → MCP process → reply →
#      pending_rpcs is exercised). The SAME channel also carries the debug
#      chat's `bt_dev_*` requests in the opposite direction (MCP → server →
#      reply), which is exercised here too.
#      The chat's MCP asks for the chat's instructions over it too.
#   2. `session_meta`: a Claude session gets the instructions as its whole
#      system prompt and loads nothing from `~/.claude`; other agents get none.

using Test
using Bonito
using BonitoAgents
import BonitoMCP, BonitoWorker, WorkerLink
const BT = BonitoAgents

@testset "MCP control channel + instructions" begin

    @testset "session_meta" begin
        claude = BT.AgentProviders.ClaudeCodeAgent()
        m = BT.session_meta(claude, "Always write tests.")["_meta"]
        # Our instructions REPLACE Claude Code's prompt: a plain string, no preset.
        @test m["systemPrompt"] == "Always write tests."
        o = m["claudeCode"]["options"]
        @test o["perTaskStopAffordance"] === true
        # Nothing from `~/.claude` or the project's `.claude`: no settings, no
        # CLAUDE.md, no skills, no MCP servers but ours.
        @test o["settingSources"] == String[]
        @test o["skills"] == String[]
        @test o["strictMcpConfig"] === true
        # The built-ins that need skills go with the skills.
        @test Set(o["disallowedTools"]) == Set(["Skill", "Workflow", "ScheduleWakeup", "ReportFindings"])
        @test o["settings"]["autoMemoryEnabled"] === false
        @test o["settings"]["autoCompactWindow"] == 600_000
        # Without the user's settings Claude Code would delete transcripts after
        # 30 days, and resuming a chat reads its transcript.
        @test o["settings"]["cleanupPeriodDays"] >= 36500
        @test !haskey(BT.session_meta(claude, "")["_meta"], "systemPrompt")
        @test BT.instructions_as_system_prompt(claude)
        @test !BT.reads_project_rule_file(claude)
        codex = BT.AgentProviders.CodexAgent()
        @test BT.session_meta(codex, "Always write tests.") == Dict{String,Any}()
        @test !BT.instructions_as_system_prompt(codex)
        @test BT.reads_project_rule_file(codex)
    end

    @testset "agents_prompt_appendix: built-in rules always ride along" begin
        state = BT.ServerState(; state_dir = mktempdir(),
                                 working_dir = mktempdir())
        # No chat → the appendix IS the built-in rules (never empty, so every
        # Claude session gets the house rules).
        @test BT.agents_prompt_appendix(state, "") == BT.BUILTIN_AGENT_RULES
        @test occursin("bt_julia_eval", BT.BUILTIN_AGENT_RULES)
        # Every background-capable tool is NAMED, so the agent is told what to
        # reach for instead of inventing a shell incantation...
        for tool in ("background=true", "bt_process", "bt_julia_wait", "bt_wait", "subagent")
            @test occursin(tool, BT.BUILTIN_AGENT_RULES)
        end
        @test occursin("nohup", BT.BUILTIN_AGENT_RULES)
        # ... and the manual names every shell form that produces an UNTRACKED
        # orphan. Backgrounding this way yields no completion signal, no
        # task-bar pill and no notification, so the agent falls back to polling,
        # the zombie-watcher failure the rest of the rule is about.
        for shell in ("run_in_background", "nohup", "disown", "setsid", "screen -dm", "tmux new -d")
            @test occursin(shell, BonitoMCP.help_text("background"))
        end
        # The composed appendix is what a Claude session gets as its prompt.
        appendix = BT.agents_prompt_appendix(state, "")
        m = BT.session_meta(BT.AgentProviders.ClaudeCodeAgent(), appendix)
        @test m["_meta"]["systemPrompt"] == appendix
    end

    @testset "control channel + interrupt round-trip" begin
        state = BT.ServerState(; state_dir = mktempdir(),
                                 working_dir = mktempdir())
        state.projects[]["ctrl-proj"] = BT.ProjectInfo("ctrl-proj", "ctrl", "ctrl-worker",
                                                       mktempdir(), mktempdir(), BT.now(BT.UTC))
        # A live server for the requests that report on it.
        srv = Bonito.Server(Bonito.App(() -> Bonito.DOM.div("x")), "127.0.0.1", 0)
        state.srv = srv
        server_link, worker_link = link_pair(; on_open = ch -> BT.accept_worker_channel(state, "ctrl-worker", ch))
        state.worker_links["ctrl-worker"] = server_link
        relay = BonitoWorker.start_mcp_relay(worker_link)
        try
            # The REAL BonitoMCP control loop, armed with a grant the way the
            # worker arms a chat's MCP process.
            # The control channel is once-per-process; reset for test isolation.
            # `reset_ctrl_dialback!` stops any prior loop, waits it out, and
            # clears grant/task/ws/stop so this arm starts fresh.
            BonitoMCP.reset_ctrl_dialback!()
            BonitoMCP.take_relay_grant!(BonitoWorker.mcp_relay_env(relay, "ctrl-proj"))
            BonitoMCP.start_ctrl_dialback!()
            @test timedwait(5.0) do
                BT.mcp_ctrl_for(state, "ctrl-proj") !== nothing
            end === :ok

            # Full round-trip: request → MCP process → interrupt_result reply.
            n = BT.interrupt_project_eval!(state, "ctrl-proj")
            @test n == 0                       # nothing in flight, but it answered

            # Scoped form goes through the same path.
            n2 = BT.interrupt_project_eval!(state, "ctrl-proj";
                                            env_path = "/tmp/nonexistent-env")
            @test n2 == 0

            # Unknown project fails fast with a clear error.
            @test_throws ErrorException BT.interrupt_project_eval!(state, "nope")

            # ── the OTHER direction: the debug chat's dev tools ──────────────
            # Same channel, MCP → server. This is the only place the request
            # framing on both sides is exercised against a real wire; every
            # other dev-API test calls `dev_request` directly and would pass
            # even if the two halves disagreed about the frame shape.
            @testset "dev_request round-trip (MCP → server → reply)" begin
                BT.set_dev_mode!(state, "ctrl-proj", true)
                BT.install_log_ring!()
                @info "unit:mcp_ctrl dev probe"

                overview = BonitoMCP.call_server("inspect"; section = "overview")
                @test overview isa AbstractDict
                @test overview["pid"] == getpid()
                @test haskey(overview["counts"], "projects")

                logs = BonitoMCP.call_server("logs"; limit = 50,
                                             contains = "unit:mcp_ctrl dev probe")
                @test logs["matched"] >= 1

                mem = BonitoMCP.call_server("memory"; gc = false)
                @test mem["live_bytes_after"] > 0

                # An op the server rejects comes back as an ERROR the tool can
                # report — not a hang until the timeout, which is what a dropped
                # reply would look like.
                @test_throws Exception BonitoMCP.call_server("no-such-op")
                @test_throws Exception BonitoMCP.call_server("inspect"; section = "bogus")

                # And through the registered TOOL, exactly as the agent calls it
                # — including the gate that decides whether it exists at all:
                # what the server said at the handshake (`chat_session`).
                BonitoMCP.SERVER.control.session = Dict{String,Any}("dev_tools" => true)
                try
                    tool = only(filter(t -> t.name == "bt_dev_inspect",
                                       BonitoMCP.available_tools()))
                    res = tool.handler(Dict{String,Any}("section" => "overview"))
                    @test res["isError"] == false
                    @test occursin("\"pid\"", res["content"][1]["text"])
                    # A bad section is a tool error with a usable message.
                    bad = tool.handler(Dict{String,Any}("section" => "bogus"))
                    @test bad["isError"] == true
                    @test occursin("bogus", bad["content"][1]["text"])
                    # Keep this MCP and its original env/tool object alive:
                    # revocation is enforced on the server, without a restart.
                    BT.set_dev_mode!(state, "ctrl-proj", false)
                    revoked = tool.handler(Dict{String,Any}("section" => "overview"))
                    @test revoked["isError"]
                    @test occursin("Dev mode is off", revoked["content"][1]["text"])
                    BT.set_dev_mode!(state, "ctrl-proj", true)
                finally
                    BonitoMCP.SERVER.control.session = nothing
                end
                @test !any(t -> t.name == "bt_dev_inspect", BonitoMCP.available_tools())
            end
            # ── the chat's instructions: asked over the channel ──────────────
            # Never through the environment: with the rule files of a big dev/
            # folder they passed Linux's 128 KiB for one variable, and the
            # chat's MCP server did not start at all (E2BIG, 2026-12-21).
            @testset "the chat's session (MCP → server → reply)" begin
                # Asked over the channel, never read from the environment: past
                # 128 KiB one variable kept the MCP from starting at all.
                text = "Rules of a big dev/ folder.\n" * "x"^200_000
                handshake(id) = (out = IOBuffer();
                                 BonitoMCP.dispatch!(out, Dict("id" => id, "method" => "initialize"));
                                 BT.JSON.parse(String(take!(out)))["result"])
                ask_again() = (BonitoMCP.SERVER.control.session = nothing)
                listed() = (out = IOBuffer();
                            BonitoMCP.dispatch!(out, Dict{String,Any}("jsonrpc" => "2.0", "id" => 9,
                                "method" => "tools/list", "params" => Dict{String,Any}()));
                            [t["name"] for t in BT.JSON.parse(String(take!(out)))["result"]["tools"]])
                chat = state.projects[]["ctrl-proj"]
                was = chat.dev_mode
                for (provider, briefed) in (("Codex", true), ("ClaudeCode", false))
                    agent = BT.WorkerAgent(state, "ctrl-worker", "/p"; project_id = "ctrl-proj",
                                           provider = BT.find_provider(provider))
                    agent.instructions = text
                    state.chat_models["ctrl-proj"] = BT.ChatModel(state, mktempdir();
                                                                  project_id = "ctrl-proj", agent)
                    chat.dev_mode = false
                    try
                        ask_again()
                        result = handshake(1)
                        # Claude has them as its system prompt: not a second time.
                        @test get(result, "instructions", nothing) == (briefed ? text : nothing)
                        @test BonitoMCP.help_text("chat") == text
                        # Dev mode as the server says, at the handshake.
                        @test !("bt_dev_inspect" in listed())
                        chat.dev_mode = true
                        ask_again(); handshake(2)
                        @test "bt_dev_inspect" in listed()
                    finally
                        delete!(state.chat_models, "ctrl-proj")
                    end
                end
                chat.dev_mode = was
                # Nothing to ask: the handshake still succeeds, and says why.
                ask_again()
                @test_throws r"has no session on the server" BonitoMCP.workflow_instructions()
                said = handshake(3)["instructions"]
                @test startswith(said, BonitoMCP.AGENT_CORE)
                @test occursin("has no session on the server", said)
                @test !("bt_dev_inspect" in listed())
                ask_again()
            end
            @testset "a job belongs to the session its channel came from" begin
                ch = only(BT.mcp_channels_for(state, "ctrl-proj"))
                @test ch.epoch == BT.managed_process_epoch(state, "ctrl-proj")
                # Whatever epoch the request names, the channel's is the one checked:
                # once the session ended, its MCP starts nothing.
                w = BT.WorkerInfo("ctrl-worker", "ctrl-worker", nothing, "ctrl-worker", "/home/u",
                                  "julia", String[], "/p", :online, BT.now(BT.UTC))
                w.capabilities = ["managed_process"]
                state.workers[]["ctrl-worker"] = w
                try
                    BT.close_managed_processes!(state, "ctrl-proj")
                    @test ch.epoch != BT.managed_process_epoch(state, "ctrl-proj")
                    @test_throws r"agent session ended" BonitoMCP.call_server("managed_process";
                        action = "start", id = "late", argv = ["true"],
                        epoch = BT.managed_process_epoch(state, "ctrl-proj"))
                finally
                    delete!(state.workers[], "ctrl-worker")
                end
            end
            # ── the apps' tools: listed next to ours, calls forwarded ────────
            # What an agent's MCP client sends, through the dispatcher, over the
            # real channel: the server knows the caller from the channel
            # (`ctrl-proj`, an ordinary chat), so it lists the tools every chat
            # gets and not the To-do app chat's own.
            @testset "app tools over the wire (tools/list, tools/call)" begin
                # An app's tools are for its users' chats: this one is the
                # admin's, as every chat made through the UI has an owner.
                state.projects[]["ctrl-proj"].owner = BT.default_owner(state.auth)
                out = IOBuffer()
                rpc(method, params) = begin
                    BonitoMCP.dispatch!(out, Dict{String,Any}("jsonrpc" => "2.0", "id" => 7,
                                                              "method" => method, "params" => params))
                    BT.JSON.parse(String(take!(out)))
                end
                names = [t["name"] for t in rpc("tools/list", Dict{String,Any}())["result"]["tools"]]
                @test "bt_julia_eval" in names
                @test all(in(names), ("todo_list", "todo_add", "todo_update", "todo_done"))
                @test !("todo_start_chat" in names)

                call(tool, args) = rpc("tools/call", Dict{String,Any}("name" => tool, "arguments" => args,
                                       "_meta" => Dict("claudecode/toolUseId" => "toolu_1")))
                r = call("todo_add", Dict("text" => "From the wire"))["result"]
                @test r["isError"] == false
                @test startswith(r["content"][1]["text"], "Added to-do #3 below ")
                t = last(state.apps["todo"].list[].todos)
                @test (t.text, t.added_by) == ("From the wire", "ctrl-proj")

                bad = call("todo_done", Dict("todo_id" => 99))["result"]
                @test bad["isError"] == true
                @test bad["content"][1]["text"] == "error: there is no to-do #99"
                # Not this chat's tool, and not anyone's: the same unknown tool.
                for name in ("todo_start_chat", "no_such_tool")
                    e = call(name, Dict{String,Any}())
                    @test e["error"]["code"] == -32602
                    @test e["error"]["message"] == "Unknown tool: $name"
                end
            end
        finally
            # Stop the loop first, so it doesn't reconnect into the closing relay.
            BonitoMCP.reset_ctrl_dialback!()
            close(relay)
            foreach(l -> WorkerLink.kill!(l, "done"), (server_link, worker_link))
            close(srv)
        end
    end
end

end
