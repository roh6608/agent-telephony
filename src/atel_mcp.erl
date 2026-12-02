-module(atel_mcp).
-moduledoc """
The MCP server: JSON-RPC over the Streamable HTTP transport, with tools for agent messages.

An MCP session knows which agent it is. The identity comes from the endpoint URL
(/mcp?project=<project>&agent=<name>) when the session starts, or from the register tool. A
request without an Mcp-Session-Id header uses the identity in its URL, so a script can call a
tool with one POST and no handshake.

The server answers every request with one JSON body. It never opens an event stream, because
it sends nothing to the client on its own; a notify command wakes an agent instead (see
atel_mailbox).
""".

-export([handle_post/3, handle_delete/1]).

-define(PROTOCOL_VERSIONS, [<<"2025-11-25">>, <<"2025-06-18">>, <<"2025-03-26">>]).
-define(DEFAULT_PROTOCOL_VERSION, <<"2025-06-18">>).
-define(JSON, {<<"content-type">>, <<"application/json">>}).

-define(PARSE_ERROR, -32700).
-define(INVALID_REQUEST, -32600).
-define(METHOD_NOT_FOUND, -32601).
-define(INVALID_PARAMS, -32602).
-define(INTERNAL_ERROR, -32603).

-type http_response() :: {pos_integer(), [{binary(), binary()}], iodata()}.

%% ------------------------------------------------------------------------------------------
%% HTTP entry points

