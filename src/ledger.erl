-module(ledger).
-export([read/2, change/4]).

read(Db, Identity) ->
    zev_store:snapshot(Db, fun(View) ->
        maybe
            {ok, Account, _, Rows} ?= load(View, Identity),
            {ok, #{email => maps:get(email, Account), revision => revision(Account),
                   main => maps:get(main_cents, Account),
                   categories => [maps:with([id, name, cents, icon], R) || R <- Rows]}}
        end
    end).

load(Db, Identity) ->
    maybe
        {ok, #{id := Id} = Account} ?= ledger_account:current(Db, Identity),
        Owned = zev_store:scope(Db, #{ledger_category => #{owner_id => Id}}),
        {ok, Rows} ?= zev_store:all(Owned, ledger_category, #{order_by => [{id, asc}]}),
        {ok, Account, Owned, Rows}
    end.

revision(#{'__meta__' := #{revision := Token}}) -> Token.

%% Every write, including a rename, advances the account revision. If either
%% side fails, Zev rolls back both the category change and the main balance.
change(Db, Identity, Action, Fields) ->
    zev_store:transaction(Db, fun(Tx) ->
        maybe
            {ok, Account, Owned, Rows} ?= load(Tx, Identity),
            true ?= revision(Account) =:= maps:get(~"revision", Fields, <<>>),
            Main = maps:get(main_cents, Account),
            {ok, NewMain} ?= apply_change(Action, Fields, Main, Owned, Rows),
            {ok, _} ?= zev_store:update(Tx, Account, #{main_cents => NewMain}),
            ok
        else
            false -> {error, conflict};
            Error -> Error
        end
    end).

apply_change(main, Fields, _, _, Rows) ->
    maybe
        {ok, Cents} ?= amount(Fields),
        case Cents + lists:sum([N || #{cents := N} <- Rows]) =< ledger_money:maximum() of
            true -> {ok, Cents};
            false -> {error, maximum}
        end
    end;
apply_change(create, Fields, Main, Db, Rows) ->
    save_category(new, Fields, Main, Db, Rows);
apply_change(Action, Fields, Main, Db, Rows) ->
    Id = maps:get(~"id", Fields, <<>>),
    case [R || #{id := N} = R <- Rows, integer_to_binary(N) =:= Id] of
        [] -> {error, missing};
        [#{cents := Balance} = Row] ->
            case Action of
                edit -> save_category(Row, Fields, Main + Balance, Db, Rows);
                delete ->
                    maybe
                        ok ?= zev_store:delete(Db, Row),
                        {ok, Main + Balance}
                    end;
                transfer -> transfer(Db, Row, Main, Fields)
            end
    end.

amount(Fields) -> ledger_money:parse(maps:get(~"amount", Fields, <<>>)).

save_category(Row, Fields, Available, Db, Rows) ->
    maybe
        {ok, Cents} ?= amount(Fields),
        true ?= Cents =< Available,
        {ok, Attrs} ?= details(Row, Fields, Rows),
        Patch = Attrs#{cents => Cents},
        {ok, _} ?= case Row of
            new -> zev_store:create(Db, ledger_category, Patch);
            _ -> zev_store:update(Db, Row, Patch)
        end,
        {ok, Available - Cents}
    else
        false -> {error, insufficient_main};
        Error -> Error
    end.

details(Row, Fields, Rows) ->
    Name = maps:get(~"name", Fields, <<>>),
    Icon = maps:get(~"icon", Fields, <<>>),
    maybe
        true ?= byte_size(Name) =< 256 andalso zev_model:valid(text, Name),
        Trimmed = string:trim(Name),
        true ?= string:length(Trimmed) >= 1 andalso string:length(Trimmed) =< 36,
        true ?= re:run(Trimmed, ~S"[\x00-\x1F\x7F]", [{capture, none}]) =:= nomatch,
        true ?= lists:member(Icon, ledger_category:icons()),
        OtherNames = [fold(N) || #{name := N} = R <- Rows, R =/= Row],
        case lists:member(fold(Trimmed), OtherNames) of
            true -> {error, duplicate};
            false -> {ok, #{name => Trimmed, icon => Icon}}
        end
    else
        false -> {error, invalid_details}
    end.

fold(Name) -> string:casefold(unicode:characters_to_nfc_binary(Name)).

transfer(Db, #{cents := Balance} = Row, Main, Fields) ->
    maybe
        {ok, Cents} ?= amount(Fields),
        {ok, Delta} ?= case maps:get(~"direction", Fields, <<>>) of
            _ when Cents =:= 0 -> {error, positive_amount};
            ~"to_category" when Cents > Main -> {error, insufficient_main};
            ~"to_main" when Cents > Balance -> {error, insufficient_category};
            ~"to_category" -> {ok, Cents};
            ~"to_main" -> {ok, -Cents};
            _ -> {error, invalid_direction}
        end,
        {ok, _} ?= zev_store:update(Db, Row, #{cents => Balance + Delta}),
        {ok, Main - Delta}
    end.
