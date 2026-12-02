-module(atel_agent).
-moduledoc """
The operations that an agent can do: register, send, reply, inbox, show and who. The MCP tools
call these. Each returns {ok, Result} or {error, Reason}, and never crashes the caller when a
peer node is gone.

A request goes straight from the sender's MCP connection process to the receiver's mailbox, on
whatever node that mailbox is. There is no central router process.
""".

-include("atel.hrl").

-export([register/2, send/5, reply/5, inbox/2, show/3, who/1]).

-define(WHO_TIMEOUT_MS, 2000).

-doc "Register the agent 'Name' of this node in 'Project'. Returns its full name.".
-spec register(binary(), binary()) -> {ok, binary()} | {error, term()}.
register(Project, Name) ->
    maybe
        ok ?= check(atel_addr:valid_name(Project), bad_project),
        ok ?= check(atel_addr:valid_name(Name), bad_name),
        Full = atel_addr:full_name(Name, atel_config:owner()),
        {ok, _Pid} ?= atel_mailbox:open(Project, Full),
        {ok, Full}
    end.

-doc """
Send a request from the local agent 'From' (a full name) to 'To' (a full or short name). Returns
the request once the receiver's mailbox has written it to disk.
""".
-spec send(binary(), binary(), term(), term(), term()) -> {ok, atel_msg:request()} | {error, term()}.
send(Project, From, To, Type, Body) ->
    maybe
        ok ?= check(atel_msg:valid_type(Type), bad_type),
        ok ?= check_body(Body),
        {ok, ToFull} ?= resolve(To),
        ok ?= check(ToFull =/= From, self_send),
        {ok, SenderPid} ?= atel_mailbox:open(Project, From),
        {ok, ReceiverPid} ?= live(Project, ToFull),
        Msg = atel_msg:new_request(Project, From, ToFull, Type, Body),
        ok ?= keep_sender_copy(SenderPid, Msg),
        case call(fun() -> atel_mailbox:deliver(ReceiverPid, Msg) end) of
            ok ->
                {ok, Msg};
            {error, Reason} = Error ->
                drop_sender_copy(SenderPid, Msg, Reason),
                Error
        end
    end.

-doc "Reply from the local agent 'From' to the request 'Id'. Returns the reply once it is delivered.".
-spec reply(binary(), binary(), term(), term(), term()) -> {ok, atel_msg:reply()} | {error, term()}.
reply(Project, From, Id, Status, Body) ->
    maybe
        ok ?= check(atel_addr:valid_id(Id), bad_id),
        ok ?= check(atel_msg:valid_status(Status), bad_status),
        ok ?= check_body(Body),
        {ok, Pid} ?= atel_mailbox:open(Project, From),
        {ok, Sender} ?= atel_mailbox:begin_reply(Pid, Id),
        {ok, SenderPid} ?= live(Project, Sender),
        Reply = atel_msg:new_reply(Project, Id, From, Sender, Status, Body),
        ok ?= delivered(call(fun() -> atel_mailbox:deliver_reply(SenderPid, Reply) end)),
        ok ?= atel_mailbox:finish_reply(Pid, Reply),
        {ok, Reply}
    end.

%% Only this agent can reply to the request, so 'already_replied' from the sender means that an
%% earlier attempt arrived and only its acknowledgement was lost. Finish the request now.
delivered({error, already_replied}) -> ok;
delivered(Result) -> Result.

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
The registered agents of 'Project' on every connected node, or of all projects for 'all'.
An agent whose node does not answer in time is shown as unreachable.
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
    {ok, lists:sort(fun by_agent/2, Answered ++ Unreachable)}.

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

%% A live agent is a mailbox in the cluster. Prefer a local one when a name is in two places,
%% which can happen for a short time after two separated nodes join again.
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

keep_sender_copy(SenderPid, Msg = #{reply_needed := true}) -> atel_mailbox:prepare_send(SenderPid, Msg);
keep_sender_copy(_SenderPid, _Msg) -> ok.

%% When the outcome is unknown, the request may have arrived, so keep the WAIT: its reply must
%% find a place.
drop_sender_copy(_SenderPid, _Msg, Reason) when Reason =:= link_lost; Reason =:= timeout; Reason =:= failed -> ok;
drop_sender_copy(SenderPid, #{id := Id, reply_needed := true}, _Reason) -> atel_mailbox:abort_send(SenderPid, Id);
drop_sender_copy(_SenderPid, _Msg, _Reason) -> ok.

%% A call to a mailbox that went away exits. Turn that into an error. 'noproc' means that the
%% mailbox did not exist, so the message did not arrive. A lost connection during the call means
%% that the message may or may not have arrived.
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

check_body(Body) when is_binary(Body) ->
    check(byte_size(Body) =< atel_config:max_body_bytes(), too_large);
check_body(_) ->
    {error, bad_body}.

check(true, _Reason) -> ok;
check(false, Reason) -> {error, Reason}.
