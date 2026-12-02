-module(atel_store).
-moduledoc """
Message files on disk. Each agent has its own folder, and each message is a folder in it:

    <data>/mail/<project>/<agent>/.seen             time of the agent's last activity
    <data>/mail/<project>/<agent>/<id>/request.md   header and body of the request
    <data>/mail/<project>/<agent>/<id>/reply.md     header and body of the reply, when there is one
    <data>/mail/<project>/<agent>/<id>/.queued      not delivered yet; holds the time it was queued
    <data>/mail/<project>/<agent>/<id>/.failed      could not be delivered; holds the reason
    <data>/mail/<project>/<agent>/<id>/.done        the agent has finished with the message

The receiver of a request keeps a copy. The sender keeps one when the request needs a reply or
must wait for delivery. Only the mailbox of the agent writes to its folder. A file is written to
a temporary name and then renamed, so a crash never leaves half a file. There is no fsync: a
message survives a crash of the node, but not a power cut.
""".
%% shortcut: one folder per message costs ~130 us of file system work, which limits one agent to
%% ~4k and one node to ~10k messages a second; move to an append-only log per agent (~9 us) if
%% agents need more.

-include_lib("kernel/include/file.hrl").

-export([agent_dir/3, write_request/2, write_reply/2, remove_reply/2, remove/2]).
-export([mark_done/2, mark_queued/3, clear_queued/2, mark_failed/3]).
-export([read/2, read_request/2, read_reply/2, load/1, prune/2, is_empty/1, read_seen/1, write_seen/2]).
-export([encode_request/1, encode_reply/1, parse/1]).

-doc "Folder of the messages of one agent.".
-spec agent_dir(binary(), binary(), binary()) -> binary().
agent_dir(DataDir, Project, Full) -> filename:join([DataDir, <<"mail">>, Project, Full]).

-doc "Write a new request into the folder of an agent.".
-spec write_request(binary(), atel_msg:request()) -> ok | {error, term()}.
write_request(Dir, Msg = #{id := Id}) ->
    MsgDir = filename:join(Dir, Id),
    case file:make_dir(MsgDir) of
        ok -> write_atomic(filename:join(MsgDir, <<"request.md">>), encode_request(Msg));
        {error, eexist} -> {error, duplicate_id};
        {error, _} = Error -> Error
    end.

-doc "Write the reply to a request that is already in the folder of an agent.".
-spec write_reply(binary(), atel_msg:reply()) -> ok | {error, term()}.
write_reply(Dir, Reply = #{id := Id}) ->
    write_atomic(filename:join([Dir, Id, <<"reply.md">>]), encode_reply(Reply)).

-doc "Delete a reply that could not be delivered, so the request is open again.".
-spec remove_reply(binary(), binary()) -> ok | {error, term()}.
remove_reply(Dir, Id) -> file:delete(filename:join([Dir, Id, <<"reply.md">>])).

-doc "Delete the message 'Id' (a request that could not be delivered).".
-spec remove(binary(), binary()) -> ok | {error, term()}.
remove(Dir, Id) -> file:del_dir_r(filename:join(Dir, Id)).

-doc "Record that the agent has finished with the message 'Id'.".
-spec mark_done(binary(), binary()) -> ok | {error, term()}.
mark_done(Dir, Id) -> file:write_file(filename:join([Dir, Id, <<".done">>]), <<>>).

-doc "Record that the message 'Id', or the agent's reply to it, waits for delivery since 'QueuedUs'.".
-spec mark_queued(binary(), binary(), integer()) -> ok | {error, term()}.
mark_queued(Dir, Id, QueuedUs) ->
    write_atomic(filename:join([Dir, Id, <<".queued">>]), integer_to_binary(QueuedUs)).

-doc "Record that the message 'Id', or the agent's reply to it, was delivered.".
-spec clear_queued(binary(), binary()) -> ok.
clear_queued(Dir, Id) ->
    _ = file:delete(filename:join([Dir, Id, <<".queued">>])),
    ok.

-doc "Record that the message 'Id', or the agent's reply to it, cannot be delivered.".
-spec mark_failed(binary(), binary(), binary()) -> ok | {error, term()}.
mark_failed(Dir, Id, Reason) ->
    clear_queued(Dir, Id),
    write_atomic(filename:join([Dir, Id, <<".failed">>]), Reason).

-doc "The text of the request and of the reply ('none' if there is no reply yet).".
-spec read(binary(), binary()) -> {ok, binary(), binary() | none} | {error, not_found}.
read(Dir, Id) ->
    MsgDir = filename:join(Dir, Id),
    case file:read_file(filename:join(MsgDir, <<"request.md">>)) of
        {ok, Request} ->
            case file:read_file(filename:join(MsgDir, <<"reply.md">>)) of
                {ok, Reply} -> {ok, Request, Reply};
                {error, _} -> {ok, Request, none}
            end;
        {error, _} ->
            {error, not_found}
    end.

-doc "The stored request 'Id', exactly as it was sent, for a new delivery attempt.".
-spec read_request(binary(), binary()) -> {ok, atel_msg:request()} | {error, term()}.
read_request(Dir, Id) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join([Dir, Id, <<"request.md">>])),
        {ok, H, Body} ?= parse(Text),
        Msg = #{
            id => maps:get(<<"id">>, H, undefined),
            project => maps:get(<<"project">>, H, undefined),
            from => maps:get(<<"from">>, H, undefined),
            to => maps:get(<<"to">>, H, undefined),
            type => maps:get(<<"type">>, H, undefined),
            reply_needed => maps:get(<<"reply_needed">>, H, undefined) =:= <<"yes">>,
            created => maps:get(<<"created">>, H, undefined),
            body => Body
        },
        ok ?= atel_msg:check_request(Msg),
        {ok, Msg}
    else
        error -> {error, bad_message};
        {error, _} = Error -> Error
    end.

