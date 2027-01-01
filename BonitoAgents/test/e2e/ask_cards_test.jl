# What the agent asks the user (a permission request, an AskUserQuestion form)
# shows as a card in every view of the chat, also one opened after the
# question was asked: a reload, another tab, the phone. Such a view used to get
# only the tool row ("Asking for your input") and no card to answer (2026-12),
# because these cards went out once as they were asked, while password prompts
# and app loads were sent again to every view that opened.
#
# A form with several questions shows each one whole: what it asks, its options
# with their explanations, and its own free-text field. Those fields all stood
# at the bottom of the card, below the last question, and the explanations were
# missing (2026-12).
@testitem "e2e:ask_cards" setup = [SharedServer] tags = [:e2e] begin
    S = SharedServer
    s = S.server()
    TK = S.TK
    s.agent_fn[] = p -> if startswith(p, "permission")
        [TK.text("Asking for permission"),
         TK.ask_permission("Run the deploy script?", [("allow", "Allow", "allow_once"), ("deny", "Deny", "reject_once")]),
         TK.end_turn()]
    elseif startswith(p, "form")
        [TK.text("Asking three questions"), TK.ask_question([
             (; header = "Timing", question = "When should a break start?", multi = false, choices = [
                 "Work hours" => "Breaks come at set times of the day.",
                 "Active time" => "Breaks come after the minutes you were active."]),
             (; header = "Extras", question = "What should a break show?", multi = true, choices = [
                 "Clock" => "The time left, large.", "Cat" => "A cat to play with."]),
             (; header = "Name", question = "What should it be called?", multi = false,
                 choices = ["Breaks", "Pause"])]),
         TK.end_turn()]
    elseif startswith(p, "question")
        [TK.text("Asking a question"), TK.ask_question("Which color?", ["Red", "Blue"]), TK.end_turn()]
    else
        [TK.text("ok")]
    end
    PANE = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
    card(cls) = "$PANE.querySelector('.$cls')"
    button(cls, label) = "[...$PANE.querySelectorAll('.$cls button')].find(b => b.textContent.trim() === $(repr(label)))"
    says(text) = "$PANE.querySelector('.bt-messages').textContent.includes($(repr(text)))"
    idle = "!$PANE.querySelector('.bt-busy').classList.contains('bt-busy-active')"
    try
        TK.new_chat(s; title = "Ask cards")

        TK.send_message(s, "question please")
        @test TK.wait_for(s, "the question card", "!!$(card("bt-question-card"))"; timeout = 30)
        @test TK.eval_js(s, "$(card("bt-question-card")).textContent.includes('Which color?')")
        # A view opened now has the card too, and can answer it.
        TK.reload!(s)
        @test TK.wait_for(s, "the question card after a reload", "!!$(button("bt-question-card", "Blue"))"; timeout = 30)
        @test TK.eval_js(s, "$PANE.querySelectorAll('.bt-question-card').length") == 1
        TK.eval_js(s, "$(button("bt-question-card", "Blue")).click(); true")
        @test TK.wait_for(s, "the agent got the answer",
            says("Answer: {") * " && " * says("\"question_0\":\"Blue\"") * " && " * says("\"accept\"") * " && $idle"; timeout = 30)
        @test TK.wait_for(s, "the answered card goes", "!$(card("bt-question-card"))"; timeout = 10)
        # Answered, it is not shown again.
        TK.reload!(s)
        @test TK.wait_for(s, "the chat after a reload", says("Answer: {"); timeout = 30)
        sleep(1.0)
        @test TK.eval_js(s, "!$(card("bt-permission-card"))")

        TK.send_message(s, "form please")
        field(i) = "$PANE.querySelectorAll('.bt-question-card .bt-question-field')[$(i - 1)]"
        option(i, label) = "[...$(field(i)).querySelectorAll('button')].find(b => b.querySelector('.bt-question-label').textContent === $(repr(label)))"
        type(i, text) = "(() => { const e = $(field(i)).querySelector('input'); e.focus(); e.value = $(repr(text)); " *
                        "e.dispatchEvent(new Event('input', { bubbles: true })); return true; })()"
        enter(i) = "$(field(i)).querySelector('input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); true"
        @test TK.wait_for(s, "the form", "!!$(card("bt-question-card"))"; timeout = 30)
        @test TK.eval_js(s, "$PANE.querySelectorAll('.bt-question-field').length") == 3
        # Every question stands with its own options and its own field.
        for (i, asks, says_what) in ((1, "When should a break start?", "Breaks come after the minutes you were active."),
                                     (2, "What should a break show?", "A cat to play with."),
                                     (3, "What should it be called?", "Pause"))
            @test TK.eval_js(s, "$(field(i)).textContent.includes($(repr(asks)))")
            @test TK.eval_js(s, "$(field(i)).textContent.includes($(repr(says_what)))")
            @test TK.eval_js(s, "$(field(i)).querySelectorAll('input').length") == 1
        end
        TK.screenshot(s, joinpath(tempdir(), "ask_form.png"))
        # Enter goes on to the next question that has no answer yet.
        TK.eval_js(s, type(1, "after lunch"))
        TK.eval_js(s, enter(1))
        @test TK.eval_js(s, "document.activeElement === $(field(2)).querySelector('input')")
        TK.eval_js(s, "$(option(1, "Active time")).click(); true")
        TK.eval_js(s, "$(option(2, "Clock")).click(); $(option(2, "Cat")).click(); $(option(2, "Clock")).click(); true")
        @test TK.eval_js(s, "$(option(2, "Clock")).getAttribute('aria-pressed') === 'false' && $(option(2, "Cat")).getAttribute('aria-pressed') === 'true'")
        TK.eval_js(s, type(3, "Siesta"))
        @test TK.eval_js(s, "!!$(card("bt-question-card"))")
        TK.eval_js(s, enter(3))
        @test TK.wait_for(s, "the agent got every answer",
            join(says.(["\"question_0\":\"Active time\"", "\"question_0_custom\":\"after lunch\"",
                        "\"question_1\":[\"Cat\"]", "\"question_2_custom\":\"Siesta\""]), " && ") * " && $idle"; timeout = 30)
        @test TK.wait_for(s, "the answered form goes", "!$(card("bt-question-card"))"; timeout = 10)

        TK.send_message(s, "permission please")
        @test TK.wait_for(s, "the permission card", "!!$(button("bt-permission-card", "Allow"))"; timeout = 30)
        TK.reload!(s)
        @test TK.wait_for(s, "the permission card after a reload", "!!$(button("bt-permission-card", "Allow"))"; timeout = 30)
        @test TK.eval_js(s, "$(card("bt-permission-card")).textContent.includes('Run the deploy script?')")
        TK.eval_js(s, "$(button("bt-permission-card", "Allow")).click(); true")
        @test TK.wait_for(s, "the agent got the permission",
            says("\"optionId\":\"allow\"") * " && " * says("\"selected\"") * " && $idle"; timeout = 30)
        @test TK.wait_for(s, "the answered permission card goes", "!$(card("bt-permission-card"))"; timeout = 10)
        @test isempty(TK.js_errors(s))
    finally
        s.agent_fn[] = S.default_agent
    end
end
