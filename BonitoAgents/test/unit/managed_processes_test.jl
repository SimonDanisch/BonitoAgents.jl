@testitem "unit:managed_processes" tags=[:unit] begin
    using BonitoWorker
    const BW = BonitoWorker
    if Sys.isunix()
        dir = mktempdir()
        s = BW.start_monitor!(BW.ProcessSupervisor(joinpath(dir,"logs")))
        start(id,script;kw...) = BW.start_process!(s,"chat-a",["sh","-c",script];
            id,cwd=dir,label=id,epoch="session-a",kw...)
        status(id) = BW.managed_process_request(s,"chat-a",Dict("action"=>"status","id"=>id))
        until(id,predicate) = timedwait(() -> predicate(status(id)),15.0;pollint=0.05) === :ok
        try
            @testset "tracked output, exit, idempotency and scope" begin
                result = start("success","printf 'hello:%s' \"\$JOB_TEST_VALUE\"";env=Dict("JOB_TEST_VALUE"=>"world"))
                @test until("success",d -> d["status"] == "succeeded")
                done = status("success")
                @test done["output"] == "hello:world"
                @test done["exitcode"] == 0
                @test done["cwd"] == dir
                @test !haskey(done,"env")
                @test start("success","printf 'hello:%s' \"\$JOB_TEST_VALUE\"")["pid"] == result["pid"]
                @test_throws ArgumentError start("success","echo another-command")
                @test_throws ArgumentError BW.managed_process_request(s,"chat-b",Dict("action"=>"kill","id"=>"success"))
                @test isempty(BW.managed_process_request(s,"chat-b",Dict("action"=>"list"))["jobs"])
                @test_throws ArgumentError start("bad/id","echo hello")
                start("failure","echo failure-message >&2; exit 7")
                @test until("failure",d -> d["status"] == "failed")
                @test status("failure")["exitcode"] == 7
                @test occursin("failure-message",status("failure")["output"])
                failed = BW.start_process!(s,"chat-a",[joinpath(dir,"missing-program")];id="missing",cwd=dir,label="missing")
                @test until("missing",d -> d["status"] == "failed")
                @test !isempty(status("missing")["output"])
            end
            @testset "signals address the complete process group" begin
                start("graceful","trap 'echo interrupted; exit 0' INT; echo ready; while :; do sleep 0.1; done")
                @test until("graceful",d -> occursin("ready",d["output"]))
                BW.signal_process!(s,"chat-a","graceful","interrupt")
                @test until("graceful",d -> d["status"] == "interrupted")
                @test occursin("interrupted",status("graceful")["output"])
                stubborn = start("stubborn","trap '' INT TERM; sleep 300 & echo child=\$!; wait")
                @test until("stubborn",d -> occursin("child=",d["output"]))
                @test BW.signal_process!(s,"chat-a","stubborn","interrupt")["status"] == "interrupting"
                sleep(0.6)
                @test status("stubborn")["status"] == "interrupting"
                @test BW.signal_process!(s,"chat-a","stubborn","terminate")["status"] == "terminating"
                # Force kill answers how the job ended, not that it was asked to.
                @test BW.signal_process!(s,"chat-a","stubborn","kill")["status"] == "killed"
                @test !(stubborn["pgid"] in BW.process_groups_alive())
                # The parent can exit while its child remains: it is still a
                # live job until that process group has actually exited.
                orphan = start("orphan","sleep 300 >/dev/null 2>&1 & echo child-started; exit 0")
                @test until("orphan",d -> occursin("child-started",d["output"]))
                sleep(0.6)
                @test status("orphan")["status"] == "running"
                BW.signal_process!(s,"chat-a","orphan","kill")
                @test until("orphan",d -> d["status"] == "killed")
                @test !(orphan["pgid"] in BW.process_groups_alive())
            end
            @testset "a temporary snapshot failure cannot stop the monitor" begin
                gate = joinpath(dir,"exit-gate")
                start("exit-while-unwritable","while [ ! -f \"\$JOB_EXIT_GATE\" ]; do sleep 0.05; done";
                      env=Dict("JOB_EXIT_GATE"=>gate))
                mkdir(joinpath(s.directory,"jobs.json.tmp"))
                try
                    write(gate,"go")
                    @test until("exit-while-unwritable",d -> d["status"] == "succeeded")
                    @test !istaskdone(s.monitor)
                finally
                    rm(joinpath(s.directory,"jobs.json.tmp"))
                end
                persisted = timedwait(10.0;pollint=0.05) do
                    jobs = BW.JSON.parsefile(joinpath(s.directory,"jobs.json"))["jobs"]
                    any(d -> d["id"] == "exit-while-unwritable" && d["status"] == "succeeded",jobs)
                end
                @test persisted === :ok
                start("after-snapshot-failure","exit 0")
                @test until("after-snapshot-failure",d -> d["status"] == "succeeded")
            end
            # 2026-11-29: the monitor died on a full disk, and for 16 hours no job
            # on that worker ended. Stop and Force kill left their rows at
            # "interrupting" and "killing", and 45 dead jobs counted as running and
            # held off the worker's update. Without a monitor at all, nothing that
            # reports, counts or stops a job may show one whose process is gone.
            @testset "a job whose process is gone never shows as running, monitor or not" begin
                lone = BW.ProcessSupervisor(mktempdir())
                ask(action,id="") = BW.managed_process_request(lone,"chat-a",Dict("action"=>action,"id"=>id))
                try
                    quick = BW.start_process!(lone,"chat-a",["sh","-c","echo done"];id="quick",cwd=dir,label="quick")
                    @test timedwait(() -> !(quick["pgid"] in BW.process_groups_alive()),10.0;pollint=0.05) === :ok
                    @test timedwait(() -> ask("status","quick")["status"] == "succeeded",10.0;pollint=0.05) === :ok
                    @test ask("status","quick")["output"] == "done\n"
                    BW.start_process!(lone,"chat-a",["sh","-c","echo ready; sleep 300"];id="stopped",cwd=dir,label="stopped")
                    @test timedwait(() -> occursin("ready",ask("status","stopped")["output"]),10.0;pollint=0.05) === :ok
                    @test BW.live_jobs(lone) == 1
                    # Stop answers how it ended, so its row goes at once.
                    @test BW.signal_process!(lone,"chat-a","stopped","interrupt")["status"] == "interrupted"
                    @test BW.live_jobs(lone) == 0
                    @test all(d -> !(d["status"] in BW.PROCESS_ACTIVE),ask("list")["jobs"])
                    # A job that already ended is not signalled: its end is recorded.
                    BW.start_process!(lone,"chat-a",["sh","-c","exit 0"];id="gone",cwd=dir,label="gone")
                    @test timedwait(() -> BW.process_groups_alive() |> g -> !(lone.jobs[BW.process_key("chat-a","gone")].record["pgid"] in g),
                                    10.0;pollint=0.05) === :ok
                    @test timedwait(() -> BW.signal_process!(lone,"chat-a","gone","kill")["status"] == "succeeded",
                                    10.0;pollint=0.1) === :ok
                finally
                    BW.close_process_jobs!(lone)
                end
            end
            @testset "the monitor starts again after it failed" begin
                flaky = BW.ProcessSupervisor(mktempdir())
                published = Dict{String,Any}[]
                failed = Ref(false)
                # A bug in the monitor's loop, once: publishing the job's output.
                flaky.publish = function (d)
                    if !failed[] && occursin("boom",d["output"])
                        failed[] = true
                        error("a bug in the monitor")
                    end
                    push!(published,d)
                end
                BW.start_monitor!(flaky)
                try
                    BW.start_process!(flaky,"chat-a",["sh","-c","sleep 0.3; echo boom; sleep 1.5"];
                        id="flaky",cwd=dir,label="flaky")
                    # Its end still reaches the server, with nothing asking for it.
                    @test timedwait(() -> any(d -> d["id"] == "flaky" && d["status"] == "succeeded",published),
                                    20.0;pollint=0.1) === :ok
                    @test failed[]
                    @test !istaskdone(flaky.monitor)
                finally
                    flaky.closed = true
                    wait(flaky.monitor)
                end
            end
            @testset "bounded logs and cursors" begin
                start("output","yes 12345678 | head -c 9000000")
                @test until("output",d -> d["status"] == "succeeded")
                chunk = BW.managed_process_request(s,"chat-a",Dict("action"=>"output","id"=>"output","offset"=>0,"max_bytes"=>32))
                @test ncodeunits(chunk["output"]) == 32
                @test chunk["output_truncated"]
                @test chunk["output_offset"] > 0
                @test chunk["next_offset"] == chunk["output_offset"]+32
                @test maximum(filesize(joinpath(s.directory,f)) for f in readdir(s.directory) if endswith(f,".log")) <= BW.PROCESS_LOG_BYTES
            end
            @testset "retired sessions cannot start or kill replacement jobs" begin
                start("old","sleep 300")
                BW.close_process_jobs!(s,"chat-a";epoch="session-a")
                @test until("old",d -> d["status"] == "killed")
                @test_throws ErrorException start("late-start","echo never")
                BW.start_process!(s,"chat-a",["sh","-c","sleep 300"];id="new",cwd=dir,label="new",epoch="session-b")
                BW.close_process_jobs!(s,"chat-a";epoch="session-a")
                @test status("new")["status"] == "running"
                BW.signal_process!(s,"chat-a","new","kill")
                @test until("new",d -> d["status"] == "killed")
                restored = BW.ProcessSupervisor(s.directory)
                BW.restore_process_jobs!(restored)
                @test "session-a" in restored.closed_epochs
                @test BW.managed_process_request(restored,"chat-a",Dict("action"=>"status","id"=>"old"))["status"] == "killed"
            end
            @testset "worker restart reaps persisted running groups" begin
                crashed = BW.ProcessSupervisor(mktempdir())
                crash = BW.start_process!(crashed,"chat-a",["sh","-c","printf crash-output; sleep 300 & wait"];
                    id="crash",cwd=dir,label="crash",epoch="session-c")
                @test timedwait(() -> BW.managed_process_request(crashed,"chat-a",Dict("action"=>"status","id"=>"crash"))["output_bytes"] > 0,
                    10.0;pollint=0.05) === :ok
                recovered = BW.ProcessSupervisor(crashed.directory)
                try
                    BW.restore_process_jobs!(recovered)
                    BW.start_monitor!(recovered)
                    inspect() = BW.managed_process_request(recovered,"chat-a",Dict("action"=>"status","id"=>"crash"))
                    @test timedwait(() -> inspect()["status"] == "lost",10.0;pollint=0.05) === :ok
                    @test !(crash["pgid"] in BW.process_groups_alive())
                    @test occursin("Worker restarted",inspect()["error"])
                    @test inspect()["output_offset"] >= 0
                    @test inspect()["output"] == "crash-output"
                    @test inspect()["output_cursor_reset"]
                finally
                    BW.close_process_jobs!(crashed)
                    recovered.closed = true
                    recovered.monitor === nothing || wait(recovered.monitor)
                end
            end
        finally
            BW.close_process_jobs!(s)
            timedwait(() -> all(j -> !(j.record["status"] in BW.PROCESS_ACTIVE),values(s.jobs)),10.0)
            s.closed = true
            wait(s.monitor)
        end
    end
