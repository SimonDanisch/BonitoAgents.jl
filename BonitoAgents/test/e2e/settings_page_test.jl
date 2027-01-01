# The Settings page: what configures rather than runs (chat defaults, Copy
# project, Debug BonitoAgents, managing a worker, the agent instructions,
# accounts) lives there, reached from the sidebar. The dashboard keeps who is
# online, new projects and how to add a worker.
@testitem "e2e:settings_page" setup = [SharedServer] tags = [:e2e] begin
    const TestKit = SharedServer.TestKit
    using .TestKit
    const TK = TestKit
    server = SharedServer.server()

    shown(view) = "(() => { const v = document.querySelector('.bt-view-$(view)'); return !!v && getComputedStyle(v).display !== 'none'; })()"
    in_view(view, text) = "document.querySelector('.bt-view-$(view)').textContent.includes($(TK.json(text)))"
    active_entry = "document.querySelector('.bt-side-item.bt-side-active')?.getAttribute('aria-label')"

    TK.to_dashboard(server)
    @test TK.wait_for(server, "the dashboard", shown("dash"); timeout = 20) == true

    @testset "the dashboard keeps workers, not settings" begin
        @test TK.eval_js(server, "!!document.querySelector('.bt-view-dash .bt-worker-chip')") == true
        @test TK.eval_js(server, "document.querySelectorAll('.bt-view-dash .bt-install-cmd').length") == 2
        @test TK.eval_js(server, "!!document.querySelector('.bt-view-dash .bt-worker-card')") == false
        for moved in ("Agent instructions", "Copy project", "Debug BonitoAgents")
            @test TK.eval_js(server, in_view("dash", moved)) == false
        end
    end

    @testset "Settings and Home from the sidebar" begin
        TK.to_settings(server)
        @test TK.eval_js(server, shown("dash")) == false
        @test TK.eval_js(server, active_entry) == "Settings"
        @test TK.eval_js(server, "!!document.querySelector('.bt-view-settings .bt-worker-card')") == true
        for here in ("General", "Workers", "Agent instructions", "Copy project…", "Debug BonitoAgents")
            @test TK.eval_js(server, in_view("settings", here)) == true
        end
        TK.to_dashboard(server)
        @test TK.wait_for(server, "back on the dashboard", shown("dash"); timeout = 10) == true
        @test TK.eval_js(server, shown("settings")) == false
        @test TK.eval_js(server, active_entry) == "Home"
    end

    @testset "the sidebar entry, and a reload stays on Settings" begin
        TK.to_settings(server)
        @test TK.eval_js(server, active_entry) == "Settings"
        @test TK.reload!(server) == :dashboard
        @test TK.wait_for(server, "Settings again after the reload", shown("settings"); timeout = 20) == true
        TK.to_dashboard(server)
    end

    @test isempty(TK.js_errors(server))
end
