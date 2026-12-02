-module(atel_SUITE).
-moduledoc """
Tests of the telephony node. Each node runs as an Erlang peer on this computer, with its own
data folder, HTTP port and owner, and the tests use the MCP endpoint as an agent would.
These tests do not check host names, firewalls or a real network between computers.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_testcase/2]).
-export([
    store_header_survives_any_body/1,
    task_and_reply_across_nodes/1,
    addresses_and_names/1,
    reconnects_after_a_drop/1,
    full_mailbox_rejects/1,
    inbox_survives_restart/1,
    notify_command_runs/1,
    mcp_protocol_and_guards/1,
    cookie_comes_from_a_private_file/1,
    reply_retry_after_lost_ack/1,
    store_and_forward_both_ways/1,
    cleanup_deletes_old_finished_messages/1
]).

all() ->
    [
        store_header_survives_any_body,
        task_and_reply_across_nodes,
        addresses_and_names,
        reconnects_after_a_drop,
        full_mailbox_rejects,
        inbox_survives_restart,
        notify_command_runs,
        mcp_protocol_and_guards,
        cookie_comes_from_a_private_file,
        reply_retry_after_lost_ack,
        store_and_forward_both_ways,
        cleanup_deletes_old_finished_messages
    ].

%% Each case gets its own folder, so no mail is left over from a different case.
init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    ok = filelib:ensure_path(Dir),
    [{case_dir, Dir} | Config].

%% ------------------------------------------------------------------------------------------

store_header_survives_any_body(_Config) ->
    Body = <<"line one\n---\nid: forged\n---\n\nend">>,
    Msg = atel_msg:new_request(<<"demo">>, <<"claude@jamie">>, <<"codex@sam">>, <<"task">>, Body),
    {ok, Header, Body} = atel_store:parse(iolist_to_binary(atel_store:encode_request(Msg))),
    ?assertEqual(maps:get(id, Msg), maps:get(<<"id">>, Header)),
    ?assertEqual(<<"codex@sam">>, maps:get(<<"to">>, Header)),
    ?assertEqual(<<"yes">>, maps:get(<<"reply_needed">>, Header)),
    ?assertEqual(ok, atel_msg:check_request(Msg)),
    ?assertEqual({error, bad_message}, atel_msg:check_request(Msg#{to := <<"../../etc@x">>})),
    ?assertEqual({error, bad_message}, atel_msg:check_request(Msg#{reply_needed := false})).

task_and_reply_across_nodes(Config) ->
    Dir = ?config(case_dir, Config),
    {_P2, N2, Port2} = atel_test_node:start(sam, Dir, #{owner => "sam"}),
    {P1, _N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(N2)}),
    ok = atel_test_node:wait_until(fun() -> lists:member(N2, peer:call(P1, erlang, nodes, [])) end, 5000),

    S1 = atel_test_node:connect(Port1),
    S2 = atel_test_node:connect(Port2),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    Codex = atel_test_node:initialize(S2, <<"?project=demo&agent=codex">>),
    ok = atel_test_node:wait_until(fun() -> who_lists(S1, Claude, <<"codex@sam">>) end, 5000),

    {ok, Sent} = call(S1, Claude, <<"send">>, #{to => <<"codex@sam">>, type => <<"task">>, body => <<"Fix the bug.">>}),
    Id = message_id(Sent),
    {ok, CodexInbox} = call(S2, Codex, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(CodexInbox, <<"^TODO  ", Id/binary, "  task  from claude@jamie">>)),
    {ok, Request} = call(S2, Codex, <<"show">>, #{id => Id}),
    ?assertMatch({match, _}, re:run(Request, <<"Fix the bug.">>)),
    {ok, ClaudeWaiting} = call(S1, Claude, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(ClaudeWaiting, <<"^WAIT  ", Id/binary>>)),

    {ok, _} = call(S2, Codex, <<"reply">>, #{id => Id, status => <<"partial">>, body => <<"Fixed half.">>}),
    {ok, ClaudeInbox} = call(S1, Claude, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(ClaudeInbox, <<"^REPLY  ", Id/binary, ".*status partial">>)),
    {ok, Shown} = call(S1, Claude, <<"show">>, #{id => Id}),
    ?assertMatch({match, _}, re:run(Shown, <<"Fixed half.">>)),
    ?assertEqual({ok, <<"Your inbox is empty.">>}, call(S1, Claude, <<"inbox">>, #{})),
    ?assertEqual({ok, <<"Your inbox is empty.">>}, call(S2, Codex, <<"inbox">>, #{})),
    ?assertMatch({error, <<"That request already has a reply.", _/binary>>}, reply_again(S2, Codex, Id)),

    SamFolder = filename:join([Dir, "sam", "mail", "demo", "codex@sam", Id]),
    ?assert(filelib:is_regular(filename:join(SamFolder, "reply.md"))),
    ?assert(filelib:is_regular(filename:join(SamFolder, ".done"))).

addresses_and_names(Config) ->
    Dir = ?config(case_dir, Config),
    {_P2, N2, Port2} = atel_test_node:start(twin, Dir, #{owner => "jamie"}),
    {P1, _N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(N2)}),
    ok = atel_test_node:wait_until(fun() -> lists:member(N2, peer:call(P1, erlang, nodes, [])) end, 5000),
    S1 = atel_test_node:connect(Port1),
    S2 = atel_test_node:connect(Port2),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    ok = atel_test_node:wait_until(
        fun() ->
            {ok, Text} = atel_test_node:call_tool(S2, <<>>, <<"who">>, #{all => true}),
            binary:match(Text, <<"claude@jamie">>) =/= nomatch
        end,
        5000
    ),

    %% Two computers with the same owner cannot both have claude@jamie.
    ?assertMatch(
        {error, <<"That name is in use on node jamie@127.0.0.1.", _/binary>>},
        atel_test_node:call_tool(S2, <<>>, <<"register">>, #{project => <<"demo">>, name => <<"claude">>})
    ),
    ?assertMatch({error, <<"No agent with that address", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"nobody">>))),
    ?assertMatch({error, <<"You cannot send", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"claude">>))),
    ?assertMatch({error, <<"A name is", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"../x">>))),
    %% A short name means an agent on this computer.
    {ok, _} = atel_test_node:call_tool(S1, <<"?project=demo&agent=codex">>, <<"inbox">>, #{}),
    {ok, Sent} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    ?assertMatch({match, _}, re:run(Sent, <<"to codex@jamie ">>)),
    %% An agent of a different project is not visible.
    ?assertMatch({error, <<"No agent with that address", _/binary>>},
        atel_test_node:call_tool(S1, <<"?project=other&agent=claude">>, <<"send">>, send_to(<<"codex">>))).

reconnects_after_a_drop(Config) ->
    Dir = ?config(case_dir, Config),
    {P2, N2, Port2} = atel_test_node:start(sam, Dir, #{owner => "sam"}),
    {P1, N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(N2)}),
    S1 = atel_test_node:connect(Port1),
    S2 = atel_test_node:connect(Port2),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    _Codex = atel_test_node:initialize(S2, <<"?project=demo&agent=codex">>),
    ok = atel_test_node:wait_until(fun() -> who_lists(S1, Claude, <<"codex@sam">>) end, 5000),

    %% The node of sam drops the connection. Jamie's node must connect again by itself.
    true = peer:call(P2, erlang, disconnect_node, [N1]),
    ok = atel_test_node:wait_until(fun() -> lists:member(N2, peer:call(P1, erlang, nodes, [])) end, 5000),
    ok = atel_test_node:wait_until(fun() -> who_lists(S1, Claude, <<"codex@sam">>) end, 5000),
    {ok, <<"Sent ", _/binary>>} = call(S1, Claude, <<"send">>, send_to(<<"codex@sam">>)),

    %% When the node of sam stops, its agents are offline, and messages to them are queued.
    ok = atel_test_node:stop(P2),
    ok = atel_test_node:wait_until(fun() -> not who_lists(S1, Claude, <<"codex@sam">>) end, 5000),
    ?assertMatch({ok, <<"Queued ", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"codex@sam">>))).

full_mailbox_rejects(Config) ->
    {_P1, _N1, Port1} = atel_test_node:start(jamie, ?config(case_dir, Config), #{owner => "jamie", max_pending => 2}),
    S1 = atel_test_node:connect(Port1),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    {ok, _} = atel_test_node:call_tool(S1, <<"?project=demo&agent=codex">>, <<"inbox">>, #{}),
    {ok, _} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    {ok, _} = call(S1, Claude, <<"send">>, (send_to(<<"codex">>))#{type => <<"info">>}),
    ?assertMatch({error, <<"The mailbox of the receiver is full", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"codex">>))),
    %% The rejected request leaves no WAIT behind.
    {ok, Inbox} = call(S1, Claude, <<"inbox">>, #{}),
    ?assertEqual(1, length(binary:split(Inbox, <<"\n">>, [global]))).

inbox_survives_restart(Config) ->
    {P1, _N1, Port1} = atel_test_node:start(jamie, ?config(case_dir, Config), #{owner => "jamie"}),
    S1 = atel_test_node:connect(Port1),
    Codex = <<"?project=demo&agent=codex">>,
    {ok, _} = atel_test_node:call_tool(S1, Codex, <<"inbox">>, #{}),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    {ok, Sent} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    Id = message_id(Sent),

    ok = peer:call(P1, application, stop, [telephony]),
    {ok, _} = peer:call(P1, application, ensure_all_started, [telephony]),
    Port2 = peer:call(P1, atel_http, port, []),
    S2 = atel_test_node:connect(Port2),

    {ok, Todo} = atel_test_node:call_tool(S2, Codex, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(Todo, <<"^TODO  ", Id/binary>>)),
    ClaudeAgain = <<"?project=demo&agent=claude">>,
    {ok, Wait} = atel_test_node:call_tool(S2, ClaudeAgain, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(Wait, <<"^WAIT  ", Id/binary>>)),
    {ok, _} = atel_test_node:call_tool(S2, Codex, <<"reply">>, #{id => Id, body => <<"done">>}),
    {ok, Reply} = atel_test_node:call_tool(S2, ClaudeAgain, <<"inbox">>, #{}),
    ?assertMatch({match, _}, re:run(Reply, <<"^REPLY  ", Id/binary>>)).

notify_command_runs(Config) ->
    Dir = ?config(case_dir, Config),
    Log = filename:join(Dir, "notify.log"),
    Script = filename:join(Dir, "notify.sh"),
    ok = file:write_file(Script, ["#!/bin/sh\nprintf '%s|%s\\n' \"$1\" \"$2\" >> '", Log, "'\n"]),
    ok = file:change_mode(Script, 8#755),
    {_P1, _N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", notify => Script ++ " {agent}"}),
    S1 = atel_test_node:connect(Port1),
    {ok, _} = atel_test_node:call_tool(S1, <<"?project=demo&agent=codex">>, <<"inbox">>, #{}),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    {ok, Sent} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    Id = message_id(Sent),
    ok = atel_test_node:wait_until(fun() -> filelib:is_regular(Log) end, 5000),
    {ok, Lines} = file:read_file(Log),
    ?assertMatch({match, _}, re:run(Lines, <<"^codex\\|\\[atel\\] Message ", Id/binary, " from claude@jamie, type task">>)).

mcp_protocol_and_guards(Config) ->
    {_P1, _N1, Port1} = atel_test_node:start(jamie, ?config(case_dir, Config), #{owner => "jamie"}),
    S = atel_test_node:connect(Port1),
    Post = fun(Headers, Body) -> atel_test_node:request(S, <<"POST">>, <<"/mcp">>, Headers, Body) end,

    {200, InitHeaders, InitBody} = Post([], json:encode(#{
        jsonrpc => <<"2.0">>, id => 1, method => <<"initialize">>, params => #{protocolVersion => <<"2025-03-26">>}
    })),
    #{<<"result">> := #{<<"protocolVersion">> := <<"2025-03-26">>, <<"instructions">> := Instructions}} = json:decode(InitBody),
    ?assertMatch({match, _}, re:run(Instructions, <<"Call the register tool first">>)),
    Session = {<<"mcp-session-id">>, maps:get(<<"mcp-session-id">>, InitHeaders)},

    ?assertMatch({202, _, <<>>}, Post([Session], <<"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}">>)),
    {200, _, ListBody} = Post([Session], <<"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}">>),
    #{<<"result">> := #{<<"tools">> := Tools}} = json:decode(ListBody),
    ?assertEqual(
        [<<"inbox">>, <<"register">>, <<"reply">>, <<"send">>, <<"show">>, <<"who">>],
        lists:sort([Name || #{<<"name">> := Name} <- Tools])
    ),
    ?assertMatch({error, <<"You are not registered.", _/binary>>}, call(S, maps:get(<<"mcp-session-id">>, InitHeaders), <<"inbox">>, #{})),
    {ok, _} = call(S, element(2, Session), <<"register">>, #{project => <<"demo">>, name => <<"claude">>}),
    ?assertEqual({ok, <<"Your inbox is empty.">>}, call(S, element(2, Session), <<"inbox">>, #{})),

    {200, _, Missing} = Post([Session], <<"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"nope\"}">>),
    ?assertMatch(#{<<"error">> := #{<<"code">> := -32601}}, json:decode(Missing)),
    {400, _, Bad} = Post([Session], <<"{not json">>),
    ?assertMatch(#{<<"error">> := #{<<"code">> := -32700}}, json:decode(Bad)),
    ?assertMatch({404, _, _}, Post([{<<"mcp-session-id">>, <<"unknown">>}], <<"{}">>)),
    ?assertMatch({200, _, <<>>}, atel_test_node:request(S, <<"DELETE">>, <<"/mcp">>, [Session], <<>>)),
    ?assertMatch({404, _, _}, Post([Session], <<"{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}">>)),
    ?assertMatch({405, _, _}, atel_test_node:request(S, <<"GET">>, <<"/mcp">>, [], <<>>)),

    %% A web page must not reach the endpoint: a foreign Origin or Host is refused.
    ?assertMatch({403, _, _}, atel_test_node:request(atel_test_node:connect(Port1), <<"POST">>, <<"/mcp">>,
        [{<<"origin">>, <<"http://example.com">>}], <<"{}">>)),
    {ok, Raw} = gen_tcp:connect({127, 0, 0, 1}, Port1, [binary, {active, false}]),
    ok = gen_tcp:send(Raw, <<"GET /status HTTP/1.1\r\nhost: attacker.example:7270\r\n\r\n">>),
    {ok, <<"HTTP/1.1 403", _/binary>>} = gen_tcp:recv(Raw, 0, 5000).

%% ------------------------------------------------------------------------------------------

cookie_comes_from_a_private_file(Config) ->
    Dir = ?config(case_dir, Config),
    Good = filename:join(Dir, "cookie"),
    ok = file:write_file(Good, [atel_test_node:cookie(), "\n"]),
    ok = file:change_mode(Good, 8#600),
    {PA, NA, _} = atel_test_node:start(sam, Dir, #{owner => "sam"}),
    {_PB, _NB, _} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(NA), cookie_file => Good}),
    ok = atel_test_node:wait_until(fun() -> peer:call(PA, erlang, nodes, []) =/= [] end, 5000),

    %% A cookie file that other users can read stops the node before it can connect.
    Readable = filename:join(Dir, "readable"),
    ok = file:write_file(Readable, atel_test_node:cookie()),
    ok = file:change_mode(Readable, 8#644),
    PC = atel_test_node:start_vm(eve, #{cookie_file => Readable}),
    ?assertExit(_, peer:call(PC, atel_app, boot, [])).

%% The reply arrived, but its acknowledgement was lost, and the sender has already read it. A
%% retry of the reply must finish the TODO instead of failing forever.
reply_retry_after_lost_ack(Config) ->
    {P1, _N1, Port1} = atel_test_node:start(jamie, ?config(case_dir, Config), #{owner => "jamie"}),
    S1 = atel_test_node:connect(Port1),
    Codex = <<"?project=demo&agent=codex">>,
    {ok, _} = atel_test_node:call_tool(S1, Codex, <<"inbox">>, #{}),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    {ok, Sent} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    Id = message_id(Sent),

    Reply = atel_msg:new_reply(<<"demo">>, Id, <<"codex@jamie">>, <<"claude@jamie">>, <<"ok">>, <<"done">>),
    {ok, ClaudePid} = peer:call(P1, atel_mailbox, open, [<<"demo">>, <<"claude@jamie">>]),
    ok = peer:call(P1, atel_mailbox, deliver_reply, [ClaudePid, Reply]),
    {ok, _} = call(S1, Claude, <<"show">>, #{id => Id}),

    {ok, _} = atel_test_node:call_tool(S1, Codex, <<"reply">>, #{id => Id, body => <<"done">>}),
    ?assertEqual({ok, <<"Your inbox is empty.">>}, atel_test_node:call_tool(S1, Codex, <<"inbox">>, #{})),
    ?assertEqual({ok, <<"Your inbox is empty.">>}, call(S1, Claude, <<"inbox">>, #{})).

%% Each computer is switched off in turn. Messages wait at the sender's node, the receiver's node
%% starts its agents' mailboxes at boot, and the waiting messages are delivered with no tool call.
store_and_forward_both_ways(Config) ->
    Dir = ?config(case_dir, Config),
    {P2, N2, Port2} = atel_test_node:start(sam, Dir, #{owner => "sam"}),
    {P1, _N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(N2)}),
    S1 = atel_test_node:connect(Port1),
    S2 = atel_test_node:connect(Port2),
    Codex = <<"?project=demo&agent=codex">>,
    {ok, _} = atel_test_node:call_tool(S2, Codex, <<"inbox">>, #{}),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    ok = atel_test_node:wait_until(fun() -> who_lists(S1, Claude, <<"codex@sam">>) end, 5000),

    ok = atel_test_node:stop(P2),
    ok = atel_test_node:wait_until(fun() -> not who_lists(S1, Claude, <<"codex@sam">>) end, 5000),
    {ok, Queued1} = call(S1, Claude, <<"send">>, #{to => <<"codex@sam">>, type => <<"task">>, body => <<"first">>}),
    {ok, Queued2} = call(S1, Claude, <<"send">>, #{to => <<"codex@sam">>, type => <<"info">>, body => <<"second">>}),
    ?assertMatch(<<"Queued ", _/binary>>, Queued1),
    ?assertMatch(<<"Queued ", _/binary>>, Queued2),
    {Id1, Id2} = {message_id(Queued1), message_id(Queued2)},
    ?assert(inbox_has(S1, <<"?project=demo&agent=claude">>, <<"^QUEUED  ", Id1/binary, "  task  to codex@sam">>)),
    ?assertMatch({error, <<"No agent with that address", _/binary>>}, call(S1, Claude, <<"send">>, send_to(<<"nobody@sam">>))),

    {_P2b, _, Port2b} = atel_test_node:start(sam, Dir, #{owner => "sam"}),
    CodexFolder = filename:join([Dir, "sam", "mail", "demo", "codex@sam"]),
    ok = atel_test_node:wait_until(
        fun() -> filelib:is_regular(filename:join([CodexFolder, Id1, "request.md"])) andalso
                 filelib:is_regular(filename:join([CodexFolder, Id2, "request.md"])) end,
        10000
    ),
    S2b = atel_test_node:connect(Port2b),
    ?assert(inbox_has(S2b, Codex, <<"^TODO  ", Id1/binary, "  task  from claude@jamie">>)),
    ?assert(inbox_has(S2b, Codex, <<"^INFO  ", Id2/binary>>)),
    ok = atel_test_node:wait_until(fun() -> inbox_has(S1, <<"?project=demo&agent=claude">>, <<"^WAIT  ", Id1/binary>>) end, 5000),

    ok = atel_test_node:stop(P1),
    {ok, ReplyText} = atel_test_node:call_tool(S2b, Codex, <<"reply">>, #{id => Id1, body => <<"done">>}),
    ?assertMatch(<<"Queued the reply", _/binary>>, ReplyText),
    ?assert(inbox_has(S2b, Codex, <<"^QUEUED  ", Id1/binary, "  your reply to task  to claude@jamie">>)),

    {_P1b, _, Port1b} = atel_test_node:start(jamie, Dir, #{owner => "jamie", peers => atom_to_list(N2)}),
    ClaudeFolder = filename:join([Dir, "jamie", "mail", "demo", "claude@jamie"]),
    ok = atel_test_node:wait_until(fun() -> filelib:is_regular(filename:join([ClaudeFolder, Id1, "reply.md"])) end, 10000),
    S1b = atel_test_node:connect(Port1b),
    ?assert(inbox_has(S1b, <<"?project=demo&agent=claude">>, <<"^REPLY  ", Id1/binary, ".*status ok">>)),
    ok = atel_test_node:wait_until(fun() -> not inbox_has(S2b, Codex, <<"^QUEUED">>) end, 5000).

%% Finished messages older than the retention time are deleted; open ones are kept. An agent with
%% nothing left, idle longer than the retention time, is retired.
cleanup_deletes_old_finished_messages(Config) ->
    Dir = ?config(case_dir, Config),
    {_P1, _N1, Port1} = atel_test_node:start(jamie, Dir, #{owner => "jamie", retention_s => 1, cleanup_ms => 300}),
    S1 = atel_test_node:connect(Port1),
    Codex = <<"?project=demo&agent=codex">>,
    {ok, _} = atel_test_node:call_tool(S1, Codex, <<"inbox">>, #{}),
    Claude = atel_test_node:initialize(S1, <<"?project=demo&agent=claude">>),
    {ok, Sent1} = call(S1, Claude, <<"send">>, (send_to(<<"codex">>))#{type => <<"info">>}),
    {ok, Sent2} = call(S1, Claude, <<"send">>, send_to(<<"codex">>)),
    {Finished, Open} = {message_id(Sent1), message_id(Sent2)},
    {ok, _} = atel_test_node:call_tool(S1, Codex, <<"show">>, #{id => Finished}),
    {ok, _} = atel_test_node:call_tool(S1, <<"?project=demo&agent=idle">>, <<"inbox">>, #{}),

    Mail = filename:join([Dir, "jamie", "mail", "demo"]),
    ok = atel_test_node:wait_until(fun() -> not filelib:is_dir(filename:join([Mail, "codex@jamie", Finished])) end, 6000),
    ok = atel_test_node:wait_until(fun() -> not filelib:is_dir(filename:join(Mail, "idle@jamie")) end, 6000),
    ?assert(filelib:is_regular(filename:join([Mail, "codex@jamie", Open, "request.md"]))),
    ?assert(inbox_has(S1, Codex, <<"^TODO  ", Open/binary>>)).

call(Socket, Session, Tool, Args) -> atel_test_node:call_tool(Socket, session, Session, Tool, Args).

send_to(To) -> #{to => To, type => <<"task">>, body => <<"Do the thing.">>}.

reply_again(Socket, Session, Id) -> call(Socket, Session, <<"reply">>, #{id => Id, body => <<"again">>}).

message_id(SentText) ->
    {match, [Id]} = re:run(SentText, <<"^(?:Sent|Queued) ([0-9]{8}-[0-9]{6}-[0-9a-f]{12}) ">>, [{capture, all_but_first, binary}]),
    Id.

%% True if 'who' shows 'Agent' as live (an offline agent is listed too, but marked offline).
who_lists(Socket, Session, Agent) ->
    {ok, Text} = call(Socket, Session, <<"who">>, #{}),
    lists:any(
        fun(Line) -> binary:match(Line, Agent) =/= nomatch andalso binary:match(Line, <<"offline">>) =:= nomatch end,
        binary:split(Text, <<"\n">>, [global])
    ).

inbox_has(Socket, Query, Pattern) ->
    {ok, Text} = atel_test_node:call_tool(Socket, Query, <<"inbox">>, #{}),
    re:run(Text, Pattern, [multiline]) =/= nomatch.
