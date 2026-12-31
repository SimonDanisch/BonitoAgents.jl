# Dashboard layout, UI-only via TestKit.
#
# The dashboard is a slim card with the workers on top and the widgets below, both
# as wide as the page and the widgets down to its bottom, on a wide monitor and on
# a phone. The Settings page keeps its centered 1080px column: every section the
# same width, also the reactive ones (a `map(...)` once escaped the cap, inside
# Bonito's inline fragment).
#
using Test
isdefined(@__MODULE__, :TestKit) || include(joinpath(@__DIR__, "..", "testkit", "TestKit.jl"))
using .TestKit
const TK = TestKit

rect(sel) = "(() => { const r = document.querySelector('$(sel)').getBoundingClientRect(); " *
            "return [r.left, r.right, r.top, r.bottom].map(Math.round); })()"

function run_suite(server)
    TK.to_dashboard(server)
    try
        @testset "BonitoAgents dashboard layout (UI-only)" begin
            for (width, height, top_most) in ((2000, 1200, 130), (1280, 820, 130), (390, 844, 330))
                TK.ECT.set_window_size(server.browser[], width, height)   # give or take a pixel without a window manager
                @test TK.wait_for(server, "dashboard rendered",
                    "Math.abs(innerWidth - $width) <= 2 && !!document.querySelector('.bt-worker-strip') && !!document.querySelector('.bt-widget-card .bw-tab')";
                    timeout = 20) == true
                sleep(1)
                page, strip, widgets = TK.eval_js.(Ref(server), rect.((".bt-dash-home", ".bt-worker-strip", ".bt-widget-card")))
                @test strip[1:2] == widgets[1:2]                       # the same width,
                @test strip[1] - page[1] <= 20 && page[2] - strip[2] <= 20   # the page's
                @test strip[4] - strip[3] <= top_most                  # little room for the workers
                @test 0 < widgets[3] - strip[4] <= 12                  # the widgets right below
                @test page[4] - widgets[4] <= 20                       # down to the bottom, or past it
                @test TK.eval_js(server, "(d => d.scrollWidth <= d.clientWidth)(document.querySelector('.bt-dash-home'))") == true
                TK.screenshot(server, joinpath(tempdir(), "dashboard_$(width).png"))
            end

            TK.ECT.set_window_size(server.browser[], 2000, 1200)
            TK.to_settings(server)
            widths = TK.wait_for(server, "the settings laid out",
                "Math.abs(innerWidth - 2000) <= 2 && [...document.querySelectorAll('.bt-settings-page > :not(style):not(script)')]" *
                ".map(e => e.offsetWidth).filter(w => w > 0)"; timeout = 10)
            @test length(widths) >= 4 && allequal(widths) && first(widths) == 1080
        end
    finally
        # Restore a normal viewport so later suites in the shared runner aren't
        # left at 2000px (responsive assertions elsewhere depend on the size).
        TK.ECT.set_window_size(server.browser[], 1280, 820)
        TK.to_dashboard(server)
    end
    return server
end

if abspath(PROGRAM_FILE) == @__FILE__
    server = TK.dev_server()
    try
        TK.open_browser(server)
        run_suite(server)
    finally
        close(server)
    end
    TK.exit_success()
end
