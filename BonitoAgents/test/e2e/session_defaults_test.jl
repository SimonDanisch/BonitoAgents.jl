# Session defaults per agent (2026-12-14). There used to be one set of defaults,
# picked from whichever agent reported its choices last, so a Claude model could
# not be told apart from a Codex one, and a default the agent did not list
# verbatim was skipped without a word. Settings now has a row per agent, and a new
# chat starts on its agent's own default.
@testitem "e2e:session_defaults" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    # The two mock agents list different models: Alpha/Beta and Gamma/Delta.
    s = TK.dev_server(; session_config = true, agent = p -> [TK.text("Received: $p")])
    pane = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    picker(root, category) = "[...(($(root))?.querySelectorAll('.bt-msearch') ?? [])]" *
        ".find(w => w.querySelector('.bt-msearch-trigger')?.textContent.trim().startsWith('$(category):'))"
    value(root, category) = "($(picker(root, category)))?.querySelector('.bt-msearch-value')?.textContent"
    chat_model = value(pane, "model")
    row(agent) = "[...document.querySelectorAll('.bt-defaults-bar')]" *
        ".find(r => r.querySelector('.bt-defaults-agent')?.textContent === $(repr(agent)))"
    function pick_default(agent, category, choice)
        p = picker(row(agent), category)
        TK.eval_js(s, "($(p)).querySelector('.bt-msearch-trigger').click(); " *
            "[...($(p)).querySelectorAll('.bt-msearch-item')].find(e => e.textContent.trim() === $(repr(choice))).click(); true")
    end
    try
        TK.open_browser(s)
        # Each agent reports its own choices once a chat runs on it.
        TK.new_chat(s; title = "First agent")
        @test TK.wait_for(s, "the first agent's model", "$(chat_model) === 'Alpha'"; timeout = 60)
        TK.switch_agent(s, "Mock Agent 2")
        @test TK.wait_for(s, "the second agent's model", "$(chat_model) === 'Gamma'"; timeout = 60)

        # Settings: a row per agent, each with its own choices.
        TK.to_settings(s)
        @test TK.wait_for(s, "a defaults row per agent",
            "!!($(picker(row("Mock Agent"), "model"))) && !!($(picker(row("Mock Agent 2"), "model")))"; timeout = 30)
        pick_default("Mock Agent", "model", "Beta")
        @test TK.wait_for(s, "the first agent's default", "$(value(row("Mock Agent"), "model")) === 'Beta'"; timeout = 30)
        pick_default("Mock Agent 2", "model", "Delta")
        @test TK.wait_for(s, "the second agent's default", "$(value(row("Mock Agent 2"), "model")) === 'Delta'"; timeout = 30)
        @test TK.eval_js(s, "$(value(row("Mock Agent"), "model")) === 'Beta'")

        # A new chat starts on its agent's default, and on the other agent on that one's.
        TK.new_chat(s; title = "Defaults apply")
        @test TK.wait_for(s, "the first agent's default in a new chat", "$(chat_model) === 'Beta'"; timeout = 60)
        TK.switch_agent(s, "Mock Agent 2")
        @test TK.wait_for(s, "the second agent's default after the switch", "$(chat_model) === 'Delta'"; timeout = 60)
        TK.send_message(s, "on the second agent's default")
        @test TK.wait_for(s, "a reply", "$(pane).querySelector('.bt-messages').textContent.includes('Received: on the second agent')";
            timeout = 30)
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
