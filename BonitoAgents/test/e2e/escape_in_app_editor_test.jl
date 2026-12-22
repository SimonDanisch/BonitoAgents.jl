
# ESC anywhere stops the agent's turn, but not in a field the user types in
# other than the composer: Monaco, and since 2026-11-16 any contentEditable in
# an app's pane (a draft's text in Community) and any other input, such as the
# sidebar's search. There ESC leaves the field; it used to stop the agent and
# pause the chat's queue as well.
#
# Nor in an app shown in the chat that uses ESC itself (2026-12-21): a file
# explorer closing its menu or its maximized preview stopped the turn, because
# the chat heard ESC before the app did. An app that leaves ESC alone still
# stops the turn with it. Files dropped on an app's own drop zone stay the
# app's: they reached the chat's composer as attachments as well.
@testitem "e2e:escape_in_app_editor" setup = [SharedServer] tags = [:e2e] begin
    S = SharedServer
    s = S.server()
    TK = S.TK

    env = abspath(joinpath(@__DIR__, "..", "evalenv"))
    app = """
        using Bonito
        App() do
            menu = DOM.div("menu open"; class = "esc-menu", tabindex = "0",
                onkeydown = js"e => { if (e.key === 'Escape') { e.preventDefault(); e.target.textContent = 'menu closed'; } }")
            zone = DOM.div("drop here"; class = "esc-drop",
                ondragover = js"e => e.preventDefault()",
                ondrop = js"e => { e.preventDefault(); e.target.textContent = 'got ' + e.dataTransfer.files[0].name; }")
            DOM.div(DOM.div("edit me"; class = "esc-editor", contenteditable = "true"),
                    menu, zone, DOM.div("plain"; class = "esc-plain", tabindex = "0"))
        end"""
    s.agent_fn[] = _ -> [TK.bt_eval(app; env_path = env, id = "esc-app"), TK.text("still working"),
                         TK.delay(60000), TK.end_turn()]
    PANE = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    in_app(cls) = "$PANE.querySelector('.$cls')"
    EDITOR = in_app("esc-editor")
    BUSY = "!!document.querySelector('.bt-busy.bt-busy-active')"
    CHIPS = "$PANE.querySelectorAll('.bt-attachments .bt-attachment-remove').length"
    # A file dragged from the desktop onto `target`, as the browser delivers it.
    drop_on(target) = TK.eval_js(s, """(() => {
        const dt = new DataTransfer();
        dt.items.add(new File(['dropped'], 'dropped.txt', {type: 'text/plain'}));
        const el = $target;
        el.dispatchEvent(new DragEvent('dragover', {bubbles: true, cancelable: true, dataTransfer: dt}));
        const highlighted = !!document.querySelector('.bt-drag-over');
        el.dispatchEvent(new DragEvent('drop', {bubbles: true, cancelable: true, dataTransfer: dt}));
        return highlighted; })()""")
    try
        TK.new_chat(s; title = "EscEditor")
        TK.send_message(s, "show an editor")
        @test TK.wait_for(s, "the app's editor", "!!$EDITOR"; timeout = 180) == true
        @test TK.wait_for(s, "the turn running", BUSY; timeout = 60) == true

        # The app's drop zone takes the file; the composer gets nothing, and
        # the chat does not light up as a drop target over it.
        @test drop_on(in_app("esc-drop")) == false
        @test TK.wait_for(s, "the app got the file", "$(in_app("esc-drop")).textContent === 'got dropped.txt'"; timeout = 10) == true
        @test TK.eval_js(s, CHIPS) == 0
        # Anywhere else in the app, a drop is the chat's, as before.
        @test drop_on(in_app("esc-plain")) == true
        @test TK.wait_for(s, "the chat attached the file", "$CHIPS === 1"; timeout = 10) == true
        TK.eval_js(s, "$PANE.querySelector('.bt-attachments .bt-attachment-remove').click(); true")
        @test TK.wait_for(s, "the attachment removed", "$CHIPS === 0"; timeout = 10) == true

        TK.eval_js(s, "$EDITOR.focus(); true")
        @test TK.eval_js(s, "document.activeElement === $EDITOR") == true
        TK.press_key!(s, "Escape")
        # The app's menu closes with ESC, and the turn goes on.
        TK.eval_js(s, "$(in_app("esc-menu")).focus(); true")
        TK.press_key!(s, "Escape")
        @test TK.wait_for(s, "the app's menu closed", "$(in_app("esc-menu")).textContent === 'menu closed'"; timeout = 10) == true
        # Nor does the sidebar's search: its ESC clears it.
        TK.set_input(s, ".bt-side-search", "esc")
        @test TK.eval_js(s, "document.activeElement === document.querySelector('.bt-side-search')") == true
        TK.press_key!(s, "Escape")
        window = 3.0
        sleep(window)
        @test TK.eval_js(s, BUSY) == true
        @test TK.eval_js(s, "document.querySelector('.bt-side-search').value") == ""

        # ESC in a part of the app that has no use for it still stops the
        # turn, and faster than the window above: had any ESC before cancelled,
        # the turn would have ended inside it.
        TK.eval_js(s, "$(in_app("esc-plain")).focus(); true")
        @test TK.eval_js(s, "document.activeElement === $(in_app("esc-plain"))") == true
        t = time()
        TK.press_key!(s, "Escape")
        @test TK.wait_for(s, "ESC elsewhere stops the turn", "!$BUSY"; timeout = 20) == true
        @test time() - t < window
        @test isempty(TK.js_errors(s))
    finally
        s.agent_fn[] = S.default_agent
    end
end
