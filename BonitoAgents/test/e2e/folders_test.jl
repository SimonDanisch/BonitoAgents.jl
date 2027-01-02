# A worker's folder in the file explorer (BonitoFiles), every way a user gets to it:
#
#   1. the agent shows a folder: a card with its files as thumbnails; a double
#      click on a picture shows it there, one on a text file opens the editor; the
#      card is there after a reload;
#   2. the card's "Open in a tab"; the file tree's button on a folder; a file
#      made meanwhile shows up in the open explorer;
#   3. Pin on the card: a widget on the dashboard, there after a reload too; and a
#      folder typed into the "Add a widget" dialog;
#   4. a file moved to the trash there is gone from the worker's disk.
#
# Own dev server: the widgets are this test's.
@testitem "e2e:folders" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    import BonitoAgents as BT

    PNG = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
                0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
                0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
                0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
                0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]
    cwd = mkpath(joinpath(mktempdir(), "renderer"))
    frames = mkpath(joinpath(cwd, "frames"))
    foreach(i -> write(joinpath(frames, "frame_$i.png"), PNG), 1:3)
    write(joinpath(frames, "render.jl"), "render(i) = i\n")
    write(joinpath(frames, "scrap.txt"), "not needed\n")
    write(joinpath(mkpath(joinpath(cwd, "docs")), "guide.md"), "# Guide\n")

    # The explorer keeps favorites, settings and thumbnails in the user's folders:
    # its own for this test's worker.
    home = mktempdir()
    z = withenv("XDG_DATA_HOME" => joinpath(home, "data"), "XDG_CACHE_HOME" => joinpath(home, "cache")) do
        TK.dev_server(; agent = _ -> [
            TK.mcp_call("bt_show"; real_process = true, id = "f1", path = "frames", title = "All frames"), TK.end_turn()])
    end
    seen(el) = "(() => { const e = $el; return !!e && e.checkVisibility({visibilityProperty: true, contentVisibilityAuto: true}); })()"
    CARD = "document.querySelector('.bt-folder-card')"
    labels(root) = "[...($root?.querySelectorAll('.bf-cell:not([hidden]) .bf-label') || [])].map(l => l.textContent)"
    cell(root, name) = "[...$root.querySelectorAll('.bf-cell:not([hidden])')].find(c => c.querySelector('.bf-label').textContent === '$name')"
    # The clicks of a real double click, where the explorer listens for them.
    double_click(root, name) = TK.eval_js(z, """(() => { const c = $(cell(root, name));
        for (const t of ['pointerdown', 'pointerup', 'click', 'dblclick'])
            c.dispatchEvent(new MouseEvent(t, {bubbles: true, cancelable: true, button: 0}));
        return true; })()""")
    tab(title) = "[...document.querySelectorAll('.bt-stage > * .bw-tab')].find(t => t.textContent.startsWith('$title'))"
    try
        TK.open_browser(z)
        pid = TK.new_chat(z; cwd)
        TK.send_message(z, "show me the frames")

        @testset "in the chat" begin
            # The first folder starts Julia on the worker.
            @test TK.wait_for(z, "the files", labels(CARD) * ".includes('frame_1.png')"; timeout = 300) == true
            @test TK.eval_js(z, labels(CARD)) == ["frame_1.png", "frame_2.png", "frame_3.png", "render.jl", "scrap.txt"]
            @test TK.wait_for(z, "thumbnails", "$CARD.querySelectorAll('.bf-has-thumb').length === 3"; timeout = 30,
                describe = "(c => [c.querySelectorAll('.bf-has-thumb').length, c.querySelector('.bf-root').className, " *
                    "c.querySelector('.bf-status-message').textContent, c.querySelector('.bf-error')?.textContent, " *
                    "c.querySelector('.bf-scroller').clientHeight].join(' | '))($CARD)") == true
            TK.screenshot(z, joinpath(tempdir(), "folders_card.png"))
            double_click(CARD, "frame_2.png")
            @test TK.wait_for(z, "the picture over the explorer",
                "!!$CARD.querySelector('.bf-maximized .bf-pv-image')"; timeout = 20) == true
            @test TK.eval_js(z, "!!($(tab("frame_2.png")))") == false
            TK.eval_js(z, "$CARD.querySelector('.bf-preview-nav').click(); true")

            double_click(CARD, "render.jl")
            @test TK.wait_for(z, "the text in the editor", """!!($(tab("render.jl"))) &&
                !![...document.querySelectorAll('.bt-file-view .view-lines')].find(e => e.innerText.replaceAll('\\u00a0', ' ').includes('render(i) = i'))""";
                timeout = 60) == true
            @test TK.eval_js(z, "!!$CARD.querySelector('.bf-maximized')") == false
        end

        # The transcript from history: the folder's row is in the page that opens.
        @testset "after a reload" begin
            TK.navigate(z, "/?pid=$pid")
            @test TK.wait_for(z, "the files again", labels(CARD) * ".includes('frame_1.png')"; timeout = 60) == true
            TK.to_dashboard(z)
            @test TK.eval_js(z, "!!document.querySelector('.backtrace')") == false
        end

        TAB = "document.querySelector('.bt-folder-tab')"
        @testset "as a tab" begin
            TK.open_chat(z, pid)
            TK.eval_js(z, "$CARD.querySelector('.bt-folder-open').click(); true")
            @test TK.wait_for(z, "the folder's tab", seen("$TAB?.querySelector('.bf-root')"); timeout = 60) == true
            # The one app of the folder: a file made now shows up in it.
            write(joinpath(frames, "frame_4.png"), PNG)
            @test TK.wait_for(z, "the new file", labels(TAB) * ".includes('frame_4.png')"; timeout = 30) == true
            TK.screenshot(z, joinpath(tempdir(), "folders_tab.png"))

            # From the file tree: the button on a folder, not the folder's name.
            TK.eval_js(z, "document.querySelector('.bt-side-tree-hint').click(); true")
            row = "[...document.querySelectorAll('.bt-tree-dir')].find(r => r.dataset.path === '$(joinpath(cwd, "docs"))')"
            TK.wait_for(z, "the tree", "!!($row)"; timeout = 30)
            TK.eval_js(z, "($row).querySelector('.bt-tree-explore').click(); true")
            @test TK.wait_for(z, "the other folder's tab",
                "[...document.querySelectorAll('.bt-folder-tab')].some(t => $(labels("t")).includes('guide.md'))"; timeout = 60) == true
        end

        WIDGETS = "document.querySelector('.bt-widget-card')"
        board() = BT.widget_board(z.h.state).widgets
        wid = only(keys(z.h.state.workers[]))
        @testset "pinned" begin
            TK.open_chat(z, pid)
            TK.eval_js(z, "$CARD.querySelector('[data-pin=dashboard]').click(); true")
            TK.wait_for(z, "it says where", "$CARD.querySelector('.bt-pin-outcome').textContent === 'Pinned on the dashboard'"; timeout = 30)
            @test last(board()).source == BT.WorkerFolder(wid, frames)
            TK.to_dashboard(z)
            @test TK.wait_for(z, "the folder on the dashboard", labels(WIDGETS) * ".includes('render.jl')"; timeout = 60) == true
            TK.reload!(z)
            @test TK.wait_for(z, "there after a reload", labels(WIDGETS) * ".includes('render.jl')"; timeout = 60) == true

            TK.click(z, ".bt-add-widget")
            TK.wait_for(z, "the dialog", "!!document.querySelector('.bt-gallery-path')"; timeout = 20)
            TK.set_input(z, ".bt-gallery-path", joinpath(cwd, "docs"))
            TK.click_text(z, "Pin")
            @test TK.wait_for(z, "the typed folder", labels(WIDGETS) * ".includes('guide.md')"; timeout = 60) == true
            @test last(board()).source == BT.WorkerFolder(wid, joinpath(cwd, "docs"))
            TK.screenshot(z, joinpath(tempdir(), "folders_widget.png"))

            # A text file opens in the editor from here, too.
            double_click(WIDGETS, "guide.md")
            @test TK.wait_for(z, "the guide's tab", "!!($(tab("guide.md")))"; timeout = 30) == true
        end

        @testset "files can be changed" begin
            TK.to_dashboard(z)
            TK.eval_js(z, """(() => { const c = $(cell(WIDGETS, "scrap.txt"));
                for (const t of ['pointerdown', 'pointerup', 'click'])
                    c.dispatchEvent(new MouseEvent(t, {bubbles: true, cancelable: true, button: 0}));
                c.closest('.bf-root').querySelector('[data-action=trash]').click(); return true; })()""")
            @test timedwait(() -> !ispath(joinpath(frames, "scrap.txt")), 20) === :ok
        end
        @test isempty(TK.js_errors(z))
    finally
        close(z)
    end
end
