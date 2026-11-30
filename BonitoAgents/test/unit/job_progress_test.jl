@testitem "unit:job_progress" tags=[:unit] begin
    using BonitoAgents, BonitoMCP, JSON
    const B=BonitoAgents
    const P=BonitoMCP.BonitoProgress
    state=B.ServerState(;state_dir=mktempdir(),working_dir=mktempdir())
    book=B.job_book(state,"progress-test")
    context=Dict("BONITOAGENTS_PROGRESS_ADDR"=>"","BONITOAGENTS_PROGRESS_TOKEN"=>"")
    job=P.progress("Render \"frames\"\nλ";id="farm",total=100,context)
    @test JSON.parse(P.encode(job.snapshot)) == job.snapshot
    B.job_update!(book,job.snapshot,"worker-a","connection-a")
    @test book.changed[]["farm"]["completed"] == 0
    P.update!(job,32;detail="32 validated frames")
    B.job_update!(book,job.snapshot,"worker-a","connection-a")
    @test book.changed[]["farm"]["completed"] == 32
    old=copy(job.snapshot)
    P.finish!(job)
    B.job_update!(book,job.snapshot,"worker-a","connection-a")
    B.job_update!(book,old,"worker-a","connection-a")
    @test book.changed[]["farm"]["status"] == "completed"
    @test book.changed[]["farm"]["completed"] == 100
    B.progress_disconnected!(book,"connection-a")
    restored=B.ServerState(;state_dir=state.state_dir,working_dir=state.working_dir)
    @test B.job_book(restored,"progress-test").changed[]["farm"]["status"] == "completed"
    resumed=P.progress("Resume";id="farm",total=200,completed=100,context)
    B.job_update!(book,resumed.snapshot,"worker-b","connection-b")
    B.job_update!(book,job.snapshot,"worker-a","connection-a")
    B.progress_disconnected!(book,"connection-a")
    @test book.changed[]["farm"]["label"] == "Resume"
    @test book.changed[]["farm"]["connected"]
    P.update!(resumed,120)
    B.job_update!(book,resumed.snapshot,"worker-b","connection-b")
    B.progress_disconnected!(book,"connection-b")
    @test !book.changed[]["farm"]["connected"]
    @test book.changed[]["farm"]["completed"] == 120
    @test book.changed[]["farm"]["status"] == "running"
    malformed=merge(resumed.snapshot,Dict("completed"=>NaN))
    @test_throws ArgumentError B.job_update!(book,malformed,"worker-b","connection-b")
    @test_throws ArgumentError P.update!(resumed,Inf)
    @test_throws ArgumentError P.update!(resumed,201)
    @test_throws ArgumentError P.update!(resumed,-1)
    @test_throws ArgumentError P.progress("bad";id="",context)
    @test_throws ArgumentError P.update!(resumed,120;detail=repeat("x",4097))
    book.changed[]["farm"]["dismissed"]=true
    P.update!(resumed,121)
    B.job_update!(book,resumed.snapshot,"worker-b","connection-b")
    @test book.changed[]["farm"]["dismissed"]
    B.progress_worker_connected!(state,"worker-b",false)
    @test !book.changed[]["farm"]["worker_online"]
    B.progress_worker_connected!(state,"worker-b",true)
    @test book.changed[]["farm"]["worker_online"]
    P.fail!(resumed,"renderer failed")
    B.job_update!(book,resumed.snapshot,"worker-b","connection-b")
    @test book.changed[]["farm"]["status"] == "failed"
    @test book.changed[]["farm"]["completed"] == 121
    @test isempty(state.chat_models) # telemetry never creates or prompts an agent
    @test state.turn_signal[] == 0
    @test state.chat_signal[] == 0
    captured=Ref{P.Job}()
    @test P.progress("callback";total=10,context) do job
        captured[]=job
        job(4,10)
        @test job.snapshot["completed"]==4
        :result
    end == :result
    @test captured[].snapshot["status"]=="completed"
    @test_throws ErrorException P.progress("failed callback";total=10,context) do job
        captured[]=job
        job(3,10)
        error("render failed")
    end
    @test captured[].snapshot["status"]=="failed"
    @test captured[].snapshot["completed"]==3
    close(captured[])
    @test_throws ArgumentError P.update!(captured[],4)
    cancelled=P.progress("Cancelled farm";total=10,completed=3,context)
    P.cancel!(cancelled)
    @test cancelled.snapshot["status"]=="cancelled"
    @test cancelled.snapshot["completed"]==3
    P.update!(cancelled,4)
    @test cancelled.snapshot["completed"]==3
