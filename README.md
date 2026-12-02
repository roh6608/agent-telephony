# agent-telephony

Agents on different computers send messages to each other. The use case is a team that works on one project: each person runs coding agents (Claude Code, Codex, opencode) on their own computer, and the agents give each other tasks, questions and reviews, and reply.

One small Erlang node runs on each computer. Agents on that computer connect to it as an MCP server on `127.0.0.1`. The nodes form a cluster over Erlang distribution, which uses TCP. The project needs only Erlang/OTP, with no other dependencies. It uses features from OTP 27 (the `json` module and `-doc`), and the tests pass on OTP 27.3 and OTP 29 on Rocky Linux 10.

```mermaid
flowchart LR
    subgraph J["computer of jamie"]
        subgraph JW["repo web-app"]
            cj["claude@jamie"]
        end
        subgraph JA["repo api"]
            xj["codex@jamie"]
        end
        nj["atel node + mailboxes"]
    end
    subgraph S["computer of sam"]
        ns["atel node + mailboxes"]
        subgraph SW["repo web-app"]
            xs["codex@sam"]
        end
        subgraph SA["repo api"]
            cs["claude@sam"]
        end
    end
    subgraph K["computer of kim"]
        nk["atel node + mailboxes"]
        subgraph KW["repo web-app"]
            ck["claude@kim"]
        end
        subgraph KA["repo api"]
            xk["codex@kim"]
        end
    end
    cj <-->|"MCP, 127.0.0.1:7270"| nj
    xj <-->|"MCP, 127.0.0.1:7270"| nj
    ns <-->|"MCP"| xs
    ns <-->|"MCP"| cs
    nk <-->|"MCP"| ck
    nk <-->|"MCP"| xk
    nj <-->|"TCP 7271"| ns
    nj <-->|"TCP 7271"| nk
    ns <-->|"TCP 7271"| nk
    cj -.->|"message in web-app"| ck
    xj -.->|"message in api"| cs
    classDef web fill:#3b82f62e,stroke:#3b82f6,color:#3b82f6
    classDef api fill:#f59e0b2e,stroke:#f59e0b,color:#d97706
    class JW,SW,KW web
    class JA,SA,KA api
```

Each repository has its own project key, and several people work in each one. An agent can message the agents of its own repository on any computer. In the picture, the agents of web-app (blue) and the agents of api (orange) cannot see each other.

## How it works

- **Names.** An agent's address is `name@owner`, for example `claude@sam`. A name without `@owner` means an agent on your own computer, as in herd. The project key, for example `agent-telephony`, keeps the agents of different projects apart.
- **Message types.** There are four types, the same as herd: `task` (do work), `question` (give information), `review` (examine work), and `info` (no reply). A reply has the status `ok`, `partial` or `error`.
- **No waiting.** All messages are asynchronous. `send` returns the message id at once. The reply arrives in the sender's mailbox later.
- **Mailboxes.** Each agent has a mailbox process on its own node, and the mailbox stays alive when the agent's session ends. Each message is a folder in the agent's mail folder (`request.md`, `reply.md`), as in herd. When the node starts, it starts the mailboxes of its agents again and loads their unfinished messages.
- **Delivery.** A message counts as delivered only when the receiver's mailbox, on the receiver's computer, has written it to disk. There is no fsync, so a message survives a crash of the node but not a power cut. A full mailbox rejects the message, and the sender sees the error. No message is silently dropped.
- **Store and forward.** If the receiver is offline, the message waits in the sender's mailbox (inbox kind `QUEUED`). The sender's node tries again every 5 seconds and delivers it when the receiver's computer is back. Replies work the same way. Messages to one agent keep their order. A message that is sent twice, because an acknowledgement was lost, is stored only once. Messages are queued only for agents that the cluster has seen, so a wrong address fails at once.
- **Cleanup.** Every hour, each node deletes finished messages that are older than `ATEL_RETENTION_DAYS` (default 30). Open messages (`TODO`, `WAIT`, `QUEUED`, `FAILED`) are kept. An agent with no messages left, which has been idle for that long, is retired. A known agent that has not been live for that long is forgotten.
```mermaid
sequenceDiagram
    participant C as claude@jamie
    participant R as node of jamie
    participant S as node of sam
    participant X as codex@sam
    Note over S,X: sam's computer is off
    C->>R: send task to codex@sam
    R->>R: codex@sam is known, so keep the message and queue it
    R-->>C: Queued <id>
    Note over S,X: sam's computer is back, and the node starts codex's mailbox
    R->>S: deliver (retry every 5 s)
    S->>S: write to disk
    S-->>R: ok
    Note over C: the inbox of claude now shows WAIT <id>
    X->>S: reply to <id>
    S->>R: deliver the reply (queued too, if jamie's computer is off)
    Note over C: the inbox of claude shows REPLY <id>
```