end

@testitem "unit:managed_processes_windows" tags=[:unit] begin
    using BonitoWorker
    const BW = BonitoWorker
    if Sys.iswindows()
        dir = mktempdir()
        supervisor = BW.ProcessSupervisor(joinpath(dir,"logs"))
        supervisor.monitor = @async BW.monitor_processes!(supervisor)
        status(id) = BW.managed_process_request(supervisor,"windows-chat",Dict("action"=>"status","id"=>id))
        try
            BW.start_process!(supervisor,"windows-chat",["cmd","/d","/c","echo quick-result"];
                id="quick",cwd=dir,label="Quick Windows command")
            @test timedwait(() -> status("quick")["status"] == "succeeded",30.0) === :ok
            @test occursin("quick-result",status("quick")["output"])
            BW.start_process!(supervisor,"windows-chat",["cmd","/d","/c","echo windows-ready & ping -n 300 127.0.0.1 >nul"];
                id="tree",cwd=dir,label="Windows process tree")
            @test timedwait(() -> occursin("windows-ready",status("tree")["output"]),30.0) === :ok
            @test supervisor.jobs[BW.process_key("windows-chat","tree")].job_handle != C_NULL
            @test_throws ErrorException BW.signal_process!(supervisor,"windows-chat","tree","interrupt")
            BW.signal_process!(supervisor,"windows-chat","tree","kill")
            @test timedwait(() -> status("tree")["status"] == "killed",30.0) === :ok
            @test supervisor.jobs[BW.process_key("windows-chat","tree")].job_handle == C_NULL
        finally
            BW.close_process_jobs!(supervisor)
            timedwait(() -> all(j -> !(j.record["status"] in BW.PROCESS_ACTIVE),values(supervisor.jobs)),10.0)
            supervisor.closed = true
            wait(supervisor.monitor)
        end
    end
