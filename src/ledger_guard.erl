-module(ledger_guard).
-behaviour(gen_server).
-export([child_spec/0, start_link/1, sign_in/2, forget/1, hash/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DEFAULTS, #{limit => 10, window_ms => 15 * 60_000, slots => 2,
                    max_keys => 50_000, reclaim_ms => 1000}).

-type options() :: #{limit => pos_integer(), window_ms => pos_integer(),
                     slots => pos_integer(), max_keys => pos_integer(),
                     reclaim_ms => non_neg_integer()}.

-spec child_spec() -> supervisor:child_spec().
child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, [#{}]}}.

-spec start_link(options()) -> gen_server:start_ret().
start_link(Options) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, maps:merge(?DEFAULTS, Options), []).

%% Unknown addresses count too, so a refusal never reveals who has an account.
-spec sign_in(Email :: binary(), fun(() -> Result)) -> Result | {error, throttled | busy}.
sign_in(Email, Fun) ->
    case request({attempt, key(Email)}) of
        {ok, Ref} ->
            try Fun() of
                Result ->
                    gen_server:cast(?MODULE, {settle, Ref, outcome(Result)}),
                    Result
            catch Class:Reason:Stack ->
                gen_server:cast(?MODULE, {settle, Ref, unknown}),
                erlang:raise(Class, Reason, Stack)
            end;
        Refused -> Refused
    end.

%% Clears past failures once the account holder has proved who they are.
%% Takes the stored address, which is already in its normal form.
-spec forget(Address :: binary()) -> ok.
forget(Address) -> gen_server:cast(?MODULE, {forget, digest(Address)}).

%% Password hashing is slow on purpose, and continues after its process is
%% killed. A separate worker holds the slot until it ends, even when the browser
%% disconnects. Fun must have no side effects, because its caller may be gone.
-spec hash(fun(() -> Hash)) -> {ok, Hash} | {error, busy}.
hash(Fun) ->
    Caller = self(),
    Tag = make_ref(),
    {_, Monitor} = spawn_monitor(fun() -> Caller ! {Tag, with_slot(Fun)} end),
    receive
        {Tag, Result} -> demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, _, Reason} -> exit(Reason)
    end.

with_slot(Fun) ->
    case request(slot) of
        {ok, Ref} ->
            Hash = Fun(),
            _ = request({release, Ref}),
            {ok, Hash};
        Refused -> Refused
    end.

%% A timeout here could abandon a reservation the guard makes later.
request(Request) ->
    try gen_server:call(?MODULE, Request, infinity)
    catch exit:_ -> {error, busy}
    end.

key(Email) ->
    case ledger_account:address(Email) of
        {ok, Address} -> digest(Address);
        _ -> digest(<<>>)
    end.

digest(Address) -> crypto:hash(sha256, Address).

outcome({ok, _}) -> passed;
outcome({error, wrong_login}) -> failed;
outcome(_) -> unknown.

