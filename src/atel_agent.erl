-module(atel_agent).
-moduledoc """
The operations that an agent can do: register, send, reply, inbox, show and who. The MCP tools
call these. Each returns {ok, ...} or {error, Reason}, and never crashes the caller when a peer
node is gone.

A message goes straight from the sender's MCP connection process to the receiver's mailbox, on
whatever node that mailbox is. There is no central router process. When the receiver is offline
and known, the message is queued in the sender's mailbox, and 'forward/4' delivers it later.
""".

-include("atel.hrl").

-export([register/2, send/5, reply/5, inbox/2, show/3, who/1]).
-export([forward/4, live/2, call/1]).

-define(WHO_TIMEOUT_MS, 2000).

-type outcome() :: delivered | queued.

-doc "Register the agent 'Name' of this node in 'Project'. Returns its full name.".
-spec register(binary(), binary()) -> {ok, binary()} | {error, term()}.
register(Project, Name) ->
    maybe
        ok ?= check(atel_addr:valid_name(Project), bad_project),
        ok ?= check(atel_addr:valid_name(Name), bad_name),
        Full = atel_addr:full_name(Name, atel_config:owner()),
        {ok, Pid} ?= atel_mailbox:open(Project, Full),
        ok = atel_mailbox:touch(Pid),
        {ok, Full}
    end.

-doc """
Send a request from the local agent 'From' (a full name) to 'To' (a full or short name).
'delivered' means that the receiver's mailbox has written it to disk. 'queued' means that the
receiver is offline, or an earlier message to it still waits, so the sender's node delivers it
later. An address that the cluster has never seen is an error.
""".
-spec send(binary(), binary(), term(), term(), term()) ->
    {ok, atel_msg:request(), outcome()} | {error, term()}.
send(Project, From, To, Type, Body) ->
    maybe
        ok ?= check(atel_msg:valid_type(Type), bad_type),
        ok ?= check_body(Body),
        {ok, ToFull} ?= resolve(To),
        ok ?= check(ToFull =/= From, self_send),
        {ok, SenderPid} ?= atel_mailbox:open(Project, From),
        Msg = atel_msg:new_request(Project, From, ToFull, Type, Body),
        case live(Project, ToFull) of
            {ok, ReceiverPid} -> send_now(SenderPid, ReceiverPid, Msg);
            {error, not_live} -> send_later(SenderPid, Msg)
        end
    end.

-doc """
Reply from the local agent 'From' to the request 'Id'. 'delivered' means that the sender's
mailbox has it; 'queued' means that the sender is offline and gets it later.
""".
-spec reply(binary(), binary(), term(), term(), term()) -> {ok, atel_msg:reply(), outcome()} | {error, term()}.
reply(Project, From, Id, Status, Body) ->
    maybe
        ok ?= check(atel_addr:valid_id(Id), bad_id),
        ok ?= check(atel_msg:valid_status(Status), bad_status),
        ok ?= check_body(Body),
        {ok, Pid} ?= atel_mailbox:open(Project, From),
        {ok, Reply, Mode} ?= atel_mailbox:prepare_reply(Pid, Id, Status, Body),
        case Mode of
            queued -> {ok, Reply, queued};
            direct -> reply_now(Pid, Project, Reply)
        end
    end.

-doc "The unfinished messages of the local agent 'Agent'.".
-spec inbox(binary(), binary()) -> {ok, [map()]} | {error, term()}.
inbox(Project, Agent) ->
    maybe
        {ok, Pid} ?= atel_mailbox:open(Project, Agent),
        {ok, atel_mailbox:inbox(Pid)}
    end.

-doc "The text of the message 'Id' of the local agent 'Agent', and of its reply.".
-spec show(binary(), binary(), term()) -> {ok, binary(), binary() | none} | {error, term()}.
show(Project, Agent, Id) ->
    maybe
        ok ?= check(atel_addr:valid_id(Id), bad_id),
        {ok, Pid} ?= atel_mailbox:open(Project, Agent),
        atel_mailbox:show(Pid, Id)
    end.

