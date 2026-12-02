-module(atel_addr).
-moduledoc """
Names, addresses and message ids. Each name and id that comes from a client or a peer node is
checked here before it is used in a file path or a process group.

An agent has a full name '<name>@<owner>', for example 'claude@jamie'. A short name without '@'
means the agent of that name on the local node, as in herd.
""".

-export([valid_name/1, valid_full/1, valid_id/1, full_name/2, resolve/2, group/2, new_id/0, now_rfc3339/0]).

-doc "True if 'Name' is a valid project, agent or owner name: 1 to 64 of [A-Za-z0-9._-], first alphanumeric.".
-spec valid_name(term()) -> boolean().
valid_name(<<C, Rest/binary>>) when byte_size(Rest) < 64 ->
    is_alnum(C) andalso valid_tail(Rest);
valid_name(_) ->
    false.

-doc "True if 'Full' is a valid full agent name '<name>@<owner>'.".
-spec valid_full(term()) -> boolean().
valid_full(Full) when is_binary(Full) ->
    case binary:split(Full, <<"@">>) of
        [Name, Owner] -> valid_name(Name) andalso valid_name(Owner);
        _ -> false
    end;
valid_full(_) ->
    false.

-doc "True if 'Id' has the form that 'new_id/0' makes.".
-spec valid_id(term()) -> boolean().
valid_id(<<Date:8/binary, $-, Time:6/binary, $-, Rand:12/binary>>) ->
    all_bytes(fun is_digit/1, Date) andalso all_bytes(fun is_digit/1, Time) andalso
        all_bytes(fun is_hex/1, Rand);
valid_id(_) ->
    false.

-doc "Full name of the agent 'Name' that belongs to 'Owner'.".
-spec full_name(binary(), binary()) -> binary().
full_name(Name, Owner) -> <<Name/binary, $@, Owner/binary>>.

-doc "Full name for an address that a client gave. A short name belongs to 'LocalOwner'.".
-spec resolve(term(), binary()) -> {ok, binary()} | error.
resolve(Address, LocalOwner) when is_binary(Address) ->
    case binary:split(Address, <<"@">>) of
        [Name] ->
            case valid_name(Name) of
                true -> {ok, full_name(Name, LocalOwner)};
                false -> error
            end;
        [_, _] ->
            case valid_full(Address) of
                true -> {ok, Address};
                false -> error
            end
    end;
resolve(_, _) ->
    error.

-doc "The pg group of an agent.".
-spec group(binary(), binary()) -> {agent, binary(), binary()}.
group(Project, Full) -> {agent, Project, Full}.

-doc """
A new message id: UTC date and time, then 48 random bits, for example 20261202-145301-3fa9c0d21b7e.
The random part keeps ids unique across nodes at tens of thousands of messages a second.
""".
-spec new_id() -> binary().
new_id() ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    Rand = binary:encode_hex(rand:bytes(6), lowercase),
    Stamp = io_lib:format("~4..0w~2..0w~2..0w-~2..0w~2..0w~2..0w-", [Y, Mo, D, H, Mi, S]),
    iolist_to_binary([Stamp, Rand]).

-doc "The time now in RFC 3339 form, UTC.".
-spec now_rfc3339() -> binary().
now_rfc3339() ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).

valid_tail(<<C, Rest/binary>>) ->
    (is_alnum(C) orelse C =:= $. orelse C =:= $_ orelse C =:= $-) andalso valid_tail(Rest);
valid_tail(<<>>) ->
    true.

all_bytes(Pred, Bin) -> lists:all(Pred, binary_to_list(Bin)).

is_alnum(C) -> is_digit(C) orelse (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z).

is_digit(C) -> C >= $0 andalso C =< $9.

is_hex(C) -> is_digit(C) orelse (C >= $a andalso C =< $f).
