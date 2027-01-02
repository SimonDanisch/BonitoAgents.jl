# A person's widgets as data: the board, its file, and where a widget goes in a
# card (widget_board.jl, widgets.jl).
@testitem "unit:widgets" tags = [:unit] begin
    import BonitoAgents as BT
    import BonitoWidgets: tabgroup, hsplit, vsplit, workspacelayout, floatpanel
    using BonitoAgents: OnDashboard, InSidebar, BesideChat, RecentChats, AppTiles, AppPart, AppFile, WorkerFolder, Widget

    ids(layout) = sort!([BT.node_panels(layout["root"]); [f["panel"] for f in layout["floating"]]])
    fresh(dir = mktempdir()) = BT.ServerState(; state_dir = dir, working_dir = mktempdir())

    @testset "a new widget gets room of its own" begin
        one = BT.fit_layout(nothing, ["a"])
        @test one["root"] == tabgroup("a")
        # Next to the only one, then below in the roomier half, half and half.
        two = BT.fit_layout(one, ["a", "b"])
        @test two["root"] == hsplit(tabgroup("a"), tabgroup("b"))
        wide = workspacelayout(hsplit(tabgroup("a"), tabgroup("b"); fractions = [0.4, 0.6]))
        three = BT.fit_layout(wide, ["a", "b", "c"])
        @test three["root"]["children"][1] == tabgroup("a")
        @test three["root"]["children"][2] == hsplit(tabgroup("b"), tabgroup("c")) ||
              three["root"]["children"][2] == vsplit(tabgroup("b"), tabgroup("c"))
        # A full card: a tab, in front.
        many = foldl((l, n) -> BT.fit_layout(l, ["w$i" for i in 1:n]), 1:9; init = nothing)
        @test ids(many) == ["w$i" for i in 1:9]
        leaves(n) = n["type"] == "tabs" ? [n] : reduce(vcat, leaves.(n["children"]))
        @test any(l -> length(l["panels"]) > 1, leaves(many["root"])) && length(leaves(many["root"])) >= 3
    end

    @testset "a layout keeps only the widgets there are" begin
        l = workspacelayout(hsplit(tabgroup("a", "b"; active = "b"), tabgroup("c")); floating = [floatpanel("d")])
        @test ids(BT.fit_layout(l, ["a", "c", "d"])) == ["a", "c", "d"]
        @test BT.fit_layout(l, ["a", "c", "d"])["floating"] == l["floating"]        # still floating
        @test BT.fit_layout(l, ["a"]) == workspacelayout(tabgroup("a"))
        @test BT.fit_layout(l, ["new"])["root"] == tabgroup("new")
        @test isempty(ids(BT.fit_layout(l, String[])))
        @test l["root"]["children"][1]["panels"] == ["a", "b"]                      # `l` is as it was
    end

    @testset "a board and its file" begin
        dir = mktempdir()
        state = fresh(dir)
        @test [w.source for w in BT.widget_board(state).widgets] == [RecentChats(), AppTiles()]
        todo = BT.add_widget!(state, AppPart("todo", "list"))
        app = BT.add_widget!(state, AppFile("w1", "/p/app.jl", "/p"), BesideChat("chat0001"); title = " Mine ")
        BT.move_widget!(state, todo.id, InSidebar())
        BT.rename_widget!(state, todo.id, "List")
        layout = workspacelayout(tabgroup("apps", "chats"))
        BT.change_board!(b -> BT.with_layout(b, OnDashboard(), layout), state, BT.acting_owner(state))
        expected = [Widget("chats", RecentChats(), "", OnDashboard()), Widget("apps", AppTiles(), "", OnDashboard()),
                    Widget(todo.id, AppPart("todo", "list"), "List", InSidebar()),
                    Widget(app.id, AppFile("w1", "/p/app.jl", "/p"), "Mine", BesideChat("chat0001"))]
        for s in (state, fresh(dir))                    # as it is, and as a restarted server reads it
            b = BT.widget_board(s)
            @test b.widgets == expected
            @test b.layouts["dashboard"] == layout && b.layouts["dashboard"] isa Dict{String,Any}
            @test b.layouts["dashboard"]["root"] isa Dict{String,Any}
        end
        # One person's changes are theirs.
        @test length(BT.widget_board(state, "someone-else").widgets) == 2
        # A deleted chat takes along what was next to it.
        BT.forget_chat_widgets!(state, "chat0001")
        @test [w.id for w in BT.widget_board(state).widgets] == ["chats", "apps", todo.id]
        BT.remove_widget!(state, todo.id)
        BT.remove_widget!(state, "gone already")
        @test length(BT.widget_board(fresh(dir)).widgets) == 2
    end

    @testset "what a widget is called, and for whom" begin
        state = fresh()
        title(source, name = "") = BT.widget_title(state, Widget("x", source, name, OnDashboard()))
        @test title(RecentChats()) == "Recent chats" && title(RecentChats(), "Mine") == "Mine"
        @test title(AppFile("w1", "/p/monitor.jl", "")) == "monitor"
        @test title(WorkerFolder("w1", "/p/renders/")) == "renders" && title(WorkerFolder("w1", "/")) == "/"
        @test title(AppPart("todo", "list")) == "To-dos" && title(AppPart("breaks", "today")) == "Today's breaks"
        @test title(AppPart("nosuchapp", "thing")) == "thing"
        # An admins' app offers a member nothing.
        member = BT.User("carol", "", "Carol", String[])
        app = state.apps["todo"]
        @test BT.app_allowed(app, member) == false
        @test_throws ArgumentError BT.widget_place("somewhere")
    end

    @testset "an app that keeps failing is tried less and less" begin
        state = fresh()
        app = BT.pinned_app(state, AppFile("w1", "/p/app.jl", ""))
        @test BT.pinned_app(state, AppFile("w1", "/p/app.jl", "")) === app      # one for all pages
        BT.run_app!(state, app)
        @test app.run[] isa BT.AppAway                                          # no such worker online
        waits = map(1:6) do _
            BT.app_failed!(state, app, "no"; pauses = (100, 200, 300, 400, 500))
            app.run[].retry_at == 0 ? 0 : 10 * round(Int, (app.run[].retry_at - time()) / 10)
        end
        @test waits == [100, 200, 300, 400, 500, 0]
        text = "eval host 'share_app': Remote exception from Malt.Worker on port 1 with PID 2:\n\nLoadError: no data\nStacktrace: ..."
        @test startswith(BT.app_error(text), "LoadError: no data")
    end

    @testset "a folder" begin
        dir = mktempdir()
        state = fresh(dir)
        folder = WorkerFolder("w1", "/p/renders")
        w = BT.add_widget!(state, folder, InSidebar())
        @test only(BT.widgets_at(BT.widget_board(fresh(dir)), InSidebar())).source == folder

        # Its row in the sidebar says what a chat's does: its machine, and whether that is there.
        row() = BT.SidebarEntry(state, only(BT.sidebar_items(state, state.projects[])))
        @test (row().id, row().label, row().worker, row().group) == (BT.widget_view(w.id), "renders", "w1", :pinned)
        @test row().status === :offline
        state.workers[]["w1"] = BT.WorkerInfo("w1", "Desk", nothing, "h", "/home/u", "julia", String[], "/p", :online, BT.now(BT.UTC))
        @test row().status === :online
        todo = BT.add_widget!(state, AppPart("todo", "list"), InSidebar())
        own = BT.SidebarEntry(state, todo)                       # the server's own: on no worker
        @test own.worker === nothing && own.status === :online
        foreach(item -> BT.close_item!(state, item), BT.sidebar_items(state, state.projects[]))    # the ✕
        @test isempty(BT.sidebar_items(state, state.projects[]))

        # One nobody pinned (a card in a chat) goes once no page shows it.
        app = BT.pinned_app(state, folder)
        app.viewers = 1
        BT.release_unused!(state, app)
        @test BT.pinned_app(state, folder) === app
        app.viewers = 0
        BT.release_unused!(state, app)
        @test isempty(BT.pinned_apps(state))
        # A pinned one stays, looked at or not.
        BT.add_widget!(state, folder, OnDashboard())
        kept = BT.pinned_app(state, folder)
        BT.release_unused!(state, kept)
        @test BT.pinned_app(state, folder) === kept

        # The tests run the explorer that workers install.
        tested = BT.TOML.parsefile(joinpath(pkgdir(BT), "test", "Project.toml"))["sources"]["BonitoFiles"]
        installed = BT.BonitoWorker.FILES_PACKAGE
        @test (tested["url"], tested["rev"]) == (installed.url, installed.rev)

        # Opened from a folder, a file belongs to the project it is in, the inner one.
        project(id, path) = (p = BT.ProjectInfo(id, id, "w1", mktempdir(), path, BT.now(BT.UTC)); state.projects[][id] = p; p)
        @test BT.project_for_file(state, "w1", "/p/renders/a.jl") === nothing
        outer, inner = project("outer", "/p"), project("inner", "/p/renders")
        project("other", "/p/render")                       # no parent of it, only a prefix
        @test BT.project_for_file(state, "w1", "/p/renders/a.jl") === inner
        @test BT.project_for_file(state, "w1", "/p/notes.md") === outer
        @test BT.project_for_file(state, "w1", "/elsewhere/x.md") !== nothing
        @test BT.project_for_file(state, "w2", "/p/notes.md") === nothing
        # On a Windows worker, as its explorer writes paths.
        windows = project("windows", "c:/users/me/Proj")
        @test BT.project_for_file(state, "w1", "C:\\Users\\me\\Proj\\src\\a.jl") === windows
        @test BT.project_for_file(state, "w1", "C:\\Users\\me\\Project 2\\a.jl") !== windows
        @test BT.folder_title("C:\\Users\\me") == BT.folder_title("C:/Users/me/") == "me"

        # A worker from before folders could be shown says what to do.
        old = BT.WorkerInfo("w3", "Desk", nothing, "h", "/home/u", "julia", String[], "/home/u/p", :online, BT.now())
        @test_throws "update the worker Desk" BT.files_env(state, old)
    end
end
