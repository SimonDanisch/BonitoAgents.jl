# The To-do app without a browser: its list (and that the list survives a
# restart with its numbers), and its tools as a chat's MCP reaches them, through
# `dev_request`, the entry point of the control channel. Who sees which tool,
# and which part of the list a chat can change, are correctness properties: a
# chat writes below its own entry only, and `todo_start_chat` creates chats, so
# only the app's own chat gets it. The tree itself is `unit:todo_list`.
@testitem "unit:todo_app" tags = [:unit] begin
    using BonitoAgents
    using Dates
    const BT = BonitoAgents
    const Todo = BT.BonitoTodo

    root = BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    root.workers[]["wid-a"] = BT.WorkerInfo("wid-a", "Desktop", nothing,
                                            "Desktop-host", "/home/u", "julia", String[],
                                            "/home/u/projects", :online, now())
    chat = BT.add_project!(root, BT.ProjectInfo("c1", "Foo", "wid-a", joinpath(root.working_dir, "Foo"),
                                                "/home/u/projects/Foo", now(UTC)))
    chat.title[] = "Fix the parser"
    other = BT.add_project!(root, BT.ProjectInfo("c2", "Foo", "wid-a", joinpath(root.working_dir, "Foo2"),
                                                 "/home/u/projects/Foo", now(UTC)))
    bar = BT.add_project!(root, BT.ProjectInfo("c3", "Bar", "wid-a", joinpath(root.working_dir, "Bar"),
                                               "/home/u/projects/Bar", now(UTC)))
    appchat = BT.ProjectInfo("t1", "todo", "wid-a", joinpath(root.working_dir, "todo"),
                             "/home/u/projects/bonitoagents-apps/todo", now(UTC))
    appchat.app = "todo"
    BT.add_project!(root, appchat)

    app = root.apps["todo"]
    @test app isa Todo.TodoApp
    @test BT.app_chat(root, app) === appchat
    @test BT.app_of(root, appchat) === app
    @test BT.app_of(root, chat) === nothing

    tools(caller) = [t["name"] for t in BT.dev_request(root, "app_tools", Dict{String,Any}(), caller)]
    call(caller, tool; args...) =
        BT.dev_request(root, "app_call", Dict{String,Any}("tool" => tool,
            "args" => Dict{String,Any}(String(k) => v for (k, v) in args)), caller)
    text(r) = r["result"]["content"][1]["text"]

    items() = [t for t in app.list[].todos if !Todo.isentry(t)]
    todo(id) = app.list[][id]

    @testset "who sees which tool" begin
        everyone = ["todo_list", "todo_add", "todo_update", "todo_done"]
        @test tools("c1") == everyone
        # A channel that names no chat, or a chat of someone with no account
        # (an app's state is the admins'): nothing.
        @test isempty(tools(""))
        stranger = BT.add_project!(root, BT.ProjectInfo("c9", "Baz", "wid-a", joinpath(root.working_dir, "Baz"),
                                                        "/home/u/projects/Foo", now(UTC)))
        stranger.owner = "nobody"
        @test isempty(tools("c9"))
        @test call("c9", "todo_list")["found"] == false
        @test tools("t1") == vcat(everyone, ["todo_suggest", "todo_projects", "todo_start_chat"])
        # Calling an app-chat tool by name from elsewhere finds nothing, the same
        # as a name no app has.
        @test call("c1", "todo_start_chat"; todo_id = 1)["found"] == false
        @test call("c1", "todo_suggest"; todo_id = 1)["found"] == false
        @test call("c1", "no_such_tool")["found"] == false
        @test call("t1", "todo_projects")["found"] == true
    end

    @testset "a chat writes below its own entry" begin
        mine = Todo.update!(l -> Todo.add!(l, "Ship it"), app)     # the user, in the pane
        @test mine.id == 1 && mine.added_by == ""
        r = call("c1", "todo_add"; text = "  Write the docs  ", priority = "high", details = "all of them")
        @test r["found"] && !r["result"]["isError"]
        @test text(r) == "Added to-do #4 below \"Fix the parser\"."
        t = todo(4)
        @test (t.text, t.added_by, t.priority, t.details) == ("Write the docs", "c1", "high", "all of them")
        @test [a.text for a in Todo.ancestors(app.list[], 4)] == ["Fix the parser", "Foo"]
        # Numbers come as floats or strings as often as integers.
        @test text(call("c1", "todo_add"; text = "The API page", parent = 4.0)) == "Added to-do #5 below #4."
        # A second chat in the same project gets its own entry next to it.
        @test text(call("c2", "todo_add"; text = "Test it")) == "Added to-do #7 below \"$(other.title[])\"."
        @test text(call("c2", "todo_add"; text = "Test it well")) ==
              "Added to-do #8 below \"$(other.title[])\". Also open there: #7."

        # It sees its own list, and the whole one when it asks.
        @test text(call("c1", "todo_list")) == """
            Chat "Fix the parser" (#3):
              #4 [ ] Write the docs (high)
                  all of them
                #5 [ ] The API page"""
        whole = text(call("c2", "todo_list"; all = true))
        @test startswith(whole, "#1 [ ] Ship it\nProject \"Foo\" (#2):\n  Chat \"Fix the parser\" (#3):\n    #4 [ ] Write the docs (high)")
        @test text(call("c2", "todo_list"; todo_id = 5)) == "#5 [ ] The API page"
        @test text(call("c3", "todo_list")) == "This chat has no open to-dos. `all` lists the user's whole list."

        # And changes nothing outside of it: not the user's, not another chat's,
        # not the entries.
        for (tool, args) in (("todo_add", (text = "x", parent = 1)), ("todo_done", (todo_id = 1,)),
                             ("todo_update", (todo_id = 4, text = "x")), ("todo_update", (todo_id = 7, parent = 4)),
                             ("todo_add", (text = "x", parent = 2)))
            r = call("c2", tool; args...)
            @test r["result"]["isError"] && occursin("is not this chat's", text(r))
        end
        r = call("c1", "todo_done"; todo_id = 3)
        @test r["result"]["isError"] && occursin("is not a to-do itself", text(r))
        @test length(items()) == 5
    end

    @testset "changing and checking off" begin
        r = call("c1", "todo_done"; todo_id = 4)
        @test r["result"]["isError"] && text(r) == "error: #4 still has open to-dos below it: #5"
        @test text(call("c1", "todo_done"; todo_id = "5", note = "wrote it")) == "Checked off to-do #5."
        @test text(call("c1", "todo_done"; todo_id = 5)) == "To-do #5 was already checked off."
        @test Todo.isdone(todo(5)) && todo(5).done_by == "c1" && todo(5).note == "wrote it"
        @test !occursin("#5", text(call("c1", "todo_list")))
        @test occursin("by chat \"Fix the parser\": wrote it)", text(call("c1", "todo_list"; include_done = true)))
        @test text(call("c1", "todo_update"; todo_id = 4, priority = "low")) == "Changed: #4 [ ] Write the docs (low)"
        @test todo(4).details == "all of them"                 # what wasn't given stays
        @test text(call("c2", "todo_update"; todo_id = 8, parent = 7)) == "Changed: #8 [ ] Test it well"
        @test todo(8).parent == 7
        @test text(call("c2", "todo_update"; todo_id = 8, drop = true)) == "Moved to-do #8 to the archive."
        @test Todo.isarchived(todo(8))
    end

    @testset "a call it cannot do is the agent's error, with the reason" begin
        before = app.list[]
        for (tool, args, msg) in (("todo_done", (todo_id = 99,), "there is no to-do #99"),
                                  ("todo_done", (todo_id = 1.5,), "argument `todo_id` must be an integer"),
                                  ("todo_done", (;), "missing argument `todo_id`"),
                                  ("todo_update", (todo_id = 4,), "nothing to change was given"),
                                  ("todo_add", (text = "   ",), "a to-do needs a text"),
                                  ("todo_add", (text = "x", priority = "urgent"), "a priority is one of high, normal, low, not \"urgent\""))
            r = call("c1", tool; args...)
            @test r["found"] && r["result"]["isError"]
            @test text(r) == "error: " * msg
        end
        @test app.list[] === before
    end

    @testset "the app chat: folders, every item, proposals" begin
        out = text(call("t1", "todo_projects"))
        lines = filter(l -> startswith(l, "- "), split(out, '\n'))
        # Two folders: the app's own is not a project of the user's.
        @test length(lines) == 2
        @test any(l -> occursin("path: /home/u/projects/Foo", l), lines)
        @test any(l -> occursin("path: /home/u/projects/Bar", l), lines)
        @test !occursin("bonitoagents-apps", out)
        @test occursin("worker: Desktop (online)", out)
        @test occursin("\"Fix the parser\"", out)
        # It adds at the top, and may change what is the user's or another chat's.
        @test text(call("t1", "todo_add"; text = "Call the bank")) == "Added to-do #9 at the top of the list."
        @test text(call("t1", "todo_update"; todo_id = 1, priority = "high")) == "Changed: #1 [ ] Ship it (high)"
        @test startswith(text(call("t1", "todo_list")), "#1 [ ] Ship it (high)\n#9 [ ] Call the bank")
        # A proposal changes nothing until the user accepts it.
        @test text(call("t1", "todo_suggest"; todo_id = 9, action = "priority", value = "low", reason = "can wait")) ==
              "Proposed to the user: priority for #9."
        @test call("t1", "todo_suggest"; todo_id = 9, action = "merge", value = "9", reason = "")["result"]["isError"]
        @test isempty(todo(9).priority)
        data = Todo.panel_data(app, app.list[])
        card = only(t for t in data["triage"] if t["id"] == 9)
        @test only(card["suggestions"]) == Dict("action" => "priority", "label" => "Priority: low", "reason" => "can wait")
        said = String[]
        panel = Todo.TodoPanel(app; open_chat = id -> push!(said, id), ask = t -> push!(said, t))
        Todo.act!(panel, "decide", 0x09, Any["priority", true])
        @test todo(9).priority == "low" && isempty(app.list[].suggestions)
        # What the pane sends is checked: a stale click changes nothing.
        before = app.list[]
        @test_logs (:info, r"skipped") Todo.act!(panel, "check", 99, true)
        @test_logs (:info, r"not understood") Todo.act!(panel, "explode", 1, nothing)
        @test app.list[] === before
        # The project a to-do sits in is told to the agent that starts a chat for it.
        Todo.act!(panel, "start", 4, nothing)
        @test occursin("to-do #4", said[1]) && occursin("/home/u/projects/Foo", said[1]) && occursin("all of them", said[1])
    end

    @testset "a chat started for a to-do works below it" begin
        Todo.update!(l -> l[1] = Todo.change(l[1]; chats = ["c3"]), app)
        @test text(call("c3", "todo_add"; text = "Tag it")) == "Added to-do #10 below #1."
        @test text(call("c3", "todo_list")) == "#1 [ ] Ship it (high) (chats: c3)\n  #10 [ ] Tag it"
        @test !call("c3", "todo_done"; todo_id = 10)["result"]["isError"]
        @test text(call("c3", "todo_done"; todo_id = 1, note = "shipped")) == "Checked off to-do #1."
    end

    @testset "a renamed and a deleted chat" begin
        chat.title[] = "Parser, second try"
        call("c1", "todo_add"; text = "More docs")
        @test todo(3).text == "Parser, second try"
        delete!(root.projects[], "c2")
        data = Todo.panel_data(app, app.list[])
        @test only(t for t in data["triage"] if t["id"] == 7)["reasons"] == ["no priority", "its chat was deleted"]
        entry = only(r for r in data["rows"] if r["id"] == 6)
        @test entry["text"] == other.title[] && entry["sub"] == "deleted chat" && isempty(entry["chat"])
    end

    @testset "the list and its numbers survive a restart" begin
        again = BT.ServerState(; state_dir = root.state_dir, working_dir = root.working_dir)
        app2 = again.apps["todo"]
        same(a, b) = all(f -> getfield(a, f) == getfield(b, f), fieldnames(Todo.Todo))
        @test all(splat(same), zip(app.list[].todos, app2.list[].todos))
        @test Todo.update!(l -> Todo.add!(l, "Next"), app2).id == app.list[].next_id
        # The app chat is still the app's chat.
        @test BT.app_chat(again, app2).id == "t1"
    end

    # The file of a server from before the tree: what a chat added moves below
    # its entry, once, and the rest stays the user's.
    @testset "a flat list is taken over" begin
        item(id, by, done) = Dict("id" => id, "text" => "item $id", "created" => "2026-12-01T10:00:00.000",
            "added_by" => by, "done_at" => done, "done_by" => "", "note" => "", "chats" => String[])
        file = joinpath(root.state_dir, "apps", "todo", "todos.json")
        BT.atomic_write_json(file, Dict("next_id" => 9, "todos" =>
            [item(1, "", nothing), item(2, "c1", nothing), item(3, "gone", nothing), item(4, "c1", "2026-12-01T11:00:00.000")]))
        old = BT.ServerState(; state_dir = root.state_dir, working_dir = root.working_dir).apps["todo"]
        l = old.list[]
        @test [("  "^d) * t.text for (d, t) in Todo.outline(l)] ==
              ["item 1", "item 3", "Foo", "  Parser, second try", "    item 2"]
        @test Todo.isarchived(l[4]) && l.next_id == 11
        Todo.update!(l -> Todo.move!(l, 2, 0), old)
        again = BT.ServerState(; state_dir = root.state_dir, working_dir = root.working_dir).apps["todo"]
        @test again.list[][2].parent == 0                      # moved by the user: stays there
    end

    @testset "the app chat's agent is briefed, an ordinary chat's is not" begin
        @test occursin("# The To-do app", BT.agents_prompt_appendix(root, "t1"))
        @test !occursin("To-do app", BT.agents_prompt_appendix(root, "c1"))
    end

    @testset "tool declarations" begin
        names = [String(t.name) for a in values(root.apps) for t in BT.app_tools(a)]
        @test allunique(names)
        # None shadows one of BonitoMCP's own.
        @test isempty(intersect(names, [t.name for t in BT.BonitoMCP.TOOLS]))
        # The schema comes from the parameters: types, descriptions, required.
        done = only(t for t in BT.app_tools(app) if t.name === :todo_done)
        schema = BT.input_schema(done)
        @test schema["required"] == ["todo_id"]
        @test schema["properties"]["todo_id"]["type"] == "integer"
        @test schema["properties"]["note"]["type"] == "string"
    end
end
