-module(atel_sup).
-moduledoc """
Top supervisor. The order matters: the pg scope first, because the mailboxes join it; then the
directory, which watches the scope; then the mailboxes, and the mailboxes of the local agents
from earlier runs; and the MCP endpoint last, so it takes requests only when the rest is up.
""".

-behaviour(supervisor).

-include("atel.hrl").

-export([start_link/0, init/1]).

-doc "Start the supervisor.".
-spec start_link() -> supervisor:startlink_ret().
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc false.
init([]) ->
    Flags = #{strategy => rest_for_one, intensity => 5, period => 10},
    Children = [
        #{id => ?SCOPE, start => {pg, start_link, [?SCOPE]}},
        #{id => atel_directory, start => {atel_directory, start_link, []}},
        #{id => atel_mailbox_sup, start => {atel_mailbox_sup, start_link, []}, type => supervisor},
        #{id => atel_restore, start => {atel_mailbox_sup, restore, []}, restart => temporary},
        #{id => atel_cluster, start => {atel_cluster, start_link, []}},
        #{id => atel_http, start => {atel_http, start_link, []}}
    ],
    {ok, {Flags, Children}}.
