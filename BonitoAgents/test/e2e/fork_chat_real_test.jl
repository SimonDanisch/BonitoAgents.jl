# A forked chat against the REAL Claude Code agent. `fork_chat_test.jl` proves
# with the mock what the fork's agent is sent. What only a real agent can show is
# that it makes use of it: its context starts empty, and asked about something
# said in the original it looks that up with `bt_history`. The fork's session is
# also restarted while it is still empty, which Claude Code has no transcript of.
#
# Opt-in (`BT_REAL_AGENT=1`), like the other real-agent items: it needs
# `claude-agent-acp`, an authenticated Claude account, and spends real tokens.
@testitem "e2e:fork_chat_real" setup = [SharedServer] tags = [:e2e, :real] begin
    TK = SharedServer.TK
    BA = TK.BT

    if get(ENV, "BT_REAL_AGENT", "") != "1"
        @info "e2e:fork_chat_real skipped: set BT_REAL_AGENT=1 (needs claude-agent-acp + an authenticated Claude account)"
        @test true
    else
        pane = "document.querySelector('.bt-chatpane[aria-hidden=false]')"
        last_reply = "([...$pane.querySelectorAll('.bt-agent-msg')].at(-1)?.innerText ?? '')"
        s = TK.dev_server(mock = false)
        cwd = mktempdir()
        try
            TK.open_browser(s)
            TK.new_chat(s; cwd)
            TK.send_message(s, "The secret word of this project is pineapple. Reply with just OK.")
            @test TK.wait_for(s, "the original answers", "$last_reply.toLowerCase().includes('ok')"; timeout = 180) == true

            TK.eval_js(s, "(() => { $pane.querySelector('.bt-header-menu .bw-menu-trigger').click(); " *
                          "$pane.querySelector('.bt-header-fork').click(); return true; })()")
            @test TK.wait_for(s, "the fork is open", "$pane.innerText.includes('Forked from')"; timeout = 60) == true
            fork = s.h.state.projects[][TK.current_chat_id(s)]
            @test timedwait(() -> fork.resume_session_id !== nothing, 120) === :ok
            model = s.h.state.chat_models[fork.id]
            starts() = count(f -> occursin("\"method\":\"initialize\"", f), let io = IOBuffer()
                BA.write_frames(io, BA.ChatHistory(s.h.state.db, fork.id)); split(String(take!(io)), '\n') end)
            @test timedwait(120; pollint = 3) do
                starts() > 1 && return true
                TK.eval_js(s, "$pane.querySelector('.bt-header-restart').click()")
                return false
            end === :ok

            TK.send_message(s, "What is the secret word of this project? Reply with the word only.")
            # Its permission prompt for the tool is answered as a user would.
            @test TK.wait_for(s, "the fork knows the word", """(() => {
                    $pane.querySelector('.bt-permission-card:not(.bt-perm-answered) .bt-perm-allow')?.click();
                    return $last_reply.toLowerCase().includes('pineapple');
                })()"""; timeout = 240, describe = last_reply) == true
            # It looked the word up: that call's card is below the fork note.
            @test TK.eval_js(s, "[...$pane.querySelectorAll('.bt-tool-msg')].some(e => e.innerText.includes('bt_history'))") == true
            @info "context of the fork after its first answer" usage = model.usage[]
            @test isempty(TK.js_errors(s))
        finally
            close(s)
            # Claude Code's record of the two sessions, so none of this shows up
            # in the user's session list.
            rm(joinpath(homedir(), ".claude", "projects", BA.AgentProviders.claude_project_key(cwd)); recursive = true, force = true)
        end
    end
end
