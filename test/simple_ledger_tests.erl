-module(simple_ledger_tests).
-include_lib("eunit/include/eunit.hrl").

money_test() ->
    [?assertEqual({ok, Cents}, ledger_money:parse(Text))
        || {Text, Cents} <- [{~"0", 0}, {~".09", 9}, {~"2.2", 220}, {~"10.27", 1027},
                             {~"999999999.99", ledger_money:maximum()}]],
    [?assertEqual({error, invalid_amount}, ledger_money:parse(Text))
        || Text <- [<<>>, ~".", ~"-1", ~"5.006", ~"1e3", ~"NaN", ~"1,000", ~"1000000000"]],
    ?assertEqual(~"$1,007,003.05", ledger_money:display(100700305)),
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
        ?assertMatch(#{main := 5, categories := [#{cents := 1000}]}, state(Db, User))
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
                {create, category(~"Food", ~"75.01"), insufficient_main},
                {edit, (category(~"Food", ~"100.01"))#{~"id" => integer_to_binary(Id)}, insufficient_main},
                {main, #{~"amount" => ~"999999999.99"}, maximum},
                {main, #{~"amount" => ~"-5"}, invalid_amount},
                {transfer, transfer(Id, ~"to_main", ~"25.01"), insufficient_category},
                {transfer, transfer(Id, ~"to_category", ~"75.01"), insufficient_main},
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
    Row = #{id => 7, name => ~"Food", cents => 2500, icon => ~"cart"},
    Ledger = #{main => 7500, categories => [Row]},
    Initial = #{ledger => Ledger, sheet => #{}},
    {ok, Editor} = ledger_live:handle_event(~"open", #{~"edit" => ~"7"}, Initial),
    {ok, Lower} = ledger_live:handle_event(~"allocation", #{~"amount" => ~"20.01"}, Editor),
    ?assertMatch(#{sheet := #{note := ~"$4.99 back to Main. Main will have $79.99."}}, Lower),
    {ok, Over} = ledger_live:handle_event(~"allocation", #{~"amount" => ~"100.01"}, Editor),
    ?assertMatch(#{sheet := #{note := ~"You can allocate up to $100.00 to this category."}}, Over),
    {ok, Transfer} = ledger_live:handle_event(~"open", #{~"panel" => ~"transfer"}, Initial),
    Fields = #{~"category" => ~"7", ~"direction" => ~"to_main", ~"amount" => ~".01"},
    {ok, Preview} = ledger_live:handle_event(~"preview", Fields, Transfer),
    ?assertMatch(#{ledger := Ledger, sheet := #{note :=
        ~"After transfer, Main will have $75.01 and Food will have $24.99."}}, Preview),
    ?assertEqual({ok, Transfer},
        ledger_live:handle_event(~"preview", Fields#{~"category" := ~"8"}, Transfer)).

pages_test() ->
    zev_test:with_app(simple_ledger, #{}, fun(C) ->
        {#{status := 303, headers := #{~"location" := ~"/login"}}, C1} = zev_test:get(C, ~"/"),
        {Page, C2} = zev_test:get(C1, ~"/login"),
        Login = zev_test:form(Page, ~"/login"),
        {#{status := 403}, _} = zev_test:submit(C2, Login, #{~"csrf" => ~"bad"}),
        {#{status := 404}, _} = zev_test:get(C2, ~"/missing")
    end).

account_flow_test_() -> {timeout, 15, fun account_flow/0}.

account_flow() ->
    {zev_store, Options} = simple_ledger:database(),
    File = filename:join("_build", "test-" ++ binary_to_list(binary:encode_hex(
        crypto:strong_rand_bytes(12))) ++ ".sqlite3"),
    {ok, Store} = zev_store:open(File, maps:get(models, Options)),
    ok = zev_store:migrate(Store),
    ok = zev_store:close(Store),
    {ok, Pool} = zev_pool:start_link(ledger_db, fun() -> Options#{database => File} end),
    try
        wait_for_database(100),
        live_access_during_read(),
        zev_test:with_app(simple_ledger, #{}, fun journey/1)
    after
        gen_server:stop(Pool),
        file:delete(File)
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
    Stale = #{zev_session => #{snapshot => #{data => #{identity => {Id, Generation + 1}}}}},
    ?assertNot(ledger_live:authorized(Stale)).

wait_for_database(0) -> error(database_timeout);
wait_for_database(N) ->
    case zev_pool:status(ledger_db) of
        {ok, #{idle := 1}} -> ok;
        _ -> timer:sleep(10), wait_for_database(N - 1)
    end.

journey(C) ->
    Login = #{~"email" => ~"local@ledger.test", ~"password" => ~"test password"},
    {Register, C1} = zev_test:get(C, ~"/register"),
    {Created, C2} = zev_test:submit(C1, zev_test:form(Register, ~"/register"), Login),
    ?assertNotEqual(zev_test:cookies(C1), zev_test:cookies(C2)),
    {KeyPage, C3} = zev_test:follow(C2, Created, 1),
    {match, [Key]} = re:run(zev_test:body(KeyPage), ~S'<code\b[^>]*\sid="key"[^>]*>([^<]+)</code>',
                            [{capture, [1], binary}]),
    {Continue, C4} = zev_test:submit(C3, zev_test:form(KeyPage, ~"/recovery-key"), #{}),
    {Home, SignedIn} = zev_test:follow(C4, Continue, 1),
    MainForm = zev_test:form(Home, ~"/main"),
    {#{status := 200}, C5} = zev_test:submit(SignedIn, MainForm, #{~"amount" => ~"101.02"}),
    {#{status := 409}, _} = zev_test:submit(C5, MainForm, #{~"amount" => ~"0"}),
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