end

@testitem "unit:process_wait_cancellation" tags=[:unit] begin
    using BonitoMCP
    const M = BonitoMCP
    first, second = Channel{Nothing}(0), Channel{Nothing}(0)
    lock(M.SERVER.waits.lock) do
        push!(M.SERVER.waits.active,first,second)
    end
    try
        M.note_wait_request!(Dict("_mcp_request_id"=>"process-wait-a"),first)
        M.note_wait_request!(Dict("_mcp_request_id"=>"process-wait-b"),second)
        M.handle_cancelled!(Dict("params"=>Dict("requestId"=>"process-wait-a")))
        @test !isopen(first)
        @test isopen(second)
        @test haskey(M.SERVER.inflight,"process-wait-b")
    finally
        for (id,wake) in (("process-wait-a",first),("process-wait-b",second))
            M.clear_inflight_request!(id)
            lock(() -> delete!(M.SERVER.waits.active,wake),M.SERVER.waits.lock)
            isopen(wake) && close(wake)
        end
    end
end

@testitem "unit:managed_process_epochs" tags=[:unit] begin
    using BonitoAgents
    const BT = BonitoAgents
    state = BT.ServerState(;state_dir=mktempdir(),working_dir=mktempdir())
    project = BT.ProjectInfo("epochs","epochs","worker",mktempdir(),"/worker/project",BT.now(BT.UTC))
    state.projects[][project.id] = project
    BT.save_projects!(state)
    epoch = BT.managed_process_epoch(state,project.id)
    restarted = BT.ServerState(;state_dir=state.state_dir,working_dir=state.working_dir)
    @test BT.managed_process_epoch(restarted,project.id) == epoch
    BT.close_managed_processes!(state,project.id)
    current = BT.managed_process_epoch(state,project.id)
    @test current != epoch
    # An offline job remains visibly running pending real cleanup. A late
    # snapshot cannot undo the fence, nor can a server restart forget it.
    frame = Dict{String,Any}("project_id"=>project.id,"id"=>"late","epoch"=>epoch,
        "status"=>"running","revision"=>1,"output_bytes"=>0,"output"=>"",
        "started"=>time(),"label"=>"Late job","pid"=>12345,"argv"=>["sleep","300"],
        "cwd"=>"/worker/project","exitcode"=>nothing)
    BT.managed_process_update!(state,"worker",frame)
    book = BT.process_book(state,project.id)
    @test epoch in book.retired
    @test book.jobs[BT.managed_task_id("worker","late")]["status"] == "running"
    BT.close_managed_processes!(state,project.id)
    again = BT.ServerState(;state_dir=state.state_dir,working_dir=state.working_dir)
    restored = BT.process_book(again,project.id)
    @test epoch in restored.retired && current in restored.retired
    @test restored.epoch != current
