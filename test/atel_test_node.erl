-module(atel_test_node).
-moduledoc """
Test helpers: start telephony nodes as Erlang peers on this computer, and talk to their MCP
endpoint over HTTP with keep-alive. The benchmark uses the same helpers.
""".

-export([start/3, start_vm/2, cookie/0, stop/1, wait_until/2]).
-export([connect/1, request/5, call_tool/4, call_tool/5, initialize/2]).

-doc """
Start a peer node 'Name'@127.0.0.1 with the telephony application and the VM flags of the
launcher. 'Env' is added to the application environment; the defaults are a data folder under
'Dir', a free HTTP port and a fast reconnect. With 'cookie_file' in 'Env', the node starts with
-nocookie and boots as the launcher does, reading its cookie from that file. Returns the peer,
its node name and its HTTP port.
""".
-spec start(atom(), file:filename(), map()) -> {pid(), node(), inet:port_number()}.
start(Name, Dir, Env) ->
    Peer = start_vm(Name, Env),
    Node = peer:call(Peer, erlang, node, []),
    Defaults = #{
        data_dir => filename:join(Dir, atom_to_list(Name)),
        http_port => 0,
        reconnect_ms => 200,
        retry_ms => 200
    },
    ok = peer:call(Peer, application, load, [telephony]),
    maps:foreach(
        fun(Key, Value) -> ok = peer:call(Peer, application, set_env, [telephony, Key, Value]) end,
        maps:without([extra_args, cookie_file], maps:merge(Defaults, Env))
    ),
    ok =
        case maps:is_key(cookie_file, Env) of
            true -> peer:call(Peer, atel_app, boot, []);
            false -> element(1, peer:call(Peer, application, ensure_all_started, [telephony]))
        end,
    {Peer, Node, peer:call(Peer, atel_http, port, [])}.

-doc "Start the VM of a peer node, without the application.".
-spec start_vm(atom(), map()) -> pid().
start_vm(Name, Env) ->
    Ebin = filename:dirname(code:which(atel_app)),
    {Cookie, OsEnv} =
        case maps:find(cookie_file, Env) of
            {ok, File} -> {["-nocookie"], [{"ATEL_COOKIE_FILE", File}]};
            error -> {["-setcookie", cookie()], []}
        end,
    Args = ["-pa", Ebin | Cookie] ++ [
        "+S", "4:4", "+SDcpu", "1:1", "+SDio", "4", "+P", "131072", "+Q", "8192",
        "+sbwt", "none", "+sbwtdcpu", "none", "+sbwtdio", "none"
    ],
    {ok, Peer, _Node} = peer:start(#{
        name => Name,
        host => "127.0.0.1",
        longnames => true,
        connection => standard_io,
        env => OsEnv,
        args => Args ++ maps:get(extra_args, Env, [])
    }),
    stop_with(self(), Peer),
    Peer.

-doc "The cookie of the test nodes.".
-spec cookie() -> string().
cookie() -> "atel_test_cookie_0123456789".


-doc "Stop a peer node.".
-spec stop(pid()) -> ok.
stop(Peer) ->
    try
        peer:stop(Peer)
    catch
        exit:_ -> ok
    end.

%% A peer linked to a test case would stop with the case's exit reason and log a crash report,
%% so stop it with a normal shutdown when the process that started it ends.
stop_with(Owner, Peer) ->
    spawn(fun() ->
        Ref = monitor(process, Owner),
        receive
            {'DOWN', Ref, process, Owner, _} -> stop(Peer)
        end
    end).

-doc "Call 'Fun' every 50 ms until it returns true, for at most 'TimeoutMs'.".
-spec wait_until(fun(() -> boolean()), non_neg_integer()) -> ok.
wait_until(Fun, TimeoutMs) when TimeoutMs =< 0 ->
    true = Fun(),
    ok;
wait_until(Fun, TimeoutMs) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(50),
            wait_until(Fun, TimeoutMs - 50)
    end.

