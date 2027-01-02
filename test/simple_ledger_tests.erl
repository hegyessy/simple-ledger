-module(simple_ledger_tests).
-include_lib("eunit/include/eunit.hrl").

money_test() ->
    [?assertEqual({ok, Cents}, ledger_money:parse(Text))
        || {Text, Cents} <- [{~"0", 0}, {~"-1", -100}, {~".09", 9}, {~"2.2", 220}, {~"10.27", 1027},
                             {~"999999999.99", ledger_money:maximum()}]],
    [?assertEqual({error, invalid_amount}, ledger_money:parse(Text))
        || Text <- [<<>>, ~".", ~"--1", ~"5.006", ~"1e3", ~"NaN", ~"1,000", ~"1000000000"]],
    ?assertEqual(~"$1,007,003.05", ledger_money:display(100700305)),
    ?assertEqual(~"-$0.05", ledger_money:display(-5)),
    ?assertEqual(~"-0.05", ledger_money:decimal(-5)),
    ?assertEqual(~"0.05", ledger_money:decimal(5)).

with_accounts(Test) ->
    {zev_store, #{models := Models}} = simple_ledger:database(),
    zev_store:temporary(Models, fun(Db) ->
        Create = fun(Email) ->
            {ok, #{id := Id, generation := Gen}} = zev_store:create(Db, ledger_account,
                #{email => Email, credential => ~"fixture", recovery_hash => ~"fixture"}),
            {Id, Gen}
        end,
        Test(Db, Create(~"one@test.local"), Create(~"two@test.local"))
    end).

state(Db, User) ->
    {ok, Ledger} = ledger:read(Db, User),
    Ledger.

save(Db, User, Action, Fields) ->
    #{revision := Revision} = state(Db, User),
    ledger:change(Db, User, Action, Fields#{~"revision" => Revision}).

category(Name, Value) -> #{~"name" => Name, ~"icon" => ~"cart", ~"amount" => Value}.

transfer(Id, Direction, Value) ->
    #{~"id" => integer_to_binary(Id), ~"direction" => Direction, ~"amount" => Value}.

balances_test() ->
    with_accounts(fun(Db, User, _) ->
        ok = save(Db, User, main, #{~"amount" => ~"100"}),
        ok = save(Db, User, create, category(~"Groceries", ~"25")),
        #{main := 7500, categories := [#{id := Id, cents := 2500}]} = state(Db, User),
        ok = save(Db, User, transfer, transfer(Id, ~"to_main", ~"10.27")),
        ?assertMatch(#{main := 8527, categories := [#{cents := 1473}]}, state(Db, User)),
        ok = save(Db, User, transfer, transfer(Id, ~"to_category", ~"5.01")),
        ?assertMatch(#{main := 8026, categories := [#{cents := 1974}]}, state(Db, User)),
        ok = save(Db, User, create, category(~"Travel", ~"10")),
        ok = save(Db, User, edit, (category(~"Food", ~"40"))#{~"id" => integer_to_binary(Id)}),
        ?assertMatch(#{main := 5000, categories := [#{cents := 4000, name := ~"Food"},
                       #{cents := 1000}]}, state(Db, User)),
        ok = save(Db, User, delete, #{~"id" => integer_to_binary(Id)}),
        ?assertMatch(#{main := 9000, categories := [#{cents := 1000}]}, state(Db, User)),
        ok = save(Db, User, main, #{~"amount" => ~"0.05"}),
        ?assertMatch(#{main := -995, total := 5, categories := [#{cents := 1000}]}, state(Db, User))
    end).

rejected_writes_test() ->
    with_accounts(fun(Db, User, _) ->
        ok = save(Db, User, main, #{~"amount" => ~"100"}),
        #{revision := Old} = state(Db, User),
        ok = save(Db, User, create, category(~"Travel", ~"25")),
        #{categories := [#{id := Id}]} = Before = state(Db, User),
        ?assertEqual({error, conflict}, ledger:change(Db, User, main,
            #{~"amount" => ~"1", ~"revision" => Old})),
        [?assertEqual({error, Reason}, save(Db, User, Action, Fields)) ||
            {Action, Fields, Reason} <- [
                {create, category(~" TRAVEL ", ~"0"), duplicate},
                {create, category(~"  ", ~"0"), invalid_details},
                {main, #{~"amount" => ~"1000000000"}, invalid_amount},
                {create, (category(~"Trip", ~"0"))#{~"goal_date" => ~"2027-02-01"}, missing_goal},
                {create, (category(~"Trip", ~"0"))#{~"goal" => ~"0"}, positive_amount},
                {create, (category(~"Trip", ~"0"))#{~"goal" => ~"10", ~"goal_date" => ~"2027-02-29"}, invalid_date},
                {transfer, transfer(Id, ~"to_main", ~"-1"), positive_amount},
                {transfer, transfer(Id, ~"to_main", ~"0"), positive_amount},
                {transfer, transfer(Id, ~"unknown", ~"1"), invalid_direction}
            ]],
        ?assertEqual(Before, state(Db, User))
    end).

ownership_test() ->
    with_accounts(fun(Db, A, B) ->
        ok = save(Db, A, main, #{~"amount" => ~"100"}),
        ok = save(Db, A, create, (category(~"Private", ~"50"))#{~"owner_id" => ~"2"}),
        #{categories := [#{id := Id}]} = Before = state(Db, A),
        ?assertMatch(#{main := 0, categories := []}, state(Db, B)),
        Fields = (category(~"Tampered", ~"1"))#{~"id" => integer_to_binary(Id),
                                               ~"direction" => ~"to_main"},
        [?assertEqual({error, missing}, save(Db, B, Action, Fields)) ||
            Action <- [edit, transfer, delete]],
        ?assertEqual(Before, state(Db, A)),
        ?assertEqual({error, unauthorized}, ledger:read(Db, undefined))
    end).

live_preview_test() ->
    Row = #{id => 7, goal => null, name => ~"Food", cents => 2500, icon => ~"cart"},
    Ledger = #{main => 7500, total => 10000, allocated => 2500, banks => [], schedules => [],
               today => date(), revision => ~"v", detail => {category, 7}, history => [], more => false,
               categories => [Row]},
    Initial = #{page => {category, ~"7", 30}, ledger => Ledger, sheet => #{}},
    {ok, Editor} = ledger_live:handle_event(~"open", #{~"panel" => ~"edit"}, Initial),
    {ok, Lower} = ledger_live:handle_event(~"allocation", #{~"amount" => ~"20.01"}, Editor),
    ?assertMatch(#{sheet := #{note := ~"Safe to Spend after saving: $79.99"}}, Lower),
    {ok, Over} = ledger_live:handle_event(~"allocation", #{~"amount" => ~"100.01"}, Editor),
    ?assertMatch(#{sheet := #{note := ~"Safe to Spend after saving: -$0.01"}}, Over),
    {ok, Transfer} = ledger_live:handle_event(~"open", #{~"panel" => ~"transfer"}, Initial),
    Fields = #{~"category" => ~"7", ~"direction" => ~"to_main", ~"amount" => ~".01"},
    {ok, Preview} = ledger_live:handle_event(~"preview", Fields, Transfer),
    ?assertMatch(#{ledger := Ledger, sheet := #{note :=
        ~"Safe to Spend: $75.01 · Food: $24.99"}}, Preview),
    ?assertEqual({ok, Transfer},
        ledger_live:handle_event(~"preview", Fields#{~"category" := ~"8"}, Transfer)).

pages_test() ->
    zev_test:with_app(simple_ledger, #{}, fun(C) ->
        {#{status := 303, headers := #{~"location" := ~"/login"}}, C1} = zev_test:get(C, ~"/"),
        {Page, C2} = zev_test:get(C1, ~"/login"),
        Login = zev_test:form(Page, ~"/login"),
        {#{status := 403}, _} = zev_test:submit(C2, Login, #{~"csrf" => ~"bad"}),
        {#{status := 404}, _} = zev_test:get(C2, ~"/missing"),
        with_invites("", "", fun() ->
            {#{status := 200} = Closed, _} = zev_test:get(C2, ~"/register"),
            ?assertNotEqual(nomatch, binary:match(zev_test:body(Closed), ~"Sign-up is closed")),
            ?assertEqual(nomatch, binary:match(zev_test:body(Closed), ~"<form"))
        end)
    end).

signup_test() ->
    Code = ~"test-invitation-code",
    with_invites("you@ledger.test, Friend@Ledger.test", "test-invitation-code", fun() ->
        ?assertEqual(ok, ledger_signup:check(~"you@ledger.test", Code)),
        ?assertEqual(ok, ledger_signup:check(~" FRIEND@ledger.test", ~" test-invitation-code ")),
        [?assertEqual({error, not_invited}, ledger_signup:check(Email, Given)) || {Email, Given} <- [
            {~"stranger@ledger.test", Code}, {~"you@ledger.test", ~"wrong"},
            {~"you@ledger.test", <<>>}, {~"stranger,you@ledger.test", Code}, {<<>>, Code}]]
    end),
    [with_invites(Emails, Given, fun() ->
        ?assertEqual({error, signup_closed},
                     ledger_signup:check(~"you@ledger.test", unicode:characters_to_binary(Given)))
     end) || {Emails, Given} <- [{"", "test-invitation-code"}, {"you@ledger.test", ""},
                                 {"you@ledger.test", "short"},
                                 {"you@ledger.test", lists:duplicate(129, $a)},
                                 {"you@ledger.test", "test-invitation\ncode"},
                                 {"you@ledger.test", " test-invitation-code"}]].

with_invites(Emails, Code, Fun) ->
    Names = ["SIGNUP_EMAILS", "SIGNUP_CODE"],
    Saved = [{Name, os:getenv(Name)} || Name <- Names],
    [os:putenv(Name, Value) || {Name, Value} <- lists:zip(Names, [Emails, Code])],
    try Fun()
    after
        [case Value of
            false -> os:unsetenv(Name);
            _ -> os:putenv(Name, Value)
         end || {Name, Value} <- Saved]
    end.

guard_test() ->
    Wrong = fun() -> {error, wrong_login} end,
    Right = fun() -> {ok, signed_in} end,
    Try = fun(Email, Fun) -> ledger_guard:sign_in(Email, Fun) end,
    {ok, Guard} = ledger_guard:start_link(#{limit => 3, window_ms => 300}),
    try
        %% A correct password clears the count, and a storage failure never adds to it.
        [Try(~"a@ledger.test", F) || F <- [Wrong, Wrong, Right, Wrong, Wrong]],
        ?assertEqual({error, closed}, Try(~"a@ledger.test", fun() -> {error, closed} end)),
        ?assertEqual({error, wrong_login}, Try(~"a@ledger.test", Wrong)),
        ?assertEqual({error, throttled}, Try(~" A@Ledger.test", Right)),
        ?assertEqual({ok, signed_in}, Try(~"b@ledger.test", Right)),
        timer:sleep(350),
        ?assertEqual({ok, signed_in}, Try(~"a@ledger.test", Right)),

        %% A check that outlasts the window still counts from when it fails.
        Slow = fun() -> timer:sleep(350), Wrong() end,
        [Try(~"slow@ledger.test", F) || F <- [Slow, Wrong, Wrong]],
        ?assertEqual({error, throttled}, Try(~"slow@ledger.test", Right)),

        ?assertError(crashed, Try(~"a@ledger.test", fun() -> error(crashed) end)),
        Hash = fun() -> hash end,
        Parent = self(),
        Hold = fun() -> Parent ! {holding, self()}, receive stop -> ok end end,
        Requests = [spawn(fun() -> ledger_guard:hash(Hold) end) || _ <- [1, 2]],
        [Worker, Killed] = [receive {holding, W} -> W after 1000 -> error(expected_slot) end || _ <- Requests],
        ?assertEqual({error, busy}, ledger_guard:hash(Hash)),
        %% A dropped request keeps its slot until its work ends.
        [begin M = monitor(process, P), exit(P, kill), receive {'DOWN', M, _, _, _} -> ok end end || P <- Requests],
        ?assertEqual({error, busy}, ledger_guard:hash(Hash)),
        Worker ! stop,
        exit(Killed, kill),
        wait_for_slots(Guard, 100),
        ?assertEqual({ok, hash}, ledger_guard:hash(Hash)),

        [Try(~"c@ledger.test", Wrong) || _ <- [1, 2, 3]],
        ?assertEqual({error, throttled}, Try(~"c@ledger.test", Right)),
        ok = ledger_guard:forget(~"c@ledger.test"),
        ?assertEqual({ok, signed_in}, Try(~"c@ledger.test", Right))
    after
        gen_server:stop(Guard)
    end.

wait_for_attempts(_, 0) -> error(attempt_timeout);
wait_for_attempts(Guard, N) ->
    case sys:get_state(Guard) of
        #{attempts := Attempts} when map_size(Attempts) =:= 0 -> ok;
        _ -> timer:sleep(10), wait_for_attempts(Guard, N - 1)
    end.

wait_for_slots(_, 0) -> error(slot_timeout);
wait_for_slots(Guard, N) ->
    case sys:get_state(Guard) of
        #{hashing := Hashing} when map_size(Hashing) =:= 0 -> ok;
        _ -> timer:sleep(10), wait_for_slots(Guard, N - 1)
    end.

guard_overlap_test() ->
    {ok, Guard} = ledger_guard:start_link(#{limit => 2}),
    Parent = self(),
    Slow = fun() -> Parent ! {checking, self()}, receive Result -> Result end end,
    Wrong = fun() -> {error, wrong_login} end,
    Try = fun(Fun) -> ledger_guard:sign_in(~"a@ledger.test", Fun) end,
    Done = fun() -> receive {done, Result} -> Result after 1000 -> timeout end end,
    [spawn(fun() -> Parent ! {done, Try(Slow)} end) || _ <- [1, 2]],
    [A, B] = [receive {checking, P} -> P after 1000 -> error(expected_check) end || _ <- [1, 2]],
    %% Two checks fill the limit, but neither has failed yet.
    ?assertEqual({error, busy}, Try(Wrong)),
    A ! {ok, signed_in},
    ?assertEqual({ok, signed_in}, Done()),
    B ! {error, wrong_login},
    ?assertEqual({error, wrong_login}, Done()),
    #{marks := Marks} = sys:get_state(Guard),
    ?assertMatch([[{At, _}]] when is_integer(At), maps:values(Marks)),
    ?assertEqual({error, wrong_login}, Try(Wrong)),
    ?assertEqual({error, throttled}, Try(Wrong)),

    Dropped = [spawn(fun() -> ledger_guard:sign_in(~"d@ledger.test", Slow) end) || _ <- [1, 2]],
    [receive {checking, D} -> exit(D, kill) after 1000 -> error(expected_check) end || D <- Dropped],
    wait_for_attempts(Guard, 100),
    ?assertEqual({error, wrong_login}, ledger_guard:sign_in(~"d@ledger.test", Wrong)),
    ?assertEqual({error, wrong_login}, ledger_guard:sign_in(~"d@ledger.test", Wrong)),

    %% Results survive a guard that stops midway, and a new guard ignores late ones.
    ?assertEqual({ok, done}, ledger_guard:sign_in(~"b@ledger.test", fun() -> gen_server:stop(Guard), {ok, done} end)),
    {ok, First} = ledger_guard:start_link(#{}),
    {ok, Second} = ledger_guard:sign_in(~"b@ledger.test", fun() -> gen_server:stop(First), ledger_guard:start_link(#{}) end),
    ?assertEqual({ok, hash}, ledger_guard:hash(fun() -> hash end)),
    ?assertEqual(Second, whereis(ledger_guard)),
    gen_server:stop(Second),
    ?assertEqual({error, busy}, ledger_guard:hash(fun() -> error(unreachable) end)).

guard_capacity_test() ->
    {ok, Guard} = ledger_guard:start_link(#{max_keys => 1}),
    Wrong = fun() -> {error, wrong_login} end,
    Later = fun(#{swept := Swept} = State) -> State#{swept := Swept - 1000} end,
    try
        ?assertEqual({error, wrong_login}, ledger_guard:sign_in(~"a@ledger.test", Wrong)),
        ?assertEqual({error, busy}, ledger_guard:sign_in(~"b@ledger.test", Wrong)),
        %% Age the entry. The next sweep is 15 minutes away, so admission must reclaim it, at most once a second.
        sys:replace_state(Guard, fun(#{marks := Marks} = State) ->
            State#{marks := #{K => [{At - 20 * 60_000, Ref} || {At, Ref} <- Times] || K := Times <- Marks}}
        end),
        ?assertEqual({error, busy}, ledger_guard:sign_in(~"b@ledger.test", Wrong)),
        sys:replace_state(Guard, Later),
        ?assertEqual({error, wrong_login}, ledger_guard:sign_in(~"b@ledger.test", Wrong))
    after
        gen_server:stop(Guard)
    end.

account_flow_test_() -> {timeout, 15, fun account_flow/0}.

account_flow() ->
    {zev_store, Options} = simple_ledger:database(),
    File = filename:join("_build", "test-" ++ binary_to_list(binary:encode_hex(
        crypto:strong_rand_bytes(12))) ++ ".sqlite3"),
    {ok, Store} = zev_store:open(File, maps:get(models, Options)),
    ok = zev_store:migrate(Store),
    ok = zev_store:close(Store),
    {ok, Pool} = zev_pool:start_link(ledger_db, fun() -> Options#{database => File} end),
    {ok, Guard} = ledger_guard:start_link(#{}),
    try
        wait_for_database(100),
        live_access_during_read(),
        abandoned_password_change(Guard),
        new_password_clears_count(),
        with_invites("local@ledger.test", "test-invitation-code", fun() ->
            zev_test:with_app(simple_ledger, #{}, fun journey/1)
        end)
    after
        gen_server:stop(Guard),
        gen_server:stop(Pool),
        file:delete(File)
    end.

new_password_clears_count() ->
    %% Folding doubles the length of this address, past the limit for typed ones.
    Email = <<(binary:copy(~"ŉ", 110))/binary, "@ledger.test">>,
    Block = fun() ->
        [ledger_guard:sign_in(Email, fun() -> {error, wrong_login} end) || _ <- lists:seq(1, 10)],
        ?assertEqual({error, throttled}, ledger_guard:sign_in(Email, fun() -> {ok, unreachable} end))
    end,
    SignIn = fun(Password) ->
        ledger_guard:sign_in(Email, fun() -> ledger_account:sign_in(Email, Password) end)
    end,
    Block(),
    {ok, First, _} = ledger_account:create(Email, ~"test password"),
    ?assertEqual({ok, First}, SignIn(~"test password")),
    Block(),
    {ok, Second, Key} = ledger_account:change_password(First, ~"test password", ~"second password"),
    ?assertEqual({ok, Second}, SignIn(~"second password")),
    Block(),
    {ok, Third, _} = ledger_account:reset(Email, Key, ~"third password"),
    ?assertEqual({ok, Third}, SignIn(~"third password")).

%% A dropped request must not replace the password and recovery key unseen.
abandoned_password_change(Guard) ->
    Email = ~"dropped@ledger.test",
    {ok, Identity, _} = ledger_account:create(Email, ~"test password"),
    %% Pausing the guard holds the request at its first hash until it is gone.
    ok = sys:suspend(Guard),
    {Request, Monitor} = spawn_monitor(fun() ->
        ledger_account:change_password(Identity, ~"test password", ~"lost password")
    end),
    wait_for_call(Guard, 1000),
    exit(Request, kill),
    receive {'DOWN', Monitor, process, _, killed} -> ok after 1000 -> error(expected_exit) end,
    ok = sys:resume(Guard),
    wait_for_slots(Guard, 100),
    ?assertEqual({ok, Identity}, ledger_account:sign_in(Email, ~"test password")).

wait_for_call(_, 0) -> error(call_timeout);
wait_for_call(Guard, N) ->
    case process_info(Guard, message_queue_len) of
        {message_queue_len, 0} -> timer:sleep(1), wait_for_call(Guard, N - 1);
        _ -> ok
    end.

live_access_during_read() ->
    {ok, Identity, _} = ledger_account:create(~"access@ledger.test", ~"test password"),
    Ctx = #{zev_session => #{snapshot => #{data => #{identity => Identity}}}},
    Parent = self(),
    Reader = spawn_link(fun() ->
        zev_pool:run(ledger_db, fun(_) ->
            Parent ! {reading, self()},
            timer:sleep(15)
        end)
    end),
    receive {reading, Reader} -> ok after 1000 -> error(reader_timeout) end,
    ?assert(ledger_live:authorized(Ctx)),
    {Id, Generation} = Identity,
    Next = #{zev_session => #{snapshot => #{data => #{identity => {Id, Generation + 1}}}}},
    ?assertNot(ledger_live:authorized(Next)),

    %% Revoke the actual session while its access check is waiting for us.
    Ref = make_ref(),
    Watch = fun
        (idle, {in, {'$gen_call', {Pid, _}, {wait, _}}}, _) -> Parent ! Ref, Pid;
        (Pid, {in, {released, _, _, {Pid, _}}}, _) -> Parent ! {released, Ref}, done;
        (State, _, _) -> State
    end,
    ok = sys:install(ledger_db, {Watch, idle}),
    try
        ok = zev_pool:run(ledger_db, fun(Db) ->
            {ok, Row} = ledger_account:current(Db, Identity),
            spawn_link(fun() -> Parent ! {Ref, ledger_live:authorized(Ctx)} end),
            receive Ref -> ok after 1000 -> error(expected_wait) end,
            {ok, _} = zev_store:update(Db, Row, #{generation => Generation + 1}),
            ok
        end),
        %% Verify the check acquired and released a connection before denying access.
        receive {released, Ref} -> ok after 1000 -> error(expected_checkout) end,
        receive {Ref, Allowed} -> ?assertNot(Allowed) after 1000 -> error(expected_denial) end
    after
        sys:remove(ledger_db, Watch)
    end,
    ?assert(ledger_live:authorized(Next)).

wait_for_database(0) -> error(database_timeout);
wait_for_database(N) ->
    case zev_pool:status(ledger_db) of
        {ok, #{idle := 1}} -> ok;
        _ -> timer:sleep(10), wait_for_database(N - 1)
    end.

journey(C) ->
    Login = #{~"email" => ~"local@ledger.test", ~"password" => ~"test password"},
    {Register, C1} = zev_test:get(C, ~"/register"),
    {#{status := 422}, Refused} = zev_test:submit(C1, zev_test:form(Register, ~"/register"), Login),
    {#{status := 303, headers := #{~"location" := ~"/login"}}, _} = zev_test:get(Refused, ~"/"),
    {Created, C2} = zev_test:submit(C1, zev_test:form(Register, ~"/register"),
                                    Login#{~"code" => ~"test-invitation-code"}),
    ?assertNotEqual(zev_test:cookies(C1), zev_test:cookies(C2)),
    {KeyPage, C3} = zev_test:follow(C2, Created, 1),
    {match, [Key]} = re:run(zev_test:body(KeyPage), ~S'<code\b[^>]*\sid="key"[^>]*>([^<]+)</code>',
                            [{capture, [1], binary}]),
    {Continue, C4} = zev_test:submit(C3, zev_test:form(KeyPage, ~"/recovery-key"), #{}),
    {Home, SignedIn} = zev_test:follow(C4, Continue, 1),
    MainForm = (zev_test:form(Home, ~"/"))#{action := ~"/main"},
    {#{status := 200}, C5} = zev_test:submit(SignedIn, MainForm, #{~"amount" => ~"101.02"}),
    {#{status := 409}, _} = zev_test:submit(C5, MainForm, #{~"amount" => ~"0"}),
    {#{status := 404}, _} = zev_test:get(C5, ~"/categories/999"),
    {#{status := 404}, _} = zev_test:get(C5, ~"/accounts/bad"),
    {Fresh, _} = zev_test:get(C5, ~"/"),
    New = (zev_test:form(Fresh, ~"/"))#{action := ~"/categories"},
    {#{status := 200}, _} = zev_test:submit(C5, New, category(~"Food", ~"20")),
    {#{status := 200} = Detail, _} = zev_test:get(C5, ~"/categories/1"),
    ?assertNotEqual(nomatch, binary:match(zev_test:body(Detail), ~"Opening balance")),
    {#{status := 303}, C6} = zev_test:submit(C5, zev_test:form(Home, ~"/logout"), #{}),
    {#{status := 303}, _} = zev_test:get(C5, ~"/"),
    {LoginPage, C7} = zev_test:get(C6, ~"/login"),
    {#{status := 422}, _} = zev_test:submit(C7, zev_test:form(LoginPage, ~"/login"),
                                             Login#{~"password" => ~"wrong"}),
    {SignedBackIn, C8} = zev_test:submit(C7, zev_test:form(LoginPage, ~"/login"), Login),
    {Saved, C9} = zev_test:follow(C8, SignedBackIn, 1),
    ?assertNotEqual(nomatch, binary:match(zev_test:body(Saved), ~"$101.02")),
    {Recovery, Other} = zev_test:get(C, ~"/recover"),
    Reset = Login#{~"key" => Key, ~"password" => ~"a new password"},
    {#{status := 303}, _} = zev_test:submit(Other, zev_test:form(Recovery, ~"/recover"), Reset),
    {#{status := 303}, _} = zev_test:get(C9, ~"/"),
    ?assertEqual({error, wrong_key}, ledger_account:reset(~"local@ledger.test", Key, ~"reused key")),
    ?assertEqual({error, wrong_login}, ledger_account:sign_in(~"local@ledger.test", ~"test password")),
    ?assertMatch({ok, _}, ledger_account:sign_in(~"LOCAL@ledger.test", ~"a new password")).

opening_balances_test() ->
    with_accounts(fun(Db, {Owner, _} = User, _) ->
        {ok, Login} = zev_store:get(Db, ledger_account, Owner),
        {ok, _} = zev_store:update(Db, Login, #{main_cents => 7500}),
        {ok, #{id := Id}} = zev_store:create(Db, ledger_category,
            #{owner_id => Owner, name => ~"Savings", icon => ~"bank", cents => 2500}),
        First = state(Db, User),
        ?assertMatch(#{main := 7500, total := 10000, banks := [#{cents := 10000}]}, First),
        ?assertEqual(First, state(Db, User)),
        ?assertMatch({ok, #{history := [#{cents := 2500}]}},
            ledger:read(Db, User, {category, integer_to_binary(Id), 10}, date()))
    end).

shared_categories_test() ->
    with_accounts(fun(Db, User, Other) ->
        ok = save(Db, User, main, #{~"amount" => ~"100"}),
        ok = save(Db, User, create_bank, #{~"name" => ~"Savings", ~"amount" => ~"50"}),
        ok = save(Db, User, create, category(~"Trip", ~"175")),
        #{main := -2500, total := 15000, banks := [_, #{id := Bank}] = Banks,
          categories := [#{id := Cat}]} = state(Db, User),
        ok = save(Db, User, transfer, transfer(Cat, ~"to_main", ~"200")),
        ?assertMatch(#{banks := Banks, main := 17500, categories := [#{cents := -2500}]}, state(Db, User)),
        Key = integer_to_binary(Bank),
        ?assertEqual({error, missing}, ledger:read(Db, Other, {bank, Key, 30}, date())),
        ?assertEqual({error, missing}, save(Db, Other, delete_bank, #{~"id" => Key})),
        ok = save(Db, User, edit_bank, #{~"id" => Key, ~"name" => ~"Cash", ~"amount" => ~"-150"}),
        ?assertMatch(#{total := -5000, main := -2500}, state(Db, User)),
        ok = save(Db, User, delete_bank, #{~"id" => Key}),
        ?assertMatch(#{total := 10000, main := 12500}, state(Db, User))
    end).

on_date(Db, User, Today, Action, Fields) ->
    {ok, #{revision := Revision}} = ledger:read(Db, User, home, Today),
    ledger:change(Db, User, Action, Fields#{~"revision" => Revision}, Today).

rule(Bank, Category, Amount) ->
    #{~"bank_id" => Bank, ~"category_id" => Category, ~"amount" => Amount,
      ~"frequency" => ~"biweekly", ~"due" => ~"2027-01-01"}.

catch_up_test() ->
    with_accounts(fun(Db, User, Other) ->
        Start = {2026,12,31},
        Trip = (category(~"Trip", ~"5"))#{~"goal" => ~"60", ~"policy" => ~"stop"},
        ok = on_date(Db, User, Start, create, Trip),
        {ok, #{banks := [#{id := B}], categories := [#{id := C}]}} = ledger:read(Db, User, home, Start),
        Bank = integer_to_binary(B),
        Cat = integer_to_binary(C),
        ?assertEqual({error, missing}, on_date(Db, Other, Start, schedule, rule(Bank, Cat, ~"1"))),
        ok = on_date(Db, User, Start, schedule, rule(Bank, Cat, ~"25")),
        ok = on_date(Db, User, Start, schedule, rule(Bank, <<>>, ~"100")),
        {ok, #{revision := Rev}} = ledger:read(Db, User, home, Start),
        End = {2027,1,30},
        ?assertEqual({error, conflict}, ledger:change(Db, User, main,
            #{~"amount" => ~"50", ~"revision" => Rev}, End)),
        Page = {category, Cat, 30},
        {ok, Result} = ledger:read(Db, User, Page, End),
        ?assertMatch(#{total := 30000, main := 24000, allocated := 6000,
            schedules := [#{category_id := null, due := {2027,2,12}}],
            history := [#{posted := {2027,1,29}, cents := 500},
                        #{posted := {2027,1,15}, cents := 2500},
                        #{posted := {2027,1,1}, cents := 2500}, #{cents := 500}]}, Result),
        ?assertEqual({ok, Result}, ledger:read(Db, User, Page, End)),
        ?assertMatch({ok, #{more := true, history := [#{cents := 10000}]}},
            ledger:read(Db, User, {bank, Bank, 1}, End))
    end).

continue_goal_test() ->
    with_accounts(fun(Db, User, _) ->
        Today = {2027,1,1},
        ok = on_date(Db, User, Today, create,
            (category(~"Travel", ~"0"))#{~"goal" => ~"10", ~"policy" => ~"continue"}),
        {ok, #{banks := [#{id := B}], categories := [#{id := C}]}} = ledger:read(Db, User, home, Today),
        F = rule(integer_to_binary(B), integer_to_binary(C), ~"25"),
        ok = on_date(Db, User, Today, schedule, F),
        {ok, #{main := -2500, schedules := [#{id := S, due := {2027,1,15}}]}} =
            ledger:read(Db, User, home, Today),
        Key = #{~"schedule_id" => integer_to_binary(S)},
        ok = on_date(Db, User, Today, cancel, Key),
        ?assertMatch({ok, #{main := -2500, schedules := []}}, ledger:read(Db, User, home, {2027,2,1}))
    end).

calendar_test() ->
    Monthly = #{frequency => ~"monthly", due => {2028,1,31}, anchor_day => 31},
    ?assertEqual({2028,2,29}, ledger_schedule:next(Monthly)),
    ?assertEqual({2028,3,31}, ledger_schedule:next(Monthly#{due := {2028,2,29}})),
    ?assertEqual({2029,2,28}, ledger_schedule:next(
        #{frequency => ~"yearly", due => {2028,2,29}, anchor_day => 29})),
    ?assertEqual({2027,1,1}, ledger_schedule:next(#{frequency => ~"weekly", due => {2026,12,25}})),
    Goal = #{goal => 1000, cents => 501, goal_date => {2027,1,4}, stop_at_goal => true},
    ?assertMatch(#{daily := ~"$1.67", percent := 50}, ledger_view:progress(Goal, {2027,1,1})),
    ?assertMatch(#{status := ~"Past due"}, ledger_view:progress(Goal, {2027,1,5})).

simultaneous_schedules_test() ->
    with_accounts(fun(Db, User, _) ->
        Start = {2026,12,31},
        ok = on_date(Db, User, Start, create_bank, #{~"name" => ~"Cash", ~"amount" => ~"50"}),
        ok = on_date(Db, User, Start, create,
            (category(~"Travel", ~"5"))#{~"goal" => ~"10", ~"policy" => ~"stop"}),
        {ok, #{banks := [#{id := First}, #{id := Second}], categories := [#{id := C}]}} =
            ledger:read(Db, User, home, Start),
        Cat = integer_to_binary(C),
        Bank = integer_to_binary(Second),
        ok = on_date(Db, User, Start, schedule, rule(Bank, Cat, ~"3")),
        ok = on_date(Db, User, Start, schedule, rule(integer_to_binary(First), Cat, ~"9")),
        ok = on_date(Db, User, Start, schedule, rule(Bank, Cat, ~"5")),
        ?assertEqual({error, linked}, on_date(Db, User, Start, delete_bank, #{~"id" => Bank})),
        {ok, #{main := 4000, total := 5000, schedules := [], history := Entries}} =
            ledger:read(Db, User, {category, Cat, 10}, {2027,1,1}),
        ?assertMatch([#{cents := 200, description := ~"From Main"},
                      #{cents := 300, description := ~"From Cash"}, #{cents := 500}], Entries),
        ok = on_date(Db, User, {2027,1,1}, delete, #{~"id" => Cat}),
        ?assertEqual({ok, []}, ledger_entry:history(Db, {category, C}, 10))
    end).

schedule_limits_test() ->
    with_accounts(fun(Db, User, _) ->
        Today = {2027,1,1},
        ok = on_date(Db, User, Today, main, #{~"amount" => ~"999999999"}),
        {ok, #{banks := [#{id := B}]}} = ledger:read(Db, User, home, Today),
        Deposit = rule(integer_to_binary(B), <<>>, ~"1"),
        ?assertEqual({error, invalid_schedule},
            on_date(Db, User, Today, schedule, Deposit#{~"due" := ~"2026-12-31"})),
        ok = on_date(Db, User, Today, schedule, Deposit),
        {ok, #{schedules := [#{id := S, paused := true}]}} = ledger:read(Db, User, home, Today),
        ok = on_date(Db, User, Today, schedule,
            Deposit#{~"schedule_id" => integer_to_binary(S), ~"amount" := ~".99"}),
        ?assertMatch({ok, #{total := 99999999999, schedules := [#{paused := false}]}},
            ledger:read(Db, User, home, Today))
    end).
