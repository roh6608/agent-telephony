-module(atel_store).
-moduledoc """
Message files on disk. Each agent has its own folder, and each message is a folder in it:

    <data>/mail/<project>/<agent>/<id>/request.md   header and body of the request
    <data>/mail/<project>/<agent>/<id>/reply.md     header and body of the reply, when there is one
    <data>/mail/<project>/<agent>/<id>/.done        the agent has finished with the message

The receiver of a request keeps a copy, and so does the sender when the request needs a reply.
Only the mailbox of the agent writes to its folder. Files are written to a temporary name and
then renamed, so a crash never leaves half a file. There is no fsync: a message survives a crash
of the node, but not a power cut.
""".
%% shortcut: one folder per message costs ~130 us of file system work, which limits one agent to
%% ~4k and one node to ~10k messages a second; move to an append-only log per agent (~9 us) if
%% agents need more.

-export([agent_dir/3, write_request/2, write_reply/2, mark_done/2, remove/2, read/2, load/1]).
-export([encode_request/1, encode_reply/1, parse_header/1]).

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

-doc "Record that the agent has finished with the message 'Id'.".
-spec mark_done(binary(), binary()) -> ok | {error, term()}.
mark_done(Dir, Id) -> file:write_file(filename:join([Dir, Id, <<".done">>]), <<>>).

-doc "Delete the message 'Id' (a request that could not be delivered).".
-spec remove(binary(), binary()) -> ok | {error, term()}.
remove(Dir, Id) -> file:del_dir_r(filename:join(Dir, Id)).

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

-doc """
The messages in 'Dir' that the agent has not finished, oldest first. Each is the header of the
request with 'reply' set to the status of the reply, or 'none'.
""".
%% shortcut: reads the header of every unfinished message at each mailbox start and never prunes
%% finished ones, add an index file and an 'atel prune' when one agent folder passes ~100k messages.
-spec load(binary()) -> [map()].
load(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> lists:filtermap(fun(Name) -> load_one(Dir, list_to_binary(Name)) end, lists:sort(Names));
        {error, _} -> []
    end.

-doc "The text of a request file: a header between '---' lines, a blank line, then the body.".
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
        with_newline(Body)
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
        with_newline(Body)
    ].

-doc "The header fields of a request or reply file.".
-spec parse_header(binary()) -> {ok, #{binary() => binary()}} | error.
parse_header(<<"---\n", Rest/binary>>) ->
    case binary:split(Rest, <<"\n---\n">>) of
        [Head, _Body] ->
            try
                {ok, maps:from_list([key_value(Line) || Line <- binary:split(Head, <<"\n">>, [global])])}
            catch
                error:{badmatch, _} -> error
            end;
        [_] ->
            error
    end;
parse_header(_) ->
    error.

load_one(Dir, Id) ->
    MsgDir = filename:join(Dir, Id),
    Done = filelib:is_regular(filename:join(MsgDir, <<".done">>)),
    case atel_addr:valid_id(Id) andalso not Done of
        true -> header_entry(Id, MsgDir);
        false -> false
    end.

header_entry(Id, MsgDir) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join(MsgDir, <<"request.md">>)),
        {ok, #{<<"from">> := From, <<"to">> := To, <<"type">> := Type, <<"created">> := Created}} ?=
            parse_header(Text),
        {true, #{
            id => Id,
            from => From,
            to => To,
            type => Type,
            reply_needed => Type =/= <<"info">>,
            created => Created,
            reply => reply_status(MsgDir)
        }}
    else
        _ ->
            logger:warning("atel: skipped unreadable message ~ts", [MsgDir]),
            false
    end.

reply_status(MsgDir) ->
    maybe
        {ok, Text} ?= file:read_file(filename:join(MsgDir, <<"reply.md">>)),
        {ok, #{<<"status">> := Status}} ?= parse_header(Text),
        Status
    else
        _ -> none
    end.

key_value(Line) ->
    [Key, Value] = binary:split(Line, <<": ">>),
    {Key, Value}.

field(Key, Value) -> [Key, <<": ">>, Value, <<"\n">>].

yes_no(true) -> <<"yes">>;
yes_no(false) -> <<"no">>.

with_newline(<<>>) ->
    <<"\n">>;
with_newline(Body) ->
    case binary:last(Body) of
        $\n -> Body;
        _ -> [Body, <<"\n">>]
    end.

write_atomic(Path, Data) ->
    Tmp = <<Path/binary, ".tmp">>,
    maybe
        ok ?= file:write_file(Tmp, Data, [raw]),
        file:rename(Tmp, Path)
    end.
