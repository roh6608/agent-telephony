-module(atel_app).
-moduledoc "The telephony application, and the entry point that the launcher uses.".

-behaviour(application).

-include_lib("kernel/include/file.hrl").

-export([start/2, stop/1, boot/0]).

-doc false.
start(_Type, _Args) -> atel_sup:start_link().

-doc false.
stop(_State) -> ok.

-doc """
Set the cookie, then start the application ('erl -nocookie -s atel_app boot'). Stops the VM
with an error if either fails.
""".
-spec boot() -> ok.
boot() ->
    case set_cookie(os:getenv("ATEL_COOKIE_FILE")) of
        ok ->
            ok;
        {error, Problem} ->
            io:format(standard_error, "atel: ~ts~n", [Problem]),
            erlang:halt(1)
    end,
    case application:ensure_all_started(telephony) of
        {ok, _} ->
            logger:notice(
                "atel: node ~ts is up, owner ~ts, MCP on http://127.0.0.1:~b/mcp",
                [node(), atel_config:owner(), atel_http:port()]
            );
        {error, Reason} ->
            io:format(standard_error, "atel: the node could not start: ~p~n", [Reason]),
            erlang:halt(1)
    end.

%% The launcher starts the VM with -nocookie, so the cookie is never on a command line, where
%% every user of the computer could read it. Until this sets it, the node accepts no connection.
set_cookie(false) ->
    ok;
set_cookie(Path) ->
    maybe
        {ok, #file_info{mode = Mode}} ?= file:read_file_info(Path),
        ok ?= private(Path, Mode),
        {ok, Text} ?= file:read_file(Path),
        Cookie = string:trim(Text),
        ok ?= valid_cookie(Path, Cookie),
        true = erlang:set_cookie(binary_to_atom(Cookie)),
        ok
    else
        {error, Reason} when is_atom(Reason) -> {error, io_lib:format("cannot read the cookie ~ts: ~p", [Path, Reason])};
        {error, _} = Error -> Error
    end.

private(_Path, Mode) when Mode band 8#077 =:= 0 -> ok;
private(Path, _Mode) -> {error, io_lib:format("other users can read the cookie ~ts. Do: chmod 600 ~ts", [Path, Path])}.

valid_cookie(_Path, Cookie) when byte_size(Cookie) >= 16 -> ok;
valid_cookie(Path, _Cookie) -> {error, io_lib:format("the cookie in ~ts is shorter than 16 characters", [Path])}.
