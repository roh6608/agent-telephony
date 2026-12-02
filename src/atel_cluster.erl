-module(atel_cluster).
-moduledoc """
Keeps this node connected to its peers. Erlang distribution does not find peers and does not
reconnect after a connection drops, so this process tries each configured peer that is not
connected, every 'reconnect_ms'. Distribution connects the rest of the cluster on its own: a node
needs only one peer that is up.
""".

-behaviour(gen_server).

-export([start_link/0, peers/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(st, {peers :: [node()], interval_ms :: pos_integer(), attempt = undefined :: reference() | undefined}).

-doc "Start the cluster process.".
-spec start_link() -> gen_server:start_ret().
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc "The configured peers of this node.".
-spec peers() -> [node()].
peers() -> gen_server:call(?MODULE, peers).

-doc false.
init([]) ->
    St = #st{peers = atel_config:peers() -- [node()], interval_ms = atel_config:reconnect_ms()},
    case is_alive() of
        true ->
            ok = net_kernel:monitor_nodes(true),
            self() ! tick;
        false ->
            logger:warning("atel: this node has no name, so it cannot connect to peers")
    end,
    {ok, St}.

-doc false.
handle_call(peers, _From, St) ->
    {reply, St#st.peers, St}.

-doc false.
handle_cast(_Request, St) ->
    {noreply, St}.

-doc false.
handle_info(tick, St) ->
    erlang:send_after(St#st.interval_ms, self(), tick),
    {noreply, maybe_connect(St)};
handle_info({'DOWN', Ref, process, _, _}, St = #st{attempt = Ref}) ->
    {noreply, St#st{attempt = undefined}};
handle_info({nodeup, Node}, St) ->
    logger:notice("atel: connected to ~ts", [Node]),
    {noreply, St};
handle_info({nodedown, Node}, St) ->
    logger:notice("atel: lost the connection to ~ts", [Node]),
    {noreply, St};
handle_info(_Info, St) ->
    {noreply, St}.

%% A connect to a host that is down can block for seconds, so it runs in its own process, and
%% only one attempt runs at a time.
maybe_connect(St = #st{attempt = undefined, peers = Peers}) ->
    case Peers -- nodes() of
        [] ->
            St;
        Missing ->
            {_, Ref} = spawn_monitor(fun() -> lists:foreach(fun net_kernel:connect_node/1, Missing) end),
            St#st{attempt = Ref}
    end;
maybe_connect(St) ->
    St.
