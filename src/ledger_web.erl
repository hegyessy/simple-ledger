-module(ledger_web).
-export([home/1, change/2, error_response/1]).

home(Ctx) ->
    case zev_session:get(identity, Ctx, undefined) of
        undefined -> zev_http:redirect(~"/login");
        Identity ->
            case zev_pool:run(ledger_db, fun(Db) -> ledger:read(Db, Identity) end) of
                {ok, State} -> zev:render(Ctx, ~"home", presentation(State));
                {error, unauthorized} -> ledger_auth:logout(Ctx);
                _ -> zev:render(Ctx, 503, ~"unavailable", #{})
            end
    end.

presentation(#{main := Main, categories := Rows} = State) ->
    Sum = lists:sum([N || #{cents := N} <- Rows]),
    State#{main_display => ledger_money:display(Main),
           main_value => ledger_money:decimal(Main),
           allocated => ledger_money:display(Sum),
           total => ledger_money:display(Main + Sum),
           funded => Main > 0, has_categories => Rows =/= [],
           icons => [#{value => I, label => string:titlecase(I)} || I <- ledger_category:icons()],
           categories => [R#{display => ledger_money:display(N),
                              value => ledger_money:decimal(N)} || #{cents := N} = R <- Rows]}.

change(Action, #{state := #{form := Form}, params := Params} = Ctx) ->
    Identity = zev_session:get(identity, Ctx, undefined),
    case zev_pool:run(ledger_db, fun(Db) ->
        ledger:change(Db, Identity, Action, maps:merge(Form, Params))
    end) of
        ok -> zev_http:json(#{ok => true});
        {error, Reason} -> error_response(Reason)
    end;
change(_, _) -> error_response(invalid_amount).

error_response(Reason) ->
    {Code, Message} = message(Reason),
    zev_http:json(Code, #{message => Message}).

message(unauthorized) -> {401, ~"Sign in again to continue."};
message(conflict) -> {409, ~"Your ledger changed in another tab. Refresh to see the latest balances."};
message(missing) -> {404, ~"Category not found. Refresh your ledger."};
message(invalid_details) -> {422, ~"Choose an icon and enter a name of up to 36 characters."};
message(duplicate) -> {422, ~"You already have a category with this name."};
message(invalid_amount) -> {422, ~"Enter a nonnegative amount with up to two decimal places."};
message(maximum) -> {422, ~"Your total balance cannot exceed $999,999,999.99."};
message(positive_amount) -> {422, ~"Enter an amount greater than zero."};
message(invalid_direction) -> {422, ~"Choose a transfer direction."};
message(insufficient_main) -> {422, ~"There isn’t enough money in your main account."};
message(insufficient_category) -> {422, ~"There isn’t enough money in this category."};
message(wrong_password) -> {422, ~"Your current password is incorrect."};
message(weak_password) -> {422, ~"Use at least 8 characters for your new password."};
message(_) -> {503, ~"Storage is unavailable. Refresh and check your balance before trying again."}.
