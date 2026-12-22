@testitem "unit:dev_api" tags = [:unit] begin

# The inspection API behind the "Debug BonitoAgents" chat. Headless: a real
# `dev_server` (so the reports describe a real worker, real registries and a real
# log stream), driven through `dev_request` — the same entry point the MCP
# control channel calls, so nothing here tests a shape the tools won't see.
#
# The assertions that matter are the ACCESS ones. The dev tools can read the
# whole server and drive it, so "only a dev_mode project gets them" is a
# correctness property, not a preference.

using Test
import BonitoAgents, BonitoMCP, BonitoWorker
const BT = BonitoAgents

# A value whose `show` throws — the case that must not be able to take the
# process down from inside the logger. Defined at the testitem's top level
# because Julia has no local `struct`.
struct Unprintable end
Base.show(::IO, ::Unprintable) = error("this show method always throws")

# The allow-lists exist so an unknown op is a sentence the agent can act on
# ("unknown control op 'foo' — expected one of …") instead of a raw MethodError.
# That only holds while the list and the methods agree: a name in the list with
# no method dispatches straight into a MethodError, which is exactly the ugly
# failure the lists were introduced to prevent. Cheap to assert, easy to drift.
@testset "every advertised op is actually implemented" begin
    for op in BT.DEV_OPS
        # Either the plain form, or the caller-aware one (remote_eval.jl) — and
        # for the latter a method for THIS op, not the generic fallback that
        # forwards every `Val` to the plain form.
        specific4 = let m = which(BT.dev_op, Tuple{BT.ServerState, Val{op}, Dict{String,Any}, String})
            m.sig.parameters[3] === Val{op}
        end
        @test hasmethod(BT.dev_op, Tuple{BT.ServerState, Val{op}, Dict{String,Any}}) || specific4
    end
    for op in BT.DEV_CONTROL_OPS
        @test hasmethod(BT.dev_control, Tuple{BT.ServerState, Val{op}, Dict{String,Any}})
    end
    for sec in BT.DEV_SECTIONS
        # Sections take the narrowing target (a project or worker id), not args.
        @test hasmethod(BT.dev_section, Tuple{BT.ServerState, Val{sec}, String})
    end
    # And the rejection path still reads like a sentence.
    err = try; BT.known_or_throw(:nope, BT.DEV_CONTROL_OPS, "control op"); catch e; sprint(showerror, e); end
    @test occursin("unknown control op", err)
    @test occursin("open_chat", err)          # it lists what IS valid
end

@testset "log ring" begin
    BT.install_log_ring!()      # idempotent; serve() already did it if it ran
    # Not `rand`: `@testset` reseeds the RNG, so the marker repeated on every run
    # in one process, and the ring still held the previous run's record.
    marker = "unit-dev-api-probe-$(time_ns())"
    @info marker answer = 42 who = "tester"
    @warn "$(marker)-warning"

    st = BT.ServerState(; state_dir = mktempdir(), working_dir = mktempdir())
    got = BT.dev_request(st, "logs", Dict("limit" => 500, "contains" => marker))
    @test got["matched"] >= 2
    recs = got["records"]
    info_rec = only(filter(r -> r["msg"] == marker, recs))
    # The message is the message — not `show`n into escaped quotes.
    @test info_rec["level"] == "Info"
    # The emitting module, as a string. Under ReTestItems that's the item's
    # generated module (`Main.var"##unit:dev_api#…"`), so only the prefix is
    # stable — what matters is that the field identifies where it came from.
    @test startswith(info_rec["mod"], "Main")
    @test info_rec["kv"]["answer"] == "42"
    @test info_rec["kv"]["who"] == "tester"      # a String value, unquoted
    @test occursin("dev_api_test.jl:", info_rec["at"])
    @test info_rec["ago_s"] < 60

    # Level filter: `warn` drops the Info record but keeps the warning.
    warned = BT.dev_request(st, "logs", Dict("limit" => 500, "level" => "warn",
                                             "contains" => marker))
    @test warned["matched"] == 1
    @test only(warned["records"])["level"] == "Warn"

    # The ring is bounded and says how much it has thrown away.
    @test got["capacity"] > 0
    @test got["evicted_total"] >= 0
    @test got["returned"] <= got["matched"]

    # An unprintable value must not lose the record.
    @info "$(marker)-unprintable" bad = Unprintable()
    bad = BT.dev_request(st, "logs", Dict("limit" => 500, "contains" => "$(marker)-unprintable"))
    @test bad["matched"] == 1
    @test occursin("unprintable", only(bad["records"])["kv"]["bad"])