-doc """
The agents of 'Project', or of all projects for 'all': the live ones on every connected node,
then the ones that are known but offline. A live agent whose node does not answer in time is
shown as unreachable.
""".
-spec who(binary() | all) -> {ok, [map()]}.
who(Which) ->
    Groups = [{P, Full} || {agent, P, Full} <- pg:which_groups(?SCOPE), Which =:= all orelse P =:= Which],
    Requests = lists:foldl(
        fun({P, Full}, Acc) ->
            case pg:get_members(?SCOPE, atel_addr:group(P, Full)) of
                [Pid | _] -> gen_server:send_request(Pid, info, {P, Full}, Acc);
                [] -> Acc
            end
        end,
        gen_server:reqids_new(),
        Groups
    ),
    Deadline = erlang:monotonic_time(millisecond) + ?WHO_TIMEOUT_MS,
    {Answered, Left} = collect(Requests, Deadline, []),
    Unreachable = [
        #{agent => Full, project => P, node => <<"?">>, unreachable => true}
     || {_, {P, Full}} <- gen_server:reqids_to_list(Left)
    ],
    Live = lists:sort(fun by_agent/2, Answered ++ Unreachable),
    {ok, Live ++ lists:sort(fun by_agent/2, atel_directory:offline(Which))}.

-doc """
Deliver the queued messages 'Items' of the mailbox 'Mailbox', in order, and send it the outcome
of each as {flushed, self(), Id, delivered | retry | {failed, Reason}}. When one message to an
agent must wait, the later ones to the same agent wait too, so they keep their order.
""".
-spec forward(pid(), binary(), binary(), [{binary(), request | reply, binary()}]) -> ok.
forward(Mailbox, Project, Dir, Items) ->
    lists:foldl(
        fun({Id, Kind, To}, Blocked) ->
            case lists:member(To, Blocked) of
                true ->
                    Blocked;
                false ->
                    Outcome = forward_one(Project, Dir, Id, Kind, To),
                    Mailbox ! {flushed, self(), Id, Outcome},
                    case Outcome of
                        retry -> [To | Blocked];
                        _ -> Blocked
                    end
            end
        end,
        [],
        Items
    ),
    ok.

-doc """
The mailbox of a live agent. Prefers a local one when a name is in two places, which can happen
for a short time after two separated nodes join again.
""".
-spec live(binary(), binary()) -> {ok, pid()} | {error, not_live}.
live(Project, Full) ->
    case pg:get_members(?SCOPE, atel_addr:group(Project, Full)) of
        [] ->
            {error, not_live};
        Pids ->
            case [P || P <- Pids, node(P) =:= node()] of
                [Local | _] -> {ok, Local};
                [] -> {ok, hd(Pids)}
            end
    end.

-doc """
Call a mailbox, which can be on a node that goes away during the call. 'noproc' means that the
mailbox did not exist, so the message did not arrive. A lost connection, a timeout or a crash
during the call means that the message may or may not have arrived.
""".
-spec call(fun(() -> Result)) -> Result | {error, not_live | link_lost | timeout | failed}.
call(Fun) ->
    try
        Fun()
    catch
        exit:{noproc, _} ->
            {error, not_live};
        exit:{Reason, _} when Reason =:= noconnection; element(1, Reason) =:= nodedown ->
            {error, link_lost};
        exit:{timeout, _} ->
            {error, timeout};
        exit:{Reason, _} ->
            logger:warning("atel: a mailbox call failed: ~p", [Reason]),
            {error, failed}
    end.

%% ------------------------------------------------------------------------------------------

