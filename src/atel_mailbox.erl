-module(atel_mailbox).
-moduledoc """
The mailbox of one agent on this node. It owns the agent's message folder, keeps an index of the
messages the agent has not finished, and runs the notify command when a message comes.

The mailbox joins the pg group {agent, Project, FullName}, so every node in the cluster can find
it. It stays alive when the agent's MCP session ends, so messages wait for the agent.

Inbox kinds, as in herd:
    todo   a request that the agent must reply to
    info   an 'info' request that the agent has not read
    reply  a reply to one of the agent's requests that the agent has not read
    wait   one of the agent's requests with no reply yet
""".

-behaviour(gen_server).

-include("atel.hrl").

-export([start_link/2, open/2]).
-export([deliver/2, deliver_reply/2, prepare_send/2, abort_send/2, begin_reply/2, finish_reply/2]).
-export([inbox/1, show/2, info/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CALL_TIMEOUT_MS, 15000).
-define(HIBERNATE_AFTER_MS, 30000).

-record(st, {
    project :: binary(),
    full :: binary(),
    dir :: binary(),
    %% Unfinished messages by id. A finished message leaves the index but stays on disk.
    entries = #{} :: #{binary() => map()},
    %% Number of entries with role 'in': the TODO and unread INFO messages.
    open_in = 0 :: non_neg_integer(),
    max_pending :: pos_integer(),
    notify = [] :: [string()],
    notify_port = undefined :: port() | undefined,
    notify_missed = 0 :: non_neg_integer(),
    last_seen :: integer()
}).

%% ------------------------------------------------------------------------------------------
%% API

-doc "Start a mailbox. Use 'open/2', which goes through the supervisor.".
-spec start_link(binary(), binary()) -> gen_server:start_ret().
start_link(Project, Full) ->
    gen_server:start_link(?MODULE, {Project, Full}, [{hibernate_after, ?HIBERNATE_AFTER_MS}]).

-doc "The mailbox of a local agent. Starts it if it is not running.".
-spec open(binary(), binary()) -> {ok, pid()} | {error, {name_taken, node()} | term()}.
open(Project, Full) ->
    case pg:get_local_members(?SCOPE, atel_addr:group(Project, Full)) of
        [Pid | _] ->
            {ok, Pid};
        [] ->
            case supervisor:start_child(atel_mailbox_sup, [Project, Full]) of
                {ok, Pid} -> {ok, Pid};
                {error, {already_started, Pid}} -> {ok, Pid};
                {error, _} = Error -> Error
            end
    end.

-doc "Give a request to the mailbox of its receiver. The receiver can be on a different node.".
-spec deliver(pid(), atel_msg:request()) -> ok | {error, term()}.
deliver(Pid, Msg) -> gen_server:call(Pid, {deliver, ?PROTO, Msg}, ?CALL_TIMEOUT_MS).

-doc "Give a reply to the mailbox of the agent that sent the request.".
-spec deliver_reply(pid(), atel_msg:reply()) -> ok | {error, term()}.
deliver_reply(Pid, Reply) -> gen_server:call(Pid, {deliver_reply, ?PROTO, Reply}, ?CALL_TIMEOUT_MS).

-doc "Keep the sender's copy of a request that needs a reply, before it is delivered.".
-spec prepare_send(pid(), atel_msg:request()) -> ok | {error, term()}.
prepare_send(Pid, Msg) -> gen_server:call(Pid, {prepare_send, Msg}, ?CALL_TIMEOUT_MS).

-doc "Forget the sender's copy of a request that could not be delivered.".
-spec abort_send(pid(), binary()) -> ok.
abort_send(Pid, Id) -> gen_server:cast(Pid, {abort_send, Id}).

-doc "The sender of the request 'Id', if the agent can reply to it now.".
-spec begin_reply(pid(), binary()) -> {ok, binary()} | {error, term()}.
begin_reply(Pid, Id) -> gen_server:call(Pid, {begin_reply, Id}, ?CALL_TIMEOUT_MS).

-doc "Keep the receiver's copy of a reply that was delivered, and finish the request.".
-spec finish_reply(pid(), atel_msg:reply()) -> ok | {error, term()}.
finish_reply(Pid, Reply) -> gen_server:call(Pid, {finish_reply, Reply}, ?CALL_TIMEOUT_MS).

-doc "The unfinished messages of the agent, oldest first.".
-spec inbox(pid()) -> [map()].
inbox(Pid) -> gen_server:call(Pid, inbox, ?CALL_TIMEOUT_MS).

-doc "The text of a message and its reply. Marks an INFO request or a reply as read.".
-spec show(pid(), binary()) -> {ok, binary(), binary() | none} | {error, not_found}.
show(Pid, Id) -> gen_server:call(Pid, {show, Id}, ?CALL_TIMEOUT_MS).

-doc "Name, node, counts and idle time of the agent, for 'who'.".
-spec info(pid()) -> map().
info(Pid) -> gen_server:call(Pid, info, ?CALL_TIMEOUT_MS).

%% ------------------------------------------------------------------------------------------
%% gen_server

-doc false.
init({Project, Full}) ->
    case pg:get_members(?SCOPE, atel_addr:group(Project, Full)) of
        [] -> {ok, start(Project, Full)};
        [Pid | _] when node(Pid) =:= node() -> {error, {already_started, Pid}};
        [Pid | _] -> {error, {name_taken, node(Pid)}}
    end.

-doc false.
handle_call({deliver, ?PROTO, Msg}, _From, St) ->
    {Result, St1} = deliver_request(Msg, St),
    {reply, Result, St1};
handle_call({deliver_reply, ?PROTO, Reply}, _From, St) ->
    {Result, St1} = accept_reply(Reply, St),
    {reply, Result, St1};
handle_call({Op, _Version, _Msg}, _From, St) when Op =:= deliver; Op =:= deliver_reply ->
    {reply, {error, protocol_version}, St};
handle_call({prepare_send, Msg = #{id := Id}}, _From, St) ->
    case atel_store:write_request(St#st.dir, Msg) of
        ok -> {reply, ok, touch(add_entry(Id, out, Msg, St))};
        {error, _} = Error -> {reply, Error, St}
    end;
handle_call({begin_reply, Id}, _From, St) ->
    Result =
        case maps:find(Id, St#st.entries) of
            {ok, #{role := in, reply_needed := true, from := Sender}} -> {ok, Sender};
            {ok, #{role := in}} -> {error, no_reply_needed};
            {ok, #{role := out}} -> {error, not_your_request};
            error -> finished_or_unknown(Id, St)
        end,
    {reply, Result, touch(St)};
handle_call({finish_reply, Reply = #{id := Id}}, _From, St) ->
    maybe
        ok ?= atel_store:write_reply(St#st.dir, Reply),
        ok ?= atel_store:mark_done(St#st.dir, Id),
        {reply, ok, touch(drop_entry(Id, St))}
    else
        {error, _} = Error -> {reply, Error, St}
    end;
handle_call(inbox, _From, St) ->
    Items = lists:sort(fun by_id/2, [inbox_item(Id, E) || Id := E <- St#st.entries]),
    {reply, Items, touch(St)};
handle_call({show, Id}, _From, St) ->
    case atel_store:read(St#st.dir, Id) of
        {ok, Request, Reply} -> {reply, {ok, Request, Reply}, touch(finish_if_read(Id, St))};
        {error, not_found} = Error -> {reply, Error, touch(St)}
    end;
handle_call(info, _From, St) ->
    Counts = count_kinds(St#st.entries),
    Info = Counts#{
        agent => St#st.full,
        project => St#st.project,
        node => atom_to_binary(node()),
        idle_s => erlang:system_time(second) - St#st.last_seen
    },
    {reply, Info, St};
handle_call(_Request, _From, St) ->
    {reply, {error, unknown_request}, St}.

-doc false.
handle_cast({abort_send, Id}, St) ->
    _ = atel_store:remove(St#st.dir, Id),
    {noreply, drop_entry(Id, St)};
handle_cast(_Request, St) ->
    {noreply, St}.

-doc false.
handle_info({Port, {exit_status, _}}, St = #st{notify_port = Port}) ->
    St1 = St#st{notify_port = undefined},
    case St1#st.notify_missed of
        0 ->
            {noreply, St1};
        Missed ->
            Line = io_lib:format("[atel] ~b more messages came for ~ts. Use the atel inbox tool.", [Missed, St#st.full]),
            {noreply, run_notify(iolist_to_binary(Line), St1#st{notify_missed = 0})}
    end;
handle_info({Port, {data, _}}, St = #st{notify_port = Port}) ->
    {noreply, St};
handle_info(_Info, St) ->
    {noreply, St}.

%% ------------------------------------------------------------------------------------------
%% Internal

start(Project, Full) ->
    Group = atel_addr:group(Project, Full),
    Dir = atel_store:agent_dir(atel_config:data_dir(), Project, Full),
    ok = filelib:ensure_path(Dir),
    ok = pg:join(?SCOPE, Group, self()),
    St = #st{
        project = Project,
        full = Full,
        dir = Dir,
        max_pending = atel_config:max_pending(),
        notify = notify_command(Full),
        last_seen = erlang:system_time(second)
    },
    lists:foldl(fun(Entry = #{id := Id}, Acc) -> add_loaded(Id, Entry, Acc) end, St, atel_store:load(Dir)).

add_loaded(Id, Entry = #{from := From}, St) ->
    Role =
        case From =:= St#st.full of
            true -> out;
            false -> in
        end,
    case {Role, Entry} of
        %% The reply was written but the node stopped before the request was marked done.
        {in, #{reply := Status}} when Status =/= none -> St;
        _ -> put_entry(Id, Entry#{role => Role}, St)
    end.

deliver_request(Msg, St) ->
    maybe
        ok ?= atel_msg:check_request(Msg),
        #{id := Id, to := To} = Msg,
        ok ?= ok_if(To =:= St#st.full, wrong_receiver),
        ok ?= ok_if(St#st.open_in < St#st.max_pending, mailbox_full),
        ok ?= atel_store:write_request(St#st.dir, Msg),
        St1 = add_entry(Id, in, Msg, St),
        {ok, run_notify(message_line(Msg, St1), St1)}
    else
        {error, _} = Error -> {Error, St}
    end.

accept_reply(Reply, St) ->
    maybe
        ok ?= atel_msg:check_reply(Reply),
        #{id := Id, from := From, status := Status} = Reply,
        {ok, Entry} ?= waiting_entry(Id, St),
        ok ?= ok_if(From =:= maps:get(to, Entry), wrong_sender),
        ok ?= atel_store:write_reply(St#st.dir, Reply),
        St1 = put_entry(Id, Entry#{reply => Status}, St),
        {ok, run_notify(reply_line(Reply, St1), St1)}
    else
        {error, _} = Error -> {Error, St}
    end.

waiting_entry(Id, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry = #{role := out, reply := none}} -> {ok, Entry};
        {ok, #{role := out}} -> {error, already_replied};
        {ok, #{role := in}} -> {error, unknown_id};
        error -> finished_or_unknown(Id, St)
    end.

%% Reading an INFO request or a reply finishes it. A TODO is finished only by its reply, and a
%% WAIT only when its reply has been read.
finish_if_read(Id, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry} ->
            case inbox_kind(Entry) of
                Kind when Kind =:= info; Kind =:= reply ->
                    _ = atel_store:mark_done(St#st.dir, Id),
                    drop_entry(Id, St);
                _ ->
                    St
            end;
        error ->
            St
    end.

%% A finished request is no longer in the index, but its reply is still on disk.
finished_or_unknown(Id, St) ->
    case filelib:is_regular(filename:join([St#st.dir, Id, <<"reply.md">>])) of
        true -> {error, already_replied};
        false -> {error, unknown_id}
    end.

add_entry(Id, Role, Msg, St) ->
    Entry = maps:with([from, to, type, reply_needed, created], Msg),
    put_entry(Id, Entry#{role => Role, reply => none}, St).

put_entry(Id, Entry, St = #st{entries = Entries, open_in = OpenIn}) ->
    Added =
        case {maps:is_key(Id, Entries), Entry} of
            {false, #{role := in}} -> 1;
            _ -> 0
        end,
    St#st{entries = Entries#{Id => Entry}, open_in = OpenIn + Added}.

drop_entry(Id, St = #st{entries = Entries, open_in = OpenIn}) ->
    case maps:take(Id, Entries) of
        {#{role := in}, Rest} -> St#st{entries = Rest, open_in = OpenIn - 1};
        {_, Rest} -> St#st{entries = Rest};
        error -> St
    end.

inbox_kind(#{role := in, reply_needed := true}) -> todo;
inbox_kind(#{role := in}) -> info;
inbox_kind(#{role := out, reply := none}) -> wait;
inbox_kind(#{role := out}) -> reply.

inbox_item(Id, Entry) ->
    Item = maps:with([from, to, type, created, reply], Entry),
    Item#{id => Id, kind => inbox_kind(Entry)}.

by_id(#{id := A}, #{id := B}) -> A =< B.

count_kinds(Entries) ->
    Zero = #{todo => 0, info => 0, reply => 0, wait => 0},
    maps:fold(fun(_, E, Acc) -> maps:update_with(inbox_kind(E), fun(N) -> N + 1 end, Acc) end, Zero, Entries).

touch(St) -> St#st{last_seen = erlang:system_time(second)}.

ok_if(true, _) -> ok;
ok_if(false, Reason) -> {error, Reason}.

message_line(#{id := Id, from := From, type := Type}, St) ->
    Next =
        case Type of
            <<"info">> -> <<"No reply is necessary.">>;
            _ -> <<"When you finish, reply with the atel reply tool.">>
        end,
    iolist_to_binary(
        io_lib:format(
            "[atel] Message ~ts from ~ts, type ~ts. Read ~ts (or use the atel show tool). ~ts",
            [Id, From, Type, filename:join([St#st.dir, Id, <<"request.md">>]), Next]
        )
    ).

reply_line(#{id := Id, from := From, status := Status}, St) ->
    iolist_to_binary(
        io_lib:format(
            "[atel] Reply to your message ~ts from ~ts, status ~ts. Read ~ts (or use the atel show tool). "
            "Do not reply to this line.",
            [Id, From, Status, filename:join([St#st.dir, Id, <<"reply.md">>])]
        )
    ).

%% The notify command comes from the node's configuration, never from a client or a peer.
%% '{agent}' in it becomes the short name of the agent. The message line is the last argument.
notify_command(Full) ->
    [Short | _] = binary:split(Full, <<"@">>),
    case string:lexemes(atel_config:notify(), " ") of
        [] ->
            [];
        [Exe | Args] ->
            case os:find_executable(Exe) of
                false ->
                    logger:warning("atel: notify command ~ts not found, notifications are off", [Exe]),
                    [];
                Path ->
                    [Path | [lists:flatten(string:replace(A, "{agent}", binary_to_list(Short), all)) || A <- Args]]
            end
    end.

%% One notify command runs at a time. Messages that come while it runs are counted, and one
%% summary line goes out when it finishes, so a burst of messages starts at most two commands.
%% shortcut: a notify command that never exits stops further notifications, add a kill timer if
%% that is seen in practice.
run_notify(_Line, St = #st{notify = []}) ->
    St;
run_notify(_Line, St = #st{notify_port = Port, notify_missed = Missed}) when Port =/= undefined ->
    St#st{notify_missed = Missed + 1};
run_notify(Line, St = #st{notify = [Exe | Args]}) ->
    try open_port({spawn_executable, Exe}, [{args, Args ++ [Line]}, exit_status, binary, stderr_to_stdout]) of
        Port -> St#st{notify_port = Port}
    catch
        error:Reason ->
            logger:warning("atel: notify command ~ts failed: ~p", [Exe, Reason]),
            St
    end.