-doc "The stored reply to 'Id', exactly as it was written, for a new delivery attempt.".
-spec read_reply(binary(), binary()) -> {ok, atel_msg:reply()} | {error, term()}.
read_reply(Dir, Id) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join([Dir, Id, <<"reply.md">>])),
        {ok, H, Body} ?= parse(Text),
        Reply = #{
            id => maps:get(<<"id">>, H, undefined),
            project => maps:get(<<"project">>, H, undefined),
            from => maps:get(<<"from">>, H, undefined),
            to => maps:get(<<"to">>, H, undefined),
            status => maps:get(<<"status">>, H, undefined),
            created => maps:get(<<"created">>, H, undefined),
            body => Body
        },
        ok ?= atel_msg:check_reply(Reply),
        {ok, Reply}
    else
        error -> {error, bad_message};
        {error, _} = Error -> Error
    end.

-doc """
The messages in 'Dir' that the agent has not finished, oldest first. Each is the header of the
request, with the status of the reply ('none' if there is no reply), the time it was queued for
delivery ('undefined' if it is not queued) and the reason it failed ('undefined' if it did not).
""".
%% shortcut: reads the header of every unfinished message at each mailbox start, add an index file
%% if one agent keeps more than ~100k unfinished messages.
-spec load(binary()) -> [map()].
load(Dir) ->
    lists:filtermap(fun(Id) -> load_one(Dir, Id) end, message_ids(Dir)).

-doc """
Delete each finished message whose '.done' is older than 'CutoffS' (Unix seconds). Returns the
number deleted. Unfinished messages are never deleted.
""".
-spec prune(binary(), integer()) -> non_neg_integer().
prune(Dir, CutoffS) ->
    Old = [
        Id
     || Id <- message_ids(Dir),
        case file:read_file_info(filename:join([Dir, Id, <<".done">>]), [{time, posix}]) of
            {ok, #file_info{mtime = Done}} -> Done < CutoffS;
            {error, _} -> false
        end
    ],
    lists:foreach(fun(Id) -> remove(Dir, Id) end, Old),
    length(Old).

-doc "True if the folder of an agent holds no messages.".
-spec is_empty(binary()) -> boolean().
is_empty(Dir) -> message_ids(Dir) =:= [].

-doc "Time of the agent's last activity (Unix seconds), if it was recorded.".
-spec read_seen(binary()) -> integer() | undefined.
read_seen(Dir) ->
    case file:read_file(filename:join(Dir, <<".seen">>)) of
        {ok, Text} ->
            try
                binary_to_integer(string:trim(Text))
            catch
                error:badarg -> undefined
            end;
        {error, _} ->
            undefined
    end.

-doc "Record the time of the agent's last activity (Unix seconds).".
-spec write_seen(binary(), integer()) -> ok | {error, term()}.
write_seen(Dir, Seconds) -> write_atomic(filename:join(Dir, <<".seen">>), integer_to_binary(Seconds)).

-doc "The text of a request file: a header between '---' lines, a blank line, then the body as it was sent.".
-spec encode_request(atel_msg:request()) -> iodata().
encode_request(#{
    id := Id,
    project := Project,
    from := From,
    to := To,
    type := Type,
    reply_needed := ReplyNeeded,
    created := Created,
    body := Body
}) ->
    [
        <<"---\n">>,
        field(<<"id">>, Id),
        field(<<"project">>, Project),
        field(<<"from">>, From),
        field(<<"to">>, To),
        field(<<"type">>, Type),
        field(<<"reply_needed">>, yes_no(ReplyNeeded)),
        field(<<"created">>, Created),
        <<"---\n\n">>,
        Body
    ].

