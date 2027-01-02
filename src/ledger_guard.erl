-module(ledger_guard).
-behaviour(gen_server).
-export([child_spec/0, start_link/1, sign_in/2, work/1, forget/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DEFAULTS, #{limit => 10, window_ms => 15 * 60_000, slots => 2,
                    max_keys => 50_000, reclaim_ms => 1000}).

-type refusal() :: {error, throttled | busy}.
-type options() :: #{limit => pos_integer(), window_ms => pos_integer(),
                     slots => pos_integer(), max_keys => pos_integer(),
                     reclaim_ms => non_neg_integer()}.

-spec child_spec() -> supervisor:child_spec().
child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, [#{}]}}.

-spec start_link(options()) -> gen_server:start_ret().
start_link(Options) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, maps:merge(?DEFAULTS, Options), []).

%% Unknown addresses count too, so a refusal never reveals who has an account.
-spec sign_in(Email :: binary(), fun(() -> Result)) -> Result | refusal().
sign_in(Email, Fun) -> run(key(Email), Fun).

%% Clears past failures once the account holder has proved who they are.
-spec forget(Email :: binary()) -> ok.
forget(Email) -> gen_server:cast(?MODULE, {forget, key(Email)}).

key(Email) ->
    Address = case ledger_account:address(Email) of
        {ok, Valid} -> Valid;
        _ -> <<>>
    end,
    {email, crypto:hash(sha256, Address)}.

%% Password hashing is slow on purpose. Sharing a few slots keeps it from
%% starving the rest of the app.
-spec work(fun(() -> Result)) -> Result | refusal().
work(Fun) -> run(none, Fun).

%% Hashing continues after its process is killed. A separate worker keeps the
%% slot until the work is done, even when the browser disconnects.
run(Key, Fun) ->
    Caller = self(),
    Tag = make_ref(),
    {_, Monitor} = spawn_monitor(fun() -> Caller ! {Tag, attempt(Key, Fun)} end),
    receive
        {Tag, Reply} ->
            demonitor(Monitor, [flush]),
            case Reply of
                {result, Result} -> Result;
                {raised, Class, Reason, Stack} -> erlang:raise(Class, Reason, Stack)
            end;
        {'DOWN', Monitor, process, _, Reason} -> exit(Reason)
    end.

attempt(Key, Fun) ->
    case start(Key) of
        {ok, Ref} ->
            try Fun() of
                Result ->
                    finish(Ref, outcome(Result)),
                    {result, Result}
            catch Class:Reason:Stack ->
                finish(Ref, failed),
                {raised, Class, Reason, Stack}
            end;
        Refused -> {result, Refused}
    end.

%% Only admission is covered, so a failing Fun still crashes its own request.
%% A timeout here could abandon a reservation the guard makes later.
start(Key) ->
    try gen_server:call(?MODULE, {start, Key}, infinity)
    catch exit:_ -> {error, busy}
    end.

%% Fun may already have saved a new password. A cast cannot fail, so its result
%% always reaches the user, along with the new recovery key.
finish(Ref, Outcome) -> gen_server:cast(?MODULE, {finish, Ref, Outcome}).

outcome({ok, _}) -> passed;
outcome({error, wrong_login}) -> failed;
outcome(_) -> unknown.

%% A restart deliberately forgets counts and slots. Checks already running last
%% a fraction of a second, so the brief overlap is not worth durable state.
init(Options) ->
    {ok, schedule_sweep(Options#{marks => #{}, running => #{}, swept => never})}.

handle_call({start, Key}, {Pid, _}, State) ->
    Now = now_ms(),
    case admit(Key, Now, State) of
        {ok, #{running := Running} = Ready} ->
            Ref = monitor(process, Pid),
            {reply, {ok, Ref}, mark(Key, {Now, Ref}, Ready#{running := Running#{Ref => Key}})};
        {Reason, Next} -> {reply, {error, Reason}, Next}
    end.

%% After a restart, late results carry references this process does not own.
handle_cast({finish, Ref, Outcome}, #{running := Running} = State) when is_map_key(Ref, Running) ->
    demonitor(Ref, [flush]),
    {noreply, settle(Ref, Outcome, State)};
handle_cast({forget, Key}, State) -> {noreply, prune(Key, passed, none, State)};
handle_cast(_, State) -> {noreply, State}.

handle_info({'DOWN', Ref, process, _, _}, State) -> {noreply, settle(Ref, failed, State)};
handle_info(sweep, State) -> {noreply, schedule_sweep(sweep(now_ms(), State))};
handle_info(_, State) -> {noreply, State}.

admit(Key, Now, #{marks := Marks, running := Running, limit := Limit, slots := Slots} = State) ->
    case length(recent(maps:get(Key, Marks, []), Now, State)) < Limit of
        false -> {throttled, State};
        true when map_size(Running) >= Slots -> {busy, State};
        true -> make_room(Key, Now, State)
    end.

%% Sweeping reads every entry, so a full table may do it only once per interval.
make_room(Key, Now, #{marks := Marks, max_keys := Max, swept := Swept, reclaim_ms := Interval} = State) ->
    case Key =:= none orelse is_map_key(Key, Marks) orelse map_size(Marks) < Max of
        true -> {ok, State};
        false when is_integer(Swept), Now - Swept < Interval -> {busy, State};
        false ->
            case sweep(Now, State) of
                #{marks := Fresh} = Next when map_size(Fresh) < Max -> {ok, Next};
                Next -> {busy, Next}
            end
    end.

sweep(Now, #{marks := Marks} = State) ->
    State#{swept := Now, marks := #{Key => Recent || Key := Times <- Marks,
                                       [_ | _] = Recent <- [recent(Times, Now, State)]}}.

%% An attempt counts from the start, so parallel guesses cannot slip past the limit.
mark(none, _, State) -> State;
mark(Key, {Now, _} = Mark, #{marks := Marks} = State) ->
    State#{marks := Marks#{Key => [Mark | recent(maps:get(Key, Marks, []), Now, State)]}}.

settle(Ref, Outcome, #{running := Running} = State) ->
    case maps:take(Ref, Running) of
        {Key, Rest} -> prune(Key, Outcome, Ref, State#{running := Rest});
        error -> State
    end.

prune(Key, Outcome, Ref, #{running := Running, marks := Marks} = State) ->
    case [M || {_, Id} = M <- maps:get(Key, Marks, []), keep(Outcome, Id, Ref, Running)] of
        [] -> State#{marks := maps:remove(Key, Marks)};
        Times -> State#{marks := Marks#{Key => Times}}
    end.

%% A correct password clears past failures, but not guesses still being checked.
keep(passed, Id, _, Running) -> is_map_key(Id, Running);
keep(unknown, Id, Ref, _) -> Id =/= Ref;
keep(failed, _, _, _) -> true.

recent(Times, Now, #{window_ms := Window}) -> [M || {At, _} = M <- Times, Now - At < Window].

schedule_sweep(#{window_ms := Window} = State) ->
    _ = erlang:send_after(Window, self(), sweep),
    State.

now_ms() -> erlang:monotonic_time(millisecond).
