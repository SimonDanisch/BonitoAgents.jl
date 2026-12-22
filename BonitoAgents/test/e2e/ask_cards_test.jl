# What the agent asks the user (a permission request, an AskUserQuestion form)
# shows as a card in every view of the chat, also one opened after the
# question was asked: a reload, another tab, the phone. Such a view used to get
# only the tool row ("Asking for your input") and no card to answer (2026-12),
# because these cards went out once as they were asked, while password prompts
# and app loads were sent again to every view that opened.
@testitem "e2e:ask_cards" setup = [SharedServer] tags = [:e2e] begin
    S = SharedServer
    s = S.server()
    TK = S.TK
    s.agent_fn[] = p -> if startswith(p, "permission")
        [TK.text("Asking for permission"),
         TK.ask_permission("Run the deploy script?", [("allow", "Allow", "allow_once"), ("deny", "Deny", "reject_once")]),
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