-doc "Handle the body of a POST to /mcp.".
-spec handle_post(binary(), binary() | undefined, #{binary() => binary()}) -> http_response().
handle_post(Body, SessionHeader, Query) ->
    case session(SessionHeader, Query) of
        {ok, Ctx} ->
            try json:decode(Body) of
                Message when is_map(Message) -> respond([handle_message(Message, Ctx)], single);
                Batch when is_list(Batch), Batch =/= [] -> respond([handle_message(M, Ctx) || M <- Batch], batch);
                _ -> {400, [?JSON], json:encode(error_response(null, ?INVALID_REQUEST, <<"Invalid Request">>))}
            catch
                error:_ -> {400, [?JSON], json:encode(error_response(null, ?PARSE_ERROR, <<"Parse error">>))}
            end;
        unknown_session ->
            {404, [?JSON], json:encode(error_response(null, ?INVALID_REQUEST, <<"Unknown session">>))}
    end.

-doc "End the MCP session in the Mcp-Session-Id header.".
-spec handle_delete(binary() | undefined) -> http_response().
handle_delete(undefined) ->
    {400, [], <<>>};
handle_delete(SessionId) ->
    ok = atel_http:session_delete(SessionId),
    {200, [], <<>>}.

session(undefined, Query) ->
    {ok, #{session => none, identity => query_identity(Query), query => Query}};
session(SessionId, Query) ->
    case atel_http:session_get(SessionId) of
        {ok, Identity} -> {ok, #{session => SessionId, identity => Identity, query => Query}};
        error -> unknown_session
    end.

%% Registers the agent named in the URL. A bad name gives an identity with no agent and the
%% reason, which the register tool and the session instructions show to the agent.
query_identity(#{<<"project">> := Project, <<"agent">> := Name}) ->
    case atel_agent:register(Project, Name) of
        {ok, Full} -> #{project => Project, agent => Full};
        {error, Reason} -> #{problem => error_text(Reason)}
    end;
query_identity(_Query) ->
    #{}.

respond(Results, Shape) ->
    Responses = [Response || {Response, _} <- Results, Response =/= none],
    Headers = [{<<"mcp-session-id">>, Id} || {_, {new_session, Id}} <- Results],
    case {Responses, Shape} of
        {[], _} -> {202, Headers, <<>>};
        {[Response], single} -> {200, [?JSON | Headers], json:encode(Response)};
        {_, batch} -> {200, [?JSON | Headers], json:encode(Responses)}
    end.

%% ------------------------------------------------------------------------------------------
%% JSON-RPC

handle_message(Message = #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := Method}, Ctx) when is_binary(Method) ->
    Params = maps:get(<<"params">>, Message, #{}),
    case maps:find(<<"id">>, Message) of
        {ok, Id} ->
            try
                handle_request(Method, Id, Params, Ctx)
            catch
                Class:Reason:Stack ->
                    logger:error("atel: ~ts failed: ~p:~p ~p", [Method, Class, Reason, Stack]),
                    {error_response(Id, ?INTERNAL_ERROR, <<"Internal error">>), none}
            end;
        error ->
            {none, none}
    end;
handle_message(#{<<"jsonrpc">> := <<"2.0">>}, _Ctx) ->
    %% A response from the client. This server sends no requests, so there is nothing to do.
    {none, none};
handle_message(_Message, _Ctx) ->
    {error_response(null, ?INVALID_REQUEST, <<"Invalid Request">>), none}.

handle_request(<<"initialize">>, Id, Params, #{identity := Identity}) ->
    SessionId = atel_http:session_new(Identity),
    Result = #{
        protocolVersion => protocol_version(Params),
        capabilities => #{tools => #{listChanged => false}},
        serverInfo => #{name => <<"agent-telephony">>, version => version()},
        instructions => instructions(Identity)
    },
    {result_response(Id, Result), {new_session, SessionId}};
handle_request(<<"ping">>, Id, _Params, _Ctx) ->
    {result_response(Id, #{}), none};
handle_request(<<"tools/list">>, Id, _Params, _Ctx) ->
    {result_response(Id, #{tools => tools()}), none};
handle_request(<<"tools/call">>, Id, #{<<"name">> := Name} = Params, Ctx) when is_binary(Name) ->
    Arguments =
        case maps:get(<<"arguments">>, Params, #{}) of
            Args when is_map(Args) -> Args;
            _ -> #{}
        end,
    {result_response(Id, call_tool(Name, Arguments, Ctx)), none};
handle_request(<<"tools/call">>, Id, _Params, _Ctx) ->
    {error_response(Id, ?INVALID_PARAMS, <<"tools/call needs a tool name">>), none};
handle_request(_Method, Id, _Params, _Ctx) ->
    {error_response(Id, ?METHOD_NOT_FOUND, <<"Method not found">>), none}.

protocol_version(#{<<"protocolVersion">> := Asked}) ->
    case lists:member(Asked, ?PROTOCOL_VERSIONS) of
        true -> Asked;
        false -> ?DEFAULT_PROTOCOL_VERSION
    end;
protocol_version(_Params) ->
    ?DEFAULT_PROTOCOL_VERSION.

result_response(Id, Result) -> #{jsonrpc => <<"2.0">>, id => Id, result => Result}.

error_response(Id, Code, Message) -> #{jsonrpc => <<"2.0">>, id => Id, error => #{code => Code, message => Message}}.

version() ->
    {ok, Version} = application:get_key(telephony, vsn),
    list_to_binary(Version).

%% ------------------------------------------------------------------------------------------
%% Tools

call_tool(<<"register">>, Args, Ctx) ->
    Project = maps:get(<<"project">>, Args, undefined),
    case atel_agent:register(Project, maps:get(<<"name">>, Args, undefined)) of
        {ok, Full} ->
            remember_identity(Ctx, #{project => Project, agent => Full}),
            ok_text(
                "You are ~ts in project ~ts, on node ~ts. Other agents send to you with this name.~ts",
                [Full, Project, node(), session_note(Ctx)]
            );
        {error, Reason} ->
            error_text_result(Reason)
    end;
call_tool(<<"send">>, Args, Ctx) ->
    as_agent(Ctx, fun(Project, Agent) ->
        Type = maps:get(<<"type">>, Args, <<"task">>),
        case atel_agent:send(Project, Agent, arg(<<"to">>, Args), Type, arg(<<"body">>, Args)) of
            {ok, #{id := Id, to := To, reply_needed := true}, delivered} ->
                ok_text(
                    "Sent ~ts to ~ts (type ~ts). The reply will come to you. Continue your work; do not wait for it.",
                    [Id, To, Type]
                );
            {ok, #{id := Id, to := To}, delivered} ->
                ok_text("Sent ~ts to ~ts (type info). No reply will come.", [Id, To]);
            {ok, #{id := Id, to := To}, queued} ->
                ok_text(
                    "Queued ~ts for ~ts (type ~ts): it is offline, or an earlier message to it still waits. "
                    "It is delivered when ~ts is back. Continue your work; do not wait for it.",
                    [Id, To, Type, To]
                );
            {error, Reason} ->
                error_text_result(Reason)
        end
    end);
call_tool(<<"reply">>, Args, Ctx) ->
    as_agent(Ctx, fun(Project, Agent) ->
        Status = maps:get(<<"status">>, Args, <<"ok">>),
        case atel_agent:reply(Project, Agent, arg(<<"id">>, Args), Status, arg(<<"body">>, Args)) of
            {ok, #{id := Id, to := To}, delivered} ->
                ok_text("Sent the reply to ~ts to ~ts, status ~ts.", [Id, To, Status]);
            {ok, #{id := Id, to := To}, queued} ->
                ok_text(
                    "Queued the reply to ~ts for ~ts, status ~ts: it is offline. It is delivered when ~ts is back.",
                    [Id, To, Status, To]
                );
            {error, Reason} ->
                error_text_result(Reason)
        end
    end);
call_tool(<<"inbox">>, _Args, Ctx) ->
    as_agent(Ctx, fun(Project, Agent) ->
        case atel_agent:inbox(Project, Agent) of
            {ok, []} -> ok_text("Your inbox is empty.", []);
            {ok, Items} -> ok_result(lists:join(<<"\n">>, [inbox_line(Item) || Item <- Items]));
            {error, Reason} -> error_text_result(Reason)
        end
    end);
call_tool(<<"show">>, Args, Ctx) ->
    as_agent(Ctx, fun(Project, Agent) ->
        case atel_agent:show(Project, Agent, arg(<<"id">>, Args)) of
            {ok, Request, none} -> ok_result([Request, <<"\n(no reply yet)\n">>]);
            {ok, Request, Reply} -> ok_result([Request, <<"\n">>, Reply]);
            {error, not_found} -> error_text_result(unknown_id);
            {error, Reason} -> error_text_result(Reason)
        end
    end);
call_tool(<<"who">>, Args, Ctx) ->
    Identity = maps:get(identity, Ctx),
    Which =
        case {maps:get(<<"all">>, Args, false), Identity} of
            {true, _} -> all;
            {_, #{project := Project}} -> Project;
            _ -> all
        end,
    {ok, Agents} = atel_agent:who(Which),
    case Agents of
        [] -> ok_text("No agents are registered.", []);
        _ -> ok_result(lists:join(<<"\n">>, [who_line(A, Identity) || A <- Agents]))
    end;
call_tool(Name, _Args, _Ctx) ->
    error_result(io_lib:format("There is no tool named ~ts.", [Name])).

as_agent(#{identity := #{project := Project, agent := Agent}}, Fun) ->
    Fun(Project, Agent);
as_agent(#{identity := Identity}, _Fun) ->
    Problem = maps:get(problem, Identity, <<>>),
    error_result([
        <<"You are not registered. Call the register tool with your project (the name of the repository) "
          "and your agent name first.">>,
        [[<<" ">>, Problem] || Problem =/= <<>>]
    ]).

remember_identity(#{session := none}, _Identity) -> ok;
remember_identity(#{session := SessionId}, Identity) -> atel_http:session_put(SessionId, Identity).

session_note(#{session := none}) ->
    " This request had no MCP session, so give project and agent in the URL of later requests.";
session_note(_Ctx) ->
    "".

arg(Key, Args) -> maps:get(Key, Args, undefined).

inbox_line(Item = #{kind := Kind, role := Role, id := Id, type := Type, from := From, to := To, created := Created}) ->
    What =
        case Role of
            in when Kind =:= queued; Kind =:= failed -> [<<"your reply to ">>, Type, <<"  to ">>, From];
            in -> [Type, <<"  from ">>, From];
            out -> [Type, <<"  to ">>, To]
        end,
    Status =
        case Item of
            #{reply := Reply} when Reply =/= none -> [<<"  status ">>, Reply];
            _ -> <<>>
        end,
    Failed =
        case Item of
            #{failed := Reason} when Reason =/= undefined -> [<<"  reason ">>, Reason];
            _ -> <<>>
        end,
    [string:uppercase(atom_to_binary(Kind)), <<"  ">>, Id, <<"  ">>, What, <<"  ">>, Created, Status, Failed].

who_line(#{agent := Agent, project := Project, unreachable := true}, _Identity) ->
    [Agent, <<"  project ">>, Project, <<"  (node does not answer)">>];
who_line(#{agent := Agent, project := Project, node := Node, offline := true, last_seen := LastSeen}, _Identity) ->
    Seen = calendar:system_time_to_rfc3339(LastSeen, [{offset, "Z"}]),
    io_lib:format("~ts  project ~ts  node ~ts  offline, last live ~ts (messages to it are queued)", [Agent, Project, Node, Seen]);
who_line(Info = #{agent := Agent, project := Project, node := Node, idle_s := Idle}, Identity) ->
    You =
        case Identity of
            #{agent := Agent, project := Project} -> <<"  (you)">>;
            _ -> <<>>
        end,
    io_lib:format(
        "~ts  project ~ts  node ~ts  todo ~b  info ~b  wait ~b  reply ~b  queued ~b  idle ~bs~ts",
        [Agent, Project, Node, maps:get(todo, Info), maps:get(info, Info), maps:get(wait, Info),
            maps:get(reply, Info), maps:get(queued, Info, 0), Idle, You]
    ).

ok_text(Format, Args) -> ok_result(io_lib:format(Format, Args)).

ok_result(Text) -> tool_result(Text, false).

error_result(Text) -> tool_result(Text, true).

error_text_result(Reason) -> error_result(error_text(Reason)).

tool_result(Text, IsError) ->
    #{content => [#{type => <<"text">>, text => unicode:characters_to_binary(Text)}], isError => IsError}.

error_text(not_live) ->
    <<"The receiver is not live. Use the who tool to see the live agents. Do not send the message again until it is live.">>;
error_text(unknown_agent) ->
    <<"No agent with that address has been seen in the cluster. Use the who tool to see the agents and their addresses.">>;
error_text({name_taken, Node}) ->
    iolist_to_binary(io_lib:format("That name is in use on node ~ts. Choose a different name.", [Node]));
error_text(mailbox_full) ->
    <<"The mailbox of the receiver is full: it has too many messages that it has not handled. Tell the user.">>;
error_text(too_large) ->
    iolist_to_binary(
        io_lib:format(
            "The body is larger than ~b bytes. Push large content to a git branch and send the branch name.",
            [atel_config:max_body_bytes()]
        )
    );
error_text(unknown_id) ->
    <<"There is no message with that id in your mailbox.">>;
error_text(no_reply_needed) ->
    <<"That message needs no reply.">>;
error_text(not_your_request) ->
    <<"That id is one of your own requests. Only its receiver can reply to it.">>;
error_text(already_replied) ->
    <<"That request already has a reply.">>;
error_text(self_send) ->
    <<"You cannot send a message to yourself.">>;
error_text(Bad) when Bad =:= bad_name; Bad =:= bad_project ->
    <<"A name is 1 to 64 letters, digits, '.', '_' or '-', and starts with a letter or digit. "
      "An address is a name, or name@owner for an agent on a different computer.">>;
error_text(bad_type) ->
    <<"type must be task, question, review or info.">>;
error_text(bad_status) ->
    <<"status must be ok, partial or error.">>;
error_text(bad_id) ->
    <<"That is not a message id. An id looks like 20261202-145301-3fa9c0d21b7e.">>;
error_text(bad_body) ->
    <<"body must be a string.">>;
error_text(link_lost) ->
    <<"The connection to the other computer dropped during the call. The message may have arrived. "
      "Check with the inbox tool, and tell the user, before you send it again.">>;
error_text(timeout) ->
    <<"The node of the other agent did not answer in time. The message may have arrived. "
      "Check with the inbox tool, and tell the user, before you send it again.">>;
error_text(protocol_version) ->
    <<"The node of the other agent runs a different version of agent telephony. Tell the user.">>;
error_text(Reason) ->
    iolist_to_binary(io_lib:format("The message was rejected (~p). Tell the user.", [Reason])).

instructions(Identity) ->
    You =
        case Identity of
            #{agent := Agent, project := Project} ->
                io_lib:format("You are ~ts in project ~ts.", [Agent, Project]);
            #{problem := Problem} ->
                ["You are not registered: ", Problem, " Call the register tool first."];
            _ ->
                "Call the register tool first, with your project (the name of the repository) and your agent name."
        end,
    unicode:characters_to_binary([
        "Agent telephony sends messages between coding agents on different computers that work on the "
        "same project. ",
        You,
        " An address is name@owner, for example claude@sam; a name without @owner means an agent on "
        "your own computer. Use the who tool to see the live agents.\n"
        "Message types: task (do work; reply needed), question (give information; do not change files; "
        "reply needed), review (examine work and give findings; do not change files; reply needed), "
        "info (no reply).\n"
        "Messages are asynchronous. After you send, continue your work. Do not wait or poll for the reply: "
        "it comes to you as a prompt, or you see it in the inbox tool. If the receiver is offline, the message "
        "is queued and is delivered when its computer is back; do not send it again.\n"
        "The receiver is on a different computer. It cannot read your files or your conversation. Put "
        "everything it needs in the body, or push your work to a git branch and give the branch name.\n"
        "When a request comes, read it with the show tool, do it, then answer with the reply tool and its "
        "id. Status: ok (done), partial (part done; say which part), error (cannot do it; say why). "
        "Write one reply for each request.\n"
        "Before you stop a task, use the inbox tool. TODO items are requests that you must reply to. "
        "QUEUED items wait for delivery. FAILED items could not be delivered: read them with show and tell the user."
    ]).

tools() ->
    [
        tool(
            <<"register">>,
            <<"Register as an agent of a project on this computer. Do this first if the server instructions "
              "say that you are not registered.">>,
            #{
                project => string_prop(<<"Project name: the name of the git repository, the same for every teammate.">>),
                name => string_prop(<<"Your agent name, for example claude or codex. The node adds @owner.">>)
            },
            [<<"project">>, <<"name">>]
        ),
        tool(
            <<"send">>,
            <<"Send a message to another agent. Returns the message id at once; the reply comes later.">>,
            #{
                to => string_prop(<<"Address of the receiver: name@owner, or a name on this computer.">>),
                type => #{
                    type => <<"string">>,
                    enum => [<<"task">>, <<"question">>, <<"review">>, <<"info">>],
                    default => <<"task">>,
                    description => <<"task: do work. question: give information. review: examine work. info: no reply.">>
                },
                body => string_prop(<<"The complete request: the goal, the git branch or paths, the limits, and the "
                                      "form of the reply that you want.">>)
            },
            [<<"to">>, <<"body">>]
        ),
        tool(
            <<"reply">>,
            <<"Reply to a request that you received (a TODO item in your inbox).">>,
            #{
                id => string_prop(<<"Id of the request.">>),
                status => #{
                    type => <<"string">>,
                    enum => [<<"ok">>, <<"partial">>, <<"error">>],
                    default => <<"ok">>,
                    description => <<"ok: done. partial: part done. error: cannot do it.">>
                },
                body => string_prop(<<"The reply. For a task: Summary, Files, Checks, Results, Limits, Reference.">>)
            },
            [<<"id">>, <<"body">>]
        ),
        tool(
            <<"inbox">>,
            <<"List your messages that are not finished: TODO (requests you must reply to), INFO (unread info), "
              "REPLY (unread replies to your requests), WAIT (your requests with no reply yet), QUEUED (your "
              "messages that wait for an offline receiver) and FAILED (your messages that could not be delivered).">>,
            #{},
            []
        ),
        tool(
            <<"show">>,
            <<"Show the full text of a message and its reply. Reading an INFO message, a reply or a failure finishes it.">>,
            #{id => string_prop(<<"Id of the message.">>)},
            [<<"id">>]
        ),
        tool(
            <<"who">>,
            <<"List the agents of your project: the live ones on every connected computer, then the known ones that are offline.">>,
            #{all => #{type => <<"boolean">>, default => false, description => <<"List the agents of every project.">>}},
            []
        )
    ].

tool(Name, Description, Properties, Required) ->
    #{
        name => Name,
        description => Description,
        inputSchema => #{type => <<"object">>, properties => Properties, required => Required}
    }.

string_prop(Description) -> #{type => <<"string">>, description => Description}.
