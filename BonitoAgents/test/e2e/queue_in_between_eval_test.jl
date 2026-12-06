# A message sent while an eval runs goes "in between", the composer's default.
# Claude Code takes it in only after the running eval returns, so the eval it
# asks for finds the env free. The mock agent used to start such a prompt at
# once, and its eval failed with "run rN is still running in this env".
@testitem "e2e:queue_in_between_eval" setup = [SharedServer] tags = [:e2e] begin
    TK = SharedServer.TK
    s = SharedServer.server()
    env = abspath(joinpath(@__DIR__, "..", "evalenv"))
    eval_for(id, code) = Any[TK.bt_eval(code; env_path = env, id), TK.end_turn()]
    s.agent_fn[] = msg -> if occursin("warm up", msg)
        eval_for("ib-warm", "1 + 1")
    elseif occursin("slow eval", msg)
        eval_for("ib-slow", "println(\"SLOW\" * \"STARTED\"); sleep(6); \"SLOW\" * \"DONE\"")
    elseif occursin("quick eval", msg)
        eval_for("ib-quick", "\"QUICK\" * \"DONE\"")
    else
        Any[TK.text("unexpected prompt: " * msg), TK.end_turn()]
    end
    pid = TK.new_chat(s)
    pane = "document.querySelector('.bt-chatpane[data-pane-pid=\"$pid\"]')"
    card(id) = "$pane?.querySelector('.bt-tool-msg[data-msg-id=\"$id\"]')"
    status(id) = "($(card(id))?.querySelector('.bt-tool-status')?.textContent || '')"
    ended(id) = "['completed','failed'].includes($(status(id)))"
    # Bodies render on expand: expand once, then read.
    shows(id, text) = """(() => {
        const c = $(card(id)); if (!c) return false;
        const h = c.querySelector('.bt-tool-header');
        if (h && !c.dataset.probeExpanded && h.dataset.expanded !== 'true') {
            c.dataset.probeExpanded = '1'; h.click(); return false; }
        return (c.querySelector('.bt-tool-body')?.innerText || '').includes($(repr(text))); })()"""

    # The env's session is up before the slow eval, so that eval's run is
    # registered from its first moment; on a cold session the second eval could
    # get in while the first still waited for its session.
    TK.send_message(s, "warm up")
    @test TK.wait_for(s, "the env is up", ended("ib-warm"); timeout = 240) == true
    TK.send_message(s, "slow eval")
    @test TK.wait_for(s, "the slow eval runs", "$(shows("ib-slow", "SLOWSTARTED")) && !$(ended("ib-slow"))"; timeout = 60) == true
    TK.send_message(s, "quick eval")
    @test TK.wait_for(s, "the slow eval ends", ended("ib-slow"); timeout = 60) == true
    @test TK.wait_for(s, "the quick eval ends", ended("ib-quick"); timeout = 60) == true
    @test TK.eval_js(s, status("ib-slow")) == "completed"
    @test TK.eval_js(s, status("ib-quick")) == "completed"
    @test TK.wait_for(s, "the slow result", shows("ib-slow", "SLOWDONE"); timeout = 30) == true
    @test TK.wait_for(s, "the quick result", shows("ib-quick", "QUICKDONE"); timeout = 30) == true
end