-doc "The text of a reply file.".
-spec encode_reply(atel_msg:reply()) -> iodata().
encode_reply(#{id := Id, project := Project, from := From, to := To, status := Status, created := Created, body := Body}) ->
    [
        <<"---\n">>,
        field(<<"id">>, Id),
        field(<<"project">>, Project),
        field(<<"from">>, From),
        field(<<"to">>, To),
        field(<<"status">>, Status),
        field(<<"created">>, Created),
        <<"---\n\n">>,
        Body
    ].

-doc "The header fields and the body of a request or reply file.".
-spec parse(binary()) -> {ok, #{binary() => binary()}, binary()} | error.
parse(<<"---\n", Rest/binary>>) ->
    case binary:split(Rest, <<"\n---\n\n">>) of
        [Head, Body] ->
            try
                {ok, maps:from_list([key_value(Line) || Line <- binary:split(Head, <<"\n">>, [global])]), Body}
            catch
                error:{badmatch, _} -> error
            end;
        [_] ->
            error
    end;
parse(_) ->
    error.

message_ids(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> lists:sort([list_to_binary(N) || N <- Names, atel_addr:valid_id(list_to_binary(N))]);
        {error, _} -> []
    end.

load_one(Dir, Id) ->
    MsgDir = filename:join(Dir, Id),
    case filelib:is_regular(filename:join(MsgDir, <<".done">>)) of
        true -> false;
        false -> header_entry(Id, MsgDir)
    end.

header_entry(Id, MsgDir) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join(MsgDir, <<"request.md">>)),
        {ok, #{<<"from">> := From, <<"to">> := To, <<"type">> := Type, <<"created">> := Created}, _} ?=
            parse(Text),
        {true, #{
            id => Id,
            from => From,
            to => To,
            type => Type,
            reply_needed => Type =/= <<"info">>,
            created => Created,
            reply => reply_status(MsgDir),
            queued => queued_time(MsgDir),
            failed => failed_reason(MsgDir)
        }}
    else
        _ ->
            logger:warning("atel: skipped unreadable message ~ts", [MsgDir]),
            false
    end.

reply_status(MsgDir) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join(MsgDir, <<"reply.md">>)),
        {ok, #{<<"status">> := Status}, _} ?= parse(Text),
        Status
    else
        _ -> none
    end.

queued_time(MsgDir) ->
    case file:read_file(filename:join(MsgDir, <<".queued">>)) of
        {ok, Text} ->
            try
                binary_to_integer(Text)
            catch
                error:badarg -> 0
            end;
        {error, _} ->
            undefined
    end.

failed_reason(MsgDir) ->
    case file:read_file(filename:join(MsgDir, <<".failed">>)) of
        {ok, Reason} -> Reason;
        {error, _} -> undefined
    end.

key_value(Line) ->
    [Key, Value] = binary:split(Line, <<": ">>),
    {Key, Value}.

field(Key, Value) -> [Key, <<": ">>, Value, <<"\n">>].

yes_no(true) -> <<"yes">>;
yes_no(false) -> <<"no">>.

write_atomic(Path, Data) ->
    Tmp = <<Path/binary, ".tmp">>,
    maybe
        ok ?= file:write_file(Tmp, Data, [raw]),
        file:rename(Tmp, Path)
    end.
