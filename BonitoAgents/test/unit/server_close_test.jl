# The server's daily and ten-minute upkeep ends with the server. It slept its
# whole interval in one go, so a closed server left a 24 h timer behind, and
# precompiling BonitoAgentsApp, which runs a server, never finished: the app
# bundle's CI build hung until its 6 h limit.
@testitem "unit:server_close" tags = [:unit] begin
    import BonitoAgents
    const BA = BonitoAgents
    using Test

    mktempdir() do dir
        state = BA.serve(; host = "127.0.0.1", port = 0, scan_on_connect = false,
                         state_dir = mkpath(joinpath(dir, "state")),
                         working_dir = mkpath(joinpath(dir, "working")))
        trim = BA.trim_history_daily!(state)
        wait_day = @async BA.sleep_while_running(state.srv, 24 * 3600.0)
        # Waits while the server runs, and no longer than asked.
        @test BA.sleep_while_running(state.srv, 0.2) === :timed_out
        @test !istaskdone(trim)
        @test !istaskdone(wait_day)
        close(state.srv)
        @test timedwait(() -> istaskdone(trim), 10.0) === :ok
        @test timedwait(() -> istaskdone(wait_day), 10.0) === :ok
        @test fetch(wait_day) === :ok
    end
end