end

@testitem "unit:managed_process_taskbar_reconciliation" tags=[:unit] begin
    using BonitoAgents
    const BT = BonitoAgents
    state = BT.ServerState(;state_dir=mktempdir(),working_dir=mktempdir())
    pid = "managed-taskbar"
    book = BT.process_book(state,pid)
    key(worker,id) = BT.managed_task_id(worker,id)
    record(worker,id) = Dict{String,Any}("worker"=>worker,"id"=>id,"status"=>"running",
        "started"=>time(),"connected"=>false,"prompt"=>nothing)
    for id in ("missing","live","updated","dismissed")
        book.jobs[key("desktop",id)] = record("desktop",id)
    end
    book.jobs[key("laptop","remote")] = record("laptop","remote")
    hidden = book.jobs[key("desktop","dismissed")]
    @test BT.dismiss_process_task!(state,pid,"desktop","dismissed")
    @test book.jobs[key("desktop","dismissed")]["status"] == "running"
    @test !haskey(hidden,"dismissed")

    before = BT.active_process_records(book,"desktop")
    book.jobs[key("desktop","updated")] = copy(book.jobs[key("desktop","updated")])
    reported = [book.jobs[key("desktop","live")],book.jobs[key("desktop","dismissed")]]
    @test BT.reconcile_process_list!(book,before,reported) == ["missing"]
    @test book.jobs[key("desktop","missing")]["status"] == "lost"
    for (worker,id) in (("desktop","live"),("desktop","updated"),("laptop","remote"))
        @test book.jobs[key(worker,id)]["status"] == "running"
    end

    restarted = BT.ServerState(;state_dir=state.state_dir,working_dir=state.working_dir)
    restored = BT.process_book(restarted,pid)
    @test restored.jobs[key("desktop","missing")]["status"] == "lost"
    @test restored.jobs[key("desktop","dismissed")]["dismissed"]