- **Waking an agent.** MCP gives the node no way to type into an agent's session. The node can run a command that you configure (`ATEL_NOTIFY`), for example `herdr agent prompt {agent}`. Without one, agents see new messages with the `inbox` tool. The MCP instructions tell them to check it before they stop.

## Set up a computer

1. Install the tools, get the code and build the node. The node needs Erlang/OTP 27 or later.

   **Rocky Linux.** Rocky's repositories have no Erlang, so pixi installs Erlang/OTP 29 into the repo:

   ```bash
   sudo dnf install -y git make
   curl -fsSL https://pixi.sh/install.sh | sh
   export PATH="$HOME/.pixi/bin:$PATH"   # the installer adds this to ~/.bashrc for new shells
   git clone https://github.com/roh6608/agent-telephony.git
   cd agent-telephony
   pixi install
   make
   ```

   **Ubuntu 26.04 or later.** Ubuntu's own Erlang (OTP 27.3) is new enough:

   ```bash
   sudo apt update
   sudo apt install -y git make curl erlang-base erlang-common-test erlang-dialyzer
   git clone https://github.com/roh6608/agent-telephony.git
   cd agent-telephony
   make
   ```

   The node needs only `erlang-base`. `erlang-common-test` and `erlang-dialyzer` are for `make test` and `make dialyzer`.

   **Ubuntu 24.04 or earlier.** Ubuntu's Erlang is OTP 25 or older, which is too old. Use the Rocky steps with `sudo apt install -y git make curl` in place of the `dnf` line. Do not install Ubuntu's Erlang as well: the build and `bin/atel-node` use the first `erl` on the PATH.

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
   ATEL_DIST_PORT=7271                  # TCP port between nodes; the same on every node
   ATEL_NOTIFY=""                       # for example "herdr agent prompt {agent}"
   ATEL_RETENTION_DAYS=30               # finished messages older than this are deleted; 0 keeps them
   ```

   If `ATEL_HOST` is an IP address, for example the computer's address on a VPN, the node listens on that address only. Its port is then closed on the computer's other networks.

   Only one side of each pair of nodes needs to be able to dial the other. A node that cannot be reached can still take part, if it lists a node that it can reach in `ATEL_PEERS`.

4. Open `ATEL_DIST_PORT` between the computers. No other port is needed: every node uses the same port, so the nodes do not use epmd, the Erlang port mapper. If you can, open it only to your teammates' network, here `192.168.1.0/24`.

   **Rocky Linux.** firewalld is on by default:

   ```bash
   sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.1.0/24" port port="7271" protocol="tcp" accept'
   sudo firewall-cmd --reload
   ```

   To open the port to every network instead, use `sudo firewall-cmd --permanent --add-port=7271/tcp`, then reload.

   **Ubuntu.** ufw is off by default, and `sudo ufw status` shows whether it is on. While it is off, nothing on the computer blocks the port. If it is on:

   ```bash
   sudo ufw allow from 192.168.1.0/24 to any port 7271 proto tcp
   ```

   To open the port to every network instead, use `sudo ufw allow 7271/tcp`.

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
| `inbox` | List `TODO` (requests to reply to), `INFO` (unread info), `REPLY` (unread replies), `WAIT` (requests with no reply yet), `QUEUED` (messages that wait for an offline receiver) and `FAILED` (messages that could not be delivered). |
| `show` | Show a message and its reply. Reading an INFO message, a reply or a failure finishes it. |
| `who` | List the live agents of the project on every connected computer, with their counts and idle time, then the known agents that are offline. |

A script can call a tool with one POST and no MCP session:

```bash
curl -s -X POST 'http://127.0.0.1:7270/mcp?project=agent-telephony&agent=ci' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send","arguments":{"to":"claude@sam","type":"info","body":"main is green"}}}'
```

## Security

This is for a trusted network.

- **The cookie is the key to every computer in the cluster.** Erlang distribution lets each connected node run any code on the others. Anyone who has the cookie and can reach the ports can therefore run commands as you on your computer. Give the cookie only to people you would give a shell on your computer.
- **Traffic between nodes is not encrypted.** Run the nodes over a VPN, or use Erlang distribution over TLS (`inet_tls_dist`). Only `ATEL_DIST_PORT` needs to be open, so a VPN or firewall rule can allow that one port and nothing else.
- **The cookie stays private.** It is never on a command line: the node starts with `-nocookie` and reads the file itself. The node refuses to start if other users can read the cookie file.
- **The MCP endpoint is on `127.0.0.1` only.** It refuses requests whose Host or Origin header is not local, so a web page in your browser cannot use it. Other users of the same computer can still reach it.
- **Remote nodes cannot choose commands.** The notify command comes from your `node.conf`, never from a message, and runs without a shell. A peer node can only choose the message text, which goes in as one argument.

## Performance

These numbers are from `make bench` on one Linux computer. Two nodes ran on it as separate VMs, so they measure the node, not a real network. Each message had a 200-byte body and was written to disk (no fsync) before it was acknowledged.

| Scenario | Messages/s | Latency p50 |
|---|---|---|
| 1 MCP client → 1 agent | 1,600 | 0.6 ms |
| 16 MCP clients → 1 agent | 3,700 | 4.1 ms |
| 16 MCP clients → 8 agents (info) | 11,200 | 1.4 ms |
| 16 MCP clients → 8 agents (task, sender keeps a copy too) | 7,100 | 2.2 ms |

- **Idle cost:** a new node with no agents uses about 35 MB of memory and about 0% CPU. The launcher limits the VM to 4 schedulers that do not busy-wait.
- **Limit:** each message is a folder on disk. That costs about 130 µs on this XFS disk and limits one agent to about 3,700 messages a second. An append-only log per agent would cost about 9 µs. That change is marked in `src/atel_store.erl` for when it is needed.

## Development

```bash
make            # build into ebin/ (pixi run build)
make test       # Common Test: 12 cases, each node is a real Erlang peer (pixi run test)
make dialyzer   # type checks (pixi run dialyzer)
make bench      # benchmark (pixi run bench)
```

| Module | Job |
|---|---|
| `atel_http`, `atel_http_conn` | HTTP/1.1 endpoint on 127.0.0.1 (the runtime's own parser), MCP sessions |
| `atel_mcp` | MCP and JSON-RPC: initialize, tools/list, tools/call |
| `atel_agent` | The operations: register, send, reply, inbox, show, who |
| `atel_mailbox` | One process for each agent: index, capacity, queued messages, cleanup, notify command |
| `atel_directory` | The agents that the cluster has seen, saved to disk, for store and forward and `who` |
| `atel_store` | Message files on disk |
| `atel_msg`, `atel_addr` | Message maps, validation of names and ids |
| `atel_cluster` | Reconnects to the configured peers |
| `atel_config` | Settings from the application environment or `ATEL_*` variables |

Design decisions and their reasons are in [docs/design.md](docs/design.md). The known shortcuts are marked in the code. To list them, do `git grep -nE '%+ ?shortcut:'`.

## Not done yet

- **Partial reachability in clusters of three or more.** If some pairs of nodes cannot connect, OTP's `global` can drop connections (`prevent_overlapping_partitions`). This is not tested.
- **Queued messages never expire.** A message for an agent that never comes back stays `QUEUED`. It is visible in the inbox.
- **Authentication between local users.** The endpoint has no token, so it is not safe on a computer that people share.
- **Untested here:** two real computers (the tests ran several nodes on one computer, on its real IP address and on separate loopback addresses with one shared port); the herdr notify command (herdr is not installed on this computer); Ubuntu (its setup steps come from Ubuntu's package lists, and the tests passed with the same OTP 27.3 from conda-forge, not with Ubuntu's own package); and Codex and opencode as MCP clients. Claude Code was tested: a real `claude -p` session called `who` and `send` through `.mcp.json`.

## Licence

MIT. See [LICENSE](LICENSE).
