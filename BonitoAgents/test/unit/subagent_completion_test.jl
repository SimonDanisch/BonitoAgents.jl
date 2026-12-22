@testitem "unit:subagent_completion" tags = [:unit] begin

# Deterministic completion for an ASYNC (`run_in_background`) subagent, headless.
#
# The wire has no "subagent finished" frame — claude-agent-acp marks the parent
# tool_call `completed` at LAUNCH (same millisecond as `async_launched`), and the
# subagent then runs for seconds. The ONLY deterministic completion signal is the
# transcript `outputFile` handed back in the launch's
# `_meta.claudeCode.toolResponse` — the TaskBar's loop tails it for the fd-close
# exactly like a background bash. Membership IS liveness: the subagent is live
# iff it's in the bar (`in_taskbar`), and it leaves ONLY via that fd-close (or a
# ⊗ stop) — never by reading the launch-ack `completed` status, never by counting.
# There is no `task_running` flag.

using Test
using BonitoAgents
const BT  = BonitoAgents
const ACP = BonitoAgents.AgentClientProtocol

function headless_model()
    state = BT.serve(; host = "127.0.0.1", port = 0,
                     state_dir = mktempdir(), working_dir = mktempdir())
    return BT.ChatModel(state, mktempdir(); project_id = "proj",
                        agent = BT.WorkerAgent(state, "w1", "/p"))
end

launch_meta(path) = Dict("_meta" => Dict("claudeCode" => Dict("toolResponse" =>
    Dict("isAsync" => true, "status" => "async_launched", "outputFile" => path))))

@testset "ACP surfaces the async subagent's outputFile" begin
    @test :output_file in fieldnames(ACP.TaskCall)
    @test ACP.async_output_file(launch_meta("/tmp/agent.output")) == "/tmp/agent.output"
    @test ACP.async_output_file(Dict()) === nothing                 # no meta
    @test ACP.async_output_file(Dict("_meta" => Dict())) === nothing # partial
end

@testset "update_from_snap! captures outputFile; launch `completed` is NOT done" begin
    model = headless_model()
    task = BT.TaskToolMsg(
        BT.Message("t1", "other", "", "Investigate", "in_progress", "",
                   time(), nothing, model);
        description = "desc", is_background = true)
    @test isempty(task.bg_output_path)
    # The async-launch snapshot carries the outputFile (and status `completed` —
    # the launch ack, which must NOT be read as the subagent finishing).
    snap = ACP.TaskCall("t1", "other", "Investigate", "completed", ACP.ToolContent[],
                        ACP.MessageStream{ACP.ToolCall}(), "desc", "prompt", true, nothing,
                        "/tmp/agent.output")
    BT.update_from_snap!(task, snap)
    @test task.bg_output_path == "/tmp/agent.output"    # captured the poll target
    # `isdone` polls the transcript CONTENT for `"stop_reason":"end_turn"` (the
    # subagent's final response), never the launch-ack status: with no worker to
    # read the file, the poll can't confirm end_turn, so it is NOT done.
    @test BT.isdone(task) == false
end

@testset "isdone ignores the launch-ack `completed`; no outputFile ⇒ stays in the bar" begin
    # A launched async subagent reports tool_call `completed` at LAUNCH (the ack),
    # with no terminal update. `isdone` must NEVER read that status — reading it
    # would finalize the pill a tick after launch. With no outputFile AND no
    # terminal-status TRANSITION (finished_at stays nothing) there is no wire
    # completion signal, so it stays live until the user ⊗-stops it.
    model = headless_model()
    launched = BT.TaskToolMsg(
        BT.Message("t5", "other", "", "Investigate", "completed", "",
                   time(), nothing, model);
        description = "desc", is_background = true)
    @test isempty(launched.bg_output_path) && BT.tool_finished_at(launched) === nothing
    @test BT.isdone(launched) == false                  # launch-ack `completed` ≠ done

    # Drive the bar's OWN poll loop: push it, let the loop tick several times, and
    # assert it stays in the bar (the loop must not finalize a launched subagent).
    push!(BT.chat_taskbar(model), launched)
    @test BT.in_taskbar(launched)
    sleep(2.6)
    @test BT.in_taskbar(launched)

    # The only ways out (no outputFile): a ⊗ stop, here via `finished!`.
    BT.finished!(launched)
    @test !BT.in_taskbar(launched) && BT.tool_finished_at(launched) !== nothing