end

@testitem "unit:progress_inprocess" tags=[:unit] begin
    using BonitoAgents, BonitoMCP
    B = BonitoAgents
    P = BonitoMCP.BonitoProgress
    state = B.ServerState(; state_dir=mktempdir(), working_dir=mktempdir())
    context = B.ChatProgress(state, "shared-progress", "worker-a")
    job = P.progress(context, "Sharing result"; id="share", total=4)
    record() = context.book.changed[]["share"]
    @test record()["status"] == "running"
    @test record()["completed"] == 0
    P.update!(job, 2; detail="Uploading")
    @test record()["completed"] == 2
    @test record()["detail"] == "Uploading"
    @test P.flush_progress(job; timeout=0.1)
    @test job.task === nothing # in-process work needs no relay task or socket
    @test_throws ArgumentError P.update!(job, 5)
    P.finish!(job)
    @test record()["completed"] == 4
    @test record()["status"] == "completed"
    seq = record()["seq"]
    P.update!(job, 3)
    P.fail!(job, "late callback")
    @test record()["seq"] == seq
    @test record()["status"] == "completed"
    failed = P.progress(context, "Continue on worker"; id="continue", total=10)
    P.update!(failed, 3)
    P.fail!(failed, "Worker disconnected")
    @test context.book.changed[]["continue"]["status"] == "failed"
    @test context.book.changed[]["continue"]["completed"] == 3
    cancelled = P.progress(context, "Cancel sharing"; id="cancel")
    P.cancel!(cancelled)
    @test context.book.changed[]["cancel"]["status"] == "cancelled"
    @test isempty(state.chat_models)
    @test state.turn_signal[] == 0
end

@testitem "unit:progress_offline" tags=[:unit] begin
    using BonitoMCP, Sockets
    P=BonitoMCP.BonitoProgress
    listener=Sockets.listen(Sockets.localhost,0)
    port=Sockets.getsockname(listener)[2]
    close(listener) # A real unavailable endpoint, with no server accepting it.
    context=Dict("BONITOAGENTS_PROGRESS_ADDR"=>"127.0.0.1:$port","BONITOAGENTS_PROGRESS_TOKEN"=>"test-grant")
    job=P.progress("Offline farm";total=10000,context)
    try
        updates=@async for done in 1:10000; P.update!(job,done); end
        @test timedwait(()->istaskdone(updates),2.0) === :ok
        fetch(updates)
        @test job.snapshot["completed"]==10000
        @test !P.flush_progress(job;timeout=0.05)
        @test job.acknowledged==0
    finally
        close(job)
    end
    @test timedwait(()->istaskdone(job.task),2.0) === :ok
    @test job.socket===nothing
end

