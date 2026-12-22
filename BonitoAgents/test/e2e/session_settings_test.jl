@testitem "e2e:session_settings" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    # A prompt starting with "slow" keeps its turn running for a while.
    agent(p) = startswith(p, "slow") ? [TK.text("Received: $p"), TK.delay(4000), TK.end_turn()] :
                                       [TK.text("Received: $p")]
    s = TK.dev_server(; session_config = true, agent)
    pane = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    picker(category) = "[...$pane.querySelectorAll('.bt-msearch')].find(w => w.querySelector('.bt-msearch-trigger')?.textContent.trim().startsWith('$category:'))"
    choices = "[...($(picker("model")))?.querySelectorAll('.bt-msearch-item') ?? []].map(e => e.textContent.trim())"
    pick(category, value) = TK.eval_js(s, "($(picker(category))).querySelector('.bt-msearch-trigger').click(); " *
        "[...($(picker(category))).querySelectorAll('.bt-msearch-item')].find(e => e.textContent.trim().toLowerCase() === $(repr(lowercase(value)))).click()")
    reply(text) = "$pane.querySelector('.bt-messages').textContent.includes($(repr("Received: " * text * " (effective permissions: full)")))"
    try
        TK.open_browser(s)
        TK.new_chat(s; title = "Confirmed session settings")
        @test TK.wait_for(s, "first provider model choices", "JSON.stringify($choices) === '[\"Alpha\",\"Beta\"]'"; timeout = 60)
        pick("model", "Beta")
        pick("permissions", "Full access")
        TK.send_message(s, "immediately after choosing full access")
        @test TK.wait_for(s, "prompt waits for full access confirmation", reply("immediately after choosing full access"); timeout = 30)

        # Switch while the old model choice is persisted. The new provider has
        # different model ids, and starts in auto-review until settings settle.
        TK.switch_agent(s, "Mock Agent 2")
        @test TK.wait_for(s, "new provider replaces all model choices", "JSON.stringify($choices) === '[\"Gamma\",\"Delta\"]'"; timeout = 60)
        TK.send_message(s, "first prompt on the new agent")
        @test TK.wait_for(s, "first new-agent prompt uses saved permissions", reply("first prompt on the new agent"); timeout = 30)
        @test TK.eval_js(s, "($(picker("model"))).querySelector('.bt-msearch-value').textContent === 'Gamma'")
        # The saved model was the first agent's: the transcript says what the
        # chat uses instead, and survives the reload below.
        note = "[...$pane.querySelectorAll('.bt-summary-note')].some(e => e.textContent.includes(" *
            "'saved model “beta” is not one Mock Agent 2 offers, so it uses “Gamma”'))"
        @test TK.wait_for(s, "the chat says the saved model is not offered", note; timeout = 30)
        @test TK.eval_js(s, "JSON.stringify($choices) === '[\"Gamma\",\"Delta\"]'")
        TK.reload!(s)
        @test TK.wait_for(s, "new choices survive reload", "JSON.stringify($choices) === '[\"Gamma\",\"Delta\"]'"; timeout = 30)
        @test TK.wait_for(s, "the note survives reload", note; timeout = 30)

        # A mode picked while a turn runs applies from the next turn, as with
        # Codex, whose guardian reviews went on after a switch to Full access
        # (2026-12-21). The header says so until the turn ends.
        status = "$pane.querySelector('.bt-header-status').textContent"
        busy = "$pane.querySelector('.bt-busy').classList.contains('bt-busy-active')"
        says(text) = "$pane.querySelector('.bt-messages').textContent.includes($(repr(text)))"
        TK.send_message(s, "slow turn")
        @test TK.wait_for(s, "the slow turn runs", busy; timeout = 30)
        pick("permissions", "Auto review")
        @test TK.wait_for(s, "the header says when the new mode applies",
            "$status.includes('Auto review applies from') && $status.includes('next turn')"; timeout = 10)
        @test TK.wait_for(s, "the running turn kept its mode", says("Received: slow turn (effective permissions: full)"); timeout = 30)
        @test TK.wait_for(s, "the note goes with the turn", "!($busy) && $status === ''"; timeout = 30)
        TK.send_message(s, "after the switch")
        @test TK.wait_for(s, "the next turn has the new mode", says("Received: after the switch (effective permissions: review)"); timeout = 30)
        # Picked while no turn runs, a mode applies at once and needs no note.
        @test TK.wait_for(s, "idle again", "!($busy)"; timeout = 30)
        pick("permissions", "Full access")
        sleep(1.0)
        @test TK.eval_js(s, "$status === ''")
        TK.screenshot(s, joinpath(tempdir(), "bonitoagents-confirmed-session-settings.png"))
        @test isempty(TK.js_errors(s))
    finally
        close(s)
    end
end