send_now(SenderPid, ReceiverPid, Msg = #{id := Id}) ->
    case atel_mailbox:prepare_send(SenderPid, Msg) of
        {ok, queued} ->
            {ok, Msg, queued};
        {ok, direct} ->
            case call(fun() -> atel_mailbox:deliver(ReceiverPid, Msg) end) of
                ok ->
                    {ok, Msg, delivered};
                {error, duplicate_id} ->
                    {ok, Msg, delivered};
                {error, Reason} when Reason =:= not_live; Reason =:= link_lost; Reason =:= timeout; Reason =:= failed ->
                    queue(SenderPid, Msg);
                {error, _} = Error ->
                    atel_mailbox:abort_send(SenderPid, Id),
                    Error
            end;
        {error, _} = Error ->
            Error
    end.

send_later(SenderPid, Msg = #{project := Project, to := To}) ->
    case atel_directory:known(Project, To) of
        true -> queue(SenderPid, Msg);
        false -> {error, unknown_agent}
    end.

queue(SenderPid, Msg) ->
    case atel_mailbox:queue_send(SenderPid, Msg) of
        ok -> {ok, Msg, queued};
        {error, _} = Error -> Error
    end.

reply_now(Pid, Project, Reply = #{id := Id, to := Sender}) ->
    Result =
        case live(Project, Sender) of
            {ok, SenderPid} -> call(fun() -> atel_mailbox:deliver_reply(SenderPid, Reply) end);
            {error, not_live} = NotLive -> NotLive
        end,
    case reply_outcome(Result) of
        delivered ->
            ok = atel_mailbox:reply_delivered(Pid, Id),
            {ok, Reply, delivered};
        retry ->
            ok = atel_mailbox:queue_reply(Pid, Id),
            {ok, Reply, queued};
        {failed, Reason} ->
            ok = atel_mailbox:undo_reply(Pid, Id),
            {error, Reason}
    end.

forward_one(Project, Dir, Id, Kind, To) ->
    case live(Project, To) of
        {error, not_live} ->
            retry;
        {ok, Pid} ->
            case {Kind, read(Kind, Dir, Id)} of
                {request, {ok, Msg}} -> request_outcome(call(fun() -> atel_mailbox:deliver(Pid, Msg) end));
                {reply, {ok, Reply}} -> reply_outcome(call(fun() -> atel_mailbox:deliver_reply(Pid, Reply) end));
                {_, {error, Reason}} -> {failed, Reason}
            end
    end.

read(request, Dir, Id) -> atel_store:read_request(Dir, Id);
read(reply, Dir, Id) -> atel_store:read_reply(Dir, Id).

%% A repeat of a message that arrived earlier, whose acknowledgement was lost, counts as delivered.
request_outcome(ok) -> delivered;
request_outcome({error, duplicate_id}) -> delivered;
request_outcome({error, Reason}) -> retry_or_fail(Reason).

reply_outcome(ok) -> delivered;
reply_outcome({error, already_replied}) -> delivered;
reply_outcome({error, Reason}) -> retry_or_fail(Reason).

retry_or_fail(Reason) ->
    case lists:member(Reason, [not_live, link_lost, timeout, failed, mailbox_full, protocol_version]) of
        true -> retry;
        false -> {failed, Reason}
    end.

collect(Requests, Deadline, Acc) ->
    case gen_server:receive_response(Requests, {abs, Deadline}, true) of
        {{reply, Info}, _Label, Rest} when is_map(Info) -> collect(Rest, Deadline, [Info | Acc]);
        {_Failed, _Label, Rest} -> collect(Rest, Deadline, Acc);
        no_request -> {Acc, Requests};
        timeout -> {Acc, Requests}
    end.

by_agent(#{project := P1, agent := A1}, #{project := P2, agent := A2}) -> {P1, A1} =< {P2, A2}.

resolve(To) ->
    case atel_addr:resolve(To, atel_config:owner()) of
        {ok, Full} -> {ok, Full};
        error -> {error, bad_name}
    end.

check_body(Body) when is_binary(Body) ->
    check(byte_size(Body) =< atel_config:max_body_bytes(), too_large);
check_body(_) ->
    {error, bad_body}.

check(true, _Reason) -> ok;
check(false, Reason) -> {error, Reason}.
