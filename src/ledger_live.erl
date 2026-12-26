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
    %% The HTTP handler already checked storage. A new connection needs a fresh revision.
    Ledger = case Ctx of
        #{ledger := Initial} -> Initial;
        _ ->
            {ok, Current} = ledger_web:read(Identity),
            Current
    end,
    {ok, #{ctx => maps:with([view, state, assets], Ctx), identity => Identity,
           ledger => Ledger, sheet => #{}}}.

render(#{ctx := Ctx, ledger := #{main := Main, categories := Rows} = Ledger, sheet := Sheet}) ->
    Sum = lists:sum([N || #{cents := N} <- Rows]),
    Data = Ledger#{main_display => ledger_money:display(Main),
                   main_value => ledger_money:decimal(Main),
                   allocated => ledger_money:display(Sum),
                   total => ledger_money:display(Main + Sum),
                   funded => Main > 0, has_categories => Rows =/= [],
                   categories => [category(R) || R <- Rows]},
    zev_view:content(zev_view:fragment(Ctx, ~"ledger/body", maps:merge(Data, Sheet), #{})).

category(#{cents := N} = Row) ->
    Row#{display => ledger_money:display(N), value => ledger_money:decimal(N)}.

handle_event(~"open", #{~"panel" := ~"main"}, State) ->
    open(#{balance => true}, State);
handle_event(~"open", #{~"panel" := ~"transfer"}, #{ledger := Ledger} = State) ->
    Note = case maps:get(categories, Ledger) of
        [] -> <<>>;
        [First | _] -> transfer_note(Ledger, First, #{})
    end,
    open(#{transfer => true, note => Note}, State);
handle_event(~"open", #{~"panel" := ~"new"}, State) ->
    editor(#{icon => ~"cart", cents => 0}, State);
handle_event(~"open", #{~"edit" := Id}, #{ledger := Ledger} = State) ->
    case find_category(Id, Ledger) of
        [Row] -> editor(category(Row), State);
        [] -> {ok, State}
    end;
handle_event(~"allocation", Fields, #{ledger := #{main := Main}, sheet := #{editor := Row}} = State) ->
    preview(allocation_note(Main, maps:get(cents, Row), cents(Fields)), State);
handle_event(~"preview", #{~"category" := Id} = Fields, #{ledger := Ledger, sheet := #{transfer := true}} = State) ->
    case find_category(Id, Ledger) of
        [Row] -> preview(transfer_note(Ledger, Row, Fields), State);
        [] -> {ok, State}
    end;
handle_event(~"balance", Fields, #{sheet := #{balance := true}} = State) ->
    save(main, Fields, State);
handle_event(~"transfer", #{~"category" := Id} = Fields, #{sheet := #{transfer := true}} = State) ->
    save(transfer, Fields#{~"id" => Id}, State);
handle_event(~"category", Fields, #{sheet := #{editor := #{id := Id}}} = State) ->
    save(edit, Fields#{~"id" => integer_to_binary(Id)}, State);
handle_event(~"category", Fields, #{sheet := #{editor := _}} = State) ->
    save(create, Fields, State);
handle_event(~"delete", Fields, #{sheet := #{editor := #{id := Id}}} = State) ->
    save(delete, Fields#{~"id" => integer_to_binary(Id)}, State);
handle_event(_, _, State) ->
    {ok, State}.

find_category(Id, #{categories := Rows}) ->
    [Row || #{id := N} = Row <- Rows, integer_to_binary(N) =:= Id].

%% A new form identity discards drafts from a previously dismissed sheet.
open(Sheet, State) ->
    {ok, State#{sheet := Sheet#{key => erlang:unique_integer([positive])}}}.

editor(#{icon := Selected, cents := Balance} = Row, #{ledger := #{main := Main}} = State) ->
    Icons = [#{value => I, label => string:titlecase(I), checked => I =:= Selected}
             || I <- ledger_category:icons()],
    open(#{editor => Row, icons => Icons, note => allocation_note(Main, Balance, Balance)}, State).

preview(Note, #{sheet := Sheet} = State) ->
    {ok, State#{sheet := Sheet#{note := Note}}}.

save(Action, Fields, #{identity := Identity, sheet := Sheet} = State) ->
    %% Live events can contain repeated values or uploads. The ledger accepts text only.
    Result = case lists:all(fun is_binary/1, maps:values(Fields)) of
        true -> ledger_web:save(Identity, Action, normalize(Action, Fields));
        false -> {error, invalid_details}
    end,
    case Result of
        ok ->
            {ok, Current} = ledger_web:read(Identity),
            {ok, State#{ledger := Current, sheet := #{}}};
        {error, Reason} ->
            {Code, Message} = ledger_web:message(Reason),
            Refresh = lists:member(Code, [401, 404, 409, 503]),
            {ok, State#{sheet := Sheet#{error => Message, refresh => Refresh}}}
    end.

normalize(Action, #{~"amount" := Value} = Fields) ->
    case string:trim(Value) of
        <<>> when Action =:= create -> Fields#{~"amount" := ~"0"};
        Trimmed -> Fields#{~"amount" := Trimmed}
    end;
normalize(_, Fields) -> Fields.

cents(Fields) ->
    case ledger_money:parse(maps:get(~"amount", Fields, <<>>)) of
        {ok, Amount} -> Amount;
        _ -> 0
    end.

allocation_note(Main, Balance, Amount) ->
    Delta = Amount - Balance,
    if
        Delta > Main ->
            iolist_to_binary([~"You can allocate up to ", ledger_money:display(Main + Balance),
                              ~" to this category."]);
        Delta =:= 0 -> available(Main, ~"Main");
        true ->
            Direction = case Delta > 0 of true -> ~" from Main. "; false -> ~" back to Main. " end,
            iolist_to_binary([ledger_money:display(abs(Delta)), Direction,
                              ~"Main will have ", ledger_money:display(Main - Delta), $.])
    end.

transfer_note(#{main := Main}, #{name := Name, cents := Balance}, Fields) ->
    Amount = cents(Fields),
    {Available, Source, Delta} = case maps:get(~"direction", Fields, ~"to_category") of
        ~"to_main" -> {Balance, Name, -Amount};
        _ -> {Main, ~"Main", Amount}
    end,
    case Amount > 0 andalso Amount =< Available of
        true -> iolist_to_binary([~"After transfer, Main will have ", ledger_money:display(Main - Delta),
                                  ~" and ", Name, ~" will have ", ledger_money:display(Balance + Delta), $.]);
        false -> available(Available, Source)
    end.

available(Amount, Source) ->
    iolist_to_binary([ledger_money:display(Amount), ~" available in ", Source, $.]).
