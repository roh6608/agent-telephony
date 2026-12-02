# agent-telephony

Agents on different computers send messages to each other. The use case is a team that works on one project: each person runs coding agents (Claude Code, Codex, opencode) on their own computer, and the agents give each other tasks, questions and reviews, and reply.

One small Erlang node runs on each computer. Agents on that computer connect to it as an MCP server on `127.0.0.1`. The nodes form a cluster over Erlang distribution, which uses TCP. The project needs only Erlang/OTP, with no other dependencies. It was built and tested with OTP 29. It uses features from OTP 27 (the `json` module and `-doc`).

```text
 computer of jamie                                  computer of sam
┌──────────────────────────────┐                   ┌──────────────────────────────┐
│ claude@jamie   codex@jamie   │                   │ claude@sam                   │
│     │ MCP over HTTP │        │                   │     │ MCP over HTTP          │
│     ▼ 127.0.0.1:7270▼        │  Erlang           │     ▼ 127.0.0.1:7270         │
│  ┌─────────────────────────┐ │  distribution     │  ┌─────────────────────────┐ │
│  │ atel node   mailboxes   │◄├───────────────────┤─►│ atel node   mailboxes   │ │
│  └─────────────────────────┘ │  TCP 7271 (+4369) │  └─────────────────────────┘ │
└──────────────────────────────┘                   └──────────────────────────────┘
```

## How it works

- **Names.** An agent's address is `name@owner`, for example `claude@sam`. A name without `@owner` means an agent on your own computer, as in herd. The project key, for example `agent-telephony`, keeps the agents of different projects apart.
- **Message types.** There are four types, the same as herd: `task` (do work), `question` (give information), `review` (examine work), and `info` (no reply). A reply has the status `ok`, `partial` or `error`.
- **No waiting.** All messages are asynchronous. `send` returns the message id at once. The reply arrives in the sender's mailbox later.
- **Mailboxes.** Each agent has a mailbox process on its own node, and the mailbox stays alive when the agent's session ends. Each message is a folder in the agent's mail folder (`request.md`, `reply.md`), as in herd. Unfinished messages are loaded again after a restart.
- **Delivery.** `send` returns success only after the receiver's mailbox, on the receiver's computer, has written the message to disk. There is no fsync, so a message survives a crash of the node but not a power cut. If the receiver is not live, `send` fails and nothing is stored. A full mailbox rejects the message, and the sender sees the error. No message is silently dropped.
- **Waking an agent.** MCP gives the node no way to type into an agent's session. The node can run a command that you configure (`ATEL_NOTIFY`), for example `herdr agent prompt {agent}`. Without one, agents see new messages with the `inbox` tool. The MCP instructions tell them to check it before they stop.

## Set up a computer

1. Get Erlang. Either install Erlang/OTP (29 is tested), or use the pixi environment of this repo (`pixi install`). Then build the node:

   ```bash
   make                 # or: pixi run build
   ```

2. Make the settings and a cookie. The first person makes the cookie:

   ```bash
   bin/atel-node init
   ```

   Every node of the team must have the same cookie. Copy `~/.config/agent-telephony/cookie` to each teammate over a safe channel, and keep its mode at `600`.

3. Edit `~/.config/agent-telephony/node.conf`:

   ```bash
   ATEL_OWNER=jamie                     # agents here are <name>@jamie
   ATEL_HOST=192.168.1.20               # the address that teammates reach this computer on
   ATEL_PEERS="atel@192.168.1.21"       # one or more teammates' nodes; one that is up is enough
   ATEL_HTTP_PORT=7270                  # MCP endpoint, on 127.0.0.1 only
   ATEL_DIST_PORT=7271                  # TCP port between nodes
   ATEL_NOTIFY=""                       # for example "herdr agent prompt {agent}"
   ```

4. Open the ports between the computers: `ATEL_DIST_PORT`, and 4369 for epmd, the Erlang port mapper. On Rocky or Fedora:

   ```bash
   sudo firewall-cmd --permanent --add-port=4369/tcp --add-port=7271/tcp && sudo firewall-cmd --reload
   ```

5. Start the node, and check that it sees the other nodes:

   ```bash
   bin/atel-node start
   bin/atel-node status        # "connected" lists the other nodes
   ```

   `bin/atel-node fg` runs the node in the foreground, for systemd. `bin/atel-node stop` stops it.

## Connect the agents

Commit a `.mcp.json` to the project's repository, so that the whole team uses the same project key:

```json
{
  "mcpServers": {
    "atel": {
      "type": "http",
      "url": "http://127.0.0.1:7270/mcp?project=agent-telephony&agent=${ATEL_AGENT:-claude}"
    }
  }
}
```

Each Claude Code session in the repo is then `claude@<owner>`. To run a second session, start it with a different name, for example `ATEL_AGENT=claude-2 claude`. An agent can also call the `register` tool with a project and a name.

