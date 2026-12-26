-module(ledger).
-export([read/2, read/4, change/4, change/5, find/2]).

read(Db, Identity) -> read(Db, Identity, home, date()).

%% The date is local to the machine hosting this local web app.
%% A schedule's cursor and its postings commit in the same transaction.
read(Db, Identity, Page, Today) ->
    zev_store:transaction(Db, fun(Tx) ->
        maybe
            {ok, Account} ?= ledger_account:current(Tx, Identity),
            Owned = scope(Tx, Account),
            {ok, State} ?= load(Owned),
            {ok, Current, Updated} ?= prepare(Tx, Owned, Account, State, Today),
            view(Owned, Current, Updated, Page, Today)
        end
    end).

scope(Db, #{id := Id}) ->
    zev_store:scope(Db, #{M => #{owner_id => Id}
        || M <- [ledger_bank, ledger_category, ledger_schedule, ledger_entry]}).

load(Db) ->
    maybe
        {ok, Banks} ?= zev_store:all(Db, ledger_bank, #{order_by => [{id, asc}]}),
        {ok, Cats} ?= zev_store:all(Db, ledger_category, #{order_by => [{id, asc}]}),
        {ok, Schedules} ?= zev_store:all(Db, ledger_schedule, #{order_by => [{due, asc}, {id, asc}]}),
        {ok, #{bank => Banks, category => Cats, schedules => Schedules}}
    end.

%% The last bank cannot be removed. Its absence identifies a new or legacy
%% ledger. The old main_cents excluded funds already assigned to categories.
prepare(Tx, Db, Account, #{bank := [], category := Cats}, Today) ->
    Opening = maps:get(main_cents, Account) + sum(Cats),
    maybe
        ok ?= create(Db, bank, #{name => ~"Main", cents => Opening}, Today),
        ok ?= openings(Db, Cats, Today),
        finish(Tx, Db, Account)
    end;
prepare(Tx, Db, Account, State, Today) ->
    case ledger_schedule:due(maps:get(schedules, State), Today) of
        [] -> {ok, Account, State};
        Pending ->
            maybe
                ok ?= post_due(Db, Pending, Today),
                finish(Tx, Db, Account)
            end
    end.

openings(_, [], _) -> ok;
openings(Db, [#{id := Id, cents := N} | Rest], Today) ->
    maybe
        ok ?= ledger_entry:record(Db, {category, Id}, Today, ~"Opening balance", N),
        openings(Db, Rest, Today)
    end.

finish(Tx, Db, Account) ->
    maybe
        {ok, Updated} ?= bump(Tx, Account),
        {ok, State} ?= load(Db),
        {ok, Updated, State}
    end.

%% Even a rename must invalidate forms based on the previous ledger.
bump(Tx, Account) -> zev_store:update(Tx, Account, #{main_cents => 0}).
revision(#{'__meta__' := #{revision := Token}}) -> Token.
sum(Rows) -> lists:sum([N || #{cents := N} <- Rows]).

view(Db, Account, #{bank := Banks, category := Cats, schedules := Schedules}, Page, Today) ->
    Total = sum(Banks),
    Allocated = sum(Cats),
    Public = fun(Rows) -> [maps:without(['__meta__', owner_id], R) || R <- Rows] end,
    State = #{email => maps:get(email, Account), revision => revision(Account),
              main => Total - Allocated, total => Total, allocated => Allocated,
              banks => Public(Banks), categories => Public(Cats),
              schedules => Public(Schedules), today => Today},
    case Page of
        home -> {ok, State};
        {Kind, Id, Limit} ->
            Rows = case Kind of bank -> Banks; category -> Cats end,
            maybe
                {ok, #{id := Key}} ?= find(Id, Rows),
                {ok, History} ?= ledger_entry:history(Db, {Kind, Key}, Limit + 1),
                {ok, State#{detail => {Kind, Key}, history => Public(lists:sublist(History, Limit)),
                            more => length(History) > Limit}}
            end
    end.

find(Id, Rows) ->
    case [R || #{id := N} = R <- Rows, integer_to_binary(N) =:= Id] of
        [Row] -> {ok, Row};
        [] -> {error, missing}
    end.

change(Db, Identity, Action, Fields) -> change(Db, Identity, Action, Fields, date()).

change(Db, Identity, Action, Fields, Today) ->
    zev_store:transaction(Db, fun(Tx) ->
        maybe
            {ok, Account} ?= ledger_account:current(Tx, Identity),
            true ?= revision(Account) =:= field(~"revision", Fields),
            Owned = scope(Tx, Account),
            {ok, State} ?= load(Owned),
            %% A form left open overnight must see today's postings first.
            [] ?= ledger_schedule:due(maps:get(schedules, State), Today),
            ok ?= apply_change(Action, Fields, Owned, State, Today),
            {ok, _} ?= bump(Tx, Account),
            ok
        else
            false -> {error, conflict};
            [_ | _] -> {error, conflict};
            Error -> Error
        end
    end).

field(Key, Fields) -> maps:get(Key, Fields, <<>>).
amount(Fields) -> ledger_money:parse(field(~"amount", Fields)).

positive(Text) ->
    case ledger_money:parse(Text) of
        {ok, N} when N =< 0 -> {error, positive_amount};
        Result -> Result
    end.

apply_change(main, F, Db, #{bank := [Row]}, Today) ->
    maybe
        {ok, N} ?= amount(F),
        adjust(Db, bank, Row, #{cents => N}, Today)
    end;
apply_change(main, _, _, _, _) -> {error, missing};
apply_change(create, F, Db, State, Today) -> save(category, new, F, Db, State, Today);
apply_change(create_bank, F, Db, State, Today) -> save(bank, new, F, Db, State, Today);
apply_change(schedule, F, Db, State, Today) ->
    save_schedule(Db, State, F, Today);
apply_change(cancel, F, Db, State, _) ->
    maybe
        {ok, Row} ?= find(field(~"schedule_id", F), maps:get(schedules, State)),
        zev_store:delete(Db, Row)
    end;
apply_change(Action, F, Db, State, Today) ->
    Kind = case Action of edit_bank -> bank; delete_bank -> bank; _ -> category end,
    maybe
        {ok, Row} ?= find(field(~"id", F), maps:get(Kind, State)),
        case Action of
            transfer -> transfer(Db, Row, F, Today);
            delete -> remove(Db, category, Row, State);
            delete_bank -> remove(Db, bank, Row, State);
            edit -> save(category, Row, F, Db, State, Today);
            edit_bank -> save(bank, Row, F, Db, State, Today)
        end
    end.

save(Kind, Row, F, Db, State, Today) ->
    maybe
        {ok, Name} ?= name(Row, field(~"name", F), maps:get(Kind, State)),
        {ok, N} ?= amount(F),
        {ok, Details} ?= details(Kind, F),
        Patch = Details#{name => Name, cents => N},
        case Row of
            new -> create(Db, Kind, Patch, Today);
            _ -> adjust(Db, Kind, Row, Patch, Today)
        end
    end.

name(Row, Input, Rows) ->
    maybe
        true ?= byte_size(Input) =< 256 andalso zev_model:valid(text, Input),
        Name = string:trim(Input),
        true ?= string:length(Name) >= 1 andalso string:length(Name) =< 36,
        true ?= re:run(Name, ~S"[\x00-\x1F\x7F]", [{capture, none}]) =:= nomatch,
        OtherNames = [fold(N) || #{name := N} = R <- Rows, R =/= Row],
        case lists:member(fold(Name), OtherNames) of
            true -> {error, duplicate};
            false -> {ok, Name}
        end
    else
        false -> {error, invalid_details}
    end.

fold(Name) -> string:casefold(unicode:characters_to_nfc_binary(Name)).

details(bank, _) -> {ok, #{}};
details(category, F) ->
    Icon = field(~"icon", F),
    maybe
        true ?= lists:member(Icon, ledger_category:icons()),
        {ok, Goal} ?= goal(field(~"goal", F), field(~"goal_date", F), field(~"policy", F)),
        {ok, Goal#{icon => Icon}}
    else
        false -> {error, invalid_details};
        Error -> Error
    end.

goal(<<>>, <<>>, _) -> {ok, #{goal => null, goal_date => null, stop_at_goal => true}};
goal(<<>>, _, _) -> {error, missing_goal};
goal(Amount, Date, Policy) ->
    maybe
        {ok, N} ?= positive(Amount),
        {ok, Target} ?= case Date of <<>> -> {ok, null}; _ -> ledger_schedule:parse_date(Date) end,
        true ?= lists:member(Policy, [~"stop", ~"continue"]),
        {ok, #{goal => N, goal_date => Target, stop_at_goal => Policy =:= ~"stop"}}
    else
        false -> {error, policy};
        Error -> Error
    end.

create(Db, Kind, #{cents := N} = Fields, Today) ->
    Model = case Kind of bank -> ledger_bank; category -> ledger_category end,
    maybe
        {ok, #{id := Id}} ?= zev_store:create(Db, Model, Fields),
        ledger_entry:record(Db, {Kind, Id}, Today, ~"Opening balance", N)
    end.

adjust(Db, Kind, #{cents := Before} = Row, #{cents := After} = Patch, Today) ->
    update(Db, Kind, Row, Patch, Today, ~"Balance adjustment", After - Before).

update(Db, Kind, #{id := Id} = Row, Patch, Date, Label, Delta) ->
    maybe
        {ok, Updated} ?= zev_store:update(Db, Row, Patch),
        ok ?= case Delta of
            0 -> ok;
            _ -> ledger_entry:record(Db, {Kind, Id}, Date, Label, Delta)
        end,
        case reached(Updated) of
            true -> stop_transfers(Db, Id);
            false -> ok
        end
    end.

reached(#{goal := G, stop_at_goal := true, cents := N}) when is_integer(G) -> N >= G;
reached(_) -> false.

stop_transfers(Db, Id) ->
    maybe
        {ok, Rows} ?= zev_store:all(Db, ledger_schedule, #{where => #{category_id => Id}}),
        delete_rows(Db, Rows)
    end.

delete_history(Db, Target) ->
    maybe
        {ok, Entries} ?= ledger_entry:history(Db, Target, 100),
        ok ?= delete_rows(Db, Entries),
        case length(Entries) of
            100 -> delete_history(Db, Target);
            _ -> ok
        end
    end.

delete_rows(_, []) -> ok;
delete_rows(Db, [Row | Rest]) ->
    maybe
        ok ?= zev_store:delete(Db, Row),
        delete_rows(Db, Rest)
    end.

remove(Db, category, #{id := Id} = Row, _) ->
    maybe
        ok ?= stop_transfers(Db, Id),
        ok ?= delete_history(Db, {category, Id}),
        zev_store:delete(Db, Row)
    end;
remove(_, bank, _, #{bank := [_]}) -> {error, last_bank};
remove(Db, bank, #{id := Id} = Row, #{schedules := Schedules}) ->
    Linked = [S || #{bank_id := B} = S <- Schedules, B =:= Id],
    case lists:any(fun(#{category_id := C}) -> C =/= null end, Linked) of
        true -> {error, linked};
        false ->
            maybe
                ok ?= delete_rows(Db, Linked),
                ok ?= delete_history(Db, {bank, Id}),
                zev_store:delete(Db, Row)
            end
    end.

transfer(Db, #{cents := Balance} = Row, Fields, Today) ->
    maybe
        {ok, Cents} ?= positive(field(~"amount", Fields)),
        {ok, Delta, Label} ?= case field(~"direction", Fields) of
            ~"to_category" -> {ok, Cents, ~"From Safe to Spend"};
            ~"to_main" -> {ok, -Cents, ~"To Safe to Spend"};
            _ -> {error, invalid_direction}
        end,
        true ?= abs(Balance + Delta) =< ledger_money:maximum(),
        update(Db, category, Row, #{cents => Balance + Delta}, Today, Label, Delta)
    else
        false -> {error, maximum};
        Error -> Error
    end.

save_schedule(Db, State, F, Today) ->
    Frequency = field(~"frequency", F),
    maybe
        {ok, #{id := Bank}} ?= find(field(~"bank_id", F), maps:get(bank, State)),
        {ok, Category} ?= destination(field(~"category_id", F), State),
        {ok, Cents} ?= positive(field(~"amount", F)),
        {ok, {_, _, Day} = Date} ?= ledger_schedule:parse_date(field(~"due", F)),
        true ?= Date >= Today andalso lists:keymember(Frequency, 1, ledger_schedule:intervals()),
        Patch = #{bank_id => Bank, category_id => Category, cents => Cents, frequency => Frequency,
                  anchor_day => Day, due => Date, paused => false},
        {ok, Saved} ?= upsert_schedule(Db, State, field(~"schedule_id", F), Patch),
        post_due(Db, ledger_schedule:due([Saved], Today), Today)
    else
        false -> {error, invalid_schedule};
        Error -> Error
    end.

destination(<<>>, _) -> {ok, null};
destination(Id, #{category := Cats}) ->
    maybe
        {ok, Row} ?= find(Id, Cats),
        case reached(Row) of
            true -> {error, reached};
            false -> {ok, maps:get(id, Row)}
        end
    end.

upsert_schedule(Db, _, <<>>, Patch) -> zev_store:create(Db, ledger_schedule, Patch);
upsert_schedule(Db, #{schedules := Rows}, Id, Patch) ->
    maybe
        {ok, Row} ?= find(Id, Rows),
        true ?= ledger_schedule:target(Row) =:= ledger_schedule:target(Patch),
        Changes = case maps:with([due, frequency], Row) =:= maps:with([due, frequency], Patch) of
            true -> maps:remove(anchor_day, Patch);
            false -> Patch
        end,
        zev_store:update(Db, Row, Changes)
    else
        false -> {error, missing};
        Error -> Error
    end.

post_due(_, [], _) -> ok;
post_due(Db, [{_, _, _, S} | _], Today) ->
    %% Re-query after each occurrence. Reaching a goal can stop several schedules.
    maybe
        {ok, Row, Label} ?= posting(Db, S),
        ok ?= post(Db, S, Row, Label),
        {ok, Rows} ?= zev_store:all(Db, ledger_schedule,
            #{where => [{due, lte, Today}, {paused, eq, false}]}),
        post_due(Db, ledger_schedule:due(Rows, Today), Today)
    end.

posting(Db, #{bank_id := B, category_id := C}) ->
    maybe
        {ok, #{name := Name} = Bank} ?= zev_store:get(Db, ledger_bank, B),
        case C of
            null -> {ok, Bank, ~"Recurring deposit"};
            _ ->
                maybe
                    {ok, Row} ?= zev_store:get(Db, ledger_category, C),
                    {ok, Row, <<"From ", Name/binary>>}
                end
        end
    end.

post(Db, #{due := Date, cents := N} = S, #{cents := Balance} = Row, Label) ->
    Delta = ledger_schedule:amount(Row, N),
    {Kind, _} = ledger_schedule:target(S),
    case Balance + Delta > ledger_money:maximum() of
        true ->
            %% Keep the ledger accessible so the user can correct the schedule.
            maybe
                {ok, _} ?= zev_store:update(Db, S, #{paused => true}),
                ok
            end;
        false ->
            maybe
                {ok, _} ?= zev_store:update(Db, S, #{due => ledger_schedule:next(S)}),
                update(Db, Kind, Row, #{cents => Balance + Delta}, Date, Label, Delta)
            end
    end.
