# The dashboard's widgets, as somebody sets them up:
#
#   1. a new account starts with its recent chats and the apps; a widget is added
#      from the dialog, renamed, moved to the sidebar and opened there full size,
#      closed there like a chat; all of it is still there after a reload;
#   2. the agent shares an app file; Pin on its card puts it on the dashboard,
#      where it runs and answers a click;
#   3. Pin next to the chat: the app stands beside the chat, not beside another
#      one, also after a reload;
#   4. its worker goes away: the widget says so. The worker comes back: the app
#      runs again, by itself. The same when only its Julia process dies;
#   5. a file that throws shows the error, and Try again runs the mended file.
#
# Own dev server: its worker gets killed, and the boards are this test's.
@testitem "e2e:widgets" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    import BonitoAgents as BT
    BW = BT.BonitoWorker

    ENV_DIR = abspath(joinpath(@__DIR__, "..", "evalenv"))
    app_code(name) = join([
        "using Bonito",
        "App() do",
        "    clicks = Observable(0)",
        "    more = Bonito.Button(\"more $name\")",
        "    on(_ -> clicks[] += 1, more.value)",
        "    DOM.div(more, DOM.span(map(n -> \"$name=\$n pid=\$(getpid())\", clicks)); class = \"probe-$name\")",
        "end"], "\n")

    z = TK.dev_server(; agent = _ -> [TK.end_turn()])
    CARD = "document.querySelector('.bt-widget-card')"
    seen(el) = "(() => { const e = $el; return !!e && e.checkVisibility({visibilityProperty: true, contentVisibilityAuto: true}); })()"
    tab(title, root = CARD) = "[...$root.querySelectorAll('.bw-tab')].find(t => t.textContent === $(repr(title)))"
    widget(id, root = "document") = "$root.querySelector('.bt-widget[data-widget=\"$id\"]')"
    # The menu of a widget: opened, and the item clicked.
    function menu!(z, id, act)
        TK.eval_js(z, "$(widget(id)).querySelector('.bt-widget-menu .bw-menu-trigger').click(); true")
        TK.wait_for(z, "the widget's menu", "!!$(widget(id)).querySelector('.bt-widget-menu.bw-menu-open')"; timeout = 10)
        TK.eval_js(z, "$(widget(id)).querySelector('[data-widget-act=\"$act\"]').click(); true")
    end
    board() = BT.widget_board(z.h.state)
    find(kind) = only(w for w in board().widgets if w.source isa kind)
    probe(name, root = "document") = "$root.querySelector('.probe-$name')"
    function click_probe!(z, name, root = "document")
        TK.eval_js(z, "$(probe(name, root)).querySelector('button').click(); true")
        TK.wait_for(z, "$name counted the click", "$(probe(name, root)).textContent.includes('$name=1')"; timeout = 30)
    end
    try
        TK.open_browser(z)
        state = z.h.state
        TK.wait_for(z, "the worker online", "!!document.querySelector('.bt-worker-chip')"; timeout = 60)
        wid = only(keys(state.workers[]))

        @testset "the dashboard's own widgets" begin
            @test TK.wait_for(z, "the first two widgets", "!!($(tab("Recent chats"))) && !!($(tab("Apps")))"; timeout = 30) == true
            @test TK.eval_js(z, seen("$CARD.querySelector('.bt-app-tile[data-app=todo]')"))
            TK.screenshot(z, joinpath(tempdir(), "widgets_first.png"))

            TK.click(z, ".bt-add-widget")
            row = "[...document.querySelectorAll('.bt-gallery-row')].find(r => r.dataset.title === 'To-dos')"
            TK.wait_for(z, "the dialog", "!!($row)"; timeout = 20)
            TK.screenshot(z, joinpath(tempdir(), "widgets_gallery.png"))
            TK.eval_js(z, "($row).click(); true")
            @test TK.wait_for(z, "the to-do widget", seen("$CARD.querySelector('.bt-todo')"); timeout = 20) == true
            todo = find(BT.AppPart).id

            menu!(z, todo, "rename")
            TK.wait_for(z, "the rename dialog", seen("document.querySelector('.bt-widget-name')"); timeout = 10)
            TK.set_input(z, ".bt-widget-name", "My list")
            TK.click_text(z, "Save")
            @test TK.wait_for(z, "the new name on its tab", "!!($(tab("My list")))"; timeout = 10) == true

            menu!(z, todo, "move:sidebar")
            entry = "document.querySelector('.bt-side-item[data-project-id=\"widget:$todo\"]')"
            @test TK.wait_for(z, "its entry in the sidebar", "!!$entry && !$(widget(todo, CARD))"; timeout = 10) == true
            TK.eval_js(z, "$entry.click(); true")
            page = "document.querySelector('.bt-widgetpane[data-pane-pid=\"widget:$todo\"]')"
            @test TK.wait_for(z, "its page", seen("$page?.querySelector('.bt-todo')") * " && !" * seen(CARD); timeout = 20) == true
            @test TK.eval_js(z, "$entry.classList.contains('bt-side-active')")
            TK.screenshot(z, joinpath(tempdir(), "widgets_sidebar.png"))

            TK.reload!(z)
            @test TK.wait_for(z, "the entry after a reload", "$entry?.querySelector('.bt-side-name').textContent === 'My list'"; timeout = 30) == true
            TK.eval_js(z, "$entry.click(); true")
            TK.wait_for(z, "the page after a reload", seen("$page?.querySelector('.bt-todo')"); timeout = 20)
            # Its row is a chat's row: the ✕ on it takes it away.
            TK.eval_js(z, "$entry.querySelector('.bt-side-close').click(); true")
            @test TK.wait_for(z, "home without it", "!$entry && " * seen(CARD); timeout = 10) == true

            # Its day line is SVG: it once came with the page only, not into an open one.
            TK.click(z, ".bt-add-widget")
            breaks = "[...document.querySelectorAll('.bt-gallery-row')].find(r => r.dataset.title === \"Today's breaks\")"
            TK.wait_for(z, "the dialog", "!!($breaks)"; timeout = 20)
            TK.eval_js(z, "($breaks).click(); true")
            @test TK.wait_for(z, "the breaks widget", seen("$CARD.querySelector('.bt-today-line [data-kind=now]')"); timeout = 20) == true
            menu!(z, find(BT.AppPart).id, "remove")
        end

        cwd = mkpath(joinpath(mktempdir(), "widgetproj"))
        write(joinpath(cwd, "monitor.jl"), app_code("monitor"))
        write(joinpath(cwd, "broken.jl"), "error(\"no data yet\")")
        pid = TK.new_chat(z; cwd)
        pane = "document.querySelector('.bt-chatpane[data-pane-pid=\"$pid\"]')"

        @testset "an app the agent shared, pinned to the dashboard" begin
            z.agent_fn[] = _ -> [TK.mcp_call("bt_share"; real_process = true, id = "w-app", path = "monitor.jl",
                                             title = "Monitor", env_path = ENV_DIR), TK.end_turn()]
            TK.send_message(z, "share the monitor")
            pin(where_) = "$pane.querySelector('.bt-shared-link [data-pin=\"$where_\"]')"
            TK.wait_for(z, "Pin on the card", "!!$(pin("dashboard"))"; timeout = 240)
            TK.screenshot(z, joinpath(tempdir(), "widgets_share_card.png"))
            TK.eval_js(z, "$(pin("dashboard")).click(); true")
            TK.wait_for(z, "it says where", "$pane.querySelector('.bt-pin-outcome').textContent === 'Pinned on the dashboard'"; timeout = 30)
            TK.to_dashboard(z)
            TK.wait_for(z, "its tab", "!!($(tab("Monitor")))"; timeout = 10)
            @test TK.wait_for(z, "the app on the dashboard", seen(probe("monitor", CARD)); timeout = 240) == true
            click_probe!(z, "monitor", CARD)
            TK.screenshot(z, joinpath(tempdir(), "widgets_app.png"))
        end
        app = find(BT.AppFile)
        @test app.source == BT.AppFile(wid, joinpath(cwd, "monitor.jl"), ENV_DIR)

        @testset "next to its chat" begin
            other = TK.new_chat(z; cwd = mkpath(joinpath(mktempdir(), "otherchat")))
            TK.to_dashboard(z)
            menu!(z, app.id, "beside")
            choice = "document.querySelector('.bt-widget-chats [data-chat=\"$pid\"]')"
            TK.wait_for(z, "the chats to choose from", "!!$choice"; timeout = 10)
            TK.eval_js(z, "$choice.click(); true")
            TK.wait_for(z, "gone from the dashboard", "!$(widget(app.id, CARD))"; timeout = 10)
            both = seen("$pane?.querySelector('.bt-text-input')") * " && " * seen("$pane?.querySelector('.probe-monitor')")
            TK.open_chat(z, pid)
            @test TK.wait_for(z, "the chat and the app next to each other", both; timeout = 60) == true
            click_probe!(z, "monitor", pane)
            TK.screenshot(z, joinpath(tempdir(), "widgets_beside.png"))
            TK.open_chat(z, other)
            @test TK.wait_for(z, "the other chat without it",
                "!!document.querySelector('.bt-chatpane[data-pane-pid=\"$other\"] .bt-text-input') && " *
                "!document.querySelector('.bt-chatpane[data-pane-pid=\"$other\"] .bt-widget')"; timeout = 30) == true
            # Still as it was left.
            TK.open_chat(z, pid)
            @test TK.wait_for(z, "its state kept", "$(probe("monitor", pane)).textContent.includes('monitor=1')"; timeout = 30) == true
            TK.reload!(z)
            TK.open_chat(z, pid)
            @test TK.wait_for(z, "both after a reload", both; timeout = 60) == true
            menu!(z, app.id, "move:dashboard")
            TK.to_dashboard(z)
            @test TK.wait_for(z, "back on the dashboard", seen(probe("monitor", CARD)); timeout = 60) == true
        end

        process() = TK.eval_js(z, "$(probe("monitor", CARD))?.textContent.match(/pid=(\\d+)/)?.[1] || ''")
        @testset "its worker goes away and comes back" begin
            before = process()
            TK.kill_worker!(z)
            @test timedwait(() -> !BT.worker_connected(state, wid), 60) === :ok
            @test TK.wait_for(z, "the widget says so",
                seen("$CARD.querySelector('.bt-pinned-over .bt-pinned-note')") *
                " && $CARD.querySelector('.bt-pinned-over').textContent.includes('is offline')"; timeout = 30) == true
            @test TK.wait_for(z, "the top card too", "!document.querySelector('.bt-worker-chip') && " *
                "document.querySelector('.bt-strip-away').textContent === '1 offline'"; timeout = 10) == true
            TK.screenshot(z, joinpath(tempdir(), "widgets_offline.png"))
            proc, _ = BW.spawn_worker(; parent = getpid())
            z.h.worker_proc = proc
            @test timedwait(() -> BT.worker_connected(state, wid), 180) === :ok
            running = "(() => { const p = $(probe("monitor", CARD)); const m = p && p.textContent.match(/pid=(\\d+)/); " *
                      "return !!m && m[1] !== $(repr(before)) && !$(seen("$CARD.querySelector('.bt-pinned-over')")); })()"
            @test TK.wait_for(z, "the app runs again", running; timeout = 240) == true
            click_probe!(z, "monitor", CARD)
        end

        @testset "only its Julia process ends" begin
            before = process()
            run(`kill -9 $before`)
            @test TK.wait_for(z, "a new process runs it",
                "(() => { const m = $(probe("monitor", CARD))?.textContent.match(/pid=(\\d+)/); " *
                "return !!m && m[1] !== $(repr(before)); })()"; timeout = 240) == true
            click_probe!(z, "monitor", CARD)
        end

        @testset "a file that throws" begin
            TK.click(z, ".bt-add-widget")
            TK.wait_for(z, "the dialog", seen("document.querySelector('.bt-gallery-path')"); timeout = 20)
            TK.set_input(z, ".bt-gallery-path", joinpath(cwd, "broken.jl"))
            TK.click_text(z, "Pin")
            broken() = "$CARD.querySelector('.bt-widget[data-widget=\"$(only(w.id for w in board().widgets if w.source isa BT.AppFile && endswith(w.source.path, "broken.jl")))\"]')"
            @test timedwait(() -> length(board().widgets) == 4, 60) === :ok
            @test TK.wait_for(z, "the error on the widget", "$(broken())?.querySelector('.bt-pinned-error')?.textContent.startsWith('LoadError: no data yet')"; timeout = 240) == true
            TK.screenshot(z, joinpath(tempdir(), "widgets_error.png"))
            write(joinpath(cwd, "broken.jl"), app_code("mended"))
            TK.eval_js(z, "[...$(broken()).querySelectorAll('button')].find(b => b.textContent.includes('Try again')).click(); true")
            @test TK.wait_for(z, "the mended app", seen("$(broken())?.querySelector('.probe-mended')"); timeout = 120) == true
        end
        @test isempty(TK.js_errors(z))
    finally
        close(z)
    end
end
