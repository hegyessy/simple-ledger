-module(ledger_guard).
-behaviour(gen_server).
-export([child_spec/0, start_link/1, sign_in/2, work/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DEFAULTS, #{limit => 10, window_ms => 15 * 60_000, slots => 2, max_keys => 50_000}).

-type refusal() :: {error, throttled | busy}.
-type options() :: #{limit => pos_integer(), window_ms => pos_integer(),
                     slots => pos_integer(), max_keys => pos_integer()}.

-spec child_spec() -> supervisor:child_spec().
child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, [#{}]}}.

-spec start_link(options()) -> gen_server:start_ret().
start_link(Options) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, maps:merge(?DEFAULTS, Options), []).

%% Unknown addresses count too, so a refusal never reveals who has an account.
-spec sign_in(Email :: binary(), fun(() -> Result)) -> Result | refusal().
sign_in(Email, Fun) ->
    Address = case ledger_account:address(Email) of
        {ok, Valid} -> Valid;
        _ -> <<>>
    end,
    run({email, crypto:hash(sha256, Address)}, Fun).

%% Password hashing is slow on purpose. Sharing a few slots keeps it from
%% starving the rest of the app.
-spec work(fun(() -> Result)) -> Result | refusal().
work(Fun) -> run(none, Fun).

run(Key, Fun) ->
    case gen_server:call(?MODULE, {start, Key}) of
        {ok, Ref} ->
            try Fun() of
                Result ->
                    ok = gen_server:call(?MODULE, {finish, Ref, outcome(Result)}),
                    Result
            catch Class:Reason:Stack ->
                ok = gen_server:call(?MODULE, {finish, Ref, failed}),
                erlang:raise(Class, Reason, Stack)
            end;
        Refused -> Refused
    end.

outcome({ok, _}) -> passed;
outcome({error, wrong_login}) -> failed;
outcome(_) -> unknown.

init(Options) ->
    {ok, schedule_sweep(Options#{marks => #{}, running => #{}})}.

handle_call({start, Key}, {Pid, _}, #{running := Running, slots := Slots} = State) ->
    Now = now_ms(),
    case admit(Key, Now, State) of
        ok when map_size(Running) < Slots ->
            Ref = monitor(process, Pid),
            {reply, {ok, Ref}, mark(Key, {Now, Ref}, State#{running := Running#{Ref => Key}})};
        ok -> {reply, {error, busy}, State};
        Refused -> {reply, Refused, State}
    end;
handle_call({finish, Ref, Outcome}, _, State) ->
    demonitor(Ref, [flush]),
    {reply, ok, settle(Ref, Outcome, State)}.

handle_cast(_, State) -> {noreply, State}.

handle_info({'DOWN', Ref, process, _, _}, State) -> {noreply, settle(Ref, failed, State)};
handle_info(sweep, #{marks := Marks} = State) ->
    Now = now_ms(),
    Fresh = #{Key => Recent || Key := Times <- Marks, [_ | _] = Recent <- [recent(Times, Now, State)]},
    {noreply, schedule_sweep(State#{marks := Fresh})};
handle_info(_, State) -> {noreply, State}.

admit(none, _, _) -> ok;
admit(Key, Now, #{marks := Marks, limit := Limit, max_keys := Max} = State) ->
    case Marks of
        #{Key := Times} ->
            case length(recent(Times, Now, State)) < Limit of
                true -> ok;
                false -> {error, throttled}
            end;
        _ when map_size(Marks) < Max -> ok;
        _ -> {error, busy}
    end.

%% An attempt counts from the start, so parallel guesses cannot slip past the limit.
mark(none, _, State) -> State;
mark(Key, {Now, _} = Mark, #{marks := Marks} = State) ->
    State#{marks := Marks#{Key => [Mark | recent(maps:get(Key, Marks, []), Now, State)]}}.

settle(Ref, Outcome, #{running := Running, marks := Marks} = State) ->
    case maps:take(Ref, Running) of
        {Key, Rest} -> State#{running := Rest, marks := tally(Outcome, Key, Ref, Marks)};
        error -> State
    end.

tally(passed, Key, _, Marks) -> maps:remove(Key, Marks);
tally(unknown, Key, Ref, Marks) when is_map_key(Key, Marks) ->
    case lists:keydelete(Ref, 2, maps:get(Key, Marks)) of
        [] -> maps:remove(Key, Marks);
        Times -> Marks#{Key := Times}
    end;
tally(_, _, _, Marks) -> Marks.

recent(Times, Now, #{window_ms := Window}) -> [M || {At, _} = M <- Times, Now - At < Window].

schedule_sweep(#{window_ms := Window} = State) ->
    _ = erlang:send_after(Window, self(), sweep),
    State.

now_ms() -> erlang:monotonic_time(millisecond).
