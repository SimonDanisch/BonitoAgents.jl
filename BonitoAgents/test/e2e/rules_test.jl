# ⋯ → Rules: the rules a chat's agent follows, from a real worker. The project
# develops a package in dev/ with an AGENTS.md: the agent is told that packages
# are in dev/, never the text of their rules. A rule saved for the folder is there when the
# dialog opens again and is part of what the agent is told.
@testitem "e2e:rules" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    s = SharedServer.server()
    pid = TK.new_chat(s)
    # The project has a dev checkout with rules of its own, as on the user's worker.
    root = s.h.state.projects[][pid].worker_path
    mkpath(joinpath(root, "dev", "Mantle"))
    write(joinpath(root, "dev", "Mantle", "AGENTS.md"), "MANTLE RULE: never specialize to a backend.")

    pane = "document.querySelector('.bt-chatpane[data-pane-pid=\"$pid\"]')"
    # A closed dialog stays in the page, hidden: the open one is the visible one.
    dialog = "[...document.querySelectorAll('.bt-rules-dialog')].find(d => d.offsetParent !== null)"
    preview = "($dialog?.querySelector('.bt-rules-preview pre')?.textContent || '')"
    function open_rules()
        TK.eval_js(s, "(() => { const m = $pane.querySelector('.bt-header-menu'); " *
            "if (!m.classList.contains('bw-menu-open')) m.querySelector('.bw-menu-trigger').click(); " *
            "m.querySelector('.bt-header-rules').click(); return true; })()")
        TK.wait_for(s, "the Rules dialog", "!!$dialog && $dialog.offsetParent !== null"; timeout = 30)
    end
    @test open_rules() == true
    @test TK.wait_for(s, "where the packages are, from the worker",
        "$preview.includes('The packages it develops are in `dev/`')"; timeout = 30) == true
    @test TK.eval_js(s, "!$preview.includes('Mantle') && !$preview.includes('MANTLE RULE')")

    folder = "$dialog.querySelector('.bt-rules-folder')"
    TK.eval_js(s, "(() => { const t = $folder; t.value = 'FOLDER RULE: run the tests before pushing.'; " *
        "t.closest('.bt-rules-block').querySelector('.bt-rules-save').click(); return true; })()")
    @test TK.wait_for(s, "saved", "$folder.closest('.bt-rules-block').querySelector('.bt-rules-status')" *
        ".textContent.startsWith('Saved')"; timeout = 30) == true

    # Closed and opened again: the saved rule, and the agent is told it.
    TK.eval_js(s, "$dialog.closest('.bw-modal-card').querySelector('.bw-modal-close').click()")
    @test TK.wait_for(s, "the dialog closed", "!$dialog || $dialog.offsetParent === null"; timeout = 30) == true
    @test open_rules() == true
    @test TK.wait_for(s, "the folder's rule again",
        "$folder.value === 'FOLDER RULE: run the tests before pushing.' && " *
        "$preview.includes('FOLDER RULE: run the tests before pushing.')";
        timeout = 30) == true
    # Closed, so no later item on the shared server finds it open.
    TK.eval_js(s, "$dialog.closest('.bw-modal-card').querySelector('.bw-modal-close').click()")
    @test TK.wait_for(s, "the dialog closed at the end", "!$dialog || $dialog.offsetParent === null"; timeout = 30) == true
end

# bt_rules: the user states a rule, the agent proposes it, and the user accepts
# it on the card the call draws. The card is open by itself and shows the whole
# rule. It is then one of their rules, and the card still says so after a reload.
@testitem "e2e:rules_proposal" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    s = SharedServer.server()
    # Longer than a line, with a path that has no place to break.
    RULE = "Never push without asking. " * "Before a design changes, read what was decided. "^6 *
           "See `dev/" * "a_folder_with_a_long_name/"^12 * "DECISIONS.md`."
    s.agent_fn[] = msg -> occursin("remember", msg) ?
        Any[TK.mcp_call("bt_rules"; real_process = true, id = "rule-1", action = "propose",
                        scope = "user", rule = RULE), TK.end_turn()] :
        Any[TK.text("ok"), TK.end_turn()]
    pid = TK.new_chat(s)
    pane = "document.querySelector('.bt-chatpane[data-pane-pid=\"$pid\"]')"
    card = "$pane?.querySelector('.bt-tool-msg[data-msg-id=\"rule-1\"]')"
    proposal = "$card?.querySelector('.bt-rule-proposal')"
    TK.send_message(s, "remember: never push without asking")
    @test TK.wait_for(s, "the proposal card", "!!$proposal && !!$proposal.querySelector('.bt-rule-accept')";
                      timeout = 90, describe = "$card?.textContent") == true
    @test TK.eval_js(s, "$proposal.querySelector('.bt-rule-text').textContent") == RULE
    # All of it can be read: no line runs out of the card, and nothing is cut off below.
    @test TK.eval_js(s, """(() => {
        const range = document.createRange();
        range.selectNodeContents($proposal.querySelector('.bt-rule-text'));
        const text = range.getBoundingClientRect(), card = $card.getBoundingClientRect();
        return text.height > 40 && text.left >= card.left && text.right <= card.right &&
               text.top >= card.top && text.bottom <= card.bottom;
    })()""") == true
    @test TK.eval_js(s, "$card.querySelector('.bt-tool-summary').textContent") == "a rule for you to decide on"
    TK.eval_js(s, "$proposal.querySelector('.bt-rule-accept').click()")
    @test TK.wait_for(s, "accepted", "($proposal?.querySelector('.bt-rule-decided')?.textContent || '')" *
                      ".startsWith('Added to your rules')"; timeout = 30) == true

    # It is one of the user's rules now.
    TK.eval_js(s, "(() => { const m = $pane.querySelector('.bt-header-menu'); " *
        "if (!m.classList.contains('bw-menu-open')) m.querySelector('.bw-menu-trigger').click(); " *
        "m.querySelector('.bt-header-rules').click(); return true; })()")
    # This chat's dialog: one a test before left open in its own chat pane
    # still counts as visible.
    open_dialog = "[...$pane.querySelectorAll('.bt-rules-dialog')].find(d => d.offsetParent !== null)"
    mine = "$open_dialog?.querySelector('.bt-rules-user')"
    @test TK.wait_for(s, "the rule in the user's rules",
        "($mine?.value || '').includes('Never push without asking.')"; timeout = 30,
        describe = "$mine === null || $mine === undefined ? 'no user rules editor' : $mine.value.slice(-300)") == true
    TK.eval_js(s, "$open_dialog.closest('.bw-modal-card').querySelector('.bw-modal-close').click()")

    # After a reload the card shows the decision, not the buttons again.
    TK.reload!(s)
    TK.open_chat(s, pid)
    @test TK.wait_for(s, "the decided card after a reload",
        "($proposal?.querySelector('.bt-rule-decided')?.textContent || '').startsWith('Added to your rules') && " *
        "!$proposal.querySelector('.bt-rule-accept')"; timeout = 60) == true
end
