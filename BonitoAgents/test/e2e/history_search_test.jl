# bt_history from a real chat. The agent's call goes through the chat's own
# BonitoMCP process and control channel, so the server knows which chat asks.
# Until the user turns on "Search other chats" in that chat's ⋯ menu, a search
# sees only the chat itself; then also the user's other chats, except one the
# user marked private.
@testitem "e2e:history_search" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    function agent(prompt)
        id = replace(prompt, " " => "-")
        startswith(prompt, "search ") &&
            return [TK.mcp_call("bt_history"; real_process = true, id, action = "search", query = "orchid"),
                    TK.end_turn()]
        return [TK.text("Noted: $prompt"), TK.end_turn()]
    end
    s = TK.dev_server(; agent)
    pane = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    card(id) = "[...$pane.querySelectorAll('.bt-tool-msg[data-msg-id=\"$id\"]')].at(-1)"
    # The finished card's body, expanded once.
    body(id) = """(() => {
        const c = $(card(id));
        if (!c || !['completed', 'failed'].includes(c.querySelector('.bt-tool-status')?.textContent)) return null;
        const h = c.querySelector('.bt-tool-header');
        if (h && !c.dataset.probeExpanded) { c.dataset.probeExpanded = '1'; if (h.dataset.expanded !== 'true') h.click(); return null; }
        const t = c.querySelector('.bt-tool-body')?.innerText || '';
        return t.includes('"chats_searched"') ? t : null;
    })()"""
    function search(prompt)
        TK.send_message(s, prompt)
        id = replace(prompt, " " => "-")
        TK.wait_for(s, "the result of $prompt", "$(body(id)) !== null"; timeout = 90,
                    describe = "$(card(id))?.textContent")
        return TK.eval_js(s, body(id))
    end
    function switch!(hook, on)
        TK.eval_js(s, "(() => { const m = $pane.querySelector('.bt-header-menu'); " *
            "if (!m.classList.contains('bw-menu-open')) m.querySelector('.bw-menu-trigger').click(); " *
            "m.querySelector('.$hook').click(); return true; })()")
        TK.wait_for(s, "$hook is $(on ? "on" : "off")",
            "$pane.querySelector('.$hook').classList.contains('bt-cap-on') === $on && " *
            "!$pane.querySelector('.$hook').classList.contains('bt-cap-busy')"; timeout = 30)
    end
    try
        TK.open_browser(s)
        notes = TK.new_chat(s)
        TK.send_message(s, "the orchid project lives on Bosgame")
        @test TK.wait_for(s, "the note is answered",
            "$pane.textContent.includes('Noted: the orchid project')"; timeout = 60) == true
        searcher = TK.new_chat(s)
        @test TK.eval_js(s, "!$pane.querySelector('.bt-header-history').classList.contains('bt-cap-on')")

        off = search("search off")
        @test occursin("Search other chats", off)            # says why it found nothing
        @test !occursin("Bosgame", off)

        switch!("bt-header-history", true)
        on = search("search on")
        @test occursin("project lives on Bosgame", on)
        @test occursin("\"chat\": \"$(notes)\"", on)
        @test !occursin("Search other chats", on)

        # The notes chat goes private: the searcher's switch no longer reaches it.
        TK.open_chat(s, notes)
        switch!("bt-header-private", true)
        TK.open_chat(s, searcher)
        hidden = search("search private")
        @test !occursin(notes, hidden)
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
