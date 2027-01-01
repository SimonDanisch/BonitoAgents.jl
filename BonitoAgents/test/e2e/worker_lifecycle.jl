# End-to-end worker lifecycle, UI-only via TestKit. We simulate a real worker
# going away by killing its OS process (a worker has no "disconnect" button — a
# real worker machine just dies), then assert the dashboard reflects it. We read
# only the rendered DOM; the kill is a real-world action, not a fake state poke.
#
# DESTRUCTIVE: this suite kills the MAIN worker process (server.h.worker_proc).
# Under the shared runner it MUST run LAST — any chat-spawning suite after it
# would have no worker to bind a session. run_all.jl orders it last.

using Test
isdefined(@__MODULE__, :TestKit) || include(joinpath(@__DIR__, "..", "testkit", "TestKit.jl"))
using .TestKit
const TK = TestKit

# How many workers the dashboard shows as online: a button each.
online_count(s) = TK.eval_js(s, "document.querySelectorAll('.bt-worker-chip').length")
online_dots(s)  = TK.eval_js(s, "document.querySelectorAll('.bt-dot-online').length")

agent_script(_p) = [TK.text("hi")]

function run_suite(server)
    server.agent_fn[] = agent_script
    TK.to_dashboard(server)

    @testset "BonitoAgents worker lifecycle (UI-only)" begin
        @testset "worker shows online on the dashboard" begin
            @test TK.wait_for(server, "1 online",
                "document.querySelectorAll('.bt-worker-chip').length === 1"; timeout = 15) == true
            @test online_dots(server) >= 1
        end

        @testset "killing the worker process shows it offline" begin
            @test server.h.worker_proc !== nothing
            TK.kill_worker!(server)   # real disconnect: the worker machine goes away
            @test TK.wait_for(server, "0 online",
                "document.querySelectorAll('.bt-worker-chip').length === 0"; timeout = 15) == true
            @test TK.wait_for(server, "no online dots",
                "document.querySelectorAll('.bt-dot-online').length === 0"; timeout = 5) == true
        end
    end
    return server
end

if abspath(PROGRAM_FILE) == @__FILE__
    server = TK.dev_server(agent = agent_script)
    try
        TK.open_browser(server)
        run_suite(server)
    finally
        close(server)
    end
    TK.exit_success()
end
