# The rules agents get beyond their chat: the server's, a user's, a folder's,
# kept in the server's database, and the rule files of the packages a project
# develops in dev/, read by its worker. `agents_prompt_appendix` composes them.
@testitem "unit:rules" tags = [:unit] begin
    using Test, Dates
    using BonitoAgents, BonitoWorker
    const BA = BonitoAgents

    @testset "one text per scope, kept in the database" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        @test BA.rule_doc(state.db, "server") == ""
        BA.store_rule_doc!(state.db, "user", "alice", "  never push without asking  \n"; by = "alice")
        BA.store_rule_doc!(state.db, "user", "bob", "bob's rule"; by = "bob")
        @test BA.rule_doc(state.db, "user", "alice") == "never push without asking"
        BA.store_rule_doc!(state.db, "user", "alice", "push only when asked"; by = "alice")
        @test BA.rule_doc(state.db, "user", "alice") == "push only when asked"
        @test BA.rule_doc(state.db, "user", "bob") == "bob's rule"
        @test_throws ArgumentError BA.store_rule_doc!(state.db, "chat", "x", "y"; by = "alice")
        # A restart reads them back.
        again = BA.ServerState(; state_dir = state.state_dir, working_dir = state.working_dir)
        @test BA.rule_doc(again.db, "user", "alice") == "push only when asked"
    end

    @testset "AGENTS.md from before the database becomes the server's rules once" begin
        dir = mktempdir()
        write(joinpath(dir, "AGENTS.md"), "## House rules\nBe pedantic.\n")
        state = BA.ServerState(; state_dir = dir, working_dir = mktempdir())
        @test BA.rule_doc(state.db, "server") == "## House rules\nBe pedantic."
        # Edited in the settings afterwards: a restart does not take the file again.
        BA.store_rule_doc!(state.db, "server", "", "Edited."; by = "admin")
        again = BA.ServerState(; state_dir = dir, working_dir = mktempdir())
        @test BA.rule_doc(again.db, "server") == "Edited."
        @test isfile(joinpath(dir, "AGENTS.md"))              # left for the version before
    end

    @testset "the worker reads dev/<package>/AGENTS.md, else CLAUDE.md" begin
        root = mktempdir()
        @test isempty(BonitoWorker.rule_files(root))           # no dev/
        mkpath(joinpath(root, "dev", "Mantle"))
        write(joinpath(root, "dev", "Mantle", "AGENTS.md"), "Mantle never specializes to its backends.")
        write(joinpath(root, "dev", "Mantle", "CLAUDE.md"), "not this one")
        mkpath(joinpath(root, "dev", "Lava"))
        write(joinpath(root, "dev", "Lava", "CLAUDE.md"), "Lava rule " * "é"^20)
        mkpath(joinpath(root, "dev", "NoRules"))
        write(joinpath(root, "dev", "README.md"), "a file, not a package")
        files = BonitoWorker.rule_files(root)
        @test [(f["package"], f["file"]) for f in files] == [("Lava", "CLAUDE.md"), ("Mantle", "AGENTS.md")]
        @test files[2]["text"] == "Mantle never specializes to its backends."
        @test !files[2]["truncated"]
        # Cut at the limit, never inside a character (é is two bytes).
        cut = only(f for f in BonitoWorker.rule_files(root; max_bytes = 13) if f["package"] == "Lava")
        @test cut["truncated"]
        @test isvalid(cut["text"]) && cut["text"] == "Lava rule é"
    end

    @testset "a chat's agent gets them in order, empty ones left out" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        p = BA.ProjectInfo("p1", "AgentsDev", "w1", mktempdir(), "/w/AgentsDev", now(UTC))
        p.owner = "alice"
        state.projects[][p.id] = p
        plain = BA.agents_prompt_appendix(state, p.id)
        @test plain == BA.agents_prompt_appendix(state)          # nothing written yet
        @test !occursin("# Rules", plain)
        BA.store_rule_doc!(state.db, "server", "", "SERVER RULE"; by = "admin")
        BA.store_rule_doc!(state.db, "user", "alice", "USER RULE"; by = "alice")
        BA.store_rule_doc!(state.db, "user", "bob", "BOB RULE"; by = "bob")
        BA.store_rule_doc!(state.db, "folder", "AgentsDev", "FOLDER RULE"; by = "alice")
        BA.store_rule_doc!(state.db, "folder", "Other", "OTHER FOLDER RULE"; by = "alice")
        packages = [BA.RuleFile("Mantle", "AGENTS.md", "PACKAGE RULE", false),
                    BA.RuleFile("Lava", "CLAUDE.md", "LONG RULE", true)]
        text = BA.agents_prompt_appendix(state, p.id; packages)
        @test startswith(text, BA.BUILTIN_AGENT_RULES)
        order = [findfirst(m, text).start for m in ("SERVER RULE", "# Rules from the user", "USER RULE",
            "# Rules for the AgentsDev folder", "FOLDER RULE", "# Rules of Mantle (dev/Mantle/AGENTS.md)",
            "PACKAGE RULE", "LONG RULE")]
        @test issorted(order)
        @test occursin("[cut here; the whole file is dev/Lava/CLAUDE.md]", text)
        @test !occursin("BOB RULE", text) && !occursin("OTHER FOLDER RULE", text)
        # The MCP briefing a chat is created with carries the same rules.
        @test occursin("FOLDER RULE", BA.mcp_env(state, p.id)["BONITOAGENTS_INSTRUCTIONS"])
        # A worker that is not connected has no package rules to give.
        @test isempty(BA.package_rule_files(state, p))
    end

    @testset "bt_rules: the agent proposes, the user decides" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        p = BA.ProjectInfo("p1", "AgentsDev", "w1", mktempdir(), "/w/AgentsDev", now(UTC))
        p.owner = "alice"
        state.projects[][p.id] = p
        ask(; kw...) = BA.dev_request(state, "rules", Dict{String,Any}(String(k) => v for (k, v) in kw), "p1")
        BA.store_rule_doc!(state.db, "user", "alice", "first rule"; by = "alice")
        r = ask(action = "propose", scope = "user", rule = "  never push without asking ")
        @test r["status"] == "open" && r["rule"] == "never push without asking"
        @test BA.rule_doc(state.db, "user", "alice") == "first rule"      # nothing kept yet
        accepted = BA.decide_rule_proposal!(state.db, r["proposal"], true; by = "alice")
        @test accepted.status == "accepted"
        @test BA.rule_doc(state.db, "user", "alice") == "first rule\nnever push without asking"
        # Decided is decided: a second click changes nothing.
        @test BA.decide_rule_proposal!(state.db, r["proposal"], false; by = "alice").status == "accepted"
        f = ask(action = "propose", scope = "folder", rule = "run the tests before pushing")
        @test BA.decide_rule_proposal!(state.db, f["proposal"], false; by = "alice").status == "dismissed"
        @test BA.rule_doc(state.db, "folder", "AgentsDev") == ""
        @test_throws r"`scope` must be" ask(action = "propose", scope = "server", rule = "x")
        @test_throws r"needs the `rule`" ask(action = "propose", scope = "user", rule = " ")
        @test_throws r"not attached to one" BA.dev_request(state, "rules", Dict{String,Any}("action" => "list"), "")
        listed = ask(action = "list")
        @test listed["user"] == "first rule\nnever push without asking"
        @test listed["folder"]["name"] == "AgentsDev" && isempty(listed["packages"])

        # The call's card: a proposal draws Accept / Dismiss, a list stays JSON.
        m = BA.build_mcp_msg(BA.RulesToolMsg, BA.Message("t1", "other", "bt_rules", "", "completed", "",
                                                         0.0, 0.0, nothing), "btworker", "bt_rules")
        reply(d) = Any[BA.TextContent("```json\n" * BA.JSON.json(d) * "\n```")]
        card = BA.render_tool_content(state, m, reply(f), p.id)
        @test card isa BA.RuleProposalCard && card.id == f["proposal"]
        @test BA.render_tool_content(state, m, reply(listed), p.id) isa BA.CodeView
        @test BA.mcp_msg_type("bt_rules") === BA.RulesToolMsg
    end
end
