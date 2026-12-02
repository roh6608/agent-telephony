-module(atel_http_conn).
-moduledoc """
One HTTP/1.1 connection to the MCP endpoint. It reads requests one at a time, with keep-alive,
and gives each to atel_mcp.

Routes:
    POST   /mcp      MCP messages (JSON-RPC)
    DELETE /mcp      end the MCP session in the Mcp-Session-Id header
    GET    /status   this node, its connections and its local agents, as JSON

A web page in a browser can send requests to 127.0.0.1 too. To stop that, a request must name a
local host in its Host header, and a request with an Origin header must come from a local origin.
""".

-include("atel.hrl").

-export([serve/1]).

-define(IDLE_TIMEOUT_MS, 300000).
-define(REQUEST_TIMEOUT_MS, 30000).
-define(MAX_HEADERS, 100).
-define(LOCAL_HOSTS, [<<"127.0.0.1">>, <<"localhost">>, <<"[::1]">>]).

-doc "Serve the connection on 'Socket' after the acceptor gives it to this process.".
-spec serve(gen_tcp:socket()) -> ok.
serve(Socket) ->
    receive
        {go, Socket} -> loop(Socket)
    after 5000 ->
        gen_tcp:close(Socket)
    end.

loop(Socket) ->
    case read_request(Socket) of
        {ok, Request} ->
            {Status, Headers, Body} = route(Request),
            KeepAlive = keep_alive(Request),
            case send_response(Socket, Status, Headers, Body, KeepAlive) of
                ok when KeepAlive -> loop(Socket);
                _ -> gen_tcp:close(Socket)
            end;
        {reject, Status} ->
            _ = send_response(Socket, Status, [], <<>>, false),
            gen_tcp:close(Socket);
        {error, _} ->
            gen_tcp:close(Socket)
    end.

%% ------------------------------------------------------------------------------------------
%% Reading a request

read_request(Socket) ->
    case gen_tcp:recv(Socket, 0, ?IDLE_TIMEOUT_MS) of
        {ok, {http_request, Method, {abs_path, Target}, Version}} ->
            Request = #{method => Method, target => Target, version => Version, headers => #{}},
            read_headers(Socket, Request, 0);
        {ok, {http_request, _, _, _}} ->
            {reject, 400};
        {ok, {http_error, _}} ->
            {reject, 400};
        {error, _} = Error ->
            Error
    end.

read_headers(_Socket, _Request, Count) when Count > ?MAX_HEADERS ->
    {reject, 431};
