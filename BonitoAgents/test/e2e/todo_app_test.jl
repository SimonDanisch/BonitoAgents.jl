# The To-do app, the way a user meets it: a tile on the dashboard (its logo, the
# details on hover), set up once in a dialog that picks the worker its chat runs
# on, opened at once after that. Its chat shows the server-wide list next to the
# conversation: a tree the user adds to, edits, folds and drags around. Another
# chat's agent adds to it through its MCP (a real BonitoMCP process, forwarding
# the app's tool to the server), below its own entry only. The app chat's agent
# proposes changes the user accepts under Triage, and "Start chat" has it pick
# the folder and start a chat there that knows which item it works on.
#
# Its own server: the app chat would otherwise sit in every later item's sidebar.
@testitem "e2e:todo_app" setup = [SharedServer] tags = [:e2e] begin
    const TK = SharedServer.TestKit
    real_call(tool; kw...) = TK.mcp_call(tool; real_process = true, kw...)
    VP = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    APP = "document.querySelector('.bt-chatpane .bt-todo')?.closest('.bt-chatpane')"
    row(id) = "$APP?.querySelector('.bt-todo-row[data-todo-id=\"$id\"]')"
    card(id) = "$APP?.querySelector('.bt-todo-card[data-todo-id=\"$id\"]')"
    # The rows on screen from top to bottom, one level of depth as two spaces.
    ROWS = "[...$APP.querySelectorAll('.bt-todo-row')].map(r => '  '.repeat(r.style.getPropertyValue('--depth')) + r.querySelector('.bt-todo-text').textContent)"
    # A tool card in the visible pane that ran to completion.
    completed(id) = """(() => { const c = $VP?.querySelector('.bt-tool-msg[data-msg-id*="$id"]');
        return c?.querySelector('.bt-tool-status')?.textContent === 'completed'; })()"""

    folder = mktempdir()
    worker = Ref("")
    agent(p) =
        startswith(p, "Start a chat for to-do #2") ?
            [real_call("todo_projects"; id = "tp"),
             real_call("todo_start_chat"; id = "ts", todo_id = 2, worker = worker[], path = folder,
                       prompt = "DO-THE-THING for the flaky test"),
             TK.text("Started it."), TK.end_turn()] :
        startswith(p, "Triage my to-do list") ?
            [real_call("todo_suggest"; id = "s1", todo_id = 1, action = "priority", value = "normal", reason = "the release is next week"),
             real_call("todo_suggest"; id = "s2", todo_id = 4, action = "drop", reason = "sounds done"),
             TK.text("Two suggestions."), TK.end_turn()] :
        occursin("remember the parser", p) ?
            [real_call("todo_add"; id = "ta", text = "Speed up the parser", priority = "high", details = "It takes 4 s on the big file."),
             real_call("todo_done"; id = "td", todo_id = 1),
             TK.text("Added it."), TK.end_turn()] :
        occursin("parser is fast", p) ?
            [real_call("todo_done"; id = "tf", todo_id = 8, note = "now 0.2 s"), TK.text("Checked it off."), TK.end_turn()] :
        occursin("DO-THE-THING", p) ? [TK.text("WORKING ON IT"), TK.end_turn()] :
        [TK.text("ok"), TK.end_turn()]
    s = TK.dev_server(agent = agent)
    try
        TK.open_browser(s)
        TK.to_dashboard(s)

        # ── the Apps tile: logo, details on hover, a setup dialog first ────
        TILE = "document.querySelector('.bt-app-tile[data-app=\"todo\"]')"
        @test TK.wait_for(s, "the To-do tile with its logo",
            "(i => !!i && i.complete && i.naturalWidth > 0)($TILE?.querySelector('img.bt-app-logo'))";
            timeout = 60) == true
        @test occursin("todo.svg", TK.eval_js(s, "$TILE.querySelector('.bt-app-logo').getAttribute('src')"))
        @test TK.eval_js(s, "$TILE.querySelector('.bt-app-title').textContent") == "To-do"
        @test TK.eval_js(s, "$TILE.querySelector('.bt-app-status').textContent") == "Not set up"
        # Hovered (a real pointer): what it is, the tools it gives agents.
        x, y = TK.eval_js(s, "(() => { const r = $TILE.querySelector('.bt-app-launch').getBoundingClientRect(); return [Math.round(r.left + r.width / 2), Math.round(r.top + r.height / 2)]; })()")
        TK.ECT.send_input(s.browser[], "{type: 'mouseMove', x: $x, y: $y}")
        @test TK.wait_for(s, "the details on hover",
            "$TILE.querySelector('.bt-app-details').matches(':popover-open')"; timeout = 5) == true
        details = TK.eval_js(s, "$TILE.querySelector('.bt-app-details').textContent")
        @test contains(details, "One to-do list for you and every chat") && contains(details, "todo_done")
        TK.ECT.send_input(s.browser[], "{type: 'mouseMove', x: 2, y: 2}")
        @test TK.wait_for(s, "gone with the pointer",
            "!$TILE.querySelector('.bt-app-details').matches(':popover-open')"; timeout = 5) == true
        # A phone: tiles side by side, nothing cut off, no hover details.
        phone = TK.emulate_phone(s) do
            sleep(0.5)
            TK.eval_js(s, """(() => { const t = $TILE, l = t.querySelector('.bt-app-launch').getBoundingClientRect(),
                    name = t.querySelector('.bt-app-title');
                return [l.width >= 100 && l.right <= visualViewport.width, name.scrollWidth <= name.clientWidth,
                        getComputedStyle(t.querySelector('.bt-app-details')).display]; })()""")
        end
        @test phone == [true, true, "none"]

        # A click asks first where its chat runs.
        TK.click(s, ".bt-app-tile[data-app=\"todo\"] .bt-app-launch")
        SETUP = "document.querySelector('.bw-modal-overlay .bt-app-setup')"
        @test TK.wait_for(s, "the setup dialog with this worker",
            "!!$SETUP?.querySelector('.bt-app-choice.bt-on .bt-app-choice-name')"; timeout = 15) == true
        worker[] = TK.eval_js(s, "$SETUP.querySelector('.bt-app-choice.bt-on .bt-app-choice-name').textContent")
        @test !isempty(worker[])
        @test TK.eval_js(s, "$SETUP.querySelector('.bt-app-start').disabled") == false
        TK.screenshot(s, joinpath(tempdir(), "todo_app_setup.png"))
        TK.click(s, ".bt-app-setup .bt-app-start")
        @test TK.wait_for(s, "the app chat with its list",
            "!!$VP?.querySelector('.bt-todo') && !!$VP?.querySelector('.bt-text-input')";
            timeout = 60) == true
        @test TK.eval_js(s, "!document.querySelector('.bw-modal-overlay.bw-modal-open')") == true
        # The ordinary chat widgets are all there, the list left of the messages.
        @test TK.wait_for(s, "the list next to the messages", """(() => { const p = $VP, t = p.querySelector('.bt-todo'),
            m = p.querySelector('.bt-messages');
            return !!p.querySelector('.bt-app[data-app="todo"] .bt-header') && t.checkVisibility() && m.checkVisibility() &&
                   t.getBoundingClientRect().right <= m.getBoundingClientRect().left + 1; })()"""; timeout = 20) == true
        @test startswith(TK.eval_js(s, "$VP.querySelector('.bt-todo-empty').textContent"), "Nothing to do yet.")
        app_pid = TK.eval_js(s, "$APP.dataset.panePid")
        # Pinned in the sidebar, under its own heading, wearing the app's logo.
        @test TK.wait_for(s, "the app chat under Apps", """(() => {
            const r = document.querySelector('.bt-side-chat .bt-side-item[data-project-id="$(app_pid)"]')?.closest('.bt-side-chat');
            const g = r?.querySelector('.bt-side-group');
            return !!g && !g.classList.contains('bt-hidden') && g.textContent === 'Apps' &&
                   (r.querySelector('img.bt-proj-thumb')?.getAttribute('src') || '').includes('todo.svg'); })()"""; timeout = 20) == true

        # Set up, the tile says where it runs and opens the chat at once.
        TK.to_dashboard(s)
        @test TK.wait_for(s, "the tile set up",
            "$TILE?.querySelector('.bt-app-status')?.textContent === $(TK.json("on " * worker[]))"; timeout = 20) == true
        TK.click(s, ".bt-app-tile[data-app=\"todo\"] .bt-app-launch")
        @test TK.wait_for(s, "the app chat again", "$VP?.dataset.panePid === $(TK.json(app_pid))"; timeout = 30) == true
        @test TK.eval_js(s, "!document.querySelector('.bw-modal-overlay.bw-modal-open')") == true

        # ── the user's own list: add, split up, edit, fold, drag ────────────
        rows_are(label, wanted) = TK.wait_for(s, label, "JSON.stringify($ROWS) === $(TK.json(TK.json(wanted)))"; timeout = 15) == true
        function add!(text; form = "$APP.querySelector('.bt-todo > .bt-todo-add')")
            TK.eval_js(s, "(f => { f.querySelector('input').value = $(TK.json(text)); f.requestSubmit(); return true; })($form)")
        end
        act!(id, what) = TK.eval_js(s, "(() => { $(row(id)).querySelector('.bt-todo-actions [data-do=\"$what\"]').click(); return true; })()")
        add!("Write the release notes")
        add!("Fix the flaky test")
        @test rows_are("two items", ["Write the release notes", "Fix the flaky test"])
        @test TK.eval_js(s, "$APP.querySelector('.bt-todo-input').value") == ""

        # "+" on a row opens a line below it that stays open, and Tab goes deeper.
        below = "$APP.querySelector('.bt-todo-list .bt-todo-add')"
        act!(1, "addBelow")
        @test TK.wait_for(s, "the line to add below #1", "document.activeElement === $below?.querySelector('input')"; timeout = 5) == true
        add!("Collect the changes"; form = below)
        @test rows_are("a to-do below #1", ["Write the release notes", "  Collect the changes", "Fix the flaky test"])
        add!("Take screenshots"; form = below)
        @test rows_are("another", ["Write the release notes", "  Collect the changes", "  Take screenshots", "Fix the flaky test"])
        @test TK.eval_js(s, "document.activeElement === $below.querySelector('input')") == true
        TK.press_key!(s, "Tab")
        add!("Of the dashboard"; form = below)
        tree = ["Write the release notes", "  Collect the changes", "  Take screenshots", "    Of the dashboard", "Fix the flaky test"]
        @test rows_are("one level deeper", tree)
        TK.press_key!(s, "Escape")
        @test TK.wait_for(s, "the line closed", "!$below"; timeout = 5) == true
        @test TK.eval_js(s, "$(row(1)).querySelector('.bt-todo-parts').textContent") == "0/3"

        # A click on the text opens the editor in its place.
        edit(id) = "$APP?.querySelector('.bt-todo-editor[data-todo-id=\"$id\"]')"
        TK.real_click(s, ".bt-todo-row[data-todo-id=\"2\"] .bt-todo-body")
        @test TK.wait_for(s, "the editor", "document.activeElement === $(edit(2))?.querySelector('.bt-todo-edit-text')"; timeout = 5) == true
        TK.eval_js(s, """(e => { e.querySelector('.bt-todo-edit-text').value = 'Fix the flaky sidebar test';
            e.querySelector('.bt-todo-edit-details').value = 'Fails one time in ten.\\nOnly on CI.';
            e.querySelector('[data-priority=high]').click(); return true; })($(edit(2)))""")
        TK.screenshot(s, joinpath(tempdir(), "todo_app_editor.png"))
        # A change from elsewhere (here: folding) leaves what is typed alone.
        TK.eval_js(s, "(() => { $(row(1)).querySelector('.bt-todo-fold').click(); return true; })()")
        @test TK.wait_for(s, "#1 folded", "!$(row(3)) && !$(row(5))"; timeout = 5) == true
        @test TK.eval_js(s, "$(edit(2)).querySelector('.bt-todo-edit-text').value") == "Fix the flaky sidebar test"
        TK.eval_js(s, "(() => { $(edit(2)).querySelector('.bt-todo-save').click(); return true; })()")
        # As important now, it goes to the top.
        @test rows_are("the edit saved", ["Fix the flaky sidebar test", "Write the release notes"])
        @test TK.eval_js(s, "[$(row(2)).querySelector('.bt-todo-check').dataset.priority, $(row(2)).querySelector('.bt-todo-details').textContent]") ==
              ["high", "Fails one time in ten.\nOnly on CI."]
        # Folded stays folded, in every tab and after a reload.
        TK.eval_js(s, "(() => { $(row(1)).querySelector('.bt-todo-fold').click(); return true; })()")
        @test rows_are("unfolded", ["Fix the flaky sidebar test"; tree[1:4]])

        # Drag "Of the dashboard" (#5) out of #4, up to before "Collect the changes" (#3).
        drag!(id, onto, y) = TK.eval_js(s, """(() => {
            const dt = new DataTransfer(), from = $(row(id)), to = $(row(onto)), box = to.getBoundingClientRect();
            const at = {bubbles: true, cancelable: true, dataTransfer: dt, clientX: box.left + 60, clientY: box.top + $y * box.height};
            from.querySelector('.bt-todo-grip').dispatchEvent(new DragEvent('dragstart', at));
            to.dispatchEvent(new DragEvent('dragover', at));
            const mark = [...to.classList].find(c => c.startsWith('bt-todo-drop-'));
            to.dispatchEvent(new DragEvent('drop', at));
            from.querySelector('.bt-todo-grip')?.dispatchEvent(new DragEvent('dragend', at));
            return mark; })()""")
        @test drag!(5, 3, 0.1) == "bt-todo-drop-before"
        @test rows_are("dragged before #3", ["Fix the flaky sidebar test", "Write the release notes", "  Of the dashboard",
                                             "  Collect the changes", "  Take screenshots"])
        @test drag!(5, 4, 0.5) == "bt-todo-drop-inside"
        @test rows_are("dragged back below #4", ["Fix the flaky sidebar test"; tree[1:4]])

        # ── another chat's agent adds below its own entry, and only there ───
        other = TK.new_chat(s; cwd = folder)
        TK.send_message(s, "remember the parser")
        @test TK.wait_for(s, "todo_add ran", completed("ta"); timeout = 120) == true
        @test TK.wait_for(s, "the user's #1 was refused", "($VP.querySelector('.bt-tool-msg[data-msg-id*=\"td\"] .bt-tool-status')?.textContent || '') === 'failed'"; timeout = 60) == true
        # The app's pane is kept mounted: it shows the change without a reload.
        name = basename(folder)
        with_chat = [["Fix the flaky sidebar test"; tree[1:4]]; [name, "  " * name, "    Speed up the parser"]]
        @test rows_are("the chat's to-do below project and chat", with_chat)
        TK.open_chat(s, app_pid)
        @test TK.eval_js(s, "$(row(6)).classList.contains('bt-todo-project') && $(row(6)).querySelector('.bt-todo-sub').textContent") == worker[]
        TK.screenshot(s, joinpath(tempdir(), "todo_app_list.png"))

        # The filter shows a match and what it is below.
        TK.set_input(s, ".bt-todo-filter", "4 s on the big")
        @test rows_are("filtered", with_chat[6:8])
        TK.set_input(s, ".bt-todo-filter", "")
        @test rows_are("no filter", with_chat)

        # Done, by the chat it belongs to: gone from the open list, with its entry.
        TK.open_chat(s, other)
        TK.send_message(s, "the parser is fast")
        @test TK.wait_for(s, "todo_done ran", completed("tf"); timeout = 60) == true
        @test rows_are("the finished to-do gone", with_chat[1:5])
        TK.open_chat(s, app_pid)
        TK.click(s, ".bt-todo-showdone")
        @test TK.wait_for(s, "shown as done", "$(row(8))?.classList.contains('bt-todo-item-done')"; timeout = 15) == true
        done_by = TK.eval_js(s, "$(row(8)).querySelector('.bt-todo-done-by').textContent")
        @test startswith(done_by, "by $name · ") && endswith(done_by, " · now 0.2 s")
        @test TK.eval_js(s, "$(row(8)).querySelector('.bt-todo-check').checked") == true
        TK.click(s, ".bt-todo-showdone")

        # ── Triage: the agent proposes, the user decides ────────────────────
        TK.click(s, ".bt-todo-tab[data-view=triage]")
        @test TK.wait_for(s, "#1 needs a priority", "$(card(1))?.textContent.includes('no priority')"; timeout = 5) == true
        @test TK.eval_js(s, "!$(card(2)) && !$(card(3))") == true      # has one; is a part of #1
        TK.click(s, ".bt-todo-head [data-do=triage]")
        @test TK.wait_for(s, "the request in the app chat",
            "($VP.querySelector('.bt-messages').textContent || '').includes('Triage my to-do list.')"; timeout = 20) == true
        proposal(id, action) = "$(card(id))?.querySelector('.bt-todo-suggestion[data-action=$action]')"
        @test TK.wait_for(s, "both proposals", "!!$(proposal(1, "priority")) && !!$(proposal(4, "drop"))"; timeout = 120) == true
        @test TK.eval_js(s, "$(proposal(1, "priority")).firstChild.textContent") == "Priority: normal · the release is next week"
        TK.screenshot(s, joinpath(tempdir(), "todo_app_triage.png"))
        TK.eval_js(s, "(() => { $(proposal(1, "priority")).querySelector('[data-do=accept]').click(); return true; })()")
        @test TK.wait_for(s, "#1 decided", "!$(card(1))"; timeout = 15) == true
        TK.eval_js(s, "(() => { $(proposal(4, "drop")).querySelector('[data-do=dismiss]').click(); return true; })()")
        @test TK.wait_for(s, "nothing left to decide", "$APP.querySelector('.bt-todo-empty')?.textContent === 'Nothing to decide.'"; timeout = 15) == true
        TK.click(s, ".bt-todo-tab[data-view=open]")
        @test rows_are("the dismissed one stays", with_chat[1:5])
        @test TK.eval_js(s, "$(row(1)).querySelector('.bt-todo-check').dataset.priority") == "normal"

        # ── "Start chat": the app chat's agent picks the folder ─────────────
        act!(2, "start")
        @test TK.wait_for(s, "todo_start_chat ran", completed("ts"); timeout = 120) == true
        @test TK.wait_for(s, "the new chat linked to #2", "!!$(row(2))?.querySelector('.bt-todo-chat')"; timeout = 20) == true
        @test TK.eval_js(s, "$(row(2)).querySelector('.bt-todo-chat').textContent") == "Fix the flaky sidebar test"
        new_pid = TK.eval_js(s, "$(row(2)).querySelector('.bt-todo-chat').dataset.value")
        @test new_pid != other
        # The link opens it: the prompt the agent wrote, told which item it is.
        TK.click(s, ".bt-todo-row[data-todo-id=\"2\"] .bt-todo-chat")
        @test TK.wait_for(s, "the new chat on screen",
            "$VP?.dataset.panePid === $(TK.json(new_pid))"; timeout = 30) == true
        @test TK.wait_for(s, "its prompt and answer", """(() => {
            const t = $VP.querySelector('.bt-messages').textContent || '';
            return t.includes('DO-THE-THING for the flaky test') && t.includes('to-do #2') &&
                   t.includes('WORKING ON IT'); })()"""; timeout = 60) == true
        @test TK.eval_js(s, "!$VP.querySelector('.bt-todo')") == true   # an ordinary chat

        # ── into the archive and back ───────────────────────────────────────
        TK.open_chat(s, app_pid)
        act!(4, "edit")
        TK.eval_js(s, "(() => { $(edit(4)).querySelector('[data-do=drop]').click(); return true; })()")
        @test rows_are("#4 removed with #5 below it", ["Fix the flaky sidebar test"; tree[1:2]])
        TK.click(s, ".bt-todo-tab[data-view=archive]")
        @test TK.wait_for(s, "both in the archive", "!!$(card(4)) && !!$(card(5))"; timeout = 15) == true
        @test TK.eval_js(s, "$(card(5)).querySelector('.bt-todo-crumb').textContent") == "Write the release notes › Take screenshots"
        TK.set_input(s, ".bt-todo-filter", "of the dash")
        @test TK.wait_for(s, "the archive searched", "!$(card(4)) && !!$(card(5))"; timeout = 15) == true
        TK.set_input(s, ".bt-todo-filter", "")
        @test TK.wait_for(s, "all of it again", "!!$(card(4))"; timeout = 15) == true
        TK.eval_js(s, "(() => { $(card(4)).querySelector('[data-do=restore]').click(); return true; })()")
        TK.click(s, ".bt-todo-tab[data-view=open]")
        @test rows_are("restored", ["Fix the flaky sidebar test"; tree[1:4]])

        # ── a phone: the list and the chat as two tabs, nothing cut off ─────
        phone = TK.emulate_phone(s) do
            sleep(1)
            TK.screenshot(s, joinpath(tempdir(), "todo_app_phone.png"))
            TK.eval_js(s, """(() => { const w = visualViewport.width, l = $APP.querySelector('.bt-todo');
                return [l.checkVisibility() && l.getBoundingClientRect().right <= w + 1,
                        [...l.querySelectorAll('.bt-todo-row, .bt-todo-tab, .bt-todo-input')].every(e => !e.checkVisibility() || e.getBoundingClientRect().right <= w + 1),
                        [...$APP.querySelectorAll('.bt-todo-split .bw-tab')].map(t => t.textContent.trim())]; })()""")
        end
        @test phone == [true, true, ["To-dos", "Chat"]]

        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
