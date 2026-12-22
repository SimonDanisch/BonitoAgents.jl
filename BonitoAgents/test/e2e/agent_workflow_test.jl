@testitem "e2e:agent_workflow" setup = [SharedServer] tags = [:e2e] begin
    s = SharedServer.server()
    TK = SharedServer.TK
    # The real worker MCP process answers: the index of the manual, then a topic.
    s.agent_fn[] = _ -> [TK.mcp_call("bt_help"; id="workflow-index", real_process=true),
        TK.mcp_call("bt_help"; id="workflow-help", topic="workflow", real_process=true),
        TK.text("Workflow read"), TK.end_turn()]
    try
        TK.new_chat(s; title="Discover BonitoAgents workflow")
        TK.send_message(s, "Read the BonitoAgents workflow")
        card(id) = "document.querySelector('.bt-chatpane[aria-hidden=false] .bt-tool-msg[data-msg-id*=$(id)]')"
        for id in ("workflow-index", "workflow-help")
            @test TK.wait_for(s, "worker MCP returned $(id)",
                "!!$(card(id)) && $(card(id)).querySelector('.bt-tool-status')?.textContent === 'completed'"; timeout=90)
            TK.eval_js(s, "$(card(id)).querySelector('.bt-tool-header').click(); true")
        end
        missing(id, words) = "['" * join(words, "', '") * "'].filter(t => !$(card(id)).innerText.includes(t))"
        index_words = ["bt_julia_wait", "background", "bt_help(topic)"]
        @test TK.wait_for(s, "the index starts with the core instructions",
            "$(missing("workflow-index", index_words)).length === 0";
            timeout=20, describe = "'missing ' + $(missing("workflow-index", index_words)).join(', ')") == true
        workflow_words = ["BonitoProgress.progress", "./src/app.jl", "bt_sync_folder"]
        @test TK.wait_for(s, "the workflow topic has progress, file links and transfers",
            "$(missing("workflow-help", workflow_words)).length === 0";
            timeout=20, describe = "'missing ' + $(missing("workflow-help", workflow_words)).join(', ')") == true
        TK.screenshot(s, joinpath(tempdir(), "bonitoagents-workflow-help.png"))
        @test isempty(TK.js_errors(s))
    finally
        s.agent_fn[] = SharedServer.default_agent
    end
end
