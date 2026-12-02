-module(atel_mailbox_sup).
-moduledoc """
Supervisor of the agent mailboxes. A mailbox that crashes restarts and reloads its unfinished
messages from disk. The supervisor starts one mailbox at a time, so two registrations of the same
name on this node cannot both succeed.
""".

-behaviour(supervisor).

-export([start_link/0, init/1]).

-doc "Start the supervisor.".
-spec start_link() -> supervisor:startlink_ret().
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc false.
init([]) ->
    Flags = #{strategy => simple_one_for_one, intensity => 10, period => 10},
    Child = #{id => atel_mailbox, start => {atel_mailbox, start_link, []}, restart => transient},
    {ok, {Flags, [Child]}}.