%% A restart deliberately forgets counts and slots. Checks already running last
%% a fraction of a second, so the brief overlap is not worth durable state.
init(Options) ->
    {ok, schedule_sweep(Options#{marks => #{}, attempts => #{}, hashing => #{}, swept => never})}.

handle_call({attempt, Key}, {Pid, _}, State) ->
    Now = now_ms(),
    case admit(Key, Now, State) of
        {ok, #{marks := Marks, attempts := Attempts} = Ready} ->
            Ref = monitor(process, Pid),
            %% Counting from the start keeps parallel guesses within the limit.
            Times = [{Now, Ref} | recent(maps:get(Key, Marks, []), Now, State)],
            {reply, {ok, Ref}, Ready#{marks := Marks#{Key => Times}, attempts := Attempts#{Ref => Key}}};
        {Reason, Next} -> {reply, {error, Reason}, Next}
    end;
handle_call(slot, {Pid, _}, #{hashing := Hashing, slots := Slots} = State) when map_size(Hashing) < Slots ->
    Ref = monitor(process, Pid),
    {reply, {ok, Ref}, State#{hashing := Hashing#{Ref => true}}};
handle_call(slot, _, State) -> {reply, {error, busy}, State};
handle_call({release, Ref}, _, State) -> {reply, ok, finish(Ref, unknown, State)}.

handle_cast({settle, Ref, Outcome}, State) -> {noreply, finish(Ref, Outcome, State)};
handle_cast({forget, Key}, State) -> {noreply, prune(Key, passed, none, State)};
handle_cast(_, State) -> {noreply, State}.

%% A dropped request never learns whether its password was right, so it is no guess.
handle_info({'DOWN', Ref, process, _, _}, State) -> {noreply, finish(Ref, unknown, State)};
handle_info(sweep, State) -> {noreply, schedule_sweep(sweep(now_ms(), State))};
handle_info(_, State) -> {noreply, State}.

admit(Key, Now, #{marks := Marks, attempts := Attempts, limit := Limit, max_keys := Max} = State) ->
    case Marks of
        #{Key := Times} ->
            Recent = recent(Times, Now, State),
            Failed = [Ref || {_, Ref} <- Recent, not is_map_key(Ref, Attempts)],
            if
                length(Failed) >= Limit -> {throttled, State};
                length(Recent) >= Limit -> {busy, State};
                true -> {ok, State}
            end;
        _ when map_size(Marks) < Max -> {ok, State};
        _ -> reclaim(Now, State)
    end.

%% Sweeping reads every entry, so a full table may do it only once per interval.
reclaim(Now, #{swept := Swept, reclaim_ms := Interval} = State)
        when is_integer(Swept), Now - Swept < Interval -> {busy, State};
reclaim(Now, #{max_keys := Max} = State) ->
    case sweep(Now, State) of
        #{marks := Marks} = Next when map_size(Marks) < Max -> {ok, Next};
        Next -> {busy, Next}
    end.

sweep(Now, #{marks := Marks} = State) ->
    State#{swept := Now, marks := #{Key => Recent || Key := Times <- Marks,
                                                     [_ | _] = Recent <- [recent(Times, Now, State)]}}.

%% After a restart, late results carry references this process does not own.
finish(Ref, Outcome, #{attempts := Attempts, hashing := Hashing} = State) ->
    case {Attempts, Hashing} of
        {#{Ref := Key}, _} ->
            demonitor(Ref, [flush]),
            prune(Key, Outcome, Ref, State#{attempts := maps:remove(Ref, Attempts)});
        {_, #{Ref := _}} ->
            demonitor(Ref, [flush]),
            State#{hashing := maps:remove(Ref, Hashing)};
        _ -> State
    end.

%% The window runs from the failure, not from the start of the check.
prune(Key, failed, Ref, #{marks := Marks} = State) ->
    Others = lists:keydelete(Ref, 2, maps:get(Key, Marks, [])),
    State#{marks := Marks#{Key => [{now_ms(), Ref} | Others]}};
prune(Key, Outcome, Ref, #{attempts := Attempts, marks := Marks} = State) ->
    case [M || {_, Id} = M <- maps:get(Key, Marks, []), keep(Outcome, Id, Ref, Attempts)] of
        [] -> State#{marks := maps:remove(Key, Marks)};
        Times -> State#{marks := Marks#{Key => Times}}
    end.

%% A correct password clears past failures, but not guesses still being checked.
keep(passed, Id, _, Attempts) -> is_map_key(Id, Attempts);
keep(unknown, Id, Ref, _) -> Id =/= Ref.

recent(Times, Now, #{window_ms := Window}) -> [M || {At, _} = M <- Times, Now - At < Window].

schedule_sweep(#{window_ms := Window} = State) ->
    _ = erlang:send_after(Window, self(), sweep),
    State.

now_ms() -> erlang:monotonic_time(millisecond).
