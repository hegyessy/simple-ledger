-module(ledger_web).
-export([home/1, change/2, error_response/1, message/1, read/2, page/1, save/3]).

home(Ctx) ->
    case zev_session:get(identity, Ctx, undefined) of
        undefined -> zev_http:redirect(~"/login");
        Identity ->
            case read(Identity, page(Ctx)) of
                {ok, State} ->
                    Error = zev_session:get(password_error, Ctx, false),
                    Page = zev:render(Ctx#{ledger => State}, ~"home",
                                      #{email => maps:get(email, State), password_error => Error}),
                    case Error of
                        false -> Page;
                        _ -> zev_session:delete(password_error, Page)
                    end;
                {error, missing} -> zev:render(Ctx, 404, ~"404", #{});
                {error, unauthorized} -> ledger_auth:logout(Ctx);
                _ -> zev:render(Ctx, 503, ~"unavailable", #{})
            end
    end.

page(#{params := #{~"id" := Id}}) -> {category, Id, 30};
page(#{params := #{~"bank_id" := Id}}) -> {bank, Id, 30};
page(_) -> home.

read(Identity, Page) ->
    zev_pool:run(ledger_db, fun(Db) -> ledger:read(Db, Identity, Page, date()) end).

save(Identity, Action, Fields) ->
    zev_pool:run(ledger_db, fun(Db) -> ledger:change(Db, Identity, Action, Fields) end).

change(Action, #{state := #{form := Form}, params := Params} = Ctx) ->
    Identity = zev_session:get(identity, Ctx, undefined),
    case save(Identity, Action, maps:merge(Form, Params)) of
        ok -> zev_http:json(#{ok => true});
        {error, Reason} -> error_response(Reason)
    end;
change(_, _) -> error_response(invalid_amount).

error_response(Reason) ->
    {Code, Message} = message(Reason),
    zev_http:json(Code, #{message => Message}).

message(unauthorized) -> {401, ~"Sign in again to continue."};
message(conflict) -> {409, ~"Your ledger has changed. Refresh to see the latest balances."};
message(missing) -> {404, ~"Item not found. Refresh your ledger."};
message(invalid_details) -> {422, ~"Enter a name of up to 36 characters."};
message(duplicate) -> {422, ~"That name is already in use."};
message(invalid_amount) -> {422, ~"Enter an amount with up to two decimal places."};
message(maximum) -> {422, ~"Each balance must stay within ±$999,999,999.99."};
message(positive_amount) -> {422, ~"Enter an amount greater than zero."};
message(invalid_direction) -> {422, ~"Choose a transfer direction."};
message(invalid_date) -> {422, ~"Choose a valid date."};
message(invalid_schedule) -> {422, ~"Choose a repeat interval and a date today or later."};
message(missing_goal) -> {422, ~"Enter a goal amount or clear the goal date."};
message(policy) -> {422, ~"Choose what happens when you reach your goal."};
message(reached) -> {422, ~"Goal reached. Edit the goal to continue transfers."};
message(last_bank) -> {422, ~"Keep at least one main account."};
message(linked) -> {422, ~"Change or remove the recurring transfers from this account first."};
message(wrong_password) -> {422, ~"Your current password is incorrect."};
message(busy) -> {503, ~"The app is busy. Try again in a moment."};
message(weak_password) -> {422, ~"Use at least 8 characters for your new password."};
message(_) -> {503, ~"Storage is unavailable. Refresh and check your balance before trying again."}.