-doc "Open a keep-alive HTTP connection to the endpoint on 'Port'.".
-spec connect(inet:port_number()) -> gen_tcp:socket().
connect(Port) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {packet, http_bin}, {active, false}, {nodelay, true}]),
    Socket.

-doc "Send one HTTP request and read its response: status, headers (lower case names) and body.".
-spec request(gen_tcp:socket(), binary(), binary(), [{binary(), binary()}], iodata()) ->
    {integer(), #{binary() => binary()}, binary()}.
request(Socket, Method, Target, Headers, Body) ->
    AllHeaders = [{<<"host">>, <<"127.0.0.1">>}, {<<"content-length">>, integer_to_binary(iolist_size(Body))} | Headers],
    ok = gen_tcp:send(Socket, [
        Method, <<" ">>, Target, <<" HTTP/1.1\r\n">>,
        [[Name, <<": ">>, Value, <<"\r\n">>] || {Name, Value} <- AllHeaders],
        <<"\r\n">>,
        Body
    ]),
    {ok, {http_response, _, Status, _}} = gen_tcp:recv(Socket, 0, 20000),
    ResponseHeaders = read_headers(Socket, #{}),
    Length = binary_to_integer(maps:get(<<"content-length">>, ResponseHeaders, <<"0">>)),
    ResponseBody =
        case Length of
            0 ->
                <<>>;
            _ ->
                ok = inet:setopts(Socket, [{packet, raw}]),
                {ok, Data} = gen_tcp:recv(Socket, Length, 20000),
                ok = inet:setopts(Socket, [{packet, http_bin}]),
                Data
        end,
    {Status, ResponseHeaders, ResponseBody}.

-doc "Start an MCP session for the agent in 'Query' (for example \"?project=p&agent=a\"). Returns the session id.".
-spec initialize(gen_tcp:socket(), binary()) -> binary().
initialize(Socket, Query) ->
    Message = #{
        jsonrpc => <<"2.0">>,
        id => 1,
        method => <<"initialize">>,
        params => #{protocolVersion => <<"2025-06-18">>, capabilities => #{}, clientInfo => #{name => <<"test">>}}
    },
    {200, #{<<"mcp-session-id">> := Session}, _} =
        request(Socket, <<"POST">>, <<"/mcp", Query/binary>>, [], json:encode(Message)),
    Session.

-doc "Call a tool with no MCP session, as the agent in 'Query'. Returns {ok, Text} or {error, Text}.".
-spec call_tool(gen_tcp:socket(), binary(), binary(), map()) -> {ok | error, binary()}.
call_tool(Socket, Query, Tool, Args) ->
    tool_request(Socket, <<"/mcp", Query/binary>>, [], Tool, Args).

-doc "Call a tool in the MCP session 'Session'.".
-spec call_tool(gen_tcp:socket(), session, binary(), binary(), map()) -> {ok | error, binary()}.
call_tool(Socket, session, Session, Tool, Args) ->
    tool_request(Socket, <<"/mcp">>, [{<<"mcp-session-id">>, Session}], Tool, Args).

tool_request(Socket, Target, Headers, Tool, Args) ->
    Message = #{jsonrpc => <<"2.0">>, id => 7, method => <<"tools/call">>, params => #{name => Tool, arguments => Args}},
    {200, _, Body} = request(Socket, <<"POST">>, Target, Headers, json:encode(Message)),
    #{<<"result">> := #{<<"content">> := [#{<<"text">> := Text}], <<"isError">> := IsError}} = json:decode(Body),
    case IsError of
        false -> {ok, Text};
        true -> {error, Text}
    end.

read_headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 20000) of
        {ok, {http_header, _, Name, _, Value}} -> read_headers(Socket, Acc#{lower(Name) => Value});
        {ok, http_eoh} -> Acc
    end.

lower(Name) when is_atom(Name) -> string:lowercase(atom_to_binary(Name));
lower(Name) -> string:lowercase(Name).