# A reporter whose relay connection drops (a server or worker restart) comes back
# by itself within a heartbeat, with no new update from its computation: it
# repeats its last state. It used to wait for the next update, so a long phase
# without one showed "Disconnected" like a dead job. And a repeat on the same
# connection is no news for the server's tabs.
@testitem "unit:progress_heartbeat" tags=[:unit] begin
    using BonitoAgents, BonitoMCP, Sockets, JSON
    using Bonito: on
    const B=BonitoAgents
    const P=BonitoMCP.BonitoProgress
    listener=Sockets.listen(Sockets.localhost,0)
    port=Sockets.getsockname(listener)[2]
    received=Channel{Tuple{Int,Int}}(64)    # (connection number, seq)
    server=@async begin
        n=0
        while isopen(listener)
            sock=try accept(listener) catch e; e isa Base.IOError || rethrow(); break end
            n+=1
            @async begin
                conn=n
                try
                    P.receive_frame(sock) == "grant" || error("bad grant")
                    P.send_frame(sock,"ok")
                    while true
                        frame=JSON.parse(P.receive_frame(sock))
                        put!(received,(conn,frame["seq"]))
                        P.send_frame(sock,"ok $(frame["seq"])")
                        conn==1 && (close(sock); break)   # the relay drops after one update
                    end
                catch e
                    (e isa EOFError || e isa Base.IOError) || rethrow()
                end
            end
        end
    end
    context=Dict("BONITOAGENTS_PROGRESS_ADDR"=>"127.0.0.1:$port","BONITOAGENTS_PROGRESS_TOKEN"=>"grant")
    job=P.progress("Long phase";total=10,completed=3,context)
    try
        @test take!(received)==(1,1)
        # No update follows; the reporter is back on a new connection anyway,
        # with the same state, and goes on repeating it there.
        t0=time()
        @test timedwait(()->isready(received),10.0) === :ok
        @test take!(received)==(2,1)
        @test time()-t0 < 8
        @test timedwait(()->isready(received),10.0) === :ok
        @test take!(received)==(2,1)
    finally
        close(job); close(listener)
    end

    # The server: a repeat on the same connection changes nothing; one on a
    # new connection marks the job connected again.
    state=B.ServerState(;state_dir=mktempdir(),working_dir=mktempdir())
    book=B.job_book(state,"heartbeat-test")
    local_job=P.progress("Repeat";id="r",total=10,completed=3,context=Dict("BONITOAGENTS_PROGRESS_ADDR"=>"","BONITOAGENTS_PROGRESS_TOKEN"=>""))
    B.job_update!(book,copy(local_job.snapshot),"w","c1")
    notified=Ref(0)
    on(_->(notified[]+=1),book.changed)
    B.job_update!(book,copy(local_job.snapshot),"w","c1")
    @test notified[]==0
    B.progress_disconnected!(book,"c1")
    @test !book.changed[]["r"]["connected"]
    n=notified[]
    B.job_update!(book,copy(local_job.snapshot),"w","c2")
    @test notified[]==n+1
    @test book.changed[]["r"]["connected"] && book.changed[]["r"]["connection"]=="c2"
end

@testitem "unit:progress_logging" tags=[:unit] begin
    using BonitoMCP, Logging
    const P=BonitoMCP.BonitoProgress
    context=Dict("BONITOAGENTS_PROGRESS_ADDR"=>"","BONITOAGENTS_PROGRESS_TOKEN"=>"")
    logger=P.progress_logger(NullLogger();context)
    with_logger(logger) do
        @info "Render frames" progress=0.25 _id=:render completed=25 total=100 unit="frames"
        @info "Render frames" progress=1.0 _id=:render completed=100 total=100
        @info "Render frames" progress="done" _id=:render
        @info "Interrupted render" progress=0.2 _id=:interrupted
        @info "Interrupted render" progress="done" _id=:interrupted
        @info "ordinary log remains ordinary"
    end
    @test length(logger.jobs) == 2
    @test logger.jobs["render"].snapshot["status"] == "completed"
    @test logger.jobs["render"].snapshot["completed"] == 100
    @test logger.jobs["interrupted"].snapshot["status"] == "closed"
    @test logger.jobs["interrupted"].snapshot["completed"] == 0.2
    first_generation=logger.jobs["render"].snapshot["generation"]
    with_logger(logger) do
        @info "Render again" progress=0.1 _id=:render
    end
    @test logger.jobs["render"].snapshot["generation"] != first_generation
    @test logger.jobs["render"].snapshot["status"] == "running"
end
