-module(atel_msg).
-moduledoc """
Requests and replies. A request goes from one agent to another; a reply answers a request that
needs one. Both are maps with binary values. 'check_request/1' and 'check_reply/1' validate the
maps that arrive from a peer node, because a peer can run a different build.
""".

-export([new_request/5, new_reply/6, check_request/1, check_reply/1, valid_type/1, valid_status/1]).

-export_type([request/0, reply/0]).

-type request() :: #{
    id := binary(),
    project := binary(),
    from := binary(),
    to := binary(),
    type := binary(),
    reply_needed := boolean(),
    created := binary(),
    body := binary()
}.
-type reply() :: #{
    id := binary(),
    project := binary(),
    from := binary(),
    to := binary(),
    status := binary(),
    created := binary(),
    body := binary()
}.

-define(TYPES, [<<"task">>, <<"question">>, <<"review">>, <<"info">>]).
-define(STATUSES, [<<"ok">>, <<"partial">>, <<"error">>]).

-doc "A new request. Only an 'info' request needs no reply.".
-spec new_request(binary(), binary(), binary(), binary(), binary()) -> request().
new_request(Project, From, To, Type, Body) ->
    #{
        id => atel_addr:new_id(),
        project => Project,
        from => From,
        to => To,
        type => Type,
        reply_needed => Type =/= <<"info">>,
        created => atel_addr:now_rfc3339(),
        body => Body
    }.

-doc "A new reply to the request 'Id'. 'From' is the agent that replies.".
-spec new_reply(binary(), binary(), binary(), binary(), binary(), binary()) -> reply().
new_reply(Project, Id, From, To, Status, Body) ->
    #{
        id => Id,
        project => Project,
        from => From,
        to => To,
        status => Status,
        created => atel_addr:now_rfc3339(),
        body => Body
    }.

-doc "ok if 'Msg' is a well-formed request.".
-spec check_request(term()) -> ok | {error, bad_message}.
check_request(
    #{
        id := Id,
        project := Project,
        from := From,
        to := To,
        type := Type,
        reply_needed := ReplyNeeded,
        created := Created,
        body := Body
    }
) ->
    ok_if(
        atel_addr:valid_id(Id) andalso atel_addr:valid_name(Project) andalso
            atel_addr:valid_full(From) andalso atel_addr:valid_full(To) andalso
            valid_type(Type) andalso ReplyNeeded =:= (Type =/= <<"info">>) andalso
            valid_created(Created) andalso valid_body(Body)
    );
check_request(_) ->
    {error, bad_message}.

-doc "ok if 'Reply' is a well-formed reply.".
-spec check_reply(term()) -> ok | {error, bad_message}.
check_reply(
    #{id := Id, project := Project, from := From, to := To, status := Status, created := Created, body := Body}
) ->
    ok_if(
        atel_addr:valid_id(Id) andalso atel_addr:valid_name(Project) andalso
            atel_addr:valid_full(From) andalso atel_addr:valid_full(To) andalso
            valid_status(Status) andalso valid_created(Created) andalso valid_body(Body)
    );
check_reply(_) ->
    {error, bad_message}.

-doc "True if 'Type' is a request type: task, question, review or info.".
-spec valid_type(term()) -> boolean().
valid_type(Type) -> lists:member(Type, ?TYPES).

-doc "True if 'Status' is a reply status: ok, partial or error.".
-spec valid_status(term()) -> boolean().
valid_status(Status) -> lists:member(Status, ?STATUSES).

ok_if(true) -> ok;
ok_if(false) -> {error, bad_message}.

%% The header of a stored message is one line for each field, so no field may hold a newline.
valid_created(Created) ->
    is_binary(Created) andalso byte_size(Created) =< 40 andalso binary:match(Created, <<"\n">>) =:= nomatch.

valid_body(Body) ->
    is_binary(Body) andalso byte_size(Body) =< atel_config:max_body_bytes().
