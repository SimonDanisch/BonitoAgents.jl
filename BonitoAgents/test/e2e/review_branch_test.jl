# Its own dev_server AND its own single chat: two review panels in one window
# cannot be told apart by `querySelector`. See review_branch.jl's header.
@testitem "e2e:review_branch" setup = [SharedServer] tags = [:e2e] begin
    const TestKit = SharedServer.TestKit
    include(joinpath(@__DIR__, "review_branch.jl"))
    server = TestKit.dev_server(agent = branch_agent)
    try
        TestKit.open_browser(server)
        run_suite(server)
    finally
        close(server)
    end
end
