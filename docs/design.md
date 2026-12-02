# Design decisions

These decisions shaped the wire protocol and the code. The repo has no decision register yet. Each entry has a title, a decision, a reason and the alternatives, so `decide add` can record it later if you run `decide init`.

## 1. Erlang distribution between nodes

**Decision.** The nodes talk over Erlang distribution: TCP, a shared cookie, and a fixed port (`inet_dist_listen_min/max`) plus epmd on 4369. `pg` holds a group for each agent, `{agent, Project, Name}`, so each node knows where every mailbox is.

**Reason.** The network is trusted, and distribution gives ordered delivery, monitors, membership and node-down detection without new code. Both nodes and the clients ran on one computer, and the HTTP path and the node-to-node path measured the same (about 10,000 to 12,000 messages a second), so distribution is not the bottleneck there. Over a real network that is untested.

**Alternatives.**
- A custom TCP protocol (`gen_tcp`, `{packet, 4}`, `binary_to_term(..., [safe])`). This keeps a peer from running code on your computer, but it needs its own membership, routing and reconnect code. Use it if the cluster must include people you do not trust with a shell.
- Distribution over TLS. This is a configuration change, for when the network is not private.

## 2. MCP endpoint inside the node; no client program

**Decision.** The node serves MCP's Streamable HTTP transport on `127.0.0.1`. Agents connect to it directly. There is no CLI.

**Reason.** This was chosen over a CLI. A CLI written in Erlang starts a VM for each call (0.35 s here, and about 5 s of CPU with the default 80 schedulers), and a CLI in Python adds a second language. With MCP, each agent sends structured tool calls, so a message body needs no shell quoting.

**Alternatives.**
- An escript CLI (about 0.5 s for each call).
- A Python CLI (about 0.04 s for each call).

## 3. Addresses are `name@owner`, and the project key comes from `.mcp.json`

**Decision.** The node adds its owner (`ATEL_OWNER`) to a short agent name. A name with no `@owner` means an agent on the local node. The project key is in the URL of the committed `.mcp.json`.

**Reason.** Every person has a `claude`, so short names alone would collide. Repository paths differ on each computer, so a path cannot be the key. A file that the team commits gives everyone the same key.

**Alternatives.**
- Names that are unique across the cluster, with no owner: they collide.
- A project key from the git remote: the MCP server cannot see the agent's working folder.

## 4. A send succeeds only when the receiver has the message on disk

**Decision.**
- `send` is a synchronous call to the receiver's mailbox, wherever it is. The mailbox writes the message (temporary file, then rename, no fsync) before it acknowledges.
- A receiver that is not live is an error, and nothing is stored.
- A full mailbox (`max_pending`, 10,000 unhandled messages) rejects the message.
- A request that needs a reply is copied to the sender's mailbox first, so its reply always has a place to land. The copy is removed only when the request certainly did not arrive. When the connection drops during the call, the outcome is unknown, so the copy stays.
- If the acknowledgement of a reply is lost, a retry of the reply finishes the request, because only the receiver can reply to it.

**Reason.** Distribution drops messages silently when a connection fails, and laptops go offline, so only an acknowledgement shows that a message arrived. The node fails loudly rather than guessing, the same as herd's exit code 4.

**Alternatives.**
- Fire and forget: messages can be lost silently.
- Store and forward to offline agents: a later feature.

## 5. One folder per message, as herd does

**Decision.** `<data>/mail/<project>/<agent>/<id>/request.md`, `reply.md` and `.done`. Only the agent's own mailbox writes to its folder. Unfinished messages are indexed in memory and loaded again when the mailbox starts.

**Reason.** The files are easy to read and survive a crash, and they match herd. The cost is about 130 µs of file system work for each message. That limits one agent to about 4,000 messages a second and one node to about 10,000, which is far more than coding agents produce.

**Alternatives.**
- An append-only log for each agent (about 9 µs a message): it needs compaction. See the `shortcut:` comment in `src/atel_store.erl`.

## 6. Low overhead on each computer

**Decision.** The launcher sets these VM flags:
- `+S 4:4`, `+SDcpu 1:1`, `+SDio 4`: fewer scheduler threads;
- `+sbwt none`, `+sbwtdcpu none`, `+sbwtdio none`: schedulers do not busy-wait;
- `+P 131072`, `+Q 8192`: smaller process and port tables.

Mailboxes hibernate after 30 s without use.

**Reason.** The VM's defaults start one scheduler for each core (80 on the test computer), and the schedulers busy-wait. Measured:

| VM flags | Idle memory |
|---|---|
| Defaults | 111 MB |
| `+S 2:2` and no busy wait | 64 MB |
| These flags | about 35 to 41 MB |

Idle CPU is about 0%. Twice the schedulers gave only about 10% more throughput, because the disk write is the limit.

## 7. The cookie never appears on a command line

**Decision.** The launcher starts the VM with `-nocookie`. `atel_app:boot/0` reads the cookie from `~/.config/agent-telephony/cookie`, and refuses to start if other users can read the file.

**Reason.** The Erlang launcher copies an `-args_file` onto the command line of the VM. A `-setcookie` would then be visible to every user in `ps`, and the cookie gives code execution on every node.

## 8. Push to agents through a command the operator configures

**Decision.** The node does not open an MCP event stream. On a new message, the mailbox runs `ATEL_NOTIFY` (for example `herdr agent prompt {agent}`). The command runs with no shell, and the message line is its last argument. One command runs at a time, and a burst of messages becomes one summary line.

**Reason.** MCP clients do not turn server notifications into prompts. The command comes from `node.conf` and never from a message or a model, so a peer can choose only the text of the line.