end

@testset "no outputFile: NEVER auto-finalizes — not finished_at, not a quiet feed" begin
    # The deterministic contract: with no transcript file there is NO completion
    # signal to read, so NOTHING the wire says (the launch-ack `completed`, its
    # `finished_at`) and NO amount of silence retires the pill. It stays until the
    # transcript's `end_turn` marker or a ⊗ stop. No timeout, no staleness guess.
    model = headless_model()
    task = BT.TaskToolMsg(
        BT.Message("t6", "other", "", "Investigate", "in_progress", "",
                   time(), nothing, model);
        description = "desc", is_background = true)
    push!(BT.chat_taskbar(model), task)
    @test BT.in_taskbar(task) && BT.isdone(task) == false
    # The launch-ack stamps finished_at while the subagent runs on — ignored.
    task.message.finished_at = time()
    @test BT.isdone(task) == false
    # Even a long-silent feed does NOT finalize it (no quiet-timeout guessing).
    task.last_activity_at = time() - 100_000.0
    @test BT.isdone(task) == false
    # The only way out (no outputFile): ⊗ stop, here via `finished!`.
    BT.finished!(task)
    @test !BT.in_taskbar(task)
end

@testset "streamed run_in_background / outputFile on a LATER update pins the subagent" begin
    # THE REAL WIRE (regression): claude-agent-acp streams rawInput, so the
    # initial Task `tool_call` arrives with NO run_in_background and NO outputFile
    # — is_background is false, it is NOT pinned yet. Both ride a later
    # `tool_call_update` (the async_launched ack). `update_from_snap!(::TaskToolMsg)`
    # must flip is_background off EITHER signal and `process_update!` must re-pin.
    # (The old mocks put run_in_background in the INITIAL rawInput, so they never
    # exercised this — the subagent pill never showed on the real wire.)
    model = headless_model()
    initial = ACP.TaskCall("t7", "other", "Investigate", "in_progress", ACP.ToolContent[],
                           ACP.MessageStream{ACP.ToolCall}(), "", "", false, nothing, "")  # empty rawInput
    b = BT.build_tool_msg(model, initial)
    BT.send!(model, b)
    @test b.is_background == false && BT.in_taskbar(b) == false     # not a bg task yet

    # The launch-ack update: run_in_background=true AND the transcript outputFile.
    upd = ACP.TaskCall("t7", "other", "Investigate", "completed", ACP.ToolContent[],
                       ACP.MessageStream{ACP.ToolCall}(), "", "", true, nothing, "/tmp/t7.output")
    put!(upd.stream, ACP.TaskCall("t7", "other", "Investigate", "completed", ACP.ToolContent[],
        ACP.MessageStream{ACP.ToolCall}(), "", "", true, nothing, "/tmp/t7.output"))
    close(upd.stream)
    BT.process_update!(b, upd)
    @test b.is_background == true                                   # flipped off the late signal
    @test b.bg_output_path == "/tmp/t7.output"                     # captured the poll target
    @test BT.in_taskbar(b) == true                                 # NOW pinned
    @test BT.is_pinned(model, "t7")
end

@testset "outputFile ALONE (no run_in_background) still pins the subagent" begin
    # Belt-and-suspenders: even if run_in_background never arrives, an outputFile
    # in the launch ack is itself proof of an async detach → background.
    model = headless_model()
    b = BT.build_tool_msg(model,
        ACP.TaskCall("t8", "other", "Investigate", "in_progress", ACP.ToolContent[],
                     ACP.MessageStream{ACP.ToolCall}(), "", "", false, nothing, ""))
    BT.send!(model, b)
    upd = ACP.TaskCall("t8", "other", "Investigate", "completed", ACP.ToolContent[],
                       ACP.MessageStream{ACP.ToolCall}(), "", "", false, nothing, "/tmp/t8.output")
    put!(upd.stream, ACP.TaskCall("t8", "other", "Investigate", "completed", ACP.ToolContent[],
        ACP.MessageStream{ACP.ToolCall}(), "", "", false, nothing, "/tmp/t8.output"))
    close(upd.stream)
    BT.process_update!(b, upd)
    @test b.is_background == true && BT.in_taskbar(b) == true
