-module(atel_mailbox_sup).
-moduledoc """
Supervisor of the agent mailboxes. A mailbox that crashes restarts and reloads its unfinished
messages from disk. The supervisor starts one mailbox at a time, so two registrations of the same
name on this node cannot both succeed.
""".

-behaviour(supervisor).

-export([start_link/0, restore/0, init/1]).

-doc "Start the supervisor.".
-spec start_link() -> supervisor:startlink_ret().
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc false.
init([]) ->
    Flags = #{strategy => simple_one_for_one, intensity => 10, period => 10},
    Child = #{id => atel_mailbox, start => {atel_mailbox, start_link, []}, restart => transient},
    {ok, {Flags, [Child]}}.

-doc """
Start the mailbox of each local agent that has a folder from an earlier run, so its messages,
and messages queued for it on other nodes, reach it before the agent makes a tool call. Runs once
as a temporary child of the top supervisor, and returns 'ignore'.
""".
-spec restore() -> ignore.
restore() ->
    Mail = filename:join(atel_config:data_dir(), <<"mail">>),
    Owner = atel_config:owner(),
    Agents = [
        {Project, Full}
     || Project <- subfolders(Mail),
        atel_addr:valid_name(Project),
        Full <- subfolders(filename:join(Mail, Project)),
        atel_addr:valid_full(Full),
        lists:last(binary:split(Full, <<"@">>)) =:= Owner
    ],
    lists:foreach(
        fun({Project, Full}) ->
            case atel_mailbox:open(Project, Full) of
                {ok, _} -> ok;
                {error, Reason} -> logger:warning("atel: could not restore ~ts in ~ts: ~p", [Full, Project, Reason])
            end
        end,
        Agents
    ),
    ignore.

subfolders(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> [list_to_binary(N) || N <- Names, filelib:is_dir(filename:join(Dir, N))];
        {error, _} -> []
    end.
