%% Shared definitions of the agent telephony node.

%% Version of the messages that nodes exchange. A node rejects a message with a different
%% version, so teammates on different builds get a clear error instead of a crash.
-define(PROTO, 1).

%% The pg scope that holds one group for each registered agent: {agent, Project, FullName}.
-define(SCOPE, atel_pg).
