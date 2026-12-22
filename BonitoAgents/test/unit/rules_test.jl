# The rules agents get beyond their chat: a user's and a folder's, kept in the
# server's database, and the rule files of the packages a project develops in
# dev/, read by its worker. `agents_prompt_appendix` composes them.
@testitem "unit:rules" tags = [:unit] begin
    using Test, Dates
    using BonitoAgents, BonitoWorker
    const BA = BonitoAgents

    @testset "one text per scope, kept in the database" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        @test BA.rule_doc(state.db, "user", "alice") == ""
        BA.store_rule_doc!(state.db, "user", "alice", "  never push without asking  \n"; by = "alice")
        BA.store_rule_doc!(state.db, "user", "bob", "bob's rule"; by = "bob")
        @test BA.rule_doc(state.db, "user", "alice") == "never push without asking"
        BA.store_rule_doc!(state.db, "user", "alice", "push only when asked"; by = "alice")
        @test BA.rule_doc(state.db, "user", "alice") == "push only when asked"
        @test BA.rule_doc(state.db, "user", "bob") == "bob's rule"
        @test_throws ArgumentError BA.store_rule_doc!(state.db, "chat", "x", "y"; by = "alice")
        # There are no rules for every chat on the server: each person has theirs.
        @test_throws ArgumentError BA.store_rule_doc!(state.db, "server", "", "y"; by = "admin")
        # A restart reads them back.
        again = BA.ServerState(; state_dir = state.state_dir, working_dir = state.working_dir)
        @test BA.rule_doc(again.db, "user", "alice") == "push only when asked"
    end

    @testset "the server's rules join every user's, once" begin
        # A server from before: rules for every chat in the database, and the
        # AGENTS.md they were taken from beside it.
        dir = mktempdir()
        db = BA.ServerDB(joinpath(dir, "bonitoagents.sqlite"))
        BA.exec!(db.db, """INSERT INTO rule_docs (scope, target, text, updated, updated_by)
                           VALUES ('server', '', 'SERVER RULE', '', 'admin')""")
        BA.store_rule_doc!(db, "user", "alice", "ALICE RULE"; by = "alice")
        close(db)
        write(joinpath(dir, "AGENTS.md"), "OLD FILE RULE")
        state = BA.ServerState(; state_dir = dir, working_dir = mktempdir())
        admin = BA.default_owner(state.auth)
        @test BA.rule_doc(state.db, "user", "alice") == "SERVER RULE\n\nALICE RULE"
        @test BA.rule_doc(state.db, "user", admin) == "SERVER RULE"
        @test !isfile(joinpath(dir, "AGENTS.md")) && isfile(joinpath(dir, "AGENTS.md.moved"))
        close(state.db)
        # Once: a restart moves nothing again.
        again = BA.ServerState(; state_dir = dir, working_dir = mktempdir())
        @test BA.rule_doc(again.db, "user", "alice") == "SERVER RULE\n\nALICE RULE"
        @test BA.rule_doc(again.db, "user", admin) == "SERVER RULE"
        close(again.db)

        # From before the database: only the file.
        dir = mktempdir()
        write(joinpath(dir, "AGENTS.md"), "## House rules\nBe pedantic.\n")
        state = BA.ServerState(; state_dir = dir, working_dir = mktempdir())
        @test BA.rule_doc(state.db, "user", BA.default_owner(state.auth)) == "## House rules\nBe pedantic."
        @test isfile(joinpath(dir, "AGENTS.md.moved"))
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
        # The project's own file, the same way, and nothing without one.
        @test BonitoWorker.folder_rule_file(joinpath(root, "dev", "NoRules")) === nothing
        write(joinpath(root, "CLAUDE.md"), "Run the e2e tests against a real server.")
        own = BonitoWorker.folder_rule_file(root)
        @test own["file"] == "CLAUDE.md" && own["text"] == "Run the e2e tests against a real server."
        # Claude Code's global instructions: ~/.claude/CLAUDE.md, or in CLAUDE_CONFIG_DIR.
        config = mktempdir()
        withenv("CLAUDE_CONFIG_DIR" => config) do
            @test BonitoWorker.home_rule_file() === nothing
            write(joinpath(config, "CLAUDE.md"), "Never add Co-Authored-By lines.")
            @test BonitoWorker.home_rule_file()["text"] == "Never add Co-Authored-By lines."
        end
    end

    @testset "a chat's agent gets them in order, empty ones left out" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        p = BA.ProjectInfo("p1", "AgentsDev", "w1", mktempdir(), "/w/AgentsDev", now(UTC))
        p.owner = "alice"
        # Named, not the default: test servers make the mock agent the default.
        claude = BA.AgentProviders.provider_name(BA.AgentProviders.ClaudeCodeAgent())
        p.provider = claude
        state.projects[][p.id] = p
        plain = BA.agents_prompt_appendix(state, p.id)
        # Nothing written yet: the built-in rules and where the chat works.
        @test plain == BA.BUILTIN_AGENT_RULES * "\n\n" * BA.where_section(state, p)
        @test occursin("Project folder: `/w/AgentsDev` on the worker w1.", plain)
        @test !occursin("# Rules", plain)
        BA.store_rule_doc!(state.db, "user", "alice", "USER RULE"; by = "alice")
        BA.store_rule_doc!(state.db, "user", "bob", "BOB RULE"; by = "bob")
        BA.store_rule_doc!(state.db, "folder", "AgentsDev", "FOLDER RULE"; by = "alice")
        BA.store_rule_doc!(state.db, "folder", "Other", "OTHER FOLDER RULE"; by = "alice")
        files = BA.WorkerRules([BA.RuleFile("Mantle", "AGENTS.md", "PACKAGE RULE", false),
                                BA.RuleFile("Lava", "CLAUDE.md", "LONG RULE", true)],
                               BA.RuleFile("", "CLAUDE.md", "PROJECT FILE RULE", false),
                               BA.RuleFile("", "CLAUDE.md", "HOME RULE", false))
        text = BA.agents_prompt_appendix(state, p.id; files)
        @test startswith(text, BA.BUILTIN_AGENT_RULES)
        order = [findfirst(m, text).start for m in ("# Rules from the user", "USER RULE",
            "# Rules for the AgentsDev folder", "FOLDER RULE", "# Rules of this project (CLAUDE.md)",
            "PROJECT FILE RULE", "# Rules of Mantle (dev/Mantle/AGENTS.md)", "PACKAGE RULE", "LONG RULE")]
        @test issorted(order)
        @test occursin("[cut here; the whole file is dev/Lava/CLAUDE.md]", text)
        @test !occursin("BOB RULE", text) && !occursin("OTHER FOLDER RULE", text)
        # The home file is never part of the instructions: it becomes the user's
        # rules once (`import_home_rules!`).
        @test !occursin("HOME RULE", text)
        # Codex reads the project's own file itself: not a second time here.
        p.provider = BA.AgentProviders.provider_name(BA.AgentProviders.CodexAgent())
        @test !occursin("PROJECT FILE RULE", BA.agents_prompt_appendix(state, p.id; files))
        @test occursin("PACKAGE RULE", BA.agents_prompt_appendix(state, p.id; files))
        p.provider = claude
        # A worker that is not connected has no rule files to give.
        none = BA.worker_rules(state, p)
        @test isempty(none.packages) && none.folder === nothing && none.home === nothing
    end

    @testset "Claude Code's global CLAUDE.md becomes the user's rules, once" begin
        state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
        p = BA.ProjectInfo("p1", "AgentsDev", "w1", mktempdir(), "/w/AgentsDev", now(UTC))
        p.owner = "alice"
        state.projects[][p.id] = p
        home(text) = BA.WorkerRules(BA.RuleFile[], nothing, BA.RuleFile("", "CLAUDE.md", text, false))
        BA.import_home_rules!(state, p, BA.WorkerRules())
        @test !BA.has_rule_doc(state.db, "user", "alice")
        BA.import_home_rules!(state, p, home("Always use the root environment."))
        @test BA.rule_doc(state.db, "user", "alice") == "Always use the root environment."
        # Rules a user has, even ones they emptied, are theirs: never replaced.
        BA.import_home_rules!(state, p, home("Another machine's file."))
        @test BA.rule_doc(state.db, "user", "alice") == "Always use the root environment."
        BA.store_rule_doc!(state.db, "user", "alice", ""; by = "alice")
        BA.import_home_rules!(state, p, home("Another machine's file."))
        @test BA.rule_doc(state.db, "user", "alice") == ""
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
