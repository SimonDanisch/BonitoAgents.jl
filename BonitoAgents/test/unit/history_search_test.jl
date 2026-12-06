# bt_history on the server: what one chat may read of the history, and the
# search, read and chats actions. Driven through `dev_request`, the entry point
# a chat's MCP reaches over its control channel, with the caller as the channel
# sets it.
@testitem "unit:history_search" tags = [:unit] begin
    using Test, Dates
    using BonitoAgents
    const BA = BonitoAgents

    state = BA.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    function chat!(id, title, owner; messages = String[], private = false)
        p = BA.ProjectInfo(id, id, "w1", mktempdir(), "/w/$id", now(UTC))
        p.owner = owner
        p.title[] = title
        p.history_private = private
        state.projects[][id] = p
        s = BA.load_session(BA.ChatHistory(state.db, id), p.server_path)
        foreach(t -> BA.append_block(s, BA.UserMsg(t)), messages)
        return p
    end
    a = chat!("a", "Windows sudo", "alice"; messages = ["make bt-sudo work on windows", "and the jail for lumi"])
    b = chat!("b", "Lumi agent jail", "alice"; messages = ["improve the jail for the lumi game agent"])
    c = chat!("c", "Bob's jail", "bob"; messages = ["bob's jail notes"])
    d = chat!("d", "Private jail", "alice"; messages = ["a private jail idea"], private = true)
    chat!("e", "Never used", "alice")
    ask(caller; kw...) = BA.dev_request(state, "history", Dict{String,Any}(String(k) => v for (k, v) in kw), caller)
    chats_of(r) = sort(unique(h["chat"] for h in r["hits"]))

    @testset "a chat reads only itself until its switch is on" begin
        r = ask("a"; action = "search", query = "jail")
        @test chats_of(r) == ["a"]
        @test occursin("Search other chats", r["note"])
        @test [c["chat"] for c in ask("a"; action = "chats")["chats"]] == ["a"]
        @test_throws r"not one this chat may read" ask("a"; action = "read", chat = "b")

        BA.set_history_switch!(state, "a", :history_search, true)
        r = ask("a"; action = "search", query = "jail")
        @test chats_of(r) == ["a", "b"]                  # not bob's, not the private one
        @test !haskey(r, "note")
        @test r["chats_searched"] == 3                   # a, b, e; d is private, c is bob's
        @test chats_of(ask("a"; action = "search", query = "jail", chat = "this")) == ["a"]
        @test chats_of(ask("a"; action = "search", query = "jail", chat = "b")) == ["b"]
        @test_throws r"not one this chat may read" ask("a"; action = "search", query = "jail", chat = "c")
        @test_throws r"not one this chat may read" ask("a"; action = "search", query = "jail", chat = "d")
        # The switch is the reader's: b may still read only itself.
        @test chats_of(ask("b"; action = "search", query = "jail")) == ["b"]
        # Private hides a chat, it does not stop it from reading.
        BA.set_history_switch!(state, "d", :history_search, true)
        @test chats_of(ask("d"; action = "search", query = "jail")) == ["a", "b", "d"]
    end

    @testset "who asks is the channel's caller" begin
        @test_throws r"not attached to one" ask(""; action = "search", query = "jail")
        @test_throws r"not attached to one" ask("nope"; action = "search", query = "jail")
        @test_throws r"unknown bt_history action" ask("a"; action = "drop")
    end

    @testset "search: ranking, snippets, filters, plain-word fallback" begin
        r = ask("a"; action = "search", query = "lumi jail")
        hit = first(r["hits"])
        @test hit["chat_title"] in ("Lumi agent jail", "Windows sudo")
        @test occursin("«", hit["snippet"])
        @test hit["kind"] == "user"
        @test hit["message"] isa Integer
        # `bt-sudo` is not FTS5 syntax; its words are searched instead, and said so.
        r = ask("a"; action = "search", query = "bt-sudo")
        @test only(r["hits"])["chat"] == "a"
        @test occursin("plain words", r["searched_as"])
        @test isempty(ask("a"; action = "search", query = "jail", kind = "agent")["hits"])
        @test isempty(ask("a"; action = "search", query = "jail", since = "2999-01-01")["hits"])
        @test !isempty(ask("a"; action = "search", query = "jail", until = "2999-01-01T00:00")["hits"])
        @test_throws r"must be a date" ask("a"; action = "search", query = "jail", since = "yesterday")
        @test_throws r"needs a `query`" ask("a"; action = "search", query = "  ")
        @test length(ask("a"; action = "search", query = "jail", limit = 1)["hits"]) == 1
    end

    @testset "read: around a hit, the newest, tool bodies" begin
        s = BA.load_session(BA.ChatHistory(state.db, "b"), b.server_path)
        BA.append_block(s, BA.AgentMsg("x", "The jail lives in Jail/src/Jail.jl."))
        tool = BA.GenericToolMsg(BA.Message("tool-1", "execute", "Bash", "git status", "completed",
                                            "clean", 0.0, 0.0, nothing))
        BA.append_block(s, tool)
        BA.store_tool!(BA.ChatHistory(state.db, "b"), "tool-1", Dict{String,Any}(
            "content" => Any[Dict("type" => "content", "content" => Dict("type" => "text", "text" => "nothing to commit"))],
            "rawInput" => Dict("command" => "git status")))
        hit = only(ask("a"; action = "search", query = "\"game agent\"")["hits"])
        r = ask("a"; action = "read", chat = "b", message = hit["message"], before = 0, after = 1)
        @test r["chat_title"] == "Lumi agent jail"
        @test [m["kind"] for m in r["messages"]] == ["user", "agent"]
        @test r["messages"][2]["text"] == "The jail lives in Jail/src/Jail.jl."
        newest = ask("a"; action = "read", chat = "b", limit = 1)["messages"]
        @test only(newest)["tool"] == "Bash"
        @test only(newest)["title"] == "git status"
        @test !haskey(only(newest), "output")
        full = only(ask("a"; action = "read", chat = "b", limit = 1, full_tools = true)["messages"])
        @test full["output"] == "nothing to commit"
        @test full["input"]["command"] == "git status"
        own = ask("a"; action = "read")
        @test own["this_chat"] && length(own["messages"]) == 2
        @test_throws r"is not in chat" ask("a"; action = "read", chat = "a", message = hit["message"])
    end

    @testset "chats: the readable ones with messages, most recently active first" begin
        chats = ask("a"; action = "chats")["chats"]
        @test [c["chat"] for c in chats] == ["b", "a"]   # b got the newest message; e has none
        @test chats[1]["messages"] == 3
        @test chats[1]["title"] == "Lumi agent jail"
        @test chats[2]["this_chat"]
    end

    @testset "query: free SQL, only over the readable chats" begin
        q(sql; kw...) = ask("a"; action = "query", sql, kw...)
        r = q("SELECT chat, count(*) AS n FROM messages GROUP BY chat ORDER BY chat")
        @test r["columns"] == ["chat", "n"]
        @test [row[1] for row in r["rows"]] == ["a", "b"]           # no bob's, no private chat
        @test [row[1] for row in q("SELECT id FROM chats ORDER BY id")["rows"]] == ["a", "b", "e"]
        @test isempty(q("SELECT * FROM messages WHERE chat = 'c'")["rows"])
        @test [row[1] for row in q("SELECT DISTINCT chat FROM messages"; chat = "this")["rows"]] == ["a"]
        @test !isempty(q("SELECT ts, kind FROM temp.messages WHERE ts >= '2000-01-01' LIMIT 1")["rows"])
        cut = q("SELECT id FROM messages"; limit = 1)
        @test length(cut["rows"]) == 1 && occursin("only the first 1 rows", cut["note"])
        # Every way past the views, and every way to change something, is refused.
        for sql in ("SELECT * FROM main.messages",
                    "SELECT text FROM messages_fts WHERE messages_fts MATCH 'jail'",
                    "SELECT name FROM sqlite_master",
                    "SELECT * FROM messages_backup",
                    "SELECT * FROM rule_docs",
                    "SELECT id FROM messages UNION SELECT id FROM main.messages",
                    "WITH x AS (SELECT * FROM main.chats) SELECT * FROM x",
                    "SELECT (SELECT count(*) FROM main.messages)",
                    "ATTACH DATABASE '$(tempname())' AS other",
                    "PRAGMA table_info(messages)",
                    "CREATE TEMP VIEW leak AS SELECT * FROM main.messages",
                    "INSERT INTO messages (chat) VALUES ('a')",
                    "DELETE FROM messages",
                    "DROP VIEW messages",
                    "SELECT load_extension('x')",
                    # A CTE is named like a view in what SQLite tells the authorizer.
                    "WITH messages AS (SELECT * FROM main.messages) SELECT * FROM messages",
                    "SELECT * FROM pragma_database_list",
                    "WITH x AS (SELECT * FROM pragma_database_list) SELECT * FROM x",
                    "SELECT sql FROM sqlite_temp_master",
                    "SELECT * FROM temp.sqlite_master")
            @test_throws r"SQLite refused the query" q(sql)
        end
        # The attached history's name, learnt in one call, is no name in the next.
        plan = join((string(r[end]) for r in q("EXPLAIN QUERY PLAN SELECT * FROM messages")["rows"]), " ")
        alias = match(r"(h[0-9a-f]{32})\.messages", plan).captures[1]
        @test_throws r"SQLite refused the query" q("WITH x AS (SELECT * FROM $alias.messages) SELECT * FROM x")
        @test_throws r"SQLite refused the query" q("SELECT * FROM $alias.messages")
        @test q("SELECT sum(value) AS s FROM json_each('[1, 2, 3]')")["rows"] == [Any[6]]
        @test_throws r"needs the `sql`" q("  ")
        # A query that never ends is ended.
        @test_throws r"interrupted" BA.query_history(state.db, ["a"],
            "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r";
            seconds = 0.5)
    end

    @testset "the system prompt names the chats it may search" begin
        briefing = BA.history_briefing(state, a)
        @test occursin("Lumi agent jail (chat b", briefing)
        @test !occursin("Windows sudo", briefing)        # not itself
        @test !occursin("Bob", briefing) && !occursin("Private", briefing)
        @test BA.history_briefing(state, b) == ""          # its switch is off
        @test occursin("Lumi agent jail", BA.agents_prompt_appendix(state, "a"))
    end

    @testset "the switches survive a restart" begin
        again = BA.ServerState(; state_dir = state.state_dir, working_dir = state.working_dir)
        @test again.projects[]["a"].history_search
        @test again.projects[]["d"].history_private
        @test !again.projects[]["b"].history_search
        @test_throws ArgumentError BA.set_history_switch!(state, "a", :dev_mode, true)
    end
end