read_headers(Socket, Request = #{headers := Headers}, Count) ->
    case gen_tcp:recv(Socket, 0, ?REQUEST_TIMEOUT_MS) of
        {ok, {http_header, _, Name, _, Value}} ->
            read_headers(Socket, Request#{headers := Headers#{lower(Name) => Value}}, Count + 1);
        {ok, http_eoh} ->
            read_body(Socket, Request);
        {ok, {http_error, _}} ->
            {reject, 400};
        {error, _} = Error ->
            Error
    end.

read_body(Socket, Request = #{headers := Headers}) ->
    case {maps:get(<<"transfer-encoding">>, Headers, none), content_length(Headers)} of
        {none, {ok, 0}} -> {ok, Request#{body => <<>>}};
        {none, {ok, Length}} -> read_body(Socket, Request, Length);
        {none, error} -> {reject, 400};
        {_Chunked, _} -> {reject, 411}
    end.

read_body(Socket, Request, Length) ->
    case Length =< max_request_bytes() of
        false ->
            {reject, 413};
        true ->
            ok = inet:setopts(Socket, [{packet, raw}]),
            Result = gen_tcp:recv(Socket, Length, ?REQUEST_TIMEOUT_MS),
            ok = inet:setopts(Socket, [{packet, http_bin}]),
            case Result of
                {ok, Body} -> {ok, Request#{body => Body}};
                {error, _} = Error -> Error
            end
    end.

content_length(Headers) ->
    case maps:find(<<"content-length">>, Headers) of
        error ->
            {ok, 0};
        {ok, Text} ->
            try binary_to_integer(Text) of
                Length when Length >= 0 -> {ok, Length};
                _ -> error
            catch
                error:badarg -> error
            end
    end.

%% A body can grow when JSON escapes it, so allow some room above the body limit.
max_request_bytes() -> 2 * atel_config:max_body_bytes() + 65536.

lower(Name) when is_atom(Name) -> string:lowercase(atom_to_binary(Name));
lower(Name) when is_binary(Name) -> string:lowercase(Name).

%% ------------------------------------------------------------------------------------------
%% Routing

route(Request = #{headers := Headers, target := Target}) ->
    {Path, Query} = split_target(Target),
    case local_host(Headers) andalso local_origin(Headers) of
        false -> {403, [], <<>>};
        true -> route(maps:get(method, Request), Path, Query, Request)
    end.

route('POST', <<"/mcp">>, Query, #{headers := Headers, body := Body}) ->
    atel_mcp:handle_post(Body, maps:get(<<"mcp-session-id">>, Headers, undefined), Query);
route('DELETE', <<"/mcp">>, _Query, #{headers := Headers}) ->
    atel_mcp:handle_delete(maps:get(<<"mcp-session-id">>, Headers, undefined));
route(_Method, <<"/mcp">>, _Query, _Request) ->
    {405, [{<<"allow">>, <<"POST, DELETE">>}], <<>>};
route('GET', <<"/status">>, _Query, _Request) ->
    {200, [{<<"content-type">>, <<"application/json">>}], status()};
route(_Method, _Path, _Query, _Request) ->
    {404, [], <<>>}.

split_target(Target) ->
    case binary:split(Target, <<"?">>) of
        [Path, QueryText] ->
            case uri_string:dissect_query(QueryText) of
                Pairs when is_list(Pairs) -> {Path, maps:from_list([{K, V} || {K, V} <- Pairs, is_binary(V)])};
                _ -> {Path, #{}}
            end;
        [Path] ->
            {Path, #{}}
    end.

local_host(Headers) ->
    case maps:find(<<"host">>, Headers) of
        {ok, Host} -> lists:member(strip_port(Host), ?LOCAL_HOSTS);
        error -> false
    end.

local_origin(Headers) ->
    case maps:find(<<"origin">>, Headers) of
        error ->
            true;
        {ok, Origin} ->
            case uri_string:parse(Origin) of
                #{scheme := Scheme, host := Host} when Scheme =:= <<"http">>; Scheme =:= <<"https">> ->
                    lists:member(Host, [<<"127.0.0.1">>, <<"localhost">>, <<"::1">>]);
                _ ->
                    false
            end
    end.

strip_port(<<"[", _/binary>> = Host) ->
    [Address | _] = binary:split(Host, <<"]">>),
    <<Address/binary, "]">>;
strip_port(Host) ->
    hd(binary:split(Host, <<":">>)).

keep_alive(#{version := {1, 1}, headers := Headers}) ->
    string:lowercase(maps:get(<<"connection">>, Headers, <<>>)) =/= <<"close">>;
keep_alive(#{headers := Headers}) ->
    string:lowercase(maps:get(<<"connection">>, Headers, <<>>)) =:= <<"keep-alive">>.

status() ->
    Local = lists:sort([
        #{project => P, agent => Full}
     || {agent, P, Full} <- pg:which_groups(?SCOPE),
        pg:get_local_members(?SCOPE, {agent, P, Full}) =/= []
    ]),
    json:encode(#{
        node => node(),
        os_pid => list_to_integer(os:getpid()),
        owner => atel_config:owner(),
        connected => lists:sort(nodes()),
        peers => atel_cluster:peers(),
        agents => Local
    }).

%% ------------------------------------------------------------------------------------------
%% Writing a response

send_response(Socket, Status, Headers, Body, KeepAlive) ->
    Connection =
        case KeepAlive of
            true -> [];
            false -> [{<<"connection">>, <<"close">>}]
        end,
    AllHeaders = [{<<"content-length">>, integer_to_binary(iolist_size(Body))} | Headers ++ Connection],
    gen_tcp:send(Socket, [
        <<"HTTP/1.1 ">>,
        integer_to_binary(Status),
        <<" ">>,
        reason(Status),
        <<"\r\n">>,
        [[Name, <<": ">>, Value, <<"\r\n">>] || {Name, Value} <- AllHeaders],
        <<"\r\n">>,
        Body
    ]).

reason(200) -> <<"OK">>;
reason(202) -> <<"Accepted">>;
reason(400) -> <<"Bad Request">>;
reason(403) -> <<"Forbidden">>;
reason(404) -> <<"Not Found">>;
reason(405) -> <<"Method Not Allowed">>;
reason(411) -> <<"Length Required">>;
reason(413) -> <<"Content Too Large">>;
reason(431) -> <<"Request Header Fields Too Large">>.