end

# A subagent the user's Stop interrupted writes an interruption where its
# end_turn would be, and claude sends no completion: the watch ends at that
# marker, and the pill leaves the bar as failed at once, with no report to wait
# for. Before, only end_turn counted and such a pill ran on for good.
@testset "an interrupted subagent leaves the bar, failed; a finished one waits for its report" begin
    model = headless_model()
    sub(id) = (t = BT.TaskToolMsg(BT.Message(id, "other", "", "Investigate", "in_progress", "",
                                             time(), nothing, model);
                                  description = "desc", is_background = true);
               t.bg_output_path = "/tmp/$(id).output"; t)
    h = BT.watch_header(sub("t0"))
    @test h["markers"] == [BT.SUBAGENT_DONE_MARKER, BT.SUBAGENT_STOPPED_MARKER]
    @test h["marker"] == BT.SUBAGENT_DONE_MARKER          # a worker from before `markers`

    stopped = sub("t3")
    stopped.watch.done = true
    stopped.watch.ended_by = BT.SUBAGENT_STOPPED_MARKER
    @test BT.isdone(stopped)
    @test BT.tool_status(stopped) == "failed"
    @test stopped.message.summary == "Interrupted before it finished"
    # Claude sends no notification for it: the agent is told by a note.
    notes = BT.shared(model).bg_notes
    @test any(l -> occursin("Background agent \"desc\" (t3) was interrupted before it finished", l) &&
                   occursin("/tmp/t3.output", l), notes.lines)

    finished = sub("t4")
    finished.watch.done = true
    finished.watch.ended_by = BT.SUBAGENT_DONE_MARKER
    @test !BT.isdone(finished)
    @test finished.phase isa BT.AwaitingReport
    @test BT.tool_status(finished) != "failed"
end

# The session ended under a running background task: Claude can no longer tell
# the agent, so the note does (the resumed session's agent would wait on it).
@testset "a background task the session ended is noted for the agent" begin
    model = headless_model()
    task = BT.TaskToolMsg(BT.Message("t5", "other", "", "Investigate", "in_progress", "",
                                     time(), nothing, model);
                          description = "survey", is_background = true)
    task.bg_output_path = "/tmp/t5.output"
    push!(BT.chat_taskbar(model), task)
    BT.interrupt_background_tasks!(model)
    @test BT.tool_status(task) == "failed"
    @test any(l -> occursin("Background agent \"survey\" (t5) ended with the previous agent session", l),
              BT.shared(model).bg_notes.lines)
end

# Claude's interrupt (the chat's Stop) spares background subagents only when the
# client says it stops them one by one; a Claude session always says so.
@testset "a Claude session starts with per-task stops" begin
    model = headless_model()
    meta = BT.session_meta(BT.ClaudeCodeAgent(), BT.agents_prompt_appendix(BT.shared(model).state, "proj"))
    @test meta["_meta"]["claudeCode"]["options"]["perTaskStopAffordance"] === true
    @test BT.session_meta(nothing, "rules") == Dict{String,Any}()
end

@testset "finished! is the deterministic end (bar's loop off the file's fd-close)" begin
    model = headless_model()
    task = BT.TaskToolMsg(
        BT.Message("t2", "other", "", "Investigate", "in_progress", "",
                   time(), nothing, model);
        description = "desc", is_background = true)
    task.bg_output_path = "/tmp/agent2.output"
    push!(BT.chat_taskbar(model), task)                 # enter the bar (membership = liveness)
    push!(BT.shared(model).msgs_store, task)
    @test BT.is_pinned(model, "t2")
    @test BT.in_taskbar(task)
    BT.finished!(task)                                  # what the bar's loop calls when isdone
    @test BT.tool_finished_at(task) !== nothing
    @test BT.tool_status(task) in ("completed", "failed")        # fd-close ⇒ terminal (not left in_progress)
    @test !BT.is_pinned(model, "t2")
    @test !BT.in_taskbar(task)
end

end