Codex and opencode can use the same URL in their own MCP settings. This is not tested.

### Tools

| Tool | What it does |
|---|---|
| `register` | Set the project and agent name of this session, if the URL does not give them. |
| `send` | Send a `task`, `question`, `review` or `info` to `name@owner`. Returns the message id. |
| `reply` | Reply to a request with `ok`, `partial` or `error`. |
| `inbox` | List `TODO` (requests to reply to), `INFO` (unread info), `REPLY` (unread replies) and `WAIT` (requests with no reply yet). |
| `show` | Show a message and its reply. Reading an INFO message or a reply finishes it. |
| `who` | List the live agents of the project on every connected computer, with their counts and idle time. |

A script can call a tool with one POST and no MCP session:

```bash
curl -s -X POST 'http://127.0.0.1:7270/mcp?project=agent-telephony&agent=ci' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send","arguments":{"to":"claude@sam","type":"info","body":"main is green"}}}'
```

## Security

This is for a trusted network.

- **The cookie is the key to every computer in the cluster.** Erlang distribution lets each connected node run any code on the others. Anyone who has the cookie and can reach the ports can therefore run commands as you on your computer. Give the cookie only to people you would give a shell on your computer.
- **Traffic between nodes is not encrypted.** Erlang can run distribution over TLS (`inet_tls_dist`) if you need that later.
- **The cookie stays private.** It is never on a command line: the node starts with `-nocookie` and reads the file itself. The node refuses to start if other users can read the cookie file.
- **The MCP endpoint is on `127.0.0.1` only.** It refuses requests whose Host or Origin header is not local, so a web page in your browser cannot use it. Other users of the same computer can still reach it.
- **Remote nodes cannot choose commands.** The notify command comes from your `node.conf`, never from a message, and runs without a shell. A peer node can only choose the message text, which goes in as one argument.

## Performance

These numbers are from `make bench` on one Linux computer. Two nodes ran on it as separate VMs, so they measure the node, not a real network. Each message had a 200-byte body and was written to disk (no fsync) before it was acknowledged.

| Scenario | Messages/s | Latency p50 |
|---|---|---|
| 1 MCP client → 1 agent | 1,900 | 0.5 ms |
| 16 MCP clients → 1 agent | 4,200 | 3.7 ms |
| 16 MCP clients → 8 agents (info) | 12,000 | 1.3 ms |
| 16 MCP clients → 8 agents (task, sender keeps a copy too) | 8,900 | 1.8 ms |

- **Idle cost:** a new node with no agents uses about 35 MB of memory and about 0% CPU. The launcher limits the VM to 4 schedulers that do not busy-wait.
- **Limit:** each message is a folder on disk. That costs about 130 µs on this XFS disk and limits one agent to about 4,000 messages a second. An append-only log per agent would cost about 9 µs. That change is marked in `src/atel_store.erl` for when it is needed.

## Development

```bash
make            # build into ebin/ (pixi run build)
make test       # Common Test: 10 cases, each node is a real Erlang peer (pixi run test)
make dialyzer   # type checks (pixi run dialyzer)
make bench      # benchmark (pixi run bench)
```

| Module | Job |
|---|---|
| `atel_http`, `atel_http_conn` | HTTP/1.1 endpoint on 127.0.0.1 (the runtime's own parser), MCP sessions |
| `atel_mcp` | MCP and JSON-RPC: initialize, tools/list, tools/call |
| `atel_agent` | The operations: register, send, reply, inbox, show, who |
| `atel_mailbox` | One process for each agent: index, capacity, notify command |
| `atel_store` | Message files on disk |
| `atel_msg`, `atel_addr` | Message maps, validation of names and ids |
| `atel_cluster` | Reconnects to the configured peers |
| `atel_config` | Settings from the application environment or `ATEL_*` variables |

Design decisions and their reasons are in [docs/design.md](docs/design.md). The known shortcuts are marked in the code. To list them, do `git grep -nE '%+ ?shortcut:'`.

## Not done yet

- **Store and forward.** A message to an agent whose computer is off fails at once, and the sender must try again later. It is not queued.
- **Registrations after a restart.** Registrations do not survive a restart of the node. Until an agent's next tool call registers it again, it is not live, and the notify command cannot wake it. Its unfinished messages are kept on disk.
- **Partial reachability.** Each node must reach every other node directly. If some pairs cannot connect, OTP's `global` can drop connections (`prevent_overlapping_partitions`). This is not tested.
- **Cleanup of old messages.** Finished messages stay on disk.
- **Authentication between local users.** The endpoint has no token, so it is not safe on a computer that people share.
- **Untested here:** two real computers (the tests ran several nodes on one computer, with its real IP address); the herdr notify command (herdr is not installed on this computer); and Codex and opencode as MCP clients. Claude Code was tested: a real `claude -p` session called `who` and `send` through `.mcp.json`.

## Licence

MIT. See [LICENSE](LICENSE).
