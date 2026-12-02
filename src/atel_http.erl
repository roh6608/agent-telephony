-module(atel_http).
-moduledoc """
The MCP endpoint: an HTTP/1.1 listener on 127.0.0.1 and the table of MCP sessions.

It uses the HTTP parser of the Erlang runtime ({packet, http_bin}), so it needs no library. Each
connection has its own process (atel_http_conn). Only local processes can connect, and requests
from a web page are refused (see atel_http_conn), but every local user can connect.
""".
%% shortcut: any local user can use the endpoint, add a token in the MCP headers when the node
%% runs on a computer that people share.

-behaviour(gen_server).

-export([start_link/0, port/0]).
-export([session_new/1, session_get/1, session_put/2, session_delete/1]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-define(SESSIONS, atel_sessions).

-doc "Start the listener.".
-spec start_link() -> gen_server:start_ret().
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc "The TCP port that the endpoint listens on.".
-spec port() -> inet:port_number().
port() -> gen_server:call(?MODULE, port).

-doc "A new session with the identity 'Identity'. Returns the session id.".
-spec session_new(map()) -> binary().
session_new(Identity) ->
    Id = binary:encode_hex(rand:bytes(16), lowercase),
    true = ets:insert(?SESSIONS, {Id, Identity}),
    Id.

-doc "The identity of a session.".
-spec session_get(binary()) -> {ok, map()} | error.
session_get(Id) ->
    case ets:lookup(?SESSIONS, Id) of
        [{Id, Identity}] -> {ok, Identity};
        [] -> error
    end.

-doc "Change the identity of a session.".
-spec session_put(binary(), map()) -> ok.
session_put(Id, Identity) ->
    true = ets:insert(?SESSIONS, {Id, Identity}),
    ok.

-doc "End a session.".
-spec session_delete(binary()) -> ok.
session_delete(Id) ->
    true = ets:delete(?SESSIONS, Id),
    ok.

-doc false.
%% shortcut: sessions stay until the client ends them or the node stops, add an idle expiry if a
%% node runs for weeks with many short sessions.
init([]) ->
    process_flag(trap_exit, true),
    ?SESSIONS = ets:new(?SESSIONS, [named_table, public, set, {read_concurrency, true}]),
    Options = [
        binary,
        {ip, {127, 0, 0, 1}},
        {packet, http_bin},
        {packet_size, 65536},
        {active, false},
        {reuseaddr, true},
        {backlog, 1024},
        {nodelay, true}
    ],
    case gen_tcp:listen(atel_config:http_port(), Options) of
        {ok, Listen} ->
            {ok, Port} = inet:port(Listen),
            _Acceptor = spawn_link(fun() -> accept_loop(Listen) end),
            {ok, #{listen => Listen, port => Port}};
        {error, Reason} ->
            {stop, {listen_failed, atel_config:http_port(), Reason}}
    end.

-doc false.
handle_call(port, _From, St = #{port := Port}) -> {reply, Port, St}.

-doc false.
handle_cast(_Request, St) -> {noreply, St}.

-doc false.
terminate(_Reason, #{listen := Listen}) -> gen_tcp:close(Listen).

accept_loop(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Pid = proc_lib:spawn(atel_http_conn, serve, [Socket]),
            case gen_tcp:controlling_process(Socket, Pid) of
                ok -> Pid ! {go, Socket};
                {error, _} -> exit(Pid, kill), gen_tcp:close(Socket)
            end,
            accept_loop(Listen);
        {error, closed} ->
            ok;
        {error, Reason} ->
            %% For example, too many open files. Wait a little instead of spinning.
            logger:warning("atel: accept failed: ~p", [Reason]),
            timer:sleep(100),
            accept_loop(Listen)
    end.
