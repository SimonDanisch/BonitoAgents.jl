@testitem "unit:subagent_revive" tags = [:unit] begin

# A background subagent that a SendMessage runs again goes back into the bar, and
# the turn whose prompt started or revived a running one ends at its reply:
# Claude's adapter holds that prompt's answer until the subagent is done
# (`holds_answer`). Also for a subagent from before a server restart, whose card
# comes back from the history with the id and transcript its launch result named. On
# 2026-11-11 a revived subagent ran for an hour with nothing in the bar.

using Test
using BonitoAgents
const BT  = BonitoAgents
const ACP = BonitoAgents.AgentClientProtocol

# A ChatModel with a never-started WorkerAgent: no worker, so nothing follows
# the transcript and a card in the bar stays as it is put there. A second one on
# the same `state` is the chat after a server restart: it reads the same history.
server_state() = BT.serve(; host = "127.0.0.1", port = 0,
                          state_dir = mktempdir(), working_dir = mktempdir())
headless_model(state = server_state()) =
    BT.ChatModel(state, "/p"; project_id = "proj", agent = BT.WorkerAgent(state, "w1", "/p"))

# The background launch as its result leaves it: completed, with the subagent's
# id and transcript.
launch(id, agent_id) = ACP.TaskCall(id, "think", "helper", "completed",
    ACP.ToolContent[ACP.TextContent("Async agent launched successfully.")],
    ACP.MessageStream{ACP.ToolCall}(), "helper", "work in the background", true, nothing,
    "/tmp/claude/tasks/$(agent_id).output", agent_id)

function send_message(id, agent_id)
    tc = ACP.GenericTool(id, "other", "SendMessage", "completed", ACP.ToolContent[])
    tc.name = "SendMessage"
    tc.resumed_agent = agent_id
    return tc
end

nstore(model) = length(BT.shared(model).msgs_store)

@testset "the launch result names the subagent" begin
    raw = Dict{String,Any}("_meta" => Dict{String,Any}("claudeCode" => Dict{String,Any}(
        "toolResponse" => Dict{String,Any}("agentId" => "a1", "outputFile" => "/t/a1.output",
                                           "status" => "async_launched"))))
    @test ACP.async_agent_id(raw) == "a1"
    @test ACP.async_output_file(raw) == "/t/a1.output"
    resumed = Dict{String,Any}("_meta" => Dict{String,Any}("claudeCode" => Dict{String,Any}(
        "toolResponse" => Dict{String,Any}("success" => true, "resumedAgentId" => "a1"))))
    @test ACP.resumed_agent_id(resumed) == "a1"
    resumed["_meta"]["claudeCode"]["toolResponse"]["success"] = false
    @test ACP.resumed_agent_id(resumed) === nothing
    @test ACP.resumed_agent_id(raw) === nothing
end

@testset "a SendMessage puts the subagent back in the bar" begin
    model = headless_model()
    tc = launch("toolu_launch", "a1")
    m = BT.send!(model, BT.to_message(model, tc))
    BT.update_from_snap!(m, tc)
    @test m isa BT.TaskToolMsg && m.agent_id == "a1"
    @test !BT.in_taskbar(m)                      # its run is over
    turn_start = nstore(model)
    @test !BT.holds_answer(model, turn_start)

    sm = send_message("toolu_send", "a1")
    card = BT.send!(model, BT.to_message(model, sm))
    BT.update_from_snap!(card, sm)
    @test BT.in_taskbar(m)
    @test m.phase isa BT.Executing
    @test m.bg_offset == -1                     # followed from the transcript's end
    @test BT.tool_status(m) == "in_progress"
    # The turn that revived it waits on it; a later turn does not.
    @test BT.holds_answer(model, turn_start)
    @test !BT.holds_answer(model, nstore(model) + 1)

    # A second SendMessage while it works changes nothing.
    offset = m.since_store
    BT.update_from_snap!(card, sm)
    @test m.since_store == offset

    # One that names no subagent of this chat leaves the bar alone.
    BT.update_from_snap!(card, send_message("toolu_other", "zz"))
    @test count(t -> t isa BT.TaskToolMsg, BT.chat_taskbar(model).items[]) == 1