end

@testset "inspect / memory / control against a live server" begin
    h = BT.dev_server(; port = 0)
    try
        registered = false
        for _ in 1:60
            isempty(h.state.workers[]) || (registered = true; break)
            sleep(0.5)
        end
        @test registered
        st = h.state
        wid = first(keys(st.workers[]))

        @testset "overview describes this process" begin
            o = BT.dev_request(st, "inspect", Dict("section" => "overview"))
            @test o["pid"] == getpid()
            @test o["uptime_s"] >= 0
            @test o["counts"]["workers"] == 1
            @test o["counts"]["workers_online"] == 1
            @test startswith(o["base_url"], "http")
            @test o["state_dir"] == st.state_dir
        end

        @testset "workers report their real connection state" begin
            ws = BT.dev_request(st, "inspect", Dict("section" => "workers"))
            w = only(ws)
            @test w["worker_id"] == wid
            @test w["online"] === true
            @test w["link"] == "connected"      # the actual link, not the flag
            @test !isempty(w["projects_root"])
            @test w["update_state"] == "current"
            @test haskey(w, "update_message")
        end

        @testset "the worker reports on ITSELF" begin
            # The other half of the picture: `workers` is what the server
            # believes, this is what the worker process actually has. A "chat
            # looks alive but nothing happens" bug is the two disagreeing.
            w = BT.dev_request(st, "inspect", Dict("section" => "worker", "worker_id" => wid))
            @test w["worker_id"] == wid
            @test w["pid"] > 0 && w["pid"] != getpid()      # a separate process
            @test w["uptime_s"] >= 0
            @test w["rss_bytes"] > 0
            @test w["session_count"] == 0                    # no agent bound yet
            @test w["sessions"] isa AbstractVector
            @test !isempty(w["worker_package"])

            # Omitting the id reports every worker; an unknown one is an error.
            @test length(BT.dev_request(st, "inspect", Dict("section" => "worker"))) == 1
            @test_throws Exception BT.dev_request(st, "inspect",
                Dict("section" => "worker", "worker_id" => "no-such-worker"))
        end

        @testset "logs reach every machine, not just the one we sit on" begin
            # A dev-mode chat runs on a WORKER and nothing but the server runs on
            # the server host, so without this the agent can read exactly one
            # machine's log: its own. That is how the 2026-09-11 hang went — the
            # worker log was local, the SERVER's had to be pasted in by hand.

            # The default source is still the in-memory ring, unchanged.
            ring = BT.dev_request(st, "logs", Dict("limit" => 5))
            @test haskey(ring, "records") && haskey(ring, "capacity")
            @test BT.dev_request(st, "logs", Dict("source" => "ring"))["records"] isa AbstractVector

            # A file source answers with the SAME shape whichever machine it is,
            # so a fan-out is a vector of these and nothing special-cases the
            # server. `ok` is false for the server under `dev_server` (which
            # passes `log_file = nothing` so it never steals the runner's
            # stdout) — a legitimate answer; what must hold is that it ANSWERS.
            srv = BT.dev_request(st, "logs", Dict("source" => "server", "limit" => 5))
            @test srv["role"] == "server"
            @test srv["ok"] isa Bool
            @test srv["ok"] || !isempty(srv["error"])
            @test haskey(srv, "host")

            # …and the worker one round-trips the REAL four-sided RPC: server
            # sends `read_log`, worker handles it, server matches the
            # `read_log_response` arm. A missing arm here is invisible — it
            # reads exactly like an offline worker — so this is the assertion
            # that catches it. The spawned worker DOES write a log file, so this
            # one comes back `ok`.
            wname = st.workers[][wid].name
            for key in (wname, wid)        # addressable by display name AND id
                j = BT.dev_request(st, "logs", Dict("source" => key, "limit" => 5))
                @test j["role"] == "worker"
                @test j["worker_id"] == wid
                @test j["ok"] isa Bool
                @test j["ok"] || !isempty(j["error"])
                # Answered by the WORKER process, not fabricated by the server.
                @test haskey(j, "host")
            end

            # "all" = the server plus every connected worker, server first.
            all = BT.dev_request(st, "logs", Dict("source" => "all", "limit" => 3))
            srcs = all["sources"]
            @test length(srcs) == 2
            @test srcs[1]["role"] == "server"
            @test srcs[2]["role"] == "worker"
            @test BonitoAgents.JSON.json(all) isa String

            # `serve()` must NOT redirect its caller's stdout by default. The
            # log file is a dup2 of fd 1 and 2, so a library that opted in for
            # you would swallow the output of every embedder — and nine unit
            # tests call `serve()` directly, so the first version of this took
            # the RUNNER's stdout and the ring went silent three testitems later.
            # Only the server binary asks for it.
            @test BonitoWorker.log_file_path() == ""

            # A typo must name what IS available, not come back as an empty
            # log — which would read like a quiet machine.
            err = try
                BT.dev_request(st, "logs", Dict("source" => "no-such-machine")); ""
            catch e
                sprint(showerror, e)
            end
            @test occursin("no-such-machine", err)
            @test occursin(wname, err) && occursin("server", err)
        end

        @testset "the MCP launch command is `julia` from PATH" begin
            # The hello frame carries what claude-agent-acp execs for every
            # chat's `bt_*` tools. A baked path (it once was `Sys.BINDIR`'s
            # julia, then a probed launcher) breaks when juliaup or a package
            # manager moves it, and stays broken until the worker restarts.
            w = st.workers[][wid]
            @test w.mcp_path == "julia"
            @test w.mcp_args == BonitoWorker.mcp_args()
            # The worker reports the same pair about itself — what it SAID, so
            # the two can be compared, not a fresh probe.
            me = BT.dev_request(st, "inspect", Dict("section" => "worker", "worker_id" => wid))
            @test me["mcp_command"] == w.mcp_path
            @test me["mcp_args"] == w.mcp_args
        end

        @testset "every section is JSON-encodable" begin
            # The reports cross a JSON wire to the MCP process, so a live object
            # leaking into one is a runtime failure in the tool, not here.
            for section in ("overview", "workers", "worker", "projects", "chats",
                            "evals", "settings")
                v = BT.dev_request(st, "inspect", Dict("section" => section))
                @test BonitoAgents.JSON.json(v) isa String
            end
            @test_throws Exception BT.dev_request(st, "inspect", Dict("section" => "nonsense"))
            @test_throws Exception BT.dev_request(st, "totally-unknown-op", Dict())
        end

        @testset "memory reports the leak-hunting counters" begin
            m = BT.dev_request(st, "memory", Dict("gc" => true))
            @test m["gc_ran"] === true
            @test m["live_bytes_after"] > 0
            @test m["rss_bytes"] > 0
            r = m["registries"]
            # The registries that have historically grown without bound are all
            # present — that list IS the point of the tool.
            for k in ("chat_models", "messages_total", "eval_bridges", "eval_parked_bytes",
                      "pending_rpcs", "worker_links", "show_mirror_stamps",
                      "bound_lru", "log_records")
                @test haskey(r, k)
            end
            @test r["worker_links"] == 1
            @test BonitoAgents.JSON.json(m) isa String

            deep = BT.dev_request(st, "memory", Dict("deep" => true))
            @test haskey(deep, "deep_sizes")
            @test deep["deep_sizes"]["projects"] > 0
        end

        @testset "control ops resolve their target, or say what's wrong" begin
            # A project to drive. (Not a chat: bringing an agent up needs a real
            # provider; the ops that don't touch one are what's tested here.)
            pid = "dev-api-proj"
            st.projects[][pid] = BT.ProjectInfo(pid, "Proj", wid, mktempdir(), mktempdir(),
                                                BT.now(BT.UTC))

            r = BT.dev_request(st, "control", Dict("op" => "set_title", "project_id" => pid,
                                                   "title" => "Renamed By Dev API"))
            @test r["ok"] === true
            @test st.projects[][pid].title[] == "Renamed By Dev API"

            # close_chat must run the same teardown as the sidebar ×. Hiding the
            # project alone leaves its ChatModel registered, so close + open
            # hands a debugger the same wedged consumer it was trying to evict.
            p = st.projects[][pid]
            agent = BT.WorkerAgent(st, wid, p.worker_path; project_id = pid)
            model = BT.ChatModel(st, p.server_path; project_id = pid, agent)
            st.chat_models[pid] = model
            push!(st.bound_lru, pid)

            chat = BT.dev_request(st, "inspect",
                Dict("section" => "chats", "project_id" => pid))
            # The agent's own provider: the default is ENV-driven, and a mock
            # server earlier in the same process sets it to MockCode.
            @test chat["agent_provider"] == BT.provider_name(agent)
            @test chat["open_turns"] == String[]
            @test chat["client_alive"] === false
            @test chat["restart_inflight"] === false
            @test chat["rendering"] === nothing

            BT.dev_request(st, "control", Dict("op" => "send_message", "project_id" => pid,
                                                "text" => "Coordination while working"))
            @test only(BT.queue_event(model)["items"])["mode"] == "next"
            @test only(BT.queue_event(model)["items"])["text"] == "Coordination while working"

            r2 = BT.dev_request(st, "control", Dict("op" => "close_chat", "project_id" => pid))
            @test r2["dismissed"] === true
            @test r2["session_closed"] === true
            @test st.projects[][pid].dismissed
            @test !haskey(st.chat_models, pid)
            @test pid ∉ st.bound_lru
            @test !isopen(BT.shared(model).user_messages)

            # A cached model is the fast path that used to skip the normal
            # bring-up's un-dismiss step.
            reopened = BT.ChatModel(st, p.server_path; project_id = pid,
                agent = BT.WorkerAgent(st, wid, p.worker_path; project_id = pid))
            st.chat_models[pid] = reopened
            r_open = BT.dev_request(st, "control",
                Dict("op" => "open_chat", "project_id" => pid))
            @test r_open["ok"] === true
            @test !p.dismissed
            BT.stop_session!(st, p)

            r3 = BT.dev_request(st, "control", Dict("op" => "rescan_worker", "worker_id" => wid))
            @test r3["ok"] === true
            @test r3["sessions_found"] >= 0

            # Wrong / missing targets are errors that NAME the target, not silent
            # no-ops — an agent driving the server blind has nothing else to go on.
            @test_throws Exception BT.dev_request(st, "control",
                Dict("op" => "set_title", "project_id" => "no-such-project"))
            @test_throws Exception BT.dev_request(st, "control", Dict("op" => "set_title"))
            @test_throws Exception BT.dev_request(st, "control",
                Dict("op" => "rescan_worker", "worker_id" => "no-such-worker"))
            @test_throws Exception BT.dev_request(st, "control", Dict("op" => "not_an_op"))
            @test_throws Exception BT.dev_request(st, "control",
                Dict("op" => "send_message", "project_id" => pid, "text" => "   "))
            # continue_project refuses the worker the chat is already on rather
            # than doing something surprising.
            @test_throws Exception BT.dev_request(st, "control",
                Dict("op" => "continue_project", "project_id" => pid, "worker_id" => wid))
        end

        @testset "the debug project is created once and gated correctly" begin
            # The WORKER provides the checkout. This suite's worker runs from
            # the monorepo (a path dep of the test env), so it answers with that
            # checkout — the tree this server runs from too — and clones nothing.
            root = BT.bonitoagents_repo_root()
            if root === nothing
                @info "not a git checkout — skipping the debug-project cases"
            else
                p = BT.ensure_debug_project!(st; worker_id = wid)
                @test p.dev_mode
                @test p.worker_id == wid
                @test p.worker_path == root
                @test p.title[] == BT.DEBUG_PROJECT_TITLE
                # Idempotent: clicking the button twice reuses the chat — also
                # when the worker is left for it to pick (the only one here).
                @test BT.ensure_debug_project!(st).id == p.id
                @test BT.ensure_debug_project!(st; worker_id = wid).id == p.id
                # A worker that isn't there is named, not silently swapped for
                # another machine: the choice is where the agent edits and what
                # a restart afterwards loads.
                err = try
                    BT.ensure_debug_project!(st; worker_id = "no-such-worker"); ""
                catch e
                    sprint(showerror, e)
                end
                @test occursin("no-such-worker", err)
                # The worker reports that checkout as its own.
                me = BT.dev_request(st, "inspect", Dict("section" => "worker", "worker_id" => wid))
                @test me["source_checkout"] == root

                # `dev_mode` is the ONLY thing that hands out the tools…
                @test haskey(BT.mcp_env(st, p.id), "BONITOAGENTS_DEV_TOOLS")
                @test occursin("Debugging BonitoAgents itself",
                               BT.agents_prompt_appendix(st, p.id))

                # …and a project sitting at the very same path without the flag
                # gets neither. (Pointing an ordinary chat at the checkout must
                # not silently grant it the server's controls.)
                other = BT.ProjectInfo("plain-at-root", "BonitoAgents", wid,
                                       mktempdir(), root, BT.now(BT.UTC))
                st.projects[]["plain-at-root"] = other
                @test !haskey(BT.mcp_env(st, "plain-at-root"), "BONITOAGENTS_DEV_TOOLS")
                @test !occursin("Debugging BonitoAgents itself",
                                BT.agents_prompt_appendix(st, "plain-at-root"))
            end
        end

        @testset "a restart re-derives the MCP env, it does not reuse the old one" begin
            # The bug this pins: `WorkerAgent` stored the env `mcp_env`
            # produced at its FIRST bring-up, and a restart re-`start!`s that
            # same object. So flipping "Dev mode" (which persists the flag and
            # restarts) composed the briefing into the system prompt — that is
            # read live at every `start!` — while the `bt_dev_*` tools never
            # arrived, because the MCP was respawned with the ORIGINAL
            # environment. No number of restarts could fix it; only closing and
            # reopening the chat. Both halves must be derived, not one of each.
            # Enabling dev mode builds a briefing by statting the project's
            # directory on its worker. Use this suite's real connected worker.
            baked = BT.ProjectInfo("baked-env", "proj", wid,
                                   mktempdir(), mktempdir(), BT.now(BT.UTC))
            st.projects[]["baked-env"] = baked
            stale = [BT.AgentClientProtocol.MCPServer(
                         BT.INJECTED_MCP_NAME, "/usr/bin/julia";
                         args = ["-e", "using BonitoMCP"],
                         env  = BT.mcp_env(st, "baked-env"))]
            @test !haskey(only(stale).env, "BONITOAGENTS_DEV_TOOLS")

            BT.set_dev_mode!(st, "baked-env", true)
            fresh = BT.refresh_injected_env(stale, st, "baked-env", "rules")
            @test haskey(only(fresh).env, "BONITOAGENTS_DEV_TOOLS")
            # Only the ENVIRONMENT is re-derived; how to launch it is the
            # worker's business and must survive untouched.
            @test only(fresh).command == "/usr/bin/julia"
            @test only(fresh).args == ["-e", "using BonitoMCP"]

            # Revoking travels the same way, or "Dev mode: off" would leave the
            # tools attached until the chat was closed.
            BT.set_dev_mode!(st, "baked-env", false)
            @test !haskey(only(BT.refresh_injected_env(stale, st, "baked-env", "rules")).env,
                          "BONITOAGENTS_DEV_TOOLS")

            # An MCP server we did NOT inject never gets handed the secret, and
            # a bring-up that matched no project keeps what it had (deriving from
            # an empty id would blank the project id the MCP dials back with).
            BT.set_dev_mode!(st, "baked-env", true)
            mixed = vcat(stale, [BT.AgentClientProtocol.MCPServer("theirs", "/bin/true")])
            got = BT.refresh_injected_env(mixed, st, "baked-env", "rules")
            @test isempty(only(s for s in got if s.name == "theirs").env)
            @test BT.refresh_injected_env(mixed, st, "", "rules") === mixed

            # And the flag is READABLE — not being reported is what made "am I
            # actually in dev mode?" the one question a debug chat could not
            # answer about itself.
            rep = BT.dev_request(st, "inspect",
                                 Dict("section" => "projects", "project_id" => "baked-env"))
            @test rep isa AbstractVector ? rep[1]["dev_mode"] : rep["dev_mode"]
            BT.set_dev_mode!(st, "baked-env", false)
        end

        @testset "dev_mode survives a save/load round trip" begin
            # The flag is what keeps the tools attached across a restart, so it
            # has to persist — and must default to OFF for entries that predate it.
            BT.save_projects!(st)
            fresh = BT.ServerState(; state_dir = st.state_dir,
                                     working_dir = mktempdir())
            devs = [p for p in values(fresh.projects[]) if p.dev_mode]
            plain = [p for p in values(fresh.projects[]) if !p.dev_mode]
            @test BT.bonitoagents_repo_root() === nothing || length(devs) == 1
            @test !isempty(plain)

            # The case that actually ships: a projects.json written BEFORE this
            # flag existed — i.e. every install that upgrades into it. The key is
            # simply absent, and reading it must default to OFF rather than throw
            # (which would take the whole project list down on first launch).
            old_dir = mktempdir()
            write(joinpath(old_dir, "projects.json"), """
            [{"id": "legacy01", "name": "legacy", "worker_id": "w1",
              "server_path": "/tmp/legacy", "worker_path": "/tmp/legacy",
              "created": "2026-01-01T00:00:00"}]
            """)
            legacy = BT.ServerState(; state_dir = old_dir,
                                      working_dir = mktempdir())
            lp = get(legacy.projects[], "legacy01", nothing)
            @test lp !== nothing            # the entry loaded at all
            @test lp.dev_mode === false     # …and defaulted OFF, not to a throw
        end

        # These come last on purpose: they leave extra dev_mode projects in `st`,
        # which the round-trip test above counts.
        @testset "set_dev_mode! grants and revokes the tools by hand" begin
            # What the header toggle does. The FLAG is the only gate — a project
            # that is nowhere near the checkout gets the tools when it's on and
            # loses them when it's off.
            hand = BT.ProjectInfo("hand-enabled", "SomeApp", wid,
                                  mktempdir(), mktempdir(), BT.now(BT.UTC))
            st.projects[]["hand-enabled"] = hand
            @test !haskey(BT.mcp_env(st, "hand-enabled"), "BONITOAGENTS_DEV_TOOLS")

            @test BT.set_dev_mode!(st, "hand-enabled", true).dev_mode
            @test haskey(BT.mcp_env(st, "hand-enabled"), "BONITOAGENTS_DEV_TOOLS")

            @test !BT.set_dev_mode!(st, "hand-enabled", false).dev_mode
            @test !haskey(BT.mcp_env(st, "hand-enabled"), "BONITOAGENTS_DEV_TOOLS")

            # Idempotent (the toggle can be clicked repeatedly), and it names a
            # project it can't find rather than quietly doing nothing — a silent
            # no-op here looks exactly like a broken button.
            @test !BT.set_dev_mode!(st, "hand-enabled", false).dev_mode
            @test_throws Exception BT.set_dev_mode!(st, "no-such-project", true)
        end

        @testset "the briefing matches where the chat actually is" begin
            # An agent told "your working directory is the BonitoAgents source"
            # when it isn't will read the wrong files and report on code that
            # isn't running. The two briefings must not be interchangeable.
            away = BT.ProjectInfo("briefing-elsewhere", "SomeApp", wid,
                                  mktempdir(), mktempdir(), BT.now(BT.UTC))
            st.projects[]["briefing-elsewhere"] = away
            BT.set_dev_mode!(st, "briefing-elsewhere", true)

            @test !BT.is_source_checkout_project(st, away)
            txt = BT.agents_prompt_appendix(st, "briefing-elsewhere")
            @test occursin("from outside its source", txt)
            @test !occursin("working directory is the **BonitoAgents source checkout**", txt)
            # It still gets the tool documentation — only the WHERE differs.
            @test occursin("bt_dev_control", txt)
            @test occursin("bt_dev_timings", txt) && occursin("bt_dev_console", txt)

            root = BT.bonitoagents_repo_root()
            if root !== nothing
                p = BT.ensure_debug_project!(st)
                @test BT.is_source_checkout_project(st, p)
                src = BT.agents_prompt_appendix(st, p.id)
                @test occursin("working directory is the **BonitoAgents source checkout**", src)
                @test !occursin("from outside its source", src)
                # A trailing slash is a different string but the same directory;
                # `find_project_by_location` normalizes it, so this must too.
                p.worker_path = rstrip(root, '/') * "/"
                @test BT.is_source_checkout_project(st, p)
                p.worker_path = root
                # The question is asked of the WORKER (the path only means
                # something there): a checkout-shaped path that doesn't exist on
                # it is not a checkout, wherever it may exist on the server.
                p.worker_path = joinpath(mktempdir(), "BonitoAgents.jl")
                @test !BT.is_source_checkout_project(st, p)
                p.worker_path = root
            end
        end
    finally
        close(h)
    end
