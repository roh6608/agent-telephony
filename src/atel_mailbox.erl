-module(atel_mailbox).
-moduledoc """
The mailbox of one agent on this node. It owns the agent's message folder, keeps an index of the
messages the agent has not finished, forwards the agent's queued messages, deletes old finished
messages, and runs the notify command when a message comes.

The mailbox joins the pg group {agent, Project, FullName}, so every node in the cluster can find
it. It stays alive when the agent's MCP session ends, and it starts again when the node starts,
so messages wait for the agent.

Inbox kinds:
    todo    a request that the agent must reply to
    info    an 'info' request that the agent has not read
    reply   a reply to one of the agent's requests that the agent has not read
    wait    one of the agent's requests with no reply yet
    queued  a request, or a reply, of the agent that waits for its receiver to come online
    failed  a request, or a reply, of the agent that could not be delivered
""".

-behaviour(gen_server).

-include("atel.hrl").

-export([start_link/2, open/2, touch/1]).
-export([deliver/2, deliver_reply/2]).
-export([prepare_send/2, queue_send/2, abort_send/2]).
-export([prepare_reply/4, reply_delivered/2, queue_reply/2, undo_reply/2]).
-export([inbox/1, show/2, info/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CALL_TIMEOUT_MS, 15000).
-define(HIBERNATE_AFTER_MS, 30000).
%% The time of the agent's last activity goes to disk at most this often.
-define(SEEN_WRITE_S, 600).

-record(st, {
    project :: binary(),
    full :: binary(),
    dir :: binary(),
    %% Unfinished messages by id. A finished message leaves the index but stays on disk until
    %% the cleanup deletes it.
    entries = #{} :: #{binary() => map()},
    %% Number of TODO and INFO entries: the messages that the agent has not handled.
    pending = 0 :: non_neg_integer(),
    max_pending :: pos_integer(),
    notify = [] :: [string()],
    notify_port = undefined :: port() | undefined,
    notify_missed = 0 :: non_neg_integer(),
    last_seen :: integer(),
    seen_written = 0 :: integer(),
    retry_timer = undefined :: reference() | undefined,
    flusher = undefined :: {pid(), reference()} | undefined,
    cleaner = undefined :: {pid(), reference()} | undefined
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

-doc "Record activity of the agent, so the cleanup does not retire it.".
-spec touch(pid()) -> ok.
touch(Pid) -> gen_server:cast(Pid, touch).

-doc "Give a request to the mailbox of its receiver. The receiver can be on a different node.".
-spec deliver(pid(), atel_msg:request()) -> ok | {error, term()}.
deliver(Pid, Msg) -> gen_server:call(Pid, {deliver, ?PROTO, Msg}, ?CALL_TIMEOUT_MS).

-doc "Give a reply to the mailbox of the agent that sent the request.".
-spec deliver_reply(pid(), atel_msg:reply()) -> ok | {error, term()}.
deliver_reply(Pid, Reply) -> gen_server:call(Pid, {deliver_reply, ?PROTO, Reply}, ?CALL_TIMEOUT_MS).

-doc """
Get a request of the agent ready to send. 'direct' means: deliver it now. 'queued' means: an
earlier message to the same receiver still waits, so this one waits behind it, to keep the order.
The sender keeps a copy of a request that needs a reply, and of every queued request.
""".
-spec prepare_send(pid(), atel_msg:request()) -> {ok, direct | queued} | {error, term()}.
prepare_send(Pid, Msg) -> gen_server:call(Pid, {prepare_send, Msg}, ?CALL_TIMEOUT_MS).

-doc "Queue a request of the agent that could not be delivered now.".
-spec queue_send(pid(), atel_msg:request()) -> ok | {error, term()}.
queue_send(Pid, Msg) -> gen_server:call(Pid, {queue_send, Msg}, ?CALL_TIMEOUT_MS).

-doc "Forget a request that the receiver refused.".
-spec abort_send(pid(), binary()) -> ok.
abort_send(Pid, Id) -> gen_server:cast(Pid, {abort_send, Id}).

-doc """
Write the agent's reply to the request 'Id' and get it ready to send ('direct' or 'queued', as in
'prepare_send/2'). Only one reply to a request can be written.
""".
-spec prepare_reply(pid(), binary(), binary(), binary()) ->
    {ok, atel_msg:reply(), direct | queued} | {error, term()}.
prepare_reply(Pid, Id, Status, Body) -> gen_server:call(Pid, {prepare_reply, Id, Status, Body}, ?CALL_TIMEOUT_MS).

-doc "Record that the agent's reply to 'Id' was delivered. This finishes the request.".
-spec reply_delivered(pid(), binary()) -> ok.
reply_delivered(Pid, Id) -> gen_server:call(Pid, {reply_delivered, Id}, ?CALL_TIMEOUT_MS).

-doc "Queue the agent's reply to 'Id', which could not be delivered now.".
-spec queue_reply(pid(), binary()) -> ok.
queue_reply(Pid, Id) -> gen_server:call(Pid, {queue_reply, Id}, ?CALL_TIMEOUT_MS).

-doc "Take back the agent's reply to 'Id', which the sender refused, so the request is open again.".
-spec undo_reply(pid(), binary()) -> ok.
undo_reply(Pid, Id) -> gen_server:call(Pid, {undo_reply, Id}, ?CALL_TIMEOUT_MS).

-doc "The unfinished messages of the agent, oldest first.".
-spec inbox(pid()) -> [map()].
inbox(Pid) -> gen_server:call(Pid, inbox, ?CALL_TIMEOUT_MS).

-doc "The text of a message and its reply. Marks an INFO request, a reply or a failure as read.".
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
    {Result, St1} = accept_request(Msg, St),
    {reply, Result, St1};
handle_call({deliver_reply, ?PROTO, Reply}, _From, St) ->
    {Result, St1} = accept_reply(Reply, St),
    {reply, Result, St1};
handle_call({Op, _Version, _Msg}, _From, St) when Op =:= deliver; Op =:= deliver_reply ->
    {reply, {error, protocol_version}, St};
handle_call({prepare_send, Msg = #{id := Id, to := To, reply_needed := ReplyNeeded}}, _From, St) ->
    Result =
        case {waits_for(To, St), ReplyNeeded} of
            {true, _} -> keep_queued_copy(Msg, St);
            {false, true} -> keep_copy(Msg, St);
            {false, false} -> {ok, St}
        end,
    case Result of
        {ok, St1} ->
            Mode =
                case maps:find(Id, St1#st.entries) of
                    {ok, #{queued := Queued}} when Queued =/= undefined -> queued;
                    _ -> direct
                end,
            {reply, {ok, Mode}, touch_seen(St1)};
        {error, _} = Error ->
            {reply, Error, St}
    end;
handle_call({queue_send, Msg}, _From, St) ->
    case keep_queued_copy(Msg, St) of
        {ok, St1} -> {reply, ok, St1};
        {error, _} = Error -> {reply, Error, St}
    end;
handle_call({prepare_reply, Id, Status, Body}, _From, St) ->
    {Result, St1} = write_own_reply(Id, Status, Body, St),
    {reply, Result, touch_seen(St1)};
handle_call({reply_delivered, Id}, _From, St) ->
    {reply, ok, finish(Id, St)};
handle_call({queue_reply, Id}, _From, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry = #{queued := Queued}} when Queued =/= undefined ->
            _ = atel_store:mark_queued(St#st.dir, Id, Queued),
            {reply, ok, schedule_retry(update(Id, Entry, St))};
        _ ->
            {reply, ok, St}
    end;
handle_call({undo_reply, Id}, _From, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry = #{role := in}} ->
            _ = atel_store:remove_reply(St#st.dir, Id),
            atel_store:clear_queued(St#st.dir, Id),
            {reply, ok, update(Id, Entry#{reply => none, queued => undefined}, St)};
        _ ->
            {reply, ok, St}
    end;
handle_call(inbox, _From, St) ->
    Items = lists:sort(fun by_id/2, [inbox_item(Id, E) || Id := E <- St#st.entries]),
    {reply, Items, touch_seen(St)};
handle_call({show, Id}, _From, St) ->
    case atel_store:read(St#st.dir, Id) of
        {ok, Request, Reply} -> {reply, {ok, Request, Reply}, touch_seen(finish_if_read(Id, St))};
        {error, not_found} = Error -> {reply, Error, touch_seen(St)}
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
handle_cast(touch, St) ->
    {noreply, touch_seen(St)};
handle_cast({abort_send, Id}, St) ->
    _ = atel_store:remove(St#st.dir, Id),
    {noreply, update(Id, undefined, St)};
handle_cast(_Request, St) ->
    {noreply, St}.

-doc false.
handle_info(retry, St) ->
    {noreply, start_flush(St#st{retry_timer = undefined})};
handle_info({flushed, Pid, Id, Outcome}, St = #st{flusher = {Pid, _}}) ->
    {noreply, flushed(Id, Outcome, St)};
handle_info({'DOWN', Ref, process, _, _}, St = #st{flusher = {_, Ref}}) ->
    {noreply, schedule_retry(St#st{flusher = undefined})};
handle_info(cleanup, St) ->
    erlang:send_after(atel_config:cleanup_ms(), self(), cleanup),
    {noreply, start_cleanup(St)};
handle_info({'DOWN', Ref, process, _, _}, St = #st{cleaner = {_, Ref}}) ->
    retire_if_idle(St#st{cleaner = undefined});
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
%% Start

start(Project, Full) ->
    Dir = atel_store:agent_dir(atel_config:data_dir(), Project, Full),
    ok = filelib:ensure_path(Dir),
    ok = pg:join(?SCOPE, atel_addr:group(Project, Full), self()),
    Now = erlang:system_time(second),
    LastSeen =
        case atel_store:read_seen(Dir) of
            undefined ->
                _ = atel_store:write_seen(Dir, Now),
                Now;
            Seen ->
                Seen
        end,
    St = #st{
        project = Project,
        full = Full,
        dir = Dir,
        max_pending = atel_config:max_pending(),
        notify = notify_command(Full),
        last_seen = LastSeen,
        seen_written = LastSeen
    },
    %% Spread the first cleanup of the mailboxes that start together at boot.
    erlang:send_after(rand:uniform(atel_config:cleanup_ms()), self(), cleanup),
    Loaded = lists:foldl(fun(Entry = #{id := Id}, Acc) -> add_loaded(Id, Entry, Acc) end, St, atel_store:load(Dir)),
    schedule_retry(Loaded).

add_loaded(Id, Entry = #{from := From, reply := Reply, queued := Queued}, St) ->
    Role =
        case From =:= St#st.full of
            true -> out;
            false -> in
        end,
    %% A reply that was written but not recorded as delivered may not have arrived. Sending it
    %% again is safe: the sender answers 'already_replied' if it has it.
    Queued1 =
        case {Role, Reply, Queued} of
            {in, Status, undefined} when Status =/= none -> 0;
            _ -> Queued
        end,
    update(Id, maps:without([id], Entry#{role => Role, queued => Queued1}), St).

%% ------------------------------------------------------------------------------------------
%% Messages that come in

accept_request(Msg, St) ->
    maybe
        ok ?= atel_msg:check_request(Msg),
        #{id := Id, to := To} = Msg,
        ok ?= ok_if(To =:= St#st.full, wrong_receiver),
        ok ?= ok_if(St#st.pending < St#st.max_pending, mailbox_full),
        ok ?= atel_store:write_request(St#st.dir, Msg),
        St1 = update(Id, new_entry(in, Msg), St),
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
        %% A reply can come for a request that this side still has queued, if the receiver got the
        %% request but its acknowledgement was lost. The reply shows that it arrived.
        atel_store:clear_queued(St#st.dir, Id),
        St1 = update(Id, Entry#{reply => Status, queued => undefined}, St),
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

%% A finished request is no longer in the index, but its reply is still on disk.
finished_or_unknown(Id, St) ->
    case filelib:is_regular(filename:join([St#st.dir, Id, <<"reply.md">>])) of
        true -> {error, already_replied};
        false -> {error, unknown_id}
    end.

%% ------------------------------------------------------------------------------------------
%% Messages that go out

keep_copy(Msg = #{id := Id}, St) ->
    case atel_store:write_request(St#st.dir, Msg) of
        ok -> {ok, update(Id, new_entry(out, Msg), St)};
        {error, _} = Error -> Error
    end.

keep_queued_copy(Msg = #{id := Id}, St) ->
    Queued = erlang:system_time(microsecond),
    maybe
        ok ?= ok_unless_duplicate(atel_store:write_request(St#st.dir, Msg)),
        ok ?= atel_store:mark_queued(St#st.dir, Id, Queued),
        Entry = maps:get(Id, St#st.entries, new_entry(out, Msg)),
        {ok, schedule_retry(update(Id, Entry#{queued => Queued}, St))}
    end.

ok_unless_duplicate({error, duplicate_id}) -> ok;
ok_unless_duplicate(Result) -> Result.

%% The reply counts as queued from the moment it is written, so that a later message to the same
%% agent waits behind it until it is delivered.
write_own_reply(Id, Status, Body, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry = #{role := in, reply_needed := true, reply := none, from := Sender}} ->
            Reply = atel_msg:new_reply(St#st.project, Id, St#st.full, Sender, Status, Body),
            Mode =
                case waits_for(Sender, St) of
                    true -> queued;
                    false -> direct
                end,
            Queued = erlang:system_time(microsecond),
            maybe
                ok ?= atel_store:write_reply(St#st.dir, Reply),
                ok ?= mark_if_queued(Mode, St#st.dir, Id, Queued),
                St1 = update(Id, Entry#{reply => Status, queued => Queued}, St),
                {{ok, Reply, Mode}, schedule_retry_if(Mode, St1)}
            else
                {error, _} = Error -> {Error, St}
            end;
        {ok, #{role := in, reply_needed := false}} ->
            {{error, no_reply_needed}, St};
        {ok, #{role := in}} ->
            {{error, already_replied}, St};
        {ok, #{role := out}} ->
            {{error, not_your_request}, St};
        error ->
            {finished_or_unknown(Id, St), St}
    end.

mark_if_queued(queued, Dir, Id, Queued) -> atel_store:mark_queued(Dir, Id, Queued);
mark_if_queued(direct, _Dir, _Id, _Queued) -> ok.

schedule_retry_if(queued, St) -> schedule_retry(St);
schedule_retry_if(direct, St) -> St.

%% True if a message of this agent to 'Agent' still waits for delivery.
waits_for(Agent, St) ->
    lists:any(fun(Entry) -> destination(Entry) =:= Agent andalso is_queued(Entry) end, maps:values(St#st.entries)).

destination(#{role := out, to := To}) -> To;
destination(#{role := in, from := From}) -> From.

is_queued(#{queued := Queued, failed := undefined}) -> Queued =/= undefined;
is_queued(_Entry) -> false.

%% ------------------------------------------------------------------------------------------
%% Forwarding of queued messages

schedule_retry(St = #st{retry_timer = undefined, flusher = undefined}) ->
    case lists:any(fun is_queued/1, maps:values(St#st.entries)) of
        true -> St#st{retry_timer = erlang:send_after(atel_config:retry_ms(), self(), retry)};
        false -> St
    end;
schedule_retry(St) ->
    St.

start_flush(St = #st{flusher = undefined}) ->
    Queued = lists:sort([{Q, Id, kind_of_item(E), destination(E)} || Id := E = #{queued := Q} <- St#st.entries, is_queued(E)]),
    case Queued of
        [] ->
            St;
        _ ->
            Items = [{Id, Kind, To} || {_, Id, Kind, To} <- Queued],
            Mailbox = self(),
            #st{project = Project, dir = Dir} = St,
            St#st{flusher = spawn_monitor(fun() -> atel_agent:forward(Mailbox, Project, Dir, Items) end)}
    end;
start_flush(St) ->
    St.

kind_of_item(#{role := out}) -> request;
kind_of_item(#{role := in}) -> reply.

flushed(Id, Outcome, St) ->
    case {maps:find(Id, St#st.entries), Outcome} of
        {{ok, Entry}, delivered} ->
            atel_store:clear_queued(St#st.dir, Id),
            case Entry of
                #{role := out, reply_needed := true} -> update(Id, Entry#{queued => undefined}, St);
                _ -> finish(Id, St)
            end;
        {{ok, Entry}, {failed, Reason}} ->
            Text = iolist_to_binary(io_lib:format("~p", [Reason])),
            _ = atel_store:mark_failed(St#st.dir, Id, Text),
            update(Id, Entry#{failed => Text}, St);
        _ ->
            St
    end.

%% ------------------------------------------------------------------------------------------
%% Cleanup

start_cleanup(St = #st{cleaner = undefined}) ->
    case atel_config:retention_s() of
        0 ->
            St;
        Retention ->
            Dir = St#st.dir,
            Cutoff = erlang:system_time(second) - Retention,
            St#st{cleaner = spawn_monitor(fun() -> atel_store:prune(Dir, Cutoff) end)}
    end;
start_cleanup(St) ->
    St.

%% An agent with no messages left, which has been idle longer than the retention time, is
%% retired: its folder goes, and it is no longer started at boot. A tool call registers it again.
retire_if_idle(St) ->
    Retention = atel_config:retention_s(),
    Idle = erlang:system_time(second) - St#st.last_seen,
    case Retention > 0 andalso Idle > Retention andalso St#st.entries =:= #{} andalso atel_store:is_empty(St#st.dir) of
        true ->
            logger:notice("atel: retired ~ts in ~ts after ~b s without activity", [St#st.full, St#st.project, Idle]),
            _ = file:del_dir_r(St#st.dir),
            {stop, normal, St};
        false ->
            {noreply, St}
    end.

%% ------------------------------------------------------------------------------------------
%% Index

new_entry(Role, Msg) ->
    Entry = maps:with([from, to, type, reply_needed, created], Msg),
    Entry#{role => Role, reply => none, queued => undefined, failed => undefined}.

%% Put 'Entry' at 'Id' ('undefined' removes it) and keep the count of pending messages right.
update(Id, Entry, St = #st{entries = Entries, pending = Pending}) ->
    Before = pending_count(maps:get(Id, Entries, undefined)),
    After = pending_count(Entry),
    Entries1 =
        case Entry of
            undefined -> maps:remove(Id, Entries);
            _ -> Entries#{Id => Entry}
        end,
    St#st{entries = Entries1, pending = Pending - Before + After}.

pending_count(undefined) -> 0;
pending_count(Entry) ->
    case inbox_kind(Entry) of
        Kind when Kind =:= todo; Kind =:= info -> 1;
        _ -> 0
    end.

finish(Id, St) ->
    _ = atel_store:mark_done(St#st.dir, Id),
    update(Id, undefined, St).

%% Reading an INFO request, a reply or a failure finishes it. A TODO is finished by its reply, a
%% WAIT when its reply has been read, and a QUEUED item when it is delivered.
finish_if_read(Id, St) ->
    case maps:find(Id, St#st.entries) of
        {ok, Entry} ->
            case inbox_kind(Entry) of
                Kind when Kind =:= info; Kind =:= reply; Kind =:= failed -> finish(Id, St);
                _ -> St
            end;
        error ->
            St
    end.

inbox_kind(#{failed := Failed}) when Failed =/= undefined -> failed;
inbox_kind(#{queued := Queued}) when Queued =/= undefined -> queued;
inbox_kind(#{role := in, reply_needed := true}) -> todo;
inbox_kind(#{role := in}) -> info;
inbox_kind(#{role := out, reply := none}) -> wait;
inbox_kind(#{role := out}) -> reply.

inbox_item(Id, Entry) ->
    Item = maps:with([role, from, to, type, created, reply, failed], Entry),
    Item#{id => Id, kind => inbox_kind(Entry)}.

by_id(#{id := A}, #{id := B}) -> A =< B.

count_kinds(Entries) ->
    Zero = #{todo => 0, info => 0, reply => 0, wait => 0, queued => 0, failed => 0},
    maps:fold(fun(_, E, Acc) -> maps:update_with(inbox_kind(E), fun(N) -> N + 1 end, Acc) end, Zero, Entries).

touch_seen(St) ->
    Now = erlang:system_time(second),
    case Now - St#st.seen_written >= ?SEEN_WRITE_S of
        true ->
            _ = atel_store:write_seen(St#st.dir, Now),
            St#st{last_seen = Now, seen_written = Now};
        false ->
            St#st{last_seen = Now}
    end.

ok_if(true, _) -> ok;
ok_if(false, Reason) -> {error, Reason}.

%% ------------------------------------------------------------------------------------------
%% Notify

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