end

@testset "after a restart, the card from the history is revived" begin
    state = server_state()
    model = headless_model(state)
    tc = launch("toolu_launch", "a1")
    m = BT.send!(model, BT.to_message(model, tc))
    BT.update_from_snap!(m, tc)
    BT.persist_tool_content!(model.history, tc)
    close(m)                                     # finished: its row goes to the history

    restarted = headless_model(state)
    restored = only(t for t in BT.shared(restarted).msgs_store if t isa BT.TaskToolMsg)
    @test BT.tool_id(restored) == "toolu_launch"
    @test restored.agent_id == "a1"
    @test restored.bg_output_path == "/tmp/claude/tasks/a1.output"
    @test restored.description == "helper"
    @test !BT.in_taskbar(restored)

    turn_start = nstore(restarted)
    sm = send_message("toolu_send", "a1")
    card = BT.send!(restarted, BT.to_message(restarted, sm))
    BT.update_from_snap!(card, sm)
    @test BT.in_taskbar(restored)
    @test BT.holds_answer(restarted, turn_start)
end

# A running subagent, as the live path leaves it: its launch's body kept, its
# card in the bar, and no history row yet (that comes as it leaves the bar).
function running_subagent(model)
    tc = launch("toolu_launch", "a1")
    m = BT.send!(model, BT.to_message(model, tc))
    BT.update_from_snap!(m, tc)
    BT.persist_tool_content!(model.history, tc)
    BT.pin_tool!(model, m)
    return m
end

# 2026-12-09: the cap on live agents closed a chat while its subagent ran. The
# card had not become history, so the reopened chat had none, a SendMessage
# found nothing to revive, and the chat sat busy on the held answer for as long
# as the subagent ran.
@testset "a subagent whose card was never history comes back from its launch" begin
    state = server_state()
    model = headless_model(state)
    @test BT.in_taskbar(running_subagent(model))

    restarted = headless_model(state)
    @test !any(t -> t isa BT.TaskToolMsg, BT.shared(restarted).msgs_store)
    turn_start = nstore(restarted)
    sm = send_message("toolu_send", "a1")
    card = BT.send!(restarted, BT.to_message(restarted, sm))
    BT.update_from_snap!(card, sm)
    revived = only(t for t in BT.shared(restarted).msgs_store if t isa BT.TaskToolMsg)
    @test BT.tool_id(revived) == "toolu_launch"
    @test revived.agent_id == "a1"
    @test revived.bg_output_path == "/tmp/claude/tasks/a1.output"
    @test BT.tool_title(revived) == "helper"
    @test BT.in_taskbar(revived)
    @test revived.phase isa BT.Executing
    @test BT.holds_answer(restarted, turn_start)
    # Another SendMessage finds this card: no second one.
    BT.update_from_snap!(card, sm)
    @test count(t -> t isa BT.TaskToolMsg, BT.shared(restarted).msgs_store) == 1
    # A subagent no launch of this chat names stays unknown.
    BT.update_from_snap!(card, send_message("toolu_other", "zz"))
    @test count(t -> t isa BT.TaskToolMsg, BT.shared(restarted).msgs_store) == 1
    close(BT.shared(model).taskbar)
    close(BT.shared(restarted).taskbar)
end

# Closing a chat emptied its bar on the spot, so nothing ended the running
# subagent's card or wrote it to the history: the reopened chat had no card.
@testset "a chat that closes ends its running subagent's card into the history" begin
    state = server_state()
    p = BT.ProjectInfo("proj", "proj", "w1", mktempdir(), "/p", BT.now(BT.UTC))
    state.projects[]["proj"] = p
    model = headless_model(state)
    state.chat_models["proj"] = model
    m = running_subagent(model)
    BT.stop_session!(state, p)
    @test !BT.in_taskbar(m)
    @test BT.tool_status(m) == "failed"
    restored = only(t for t in BT.shared(headless_model(state)).msgs_store if t isa BT.TaskToolMsg)
    @test BT.tool_id(restored) == "toolu_launch"
    @test restored.agent_id == "a1"
    @test BT.tool_status(restored) == "failed"
end

end
