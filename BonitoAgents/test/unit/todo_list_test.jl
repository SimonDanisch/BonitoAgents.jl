# The to-do tree as data: what each change does to the items around it, how the
# list sorts, what ends up under Triage and in the archive, and that a proposal
# is only carried out when it is accepted.
@testitem "unit:todo_list" tags = [:unit] begin
    using BonitoAgents
    using Dates
    const Todo = BonitoAgents.BonitoTodo
    const AppError = BonitoAgents.AppError

    # "  #2 b" for a to-do one level down.
    shown(l; kw...) = [("  "^d) * "#$(t.id) $(t.text)" for (d, t) in Todo.outline(l; kw...)]
    # Items as `parent => text`, numbered from 1.
    function tree(items...)
        l = Todo.TodoList(; version = 2)
        foreach(((parent, text),) -> Todo.add!(l, text; parent), items)
        return l
    end
    aged!(l, id, days) = (l[id] = Todo.change(l[id]; created = now(UTC) - Day(days), changed = nothing))

    @testset "a tree, sorted by priority" begin
        l = tree(0 => "a", 1 => "a1", 2 => "a11", 0 => "b", 0 => "c", 0 => "d")
        @test shown(l) == ["#1 a", "  #2 a1", "    #3 a11", "#4 b", "#5 c", "#6 d"]
        Todo.edit!(l, 5; priority = "High")
        Todo.edit!(l, 1; priority = "low")
        Todo.edit!(l, 6; priority = "normal")
        # Undecided ones come before the low ones, so they aren't lost.
        @test shown(l) == ["#5 c", "#6 d", "#4 b", "#1 a", "  #2 a1", "    #3 a11"]
        @test shown(l; root = 2) == ["#2 a1", "  #3 a11"]
        @test_throws AppError Todo.edit!(l, 1; priority = "urgent")
        @test_throws AppError Todo.edit!(l, 1; text = "  ")
        @test_throws AppError Todo.add!(l, "x"; parent = 99)
    end

    @testset "checking off and opening again" begin
        l = tree(0 => "a", 1 => "a1", 1 => "a2")
        Todo.check!(l, 2, true; by = "c1", note = "first")
        Todo.check!(l, 2, true; by = "c2", note = "again")
        @test (l[2].done_by, l[2].note) == ("c1", "first")
        # The rest goes along with the whole.
        Todo.check!(l, 1, true)
        @test all(Todo.isdone, l.todos) && l[2].done_by == "c1" && isempty(l[3].note)
        # Open work below a finished to-do opens that one too.
        Todo.check!(l, 3, false)
        @test map(Todo.isdone, l.todos) == [false, true, false]
        Todo.check!(l, 1, true)
        Todo.add!(l, "a11"; parent = 2)
        @test map(Todo.isdone, l.todos) == [false, false, true, false]
    end

    @testset "moving" begin
        l = tree(0 => "a", 0 => "b", 0 => "c", 1 => "a1")
        Todo.move!(l, 3, 0; beside = 1, after = false)
        @test shown(l) == ["#3 c", "#1 a", "  #4 a1", "#2 b"]
        Todo.move!(l, 3, 0; beside = 1, after = true)
        @test shown(l) == ["#1 a", "  #4 a1", "#3 c", "#2 b"]
        Todo.move!(l, 1, 2)
        @test shown(l) == ["#3 c", "#2 b", "  #1 a", "    #4 a1"]
        @test_throws AppError Todo.move!(l, 2, 4)              # below itself
        @test_throws AppError Todo.move!(l, 2, 0; beside = 4)  # not a sibling there
        # Next to an important one means as important, or it would jump away again.
        Todo.edit!(l, 3; priority = "high")
        Todo.move!(l, 2, 0; beside = 3, after = false)
        @test l[2].priority == "high" && first(shown(l)) == "#2 b"
    end

    @testset "archive, restore, delete" begin
        l = tree(0 => "a", 1 => "a1", 2 => "a11", 0 => "b")
        Todo.archive!(l, 1; note = "not now")
        @test shown(l) == ["#4 b"]
        # Its parent is archived too, so it comes back to the top, with what is below it.
        Todo.restore!(l, 2)
        @test shown(l) == ["#2 a1", "  #3 a11", "#4 b"]
        Todo.restore!(l, 1)
        @test "#1 a" in shown(l) && isempty(l[1].note)
        Todo.delete!(l, 2)
        @test [t.id for t in l.todos] == [1, 4]
        @test Todo.add!(l, "next").id == 5                     # numbers aren't handed out again
        # Below an entry it goes back to that entry, which comes back with it.
        p = Todo.entry!(l, "project:w:/p", "P")
        c = Todo.entry!(l, "chat:c1", "C"; parent = p.id)
        t = Todo.add!(l, "t"; parent = c.id)
        Todo.archive!(l, p.id)
        Todo.restore!(l, t.id)
        @test last(shown(l), 3) == ["#6 P", "  #7 C", "    #8 t"]
        Todo.archive!(l, p.id)
        @test Todo.entry!(l, "chat:c1", "C"; parent = p.id).id == c.id && !Todo.isarchived(l[p.id])
    end

    @testset "entries hold to-dos and are none" begin
        l = tree(0 => "mine")
        p = Todo.entry!(l, "project:w:C:/p", "P")
        @test Todo.entry_project(p) == (worker_id = "w", path = "C:/p") && isempty(Todo.entry_chat(p))
        @test shown(l) == ["#1 mine"]                          # empty: not shown
        t = Todo.add!(l, "t"; parent = p.id, priority = "high")
        @test shown(l) == ["#1 mine", "#2 P", "  #3 t"]        # after the user's own
        for f in (() -> Todo.check!(l, p.id, true), () -> Todo.edit!(l, p.id; text = "x"),
                  () -> Todo.merge!(l, t.id, p.id))
            @test_throws AppError f()
        end
        Todo.check!(l, t.id, true)
        @test shown(l; done = false) == ["#1 mine"]
    end

    @testset "finished to-dos go to the archive after a week" begin
        l = tree(0 => "a", 1 => "a1", 0 => "b", 3 => "b1", 0 => "c")
        for id in (1, 4, 5)
            Todo.check!(l, id, true)
        end
        l[5] = Todo.change(l[5]; done_at = now(UTC) - Day(2))
        for id in (1, 2, 4)
            l[id] = Todo.change(l[id]; done_at = now(UTC) - Day(8))
        end
        Todo.tidy!(l)
        @test [t.id for t in l.todos if Todo.isarchived(t)] == [1, 2, 4]
    end

    @testset "what needs a decision" begin
        l = tree(0 => "a", 1 => "a1", 0 => "b")
        p = Todo.entry!(l, "project:w:/p", "P")
        c = Todo.entry!(l, "chat:c1", "C"; parent = p.id)
        t = Todo.add!(l, "t"; parent = c.id, priority = "low")
        gone(id) = id == "c1"
        why(id; gone = Returns(false)) = Todo.triage_reasons(l, l[id], gone)
        @test why(1) == ["no priority"] && isempty(why(2))     # a part goes with the whole
        Todo.edit!(l, 1; priority = "normal")
        @test isempty(why(1)) && isempty(why(t.id))
        @test why(t.id; gone) == ["its chat was deleted"]
        Todo.keep!(l, t.id, gone)
        @test l[t.id].parent == p.id && isempty(why(t.id; gone))
        foreach(id -> aged!(l, id, 40), (1, 2, 3))
        @test why(1) == ["untouched for 40 days"]
        Todo.edit!(l, 2; text = "a1 changed")                  # work on a part counts
        @test isempty(why(1))
        @test why(3) == ["no priority", "untouched for 40 days"]
        Todo.keep!(l, 3, gone)
        @test why(3) == ["no priority"]
        Todo.check!(l, 3, true)
        @test isempty(why(3))
    end

    @testset "proposals" begin
        propose!(l, todo, action, value = "") = Todo.suggest!(l, Todo.Suggestion(todo, action, value, "because"))
        l = tree(0 => "a", 1 => "a1", 0 => "a again", 0 => "b", 0 => "c", 0 => "d")
        l[3] = Todo.change(l[3]; details = "more about it", chats = ["c1"])
        propose!(l, 1, "priority", "low")
        propose!(l, 1, "priority", "high")                     # replaces the first
        propose!(l, 3, "merge", "#1")
        propose!(l, 4, "text", "b, spelled out")
        propose!(l, 5, "done")
        propose!(l, 6, "drop")
        @test length(l.suggestions) == 5
        # One that can't be carried out is refused, and nothing has changed so far.
        for (todo, action, value) in ((1, "merge", "2"), (1, "merge", "99"), (1, "move", "2"), (1, "move", "x"),
                                      (1, "priority", ""), (1, "priority", "urgent"), (1, "explode", ""))
            @test_throws AppError propose!(l, todo, action, value)
        end
        @test shown(l) == ["#1 a", "  #2 a1", "#3 a again", "#4 b", "#5 c", "#6 d"]
        for (todo, action) in ((1, "priority"), (3, "merge"), (4, "text"), (5, "done"))
            Todo.decide!(l, todo, action, true)
        end
        Todo.decide!(l, 6, "drop", false)
        @test l[1].priority == "high" && occursin("a again\nmore about it", l[1].details) && l[1].chats == ["c1"]
        @test Todo.isarchived(l[3]) && l[3].note == "Merged into #1"
        @test l[4].text == "b, spelled out" && l[5].note == "because" && Todo.isopenitem(l[6])
        @test isempty(l.suggestions)
        # One for an item that got done meanwhile goes with it.
        propose!(l, 6, "drop")
        Todo.check!(l, 6, true)
        @test isempty(Todo.tidy!(l).suggestions)
    end
end
