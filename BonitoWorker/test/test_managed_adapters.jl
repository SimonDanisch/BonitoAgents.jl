# The managed agent adapters for real: Node from nodejs.org (checksum-verified)
# and the real `claude-agent-acp` and `codex-acp` from npm, installed the way a
# worker does it (`sync_harnesses!`), then started the way a chat starts them
# (`agent_command`) and asked for an ACP `initialize`, which needs no login. That
# proves a fresh machine gets a working adapter without anything installed by
# hand, and that the worker's patches (adapter_patches.jl) still take on the
# newest releases: without them mid-turn messages wait for the turn to end.
# claude-agent-acp 0.113 moved its agent file and codex-acp 2.12 rewrote its
# steering; both went unnoticed because nothing checked the advertised result.
#
# The install goes to a cache that outlives the run (a second run finds it
# current and only asks the registry for "latest"); BonitoAgents' unit items
# cover the same code against a local mirror on every run. Skipped, saying so,
# without a network, except on CI (.github/workflows/adapters.yml runs it daily).

using Test, JSON, HTTP
using BonitoWorker
const BW = BonitoWorker
const AP = BW.AgentProviders

online = try
    HTTP.get("https://nodejs.org/dist/index.json"; retry = false, request_timeout = 15).status == 200
catch e
    e isa HTTP.Exceptions.HTTPError || e isa Base.IOError || rethrow()
    false
end

@testset "managed adapters from nodejs.org and npm" begin
    if !online || !Sys.isunix()
        # CI runs this to catch an upstream release; a skip there passes unseen.
        get(ENV, "CI", "") == "true" && error("nodejs.org is not reachable from CI")
        @info "skipping: nodejs.org is not reachable from here (or not a Unix machine)"
        return
    end
    root = joinpath(get(ENV, "XDG_CACHE_HOME", joinpath(homedir(), ".cache")), "bonitoagents-test", "harnesses")
    providers = (AP.ClaudeCodeAgent(), AP.CodexAgent())
    packages = [AP.npm_package(p) for p in providers]
    installed = BW.sync_harnesses!(BW.HarnessSpec("lts", Dict(pkg => "latest" for pkg in packages)); root)
    @test occursin(r"^\d+\.\d+\.\d+$", installed["node"])
    @test all(pkg -> occursin(r"^\d+\.\d+\.\d+", installed[pkg]), packages)
    @test BW.installed_harnesses(root, packages) == installed
    # Every patch took on these releases (`sync_harnesses!` only warns).
    @test BW.patch_prompt_receipts!(root) === :patched
    @test BW.patch_thinking_tokens!(root) === :patched
    @test BW.patch_active_steering!(root) === :patched

    release = realpath(joinpath(root, BW.node_asset(installed["node"]).name))
    @testset "$(AP.npm_package(provider)) $(installed[AP.npm_package(provider)])" for provider in providers
        # What a chat runs on this worker: the managed adapter, on the private Node.
        saved = get(ENV, "BONITOAGENTS_CONFIG_DIR", nothing)
        config = mktempdir()
        symlink(root, joinpath(config, "harnesses"))
        ENV["BONITOAGENTS_CONFIG_DIR"] = config
        agent = try
            withenv(() -> BW.agent_command(provider), "CLAUDE_AGENT_ACP" => nothing, "CODEX_AGENT_ACP" => nothing)
        finally
            saved === nothing ? delete!(ENV, "BONITOAGENTS_CONFIG_DIR") : (ENV["BONITOAGENTS_CONFIG_DIR"] = saved)
        end
        @test startswith(realpath(agent.bin), realpath(root))
        @test realpath(agent.path) == BW.node_bin_dir(release)

        env = BW.inherited_env()
        env["PATH"] = agent.path * ":" * get(env, "PATH", "")
        proc = open(Cmd(`$(agent.bin)`; env, dir = mktempdir()), "r+")
        try
            println(proc, JSON.json(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
                "params" => Dict("protocolVersion" => 1,
                                 "clientCapabilities" => Dict("fs" => Dict("readTextFile" => false,
                                                                           "writeTextFile" => false))))))
            reply = Channel{Any}(1)
            reader = @async for line in eachline(proc)
                msg = JSON.parse(line)
                get(msg, "id", nothing) == 1 && (put!(reply, msg); break)
            end
            @test timedwait(() -> isready(reply) || istaskdone(reader), 60.0) === :ok
            msg = isready(reply) ? take!(reply) : nothing
            @test msg !== nothing && msg["result"]["protocolVersion"] isa Number
            # What "Queue after current message" needs (agents.jl reads these):
            # steering with the host-owned idle fallback, and for Claude the
            # receipt of a queued prompt.
            result = msg === nothing ? Dict{String,Any}() : msg["result"]
            steering = get(get(result, "_meta", Dict()), "steering", Dict())
            @test get(steering, "supported", false) === true
            @test get(steering, "idleBehavior", "") == "promptRequired"
            if provider isa AP.ClaudeCodeAgent
                @test get(get(get(result, "agentCapabilities", Dict()), "_meta", Dict()), "promptReceipts", false) === true
            end
            # The adapter runs on the worker's own Node, not one the machine has.
            if Sys.islinux()
                node = readlink("/proc/$(getpid(proc))/exe")
                @test startswith(node, release)
            end
        finally
            kill(proc)
        end
    end
end
