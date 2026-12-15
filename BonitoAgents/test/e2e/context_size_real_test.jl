# How much context a fresh chat with the REAL Claude Code agent starts with,
# read off the chat header's context meter after one short reply. In December
# 2026 BonitoAgents chats started at 29–54k tokens before the user typed
# anything: Claude Code's own prompt, every skill and settings file on the
# machine, the auto memory, and our instructions sent twice. A chat now gets
# our prompt in place of Claude Code's, our tools with short descriptions, and
# nothing from `~/.claude` (rules.jl carries the CLAUDE.md files instead).
#
# Opt-in like `e2e:subagent_real` (`BT_REAL_AGENT=1`): it needs claude-agent-acp
# on PATH (or CLAUDE_AGENT_ACP), an authenticated Claude account, and it spends
# real tokens.
@testitem "e2e:context_size_real" setup = [SharedServer] tags = [:e2e, :real] begin
    const TestKit = SharedServer.TestKit
    using .TestKit
    const TK = TestKit
    import BonitoAgents as BT

    # "21.8k/200k · 11% · $0.42" → 21800
    function meter_tokens(label::AbstractString)
        m = match(r"^([\d.]+)(k|M)?/", label)
        m === nothing && return nothing
        x = parse(Float64, m.captures[1])
        return round(Int, x * (m.captures[2] == "k" ? 1_000 : m.captures[2] == "M" ? 1_000_000 : 1))
    end

    if get(ENV, "BT_REAL_AGENT", "") != "1"
        @info "e2e:context_size_real skipped — set BT_REAL_AGENT=1 (needs claude-agent-acp + an authenticated Claude account)"
        @test meter_tokens("21.8k/200k · 11% · \$0.42") == 21_800
    elseif Sys.which("claude-agent-acp") === nothing && isempty(get(ENV, "CLAUDE_AGENT_ACP", ""))
        error("BT_REAL_AGENT=1 but no claude-agent-acp on PATH (or CLAUDE_AGENT_ACP)")
    else
        bin = something(get(ENV, "CLAUDE_AGENT_ACP", nothing), Sys.which("claude-agent-acp"))
        pkg = read(joinpath(dirname(dirname(realpath(bin))), "package.json"), String)
        @info "e2e:context_size_real runs claude-agent-acp" version = match(r"\"version\":\s*\"([^\"]+)\"", pkg)[1] bin
        server = TK.dev_server(mock = false, agent_bin = bin)
        cwd = mktempdir()
        try
            TK.open_browser(server)
            pid = TK.new_chat(server; cwd = cwd, title = "contextsize")
            P = ".bt-chatpane[data-pane-pid=\"$(pid)\"] "
            TK.send_message(server, "Reply with the single word ok and nothing else.")
            label = "(document.querySelector('$(P).bt-header-usage')?.textContent || '')"
            @test TK.wait_for(server, "the context meter after the reply", "$(label).includes('/')"; timeout = 180) == true
            tokens = meter_tokens(TK.eval_js(server, label))
            @info "e2e:context_size_real: context after one short reply" label = TK.eval_js(server, label) tokens
            @test tokens !== nothing
            @test tokens < 20_000
        finally
            close(server)
            rm(joinpath(homedir(), ".claude", "projects", BT.AgentProviders.claude_project_key(cwd));
               recursive = true, force = true)
        end
    end
end