end

@testset "the MCP side only offers the tools when the server enabled them" begin
    names() = [t.name for t in BonitoMCP.available_tools()]
    dev = ("bt_dev_inspect", "bt_dev_logs", "bt_dev_memory", "bt_dev_control",
           "bt_dev_timings", "bt_dev_console")
    had = get(ENV, "BONITOAGENTS_DEV_TOOLS", nothing)
    try
        delete!(ENV, "BONITOAGENTS_DEV_TOOLS")
        @test !any(in(names()), dev)
        # They're still REGISTERED — the registry is baked at precompile time, so
        # the gate has to be a runtime check.
        @test all(d -> any(t -> t.name == d, BonitoMCP.TOOLS), dev)
        # The normal tools are unaffected either way.
        @test "bt_julia_eval" in names()

        ENV["BONITOAGENTS_DEV_TOOLS"] = "1"
        @test all(in(names()), dev)
        @test "bt_julia_eval" in names()

        # Only an exact "1" opens the gate.
        ENV["BONITOAGENTS_DEV_TOOLS"] = "0"
        @test !any(in(names()), dev)
    finally
        had === nothing ? delete!(ENV, "BONITOAGENTS_DEV_TOOLS") :
                          (ENV["BONITOAGENTS_DEV_TOOLS"] = had)
    end
end

end
