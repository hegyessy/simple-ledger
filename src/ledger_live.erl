-module(ledger_live).
-behaviour(zev_live).
-export([authorized/1, mount/1, render/1, handle_event/3]).

authorized(Ctx) ->
    authorized(zev_session:get(identity, Ctx, undefined), 5).

%% A transiently busy pool during a live access check would end the stream.
authorized(Identity, Retries) ->
    case zev_pool:run(ledger_db, fun(Db) -> ledger_account:current(Db, Identity) end) of
        {ok, _} -> true;
        {error, busy} when Retries > 0 ->
            timer:sleep(10),
            authorized(Identity, Retries - 1);
        _ -> false
    end.

mount(Ctx) ->
    Identity = zev_session:get(identity, Ctx, undefined),
    Page = ledger_web:page(Ctx),
    Ledger = case Ctx of
        #{ledger := Initial} -> Initial;
        _ ->
            {ok, Current} = ledger_web:read(Identity, Page),
            Current
    end,
    {ok, #{ctx => maps:with([view, state, assets], Ctx), identity => Identity,
           page => Page, ledger => Ledger, sheet => #{}}}.

render(#{ctx := Ctx, ledger := Ledger, sheet := Sheet}) ->
    Data = maps:merge(ledger_view:data(Ledger), Sheet),
    zev_view:content(zev_view:fragment(Ctx, ~"ledger/body", Data, #{})).

handle_event(~"open", #{~"panel" := ~"new"}, State) ->
    editor(category, #{icon => ~"cart", cents => 0, value => <<>>}, State);
handle_event(~"open", #{~"panel" := ~"bank"}, State) ->
    editor(bank, #{cents => 0, value => <<>>}, State);
handle_event(~"open", #{~"panel" := ~"edit"}, #{page := {Kind, _, _}, ledger := L} = State) ->
    editor(Kind, ledger_view:detail(L), State);
handle_event(~"open", #{~"panel" := ~"transfer"}, #{ledger := #{categories := [First | _] = Cats} = L} = State) ->
    Selected = case L of
        #{detail := {category, _}} -> ledger_view:detail(L);
        _ -> First
    end,
    Rows = [R#{selected => Id =:= maps:get(id, Selected)} || #{id := Id} = R <- Cats],
    open(#{transfer => true, choices => Rows, note => transfer_note(L, Selected, #{})}, State);
handle_event(~"open", #{~"schedule" := Key}, #{ledger := #{detail := Target} = L} = State) ->
    case Key of
        ~"new" -> schedule(#{frequency => ~"biweekly", date => ledger_schedule:iso(maps:get(today, L))}, State);
        _ ->
            Rows = [S || S <- maps:get(schedules, L), ledger_schedule:target(S) =:= Target],
            case ledger:find(Key, Rows) of
                {ok, Rule} -> schedule(ledger_view:schedule(Rule, L), State);
                _ -> {ok, State}
            end
    end;
handle_event(~"open", #{~"panel" := ~"more"}, #{page := {Kind, Id, Limit}} = State) ->
    refresh({Kind, Id, Limit + 30}, State);
handle_event(~"allocation", Fields, #{ledger := #{main := Main}, sheet := #{editor := Row}} = State) ->
    preview(allocation_note(Main, maps:get(cents, Row), cents(Fields)), State);
handle_event(~"preview", #{~"category" := Id} = F, #{ledger := L, sheet := #{transfer := true}} = State) ->
    case ledger:find(Id, maps:get(categories, L)) of
        {ok, Row} -> preview(transfer_note(L, Row, F), State);
        _ -> {ok, State}
    end;
handle_event(~"transfer", #{~"category" := Id} = F, #{sheet := #{transfer := true}} = State) ->
    save(transfer, F#{~"id" => Id}, State);
handle_event(~"editor", F, #{sheet := #{editor := Row, editing_category := Cat}} = State) ->
    case {Cat, maps:find(id, Row)} of
        {true, error} -> save(create, F, State);
        {false, error} -> save(create_bank, F, State);
        {true, {ok, Id}} -> save(edit, F#{~"id" => integer_to_binary(Id)}, State);
        {false, {ok, Id}} -> save(edit_bank, F#{~"id" => integer_to_binary(Id)}, State)
    end;
handle_event(~"delete", F, #{sheet := #{editor := #{id := Id}, editing_category := Cat}} = State) ->
    Action = case Cat of true -> delete; false -> delete_bank end,
    save(Action, F#{~"id" => integer_to_binary(Id)}, State);
handle_event(~"schedule", F, #{sheet := #{rule := Rule}, page := {Kind, Id, _}} = State) ->
    Fields = case Kind of
        bank -> F#{~"bank_id" => Id, ~"category_id" => <<>>};
        category -> F#{~"category_id" => Id}
    end,
    Key = case maps:find(id, Rule) of {ok, N} -> integer_to_binary(N); error -> <<>> end,
    save(schedule, Fields#{~"schedule_id" => Key}, State);
handle_event(~"cancel", F, #{sheet := #{rule := #{id := Id}}} = State) ->
    save(cancel, F#{~"schedule_id" => integer_to_binary(Id)}, State);
handle_event(_, _, State) -> {ok, State}.

open(Sheet, State) ->
    {ok, State#{sheet := Sheet#{key => erlang:unique_integer([positive])}}}.

editor(Kind, #{cents := Balance} = Row, #{ledger := #{main := Main, banks := Banks}} = State) ->
    Icons = [#{value => I, label => string:titlecase(I), checked => I =:= maps:get(icon, Row, none)}
             || I <- ledger_category:icons()],
    Title = case Kind of bank -> ~"Account"; category -> ~"Category" end,
    open(#{editor => Row, editing_category => Kind =:= category, title => Title,
           removable => maps:is_key(id, Row) andalso (Kind =:= category orelse length(Banks) > 1),
           icons => Icons, note => allocation_note(Main, Balance, Balance)}, State).

schedule(Rule, #{ledger := #{banks := Banks}} = State) ->
    Options = [B#{selected => maps:get(bank_id, Rule, none) =:= maps:get(id, B)} || B <- Banks],
    Repeat = [#{value => F, label => Label, selected => F =:= maps:get(frequency, Rule)}
              || {F, Label} <- ledger_schedule:intervals()],
    open(#{rule => Rule, sources => Options, intervals => Repeat}, State).

preview(Note, #{sheet := Sheet} = State) ->
    {ok, State#{sheet := Sheet#{note := Note}}}.

save(Action, Fields, #{identity := Identity, page := Page} = State) ->
    Result = case lists:all(fun is_binary/1, maps:values(Fields)) of
        true -> ledger_web:save(Identity, Action, normalize(Action, Fields));
        false -> {error, invalid_details}
    end,
    case Result of
        ok when Action =:= delete; Action =:= delete_bank ->
            {ok, State#{sheet := #{deleted => true}}};
        ok -> refresh(Page, State);
        {error, Reason} -> failure(Reason, State)
    end.

refresh(Page, #{identity := Identity} = State) ->
    case ledger_web:read(Identity, Page) of
        {ok, Current} -> {ok, State#{ledger := Current, sheet := #{}, page := Page}};
        {error, Reason} -> failure(Reason, State)
    end.

failure(Reason, #{sheet := Sheet} = State) ->
    {Code, Message} = ledger_web:message(Reason),
    Refresh = lists:member(Code, [401, 404, 409, 503]),
    {ok, State#{sheet := Sheet#{error => Message, refresh => Refresh}}}.

normalize(Action, #{~"amount" := Value} = Fields) ->
    case string:trim(Value) of
        <<>> when Action =:= create; Action =:= create_bank -> Fields#{~"amount" := ~"0"};
        Trimmed -> Fields#{~"amount" := Trimmed}
    end;
normalize(_, Fields) -> Fields.

cents(Fields) ->
    case ledger_money:parse(maps:get(~"amount", Fields, <<>>)) of
        {ok, Amount} -> Amount;
        _ -> 0
    end.

allocation_note(Main, Balance, Amount) ->
    iolist_to_binary([~"Safe to Spend after saving: ", ledger_money:display(Main + Balance - Amount)]).

transfer_note(#{main := Main}, #{name := Name, cents := Balance}, Fields) ->
    Amount = max(0, cents(Fields)),
    Delta = case maps:get(~"direction", Fields, ~"to_category") of
        ~"to_main" -> -Amount;
        _ -> Amount
    end,
    iolist_to_binary([~"Safe to Spend: ", ledger_money:display(Main - Delta), ~" · ",
                      Name, ~": ", ledger_money:display(Balance + Delta)]).
