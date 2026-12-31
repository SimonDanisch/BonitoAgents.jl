# Apps as plugins: an app defined outside BonitoAgents, the way an app package
# defines one (its own module, BonitoAgents' public names only), started by a
# server that is given it. And the tool machinery it relies on: parameters
# checked and converted before the app sees them, scopes as types an app can
# add to.
@testitem "unit:app_platform" tags = [:unit] begin
    using BonitoAgents
    using Dates
    using Base64
    const BT = BonitoAgents

    # An app package, as small as one gets. Everything it touches is public.
    module NotesPkg
        import BonitoAgents
        using BonitoAgents: AgentApp, AppContext, AppTool, Param, ToolScope, AppKeyedChats, AppCall, AppError,
                            ProjectInfo, atomic_write_json, load_json_tolerant
        using Bonito: Observable

        # A scope of its own: chats in folders whose path mentions "notes".
        struct NotesFolders <: ToolScope end
        BonitoAgents.in_scope(::NotesFolders, ::AgentApp, chat::ProjectInfo) =
            occursin("notes", chat.worker_path)

        struct NotesApp <: AgentApp
            ctx::AppContext
            notes::Observable{Vector{String}}
        end
        NotesApp(ctx::AppContext) =
            NotesApp(ctx, Observable(something(load_json_tolerant(joinpath(ctx.dir, "notes.json"),
                                                                  "notes.json", Vector{String}), String[])))
        BonitoAgents.app_id(::Type{NotesApp}) = "notes"
        BonitoAgents.app_tools(::NotesApp) = [
            AppTool(:notes_add, "Add a note.",
                    (text = Param(String, "The note."), times = Param(Int, "How often.", 1),
                     weight = Param(Float64, "How much.", 1.0), loud = Param(Bool, "Shout?", false))),
            AppTool(:notes_clear, "Clear them.", (;); scope = NotesFolders()),
            AppTool(:notes_item, "Which item this chat is for.", (;); scope = AppKeyedChats("item/")),
        ]
        function BonitoAgents.call_tool(app::NotesApp, ::Val{:notes_add}, call::AppCall)
            (; text, times, weight, loud) = call.args
            isempty(text) && throw(AppError("an empty note"))
            note = (loud ? uppercase(text) : text) * " x$times w$weight by $(call.caller.id)"
            app.notes[] = vcat(app.notes[], note)
            atomic_write_json(joinpath(app.ctx.dir, "notes.json"), app.notes[])
            return "noted"
        end
        BonitoAgents.call_tool(app::NotesApp, ::Val{:notes_clear}, ::AppCall) =
            (app.notes[] = String[]; "cleared")
        BonitoAgents.call_tool(::NotesApp, ::Val{:notes_item}, call::AppCall) = "for " * call.caller.app_key
        BonitoAgents.app_briefing(::NotesApp) = "the notes app"
        BonitoAgents.app_briefing(::NotesApp, key::AbstractString) = isempty(key) ? "the notes app" : "notes for $key"
    end

    # An app whose logo isn't there.
    module BrokenPkg
        import BonitoAgents
        using BonitoAgents: AgentApp, AppContext
        struct Broken <: AgentApp
            ctx::AppContext
        end
        BonitoAgents.app_id(::Type{Broken}) = "broken"
        BonitoAgents.app_icon(::Broken) = "/no/such/logo.svg"
    end

    state_dir = mktempdir()
    server = BT.ServerState(; state_dir, working_dir = mktempdir(), apps = (NotesPkg.NotesApp,))
    server.workers[]["w"] = BT.WorkerInfo("w", "Desk", nothing, "h", "/home/u", "julia", String[],
                                          "/home/u/p", :online, now())
    plain = BT.add_project!(server, BT.ProjectInfo("c1", "Foo", "w", mktempdir(), "/home/u/p/Foo", now(UTC)))
    notes = BT.add_project!(server, BT.ProjectInfo("c2", "Mynotes", "w", mktempdir(), "/home/u/p/notes", now(UTC)))

    tools(caller) = [t["name"] for t in BT.dev_request(server, "app_tools", Dict{String,Any}(), caller)]
    call(caller, tool; args...) =
        BT.dev_request(server, "app_call", Dict{String,Any}("tool" => tool,
            "args" => Dict{String,Any}(String(k) => v for (k, v) in args)), caller)
    text(r) = r["result"]["content"][1]["text"]

    @testset "the server runs the apps it is given" begin
        @test collect(keys(server.apps)) == ["notes"]       # and not the built-in ones
        app = server.apps["notes"]
        @test app.ctx.server === server
        @test app.ctx.dir == joinpath(state_dir, "apps", "notes")
        @test BT.app_id(app) == "notes" == BT.app_title(app)   # the title defaults to the id
        # By default the built-in ones.
        @test BT.BonitoTodo.TodoApp in BT.BUILTIN_APPS
        @test haskey(BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir()).apps, "todo")
        # Two apps with one id is a mistake to say out loud.
        @test_throws ErrorException BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir(),
                                                     apps = (NotesPkg.NotesApp, NotesPkg.NotesApp))
    end

    @testset "a logo: the app's file, or its first letter" begin
        app = server.apps["notes"]
        @test BT.app_icon(app) === nothing
        prefix = "data:image/svg+xml;base64,"
        src = BT.app_icon_src(app)
        @test startswith(src, prefix)
        @test occursin(">N</text>", String(base64decode(src[(length(prefix) + 1):end])))
        @test occursin(">3</text>", BT.letter_icon_svg(" 3d viewer", "x"))
        @test occursin(">?</text>", BT.letter_icon_svg("--", "x"))
        todo = BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir()).apps["todo"]
        @test isfile(BT.app_icon(todo))
        @test BT.app_icon_src(todo) isa BT.Bonito.Asset
        # A logo that isn't there is a mistake to say out loud, at start.
        @test_throws ErrorException BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir(),
                                                     apps = (BrokenPkg.Broken,))
        # The app's chat wears it.
        chat = BT.ProjectInfo("c9", "notes", "w", mktempdir(), "/home/u/p/notes-app", now(UTC))
        chat.app = "notes"
        @test BT.chat_icon_image(server, chat) == src
    end

    @testset "a scope of the app's own" begin
        @test tools("c1") == ["notes_add"]
        @test tools("c2") == ["notes_add", "notes_clear"]
        @test call("c1", "notes_clear")["found"] == false
    end

    @testset "arguments arrive checked and converted" begin
        @test text(call("c1", "notes_add"; text = "a")) == "noted"
        # Whole numbers as floats or strings, an Int for a Float64, JSON null as absent.
        @test text(call("c1", "notes_add"; text = "b", times = 2.0, weight = 3, loud = true)) == "noted"
        @test text(call("c1", "notes_add"; text = "c", times = "4", weight = nothing)) == "noted"
        @test server.apps["notes"].notes[] == ["a x1 w1.0 by c1", "B x2 w3.0 by c1", "c x4 w1.0 by c1"]
        for (args, msg) in ((Dict(), "missing argument `text`"),
                            (Dict(:text => nothing), "missing argument `text`"),
                            (Dict(:text => 1), "argument `text` must be a string"),
                            (Dict(:text => "x", :times => 1.5), "argument `times` must be an integer"),
                            (Dict(:text => "x", :loud => "yes"), "argument `loud` must be true or false"),
                            (Dict(:text => ""), "an empty note"))
            r = call("c1", "notes_add"; args...)
            @test r["result"]["isError"] && text(r) == "error: " * msg
        end
        schema = BT.input_schema(first(BT.app_tools(server.apps["notes"])))
        @test schema["required"] == ["text"]
        @test [schema["properties"][k]["type"] for k in ("text", "times", "weight", "loud")] ==
              ["string", "integer", "number", "boolean"]
        @test text(call("c2", "notes_clear")) == "cleared"
    end

    @testset "its state is its own, and survives a restart" begin
        call("c1", "notes_add"; text = "kept")
        again = BT.ServerState(; state_dir, working_dir = mktempdir(), apps = (NotesPkg.NotesApp,))
        @test again.apps["notes"].notes[] == ["kept x1 w1.0 by c1"]
    end

    # Besides its own chat, an app starts chats of its own with a key: they get
    # its pane, its briefing for that key and the tools scoped to keyed chats,
    # but they are not "the app's chat".
    @testset "keyed chats" begin
        app = server.apps["notes"]
        own = BT.add_project!(server, BT.ProjectInfo("c3", "notes-app", "w", mktempdir(), "/home/u/p/notes-app", now(UTC)))
        own.app = "notes"
        item = BT.add_project!(server, BT.ProjectInfo("c4", "item", "w", mktempdir(), "/home/u/p/item-1", now(UTC) + Second(1)))
        item.app = "notes"; item.app_key = "item/1"
        other = BT.add_project!(server, BT.ProjectInfo("c5", "x", "w", mktempdir(), "/home/u/p/x", now(UTC) + Second(2)))
        other.app = "notes"; other.app_key = "draft/7"
        # the newest chat without a key is the app's chat, however new a keyed one is
        @test BT.app_chat(server, app).id == "c3"
        # a keyed chat by its key; "Continue on" leaves the original behind, the newest wins
        @test BT.app_chat(server, app, "item/1").id == "c4"
        @test BT.app_chat(server, app, "item/2") === nothing
        moved = BT.add_project!(server, BT.ProjectInfo("c6", "item", "w2", mktempdir(), "/home/v/p/item-1", now(UTC) + Second(3)))
        moved.app = "notes"; moved.app_key = "item/1"
        @test BT.app_chat(server, app, "item/1").id == "c6"
        @test startswith(BT.chat_file_url(server, moved, "/home/v/p/item-1/a.png"),
                         "/worker-file/w2?path=" * BT.HTTP.escapeuri("/home/v/p/item-1/a.png") * "&")
        # scopes: the app's chat, and the keyed chats by prefix
        @test BT.in_scope(BT.AppChat(), app, own) && !BT.in_scope(BT.AppChat(), app, item)
        @test BT.in_scope(BT.AppKeyedChats("item/"), app, item)
        @test !BT.in_scope(BT.AppKeyedChats("item/"), app, other) && !BT.in_scope(BT.AppKeyedChats(), app, own)
        @test "notes_item" in tools("c4") && !("notes_item" in tools("c5")) && !("notes_item" in tools("c3"))
        @test text(call("c4", "notes_item")) == "for item/1"
        # the briefing for each, through the system prompt
        @test BT.app_prompt_appendix(server, own) == "the notes app"
        @test BT.app_prompt_appendix(server, item) == "notes for item/1"
        # the app's chat is pinned; its keyed chats sort like any other
        @test BT.sidebar_group(own, :other) === :app
        @test BT.sidebar_group(item, :active) === :active
        # an app's chat needs a key: "" is its own
        user = BT.User("u", "", "u", ["admins"])
        @test_throws BT.AppError BT.start_chat!(server, user, server.workers[]["w"], "/home/u/p/y"; app, key = " ")
        # the key is saved with the chat
        lock(() -> BT.save_projects!(server), server.lock)
        again = BT.ServerState(; state_dir, working_dir = mktempdir(), apps = (NotesPkg.NotesApp,))
        @test again.projects[]["c4"].app_key == "item/1" && again.projects[]["c3"].app_key == ""
    end

    @testset "chat_pane: one node or several" begin
        @test BT.pane_nodes((1, 2)) == (1, 2)
        @test BT.pane_nodes([1, 2]) == [1, 2]
        @test BT.pane_nodes(1) == (1,)
    end

    # The built-in apps are written as a package would be: every name of
    # BonitoAgents they use, imported or qualified, is public.
    @testset "$name uses public names only" for name in ("BonitoTodo", "BonitoBreaks")
        dir = joinpath(pkgdir(BonitoAgents), "src", "apps", name)
        src = join((read(joinpath(dir, f), String) for f in readdir(dir) if endswith(f, ".jl")), "\n")
        imported = only(match(r"using \.\.BonitoAgents:([^\n]*(?:\n    [^\n]*)*)", src).captures)
        used = vcat(strip.(split(imported, r"[,\s]+"; keepempty = false)),
                    [m.captures[1] for m in eachmatch(r"BonitoAgents\.([A-Za-z_!]+)", src)])
        @test !isempty(used)
        @test [n for n in unique(used) if !Base.ispublic(BonitoAgents, Symbol(n))] == String[]
    end
end