end

# A chat's commands on another worker (2026-11-13): which worker a call means, the
# switch it needs there, and which reports of that worker's jobs the chat keeps.
@testitem "unit:remote_jobs" tags=[:unit] begin
    using BonitoAgents
    const BT = BonitoAgents
    state = BT.ServerState(;state_dir=mktempdir(),working_dir=mktempdir())
    p = BT.ProjectInfo("remote-jobs","remote-jobs","wa",mktempdir(),"/a/project",BT.now(BT.UTC))
    state.projects[][p.id] = p
    BT.save_projects!(state)
    for (id,name,home) in (("wa","A","/home/a"),("wb","B","/home/b"),("wc","C",""))
        w = BT.WorkerInfo(id,name,nothing,"h",home,"julia",String[],"/root",:online,BT.now())
        push!(w.capabilities,"managed_process")
        state.workers[][id] = w
    end
    book = BT.process_book(state,p.id)
    worker(args...) = BT.job_worker(state,p,book,Dict{String,Any}(args...)).worker_id
    frame(worker,id) = Dict{String,Any}("project_id"=>p.id,"id"=>id,"epoch"=>book.epoch,
        "status"=>"running","revision"=>1,"output_bytes"=>0,"output"=>"","started"=>time(),
        "label"=>id,"pid"=>7,"argv"=>["sleep","300"],"cwd"=>"/home/b","exitcode"=>nothing)

    @test worker("action"=>"start") == "wa"
    @test worker("action"=>"start","worker"=>"A") == "wa"           # its own worker needs no switch
    err = try worker("action"=>"start","worker"=>"b"); "" catch e; sprint(showerror,e) end
    @test occursin("Running commands on another worker is switched OFF",err)
    p.remote_eval = true
    @test worker("action"=>"start","worker"=>"b") == "wb"
    @test BT.default_job_folder(p,state.workers[]["wa"]) == "/a/project"
    @test BT.default_job_folder(p,state.workers[]["wb"]) == "/home/b"
    @test_throws ErrorException BT.default_job_folder(p,state.workers[]["wc"])

    # B's reports count once the chat started the job there, not before.
    BT.managed_process_update!(state,"wb",frame("wb","job"))
    @test !haskey(book.jobs,BT.managed_task_id("wb","job"))
    BT.managed_process_update!(state,"wb",frame("wb","job"); requested = true)
    @test haskey(book.jobs,BT.managed_task_id("wb","job"))
    later = merge(frame("wb","job"),Dict{String,Any}("revision"=>2,"status"=>"succeeded","exitcode"=>0))
    BT.managed_process_update!(state,"wb",later)
    @test book.jobs[BT.managed_task_id("wb","job")]["status"] == "succeeded"

    # A later call names the job only.
    @test worker("action"=>"status","id"=>"job") == "wb"
    @test worker("action"=>"status","id"=>"unknown") == "wa"
    BT.managed_process_update!(state,"wa",frame("wa","job"))
    @test worker("action"=>"status","id"=>"job") == "wa"              # the chat's own first
    BT.managed_process_update!(state,"wb",frame("wb","twice"); requested = true)
    BT.managed_process_update!(state,"wc",frame("wc","twice"); requested = true)
    @test_throws ErrorException worker("action"=>"status","id"=>"twice")
    @test worker("action"=>"status","id"=>"twice","worker"=>"C") == "wc"
    # A sudo through a bt_ssh connection runs where the connection is.
    BT.managed_process_update!(state,"wb",frame("wb","master"); requested = true)
    @test worker("action"=>"sudo","ssh"=>"master") == "wb"

    # With the switch off again, the jobs on B are out of the agent's reach.
    p.remote_eval = false
    @test_throws ErrorException worker("action"=>"status","id"=>"master")
    # The agent never answers a password prompt, on any worker.
    @test_throws ErrorException BT.process_request(state,p.id,
        Dict{String,Any}("action"=>"answer","id"=>"master","worker"=>"B","seq"=>1,"secret"=>"guess"))
end
