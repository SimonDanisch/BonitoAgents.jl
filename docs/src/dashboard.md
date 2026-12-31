# The Dashboard

The dashboard is the page behind the BonitoAgents logo. It has two parts: a
strip with your workers, and a card for your widgets.

## Workers and new projects

The strip shows every connected worker, with a dot when an update waits for it
and the number of those that are offline. From here you start a project:

- **New project**, or a click on a worker, opens a folder of that worker as a
  chat.
- **From GitHub** clones a repository onto a worker. For an issue or a pull
  request, its chat starts on it.

Below are the commands that install a worker, or update one, for Linux, macOS and
Windows. On a server with logins, **Add a worker with a new token** has the command
for a new machine.

**Settings → Workers** has everything else about a worker: its name and colour,
the sessions found on it, who may use it, and its token. See
[Workers & Machines](@ref).

## Widgets

**+ Widget** lists what there is:

- **Recent chats** and **Apps**, which a new dashboard starts with.
- Widgets of the server's apps, such as the **To-dos** and **Today's breaks**.
- **An app of your own**: any Julia file whose last value is a Bonito app or a
  plot. Apps you shared with `bt_share` are listed, others you pick by worker and
  path.
- **A folder** of a worker, picked the same way: its files as thumbnails, to browse,
  preview and sort. See [Folders](@ref).

Drag a widget by its tab to put it beside, above or on top of another one, and
drag the border between two to resize them. The layout is saved to your account,
so every browser shows the same dashboard.

A widget's ⋯ menu moves it to another place, renames it or removes it:

| Place | What it is good for |
| --- | --- |
| **Dashboard** | an overview of several things |
| **Sidebar** | an entry of its own under **Pinned**, that opens it as a page |
| **Next to a chat** | what you watch while you work in that chat |

A widget next to a chat stays with that chat, and goes when the chat is deleted.

## Pinning an app

When an agent shares an app with `bt_share`, the card in the chat has a **Pin**
button: on the dashboard, in the sidebar, or next to that chat. A Julia file you
open in the file view has the same button, and so has a folder an agent shows.

A pinned app is there to stay:

- It starts when somebody looks at it, and keeps running after you close the
  browser.
- When its worker restarts or goes away, the widget says so and the app starts
  again as soon as the worker is back. The same goes for an app whose Julia
  process dies.
- When the file changes, the app is evaluated again.
- When it fails, the widget shows the error and **Try again**. It is also tried
  again by itself, less and less often.

Pinned apps share one Julia process per worker, separate from your chats, and
use the environment of the project their file is in. **Restart its Julia** in the
⋯ menu starts that process anew, for all pinned apps on the worker.

It has to be a file. A result that exists only in a chat's Julia session cannot
be pinned, since nothing could start it again: ask the agent to save it as a
file and share that one.

Your own apps can offer widgets too, see [Widgets of an app](@ref).
