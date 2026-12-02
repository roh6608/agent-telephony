-module(atel_bench).
-moduledoc """
Benchmark of the telephony node, run with 'make bench'.

Two nodes run as peers on this computer with the launcher's VM flags. Agents on node A send to
agents on node B. Each send is acknowledged only after B's mailbox has written the message to
disk (no fsync). Then the nodes sit idle and the benchmark reads their memory and CPU time.

Both nodes and the clients share one computer and one loopback interface, so the numbers show
the cost of the node, not of a real network.
""".

-export([main/0]).

-define(MESSAGES, 20000).
-define(BODY, binary:copy(<<"x">>, 200)).
-define(IDLE_S, 10).

-doc "Run every scenario and print the results.".
-spec main() -> ok.
main() ->
    Dir = filename:absname("_build/bench/data"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    %% The nodes load this module too, for the scenario that runs inside node A.
    Extra = ["-pa", filename:dirname(code:which(?MODULE)) | string:lexemes(os:getenv("ATEL_BENCH_ARGS", ""), " ")],
    {PB, NB, PortB} = atel_test_node:start(bench_b, Dir, #{owner => "bob", max_pending => 100000000, extra_args => Extra}),
    {PA, NA, PortA} = atel_test_node:start(
        bench_a, Dir, #{owner => "alice", max_pending => 100000000, peers => atom_to_list(NB), extra_args => Extra}
    ),
    ok = atel_test_node:wait_until(fun() -> lists:member(NB, peer:call(PA, erlang, nodes, [])) end, 5000),
    io:format("~nnodes ~ts and ~ts, ~b messages of ~b bytes in each scenario~n~n", [NA, NB, ?MESSAGES, byte_size(?BODY)]),

    Receivers = [register_agent(PortB, <<"r", (integer_to_binary(I))/binary>>) || I <- lists:seq(1, 8)],
    Senders = [register_agent(PortA, <<"s", (integer_to_binary(I))/binary>>) || I <- lists:seq(1, 16)],
    ok = atel_test_node:wait_until(fun() -> length(who(PortA)) =:= 24 end, 5000),

    report("MCP over HTTP, 1 client -> 1 agent, info", http_run(PortA, lists:sublist(Senders, 1), [hd(Receivers)], <<"info">>)),
    report("MCP over HTTP, 16 clients -> 1 agent, info", http_run(PortA, Senders, [hd(Receivers)], <<"info">>)),
    report("MCP over HTTP, 16 clients -> 8 agents, info", http_run(PortA, Senders, Receivers, <<"info">>)),
    report("MCP over HTTP, 16 clients -> 8 agents, task (sender copy too)", http_run(PortA, Senders, Receivers, <<"task">>)),
    report("node to node only (no HTTP), 16 senders -> 8 agents, info", direct_run(PA, Senders, Receivers)),

    io:format("~nidle for ~b s after the load:~n", [?IDLE_S]),
    idle_report([{NA, PA}, {NB, PB}]),
    {PC, NC, _} = atel_test_node:start(bench_c, Dir, #{owner => "carol"}),
    io:format("~nidle for ~b s, a new node with no agents:~n", [?IDLE_S]),
    idle_report([{NC, PC}]),
    lists:foreach(fun atel_test_node:stop/1, [PA, PB, PC]),
    ok.

register_agent(Port, Name) ->
    Socket = atel_test_node:connect(Port),
    {ok, _} = atel_test_node:call_tool(Socket, <<"?project=bench&agent=", Name/binary>>, <<"inbox">>, #{}),
    gen_tcp:close(Socket),
    Name.

who(Port) ->
    Socket = atel_test_node:connect(Port),
    {ok, Text} = atel_test_node:call_tool(Socket, <<>>, <<"who">>, #{all => true}),
    gen_tcp:close(Socket),
    binary:split(Text, <<"\n">>, [global]).

%% Each sender is one HTTP client with one keep-alive connection, sending one request at a time.
http_run(Port, Senders, Receivers, Type) ->
    PerSender = ?MESSAGES div length(Senders),
    run(Senders, fun(Sender) ->
        Socket = atel_test_node:connect(Port),
        Query = <<"?project=bench&agent=", Sender/binary>>,
        Latencies = [
            timed(fun() ->
                To = <<(lists:nth(1 + I rem length(Receivers), Receivers))/binary, "@bob">>,
                {ok, _} = atel_test_node:call_tool(Socket, Query, <<"send">>, #{to => To, type => Type, body => ?BODY})
            end)
         || I <- lists:seq(1, PerSender)
        ],
        gen_tcp:close(Socket),
        Latencies
    end).

%% The same sends, but made inside node A: shows the cost of the node-to-node path alone.
direct_run(PeerA, Senders, Receivers) ->
    PerSender = ?MESSAGES div length(Senders),
    Body = ?BODY,
    ReceiverNames = [<<R/binary, "@bob">> || R <- Receivers],
    Work = fun(Sender) ->
        From = <<Sender/binary, "@alice">>,
        [
            timed(fun() ->
                To = lists:nth(1 + I rem length(ReceiverNames), ReceiverNames),
                {ok, _, delivered} = atel_agent:send(<<"bench">>, From, To, <<"info">>, Body)
            end)
         || I <- lists:seq(1, PerSender)
        ]
    end,
    peer:call(PeerA, erlang, apply, [fun() -> run(Senders, Work) end, []], 120000).

run(Senders, Fun) ->
    Parent = self(),
    T0 = erlang:monotonic_time(microsecond),
    Pids = [spawn_link(fun() -> Parent ! {self(), Fun(S)} end) || S <- Senders],
    Latencies = lists:append([receive {Pid, L} -> L end || Pid <- Pids]),
    {erlang:monotonic_time(microsecond) - T0, Latencies}.

timed(Fun) ->
    T0 = erlang:monotonic_time(microsecond),
    Fun(),
    erlang:monotonic_time(microsecond) - T0.

report(Name, {ElapsedUs, Latencies}) ->
    Sorted = lists:sort(Latencies),
    N = length(Sorted),
    Rate = N * 1000000 div max(ElapsedUs, 1),
    io:format(
        "~-62ts ~7b msg/s   latency p50 ~5b us  p99 ~6b us~n",
        [Name, Rate, lists:nth(max(1, N div 2), Sorted), lists:nth(max(1, N * 99 div 100), Sorted)]
    ).

idle_report(Nodes) ->
    Pids = [{Node, list_to_integer(peer:call(Peer, os, getpid, []))} || {Node, Peer} <- Nodes],
    Before = [{Node, cpu_ticks(Pid)} || {Node, Pid} <- Pids],
    timer:sleep(?IDLE_S * 1000),
    lists:foreach(
        fun({Node, Pid}) ->
            {Node, Ticks0} = lists:keyfind(Node, 1, Before),
            CpuPercent = (cpu_ticks(Pid) - Ticks0) / ?IDLE_S,
            io:format("  ~-28ts RSS ~5.1f MB   CPU ~.2f %~n", [Node, rss_kb(Pid) / 1024, CpuPercent])
        end,
        Pids
    ).

%% utime + stime of a Linux process, in clock ticks of 10 ms (field 14 and 15 of /proc/pid/stat).
cpu_ticks(Pid) ->
    {ok, Stat} = file:read_file(["/proc/", integer_to_list(Pid), "/stat"]),
    [_, AfterName] = binary:split(Stat, <<") ">>),
    Fields = binary:split(AfterName, <<" ">>, [global]),
    binary_to_integer(lists:nth(12, Fields)) + binary_to_integer(lists:nth(13, Fields)).

rss_kb(Pid) ->
    {ok, Status} = file:read_file(["/proc/", integer_to_list(Pid), "/status"]),
    {match, [Kb]} = re:run(Status, <<"VmRSS:\\s+([0-9]+) kB">>, [{capture, all_but_first, binary}]),
    binary_to_integer(Kb).
