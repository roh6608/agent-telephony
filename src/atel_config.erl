-module(atel_config).
-moduledoc """
Settings of the node. Each setting comes from the application environment if it is set there
(tests use this), else from an ATEL_* environment variable (the launcher uses this), else a default.
""".

-export([data_dir/0, http_port/0, owner/0, peers/0, notify/0, max_pending/0, max_body_bytes/0, reconnect_ms/0]).
-export([retention_s/0, cleanup_ms/0, retry_ms/0]).

-doc "Folder that holds the mail of the local agents and the list of peers.".
-spec data_dir() -> binary().
data_dir() ->
    unicode:characters_to_binary(setting(data_dir, "ATEL_DATA_DIR", fun default_data_dir/0)).

-doc "TCP port of the MCP endpoint on 127.0.0.1. 0 picks a free port (tests use this).".
-spec http_port() -> inet:port_number().
http_port() ->
    case setting(http_port, "ATEL_HTTP_PORT", fun() -> 7270 end) of
        Port when is_integer(Port) -> Port;
        Text -> list_to_integer(Text)
    end.

-doc "Owner label of this node. A short agent name 'claude' becomes 'claude@<owner>'.".
-spec owner() -> binary().
owner() ->
    unicode:characters_to_binary(setting(owner, "ATEL_OWNER", fun() -> user_name() end)).

-doc "Nodes to stay connected to, from a space or comma separated list.".
-spec peers() -> [node()].
peers() ->
    Text = setting(peers, "ATEL_PEERS", fun() -> "" end),
    [list_to_atom(P) || P <- string:lexemes(unicode:characters_to_list(Text), " ,")].

-doc """
Command that wakes an agent when a message comes, for example "herdr agent prompt {agent}".
'{agent}' becomes the short agent name and the message line is added as the last argument.
Empty means no command.
""".
-spec notify() -> string().
notify() -> unicode:characters_to_list(setting(notify, "ATEL_NOTIFY", fun() -> "" end)).

-doc "Most TODO and unread INFO messages an agent can hold before new ones are rejected.".
-spec max_pending() -> pos_integer().
max_pending() -> application:get_env(telephony, max_pending, 10000).

-doc "Largest message body in bytes.".
-spec max_body_bytes() -> pos_integer().
max_body_bytes() -> application:get_env(telephony, max_body_bytes, 1048576).

-doc """
How long a finished message, and a known agent that is no longer live, are kept, in seconds.
From 'retention_s' in the application environment, else ATEL_RETENTION_DAYS, else 30 days.
0 keeps everything.
""".
-spec retention_s() -> non_neg_integer().
retention_s() ->
    case application:get_env(telephony, retention_s) of
        {ok, Seconds} ->
            Seconds;
        undefined ->
            case os:getenv("ATEL_RETENTION_DAYS") of
                Days when is_list(Days), Days =/= "" -> list_to_integer(Days) * 86400;
                _ -> 30 * 86400
            end
    end.

-doc "Time between two cleanups of old messages and stale directory entries.".
-spec cleanup_ms() -> pos_integer().
cleanup_ms() -> application:get_env(telephony, cleanup_ms, 3600000).

-doc "Time between attempts to deliver queued messages.".
-spec retry_ms() -> pos_integer().
retry_ms() -> application:get_env(telephony, retry_ms, 5000).

-doc "Time between attempts to reconnect to the configured peers.".
-spec reconnect_ms() -> pos_integer().
reconnect_ms() -> application:get_env(telephony, reconnect_ms, 5000).

setting(Key, EnvVar, Default) ->
    case application:get_env(telephony, Key) of
        {ok, Value} ->
            Value;
        undefined ->
            case os:getenv(EnvVar) of
                Value when is_list(Value), Value =/= "" -> Value;
                _ -> Default()
            end
    end.

default_data_dir() ->
    Base =
        case os:getenv("XDG_DATA_HOME") of
            Dir when is_list(Dir), Dir =/= "" -> Dir;
            _ -> filename:join([home(), ".local", "share"])
        end,
    filename:join(Base, "agent-telephony").

home() ->
    case os:getenv("HOME") of
        Dir when is_list(Dir), Dir =/= "" -> Dir;
        _ -> "/tmp"
    end.

user_name() ->
    case os:getenv("USER") of
        Name when is_list(Name), Name =/= "" -> Name;
        _ -> "user"
    end.
