register!("bt_rules", """
The rules this chat's agent follows beyond the built-in ones, and a way to
propose new ones.

action="list": the server's rules, the user's (for all their chats), this
folder's (for every chat in a project folder of this name) and which packages
in dev/ bring their own AGENTS.md or CLAUDE.md. All of them are already in your
instructions; read them here after a long session.

action="propose": when the user states a lasting rule or preference ("never
push without asking", "this package never specializes to a backend"), propose
it as one `rule` in Markdown with `scope` "user" (it holds for all their chats)
or "folder" (it holds for every chat in this folder). The user sees it on a
card with Accept and Dismiss; nothing is kept unless they accept, and then it
reaches sessions started after. Propose only what the user said should hold
from now on, in their words, one rule per call. A rule about a package's code
belongs in that package's AGENTS.md in its repository instead.
""", Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}(
    "action" => Dict("type" => "string", "enum" => ["list", "propose"], "default" => "list"),
    "scope" => Dict("type" => "string", "enum" => ["user", "folder"], "default" => "user"),
    "rule" => Dict("type" => "string", "description" => "action=propose: the rule, in Markdown"))),
    function(args::AbstractDict)
        result = dev_call("rules"; (Symbol(k) => v for (k, v) in args)...)
        if !result["isError"]
            # JSON keys and worker paths must remain literal in chat Markdown.
            block = only(result["content"])
            block["text"] = "```json\n" * block["text"] * "\n```"
        end
        return result
    end)
