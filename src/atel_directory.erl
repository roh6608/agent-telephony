-module(atel_directory).
-moduledoc """
The agents that this node has seen in the cluster, live or not, with their node and the time
they were last live. It watches the pg scope, so it learns each agent when its mailbox joins,
and it keeps the list in '<data>/directory', so it remembers agents whose computer is off.

A message to an agent that is offline is queued only if the agent is in this list. An address
that the cluster has never seen is an error, so a wrong name fails at once instead of waiting.
An entry that has not been live for the retention time is removed.

The file has one line for each agent: '<project> <agent> <node> <last seen, Unix seconds>'.
""".

-behaviour(gen_server).

-include("atel.hrl").

-export([start_link/0, known/2, offline/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(SAVE_DELAY_MS, 1000).

-record(st, {
    ref :: reference(),
    path :: binary(),
    %% {Project, Full} => {Node, LastSeen}
    entries = #{} :: #{{binary(), binary()} => {node(), integer()}},
    save_timer = undefined :: reference() | undefined
}).

-doc "Start the directory.".
-spec start_link() -> gen_server:start_ret().
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc "True if the agent 'Full' of 'Project' has been seen in the cluster.".
-spec known(binary(), binary()) -> boolean().
known(Project, Full) -> gen_server:call(?MODULE, {known, Project, Full}).

-doc "The known agents of 'Project' (or of all projects) that are not live now.".
-spec offline(binary() | all) -> [map()].
offline(Which) -> gen_server:call(?MODULE, {offline, Which}).

-doc false.
init([]) ->
    process_flag(trap_exit, true),
    Path = filename:join(atel_config:data_dir(), <<"directory">>),
    {Ref, Groups} = pg:monitor_scope(?SCOPE),
    Now = erlang:system_time(second),
    Entries = maps:fold(
        fun
            ({agent, P, Full}, Pids, Acc) -> seen(P, Full, Pids, Now, Acc);
            (_Group, _Pids, Acc) -> Acc
        end,
        load(Path),
        Groups
    ),
    erlang:send_after(atel_config:cleanup_ms(), self(), prune),
    {ok, schedule_save(#st{ref = Ref, path = Path, entries = Entries})}.

-doc false.
handle_call({known, Project, Full}, _From, St) ->
    {reply, maps:is_key({Project, Full}, St#st.entries), St};
handle_call({offline, Which}, _From, St) ->
    Offline = [
        #{agent => Full, project => P, node => atom_to_binary(Node), last_seen => LastSeen, offline => true}
     || {P, Full} := {Node, LastSeen} <- St#st.entries,
        Which =:= all orelse P =:= Which,
        pg:get_members(?SCOPE, atel_addr:group(P, Full)) =:= []
    ],
    {reply, Offline, St}.

-doc false.
handle_cast(_Request, St) ->
    {noreply, St}.

-doc false.
handle_info({Ref, join, {agent, P, Full}, Pids}, St = #st{ref = Ref}) ->
    Entries = seen(P, Full, Pids, erlang:system_time(second), St#st.entries),
    {noreply, schedule_save(St#st{entries = Entries})};
handle_info({Ref, leave, {agent, P, Full}, _Pids}, St = #st{ref = Ref, entries = Entries}) ->
    %% The agent was live until now.
    case maps:find({P, Full}, Entries) of
        {ok, {Node, _}} ->
            Entries1 = Entries#{{P, Full} => {Node, erlang:system_time(second)}},
            {noreply, schedule_save(St#st{entries = Entries1})};
        error ->
            {noreply, St}
    end;
handle_info(save, St) ->
    save(St),
    {noreply, St#st{save_timer = undefined}};
handle_info(prune, St) ->
    erlang:send_after(atel_config:cleanup_ms(), self(), prune),
    {noreply, prune(St)};
handle_info(_Info, St) ->
    {noreply, St}.

-doc false.
terminate(_Reason, St) ->
    save(St).

%% ------------------------------------------------------------------------------------------

seen(P, Full, [Pid | _], Now, Entries) -> Entries#{{P, Full} => {node(Pid), Now}};
seen(_P, _Full, [], _Now, Entries) -> Entries.

prune(St = #st{entries = Entries}) ->
    case atel_config:retention_s() of
        0 ->
            St;
        Retention ->
            Cutoff = erlang:system_time(second) - Retention,
            Kept = maps:filter(
                fun({P, Full}, {_Node, LastSeen}) ->
                    LastSeen >= Cutoff orelse pg:get_members(?SCOPE, atel_addr:group(P, Full)) =/= []
                end,
                Entries
            ),
            case map_size(Kept) =:= map_size(Entries) of
                true -> St;
                false -> schedule_save(St#st{entries = Kept})
            end
    end.

schedule_save(St = #st{save_timer = undefined}) ->
    St#st{save_timer = erlang:send_after(?SAVE_DELAY_MS, self(), save)};
schedule_save(St) ->
    St.

save(#st{path = Path, entries = Entries}) ->
    Lines = [
        [P, $\s, Full, $\s, atom_to_binary(Node), $\s, integer_to_binary(LastSeen), $\n]
     || {P, Full} := {Node, LastSeen} <- Entries
    ],
    Tmp = <<Path/binary, ".tmp">>,
    maybe
        ok ?= filelib:ensure_path(filename:dirname(Path)),
        ok ?= file:write_file(Tmp, Lines),
        ok ?= file:rename(Tmp, Path)
    else
        {error, Reason} -> logger:warning("atel: could not save the directory ~ts: ~p", [Path, Reason])
    end.

%% The file is this node's own, but check each line anyway: a bad line is skipped, not trusted.
load(Path) ->
    case file:read_file(Path) of
        {ok, Text} ->
            maps:from_list(lists:filtermap(fun parse_line/1, binary:split(Text, <<"\n">>, [global, trim_all])));
        {error, _} ->
            #{}
    end.

parse_line(Line) ->
    case binary:split(Line, <<" ">>, [global]) of
        [P, Full, Node, LastSeen] ->
            case atel_addr:valid_name(P) andalso atel_addr:valid_full(Full) andalso valid_node(Node) of
                true ->
                    try
                        {true, {{P, Full}, {binary_to_atom(Node), binary_to_integer(LastSeen)}}}
                    catch
                        error:badarg -> false
                    end;
                false ->
                    false
            end;
        _ ->
            false
    end.

valid_node(Node) -> byte_size(Node) =< 255 andalso length(binary:split(Node, <<"@">>, [global])) =:= 2.
