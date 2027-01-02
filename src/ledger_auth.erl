-module(ledger_auth).
-export([login/1, register/1, recover/1, key/1, logout/1, password/1]).

login(Ctx) -> screen(login, Ctx).
register(Ctx) -> screen(register, Ctx).
recover(Ctx) -> screen(recover, Ctx).

screen(Mode, Ctx) ->
    case {zev_session:get(identity, Ctx, undefined), maps:get(state, Ctx)} of
        {undefined, #{form := Fields}} ->
            Email = field(~"email", Fields),
            Password = field(~"password", Fields),
            Result = case Mode of
                login -> ledger_guard:sign_in(Email, fun() -> ledger_account:sign_in(Email, Password) end);
                register -> create(Email, Password, field(~"code", Fields));
                recover ->
                    RecoveryKey = field(~"key", Fields),
                    ledger_guard:work(fun() ->
                        maybe
                            {ok, _, _} = Reset ?= ledger_account:reset(Email, RecoveryKey, Password),
                            ok = ledger_guard:forget(Email),
                            Reset
                        end
                    end)
            end,
            case Result of
                {ok, Identity} ->
                    zev_session:renew(#{identity => Identity}, zev_http:redirect(~"/"));
                {ok, Identity, Key} ->
                    with_key(Identity, Key, zev_http:redirect(~"/recovery-key"));
                {error, Reason} ->
                    {Status, Message} = message(Reason),
                    page(Ctx, Mode, Status, #{error => Message, email => Email})
            end;
        {undefined, _} -> page(Ctx, Mode, 200, #{});
        _ -> zev_http:redirect(~"/")
    end.

create(Email, Password, Code) ->
    maybe
        ok ?= ledger_signup:check(Email, Code),
        ledger_guard:work(fun() -> ledger_account:create(Email, Password) end)
    end.

field(Name, Fields) ->
    Value = maps:get(Name, Fields, <<>>),
    case byte_size(Value) =< 512 andalso zev_model:valid(text, Value) of
        true -> Value;
        false -> <<>>
    end.

page(Ctx, Mode, Status, Data) ->
    Access = case Mode of register -> ledger_signup:access(); _ -> open end,
    zev:render(Ctx, Status, ~"auth", Data#{Mode => true, action => atom_to_binary(Mode),
        invite => is_tuple(Access), closed => Access =:= closed}).

message(wrong_login) -> {422, ~"The email or password is incorrect."};
message(throttled) -> {429, ~"Too many attempts. Wait 15 minutes, or reset your password with your recovery key."};
message(busy) -> {503, ~"The app is busy. Try again in a moment."};
message(not_invited) -> {422, ~"Sign-up is by invitation only. Check your email and invitation code."};
message(signup_closed) -> {503, ~"Sign-up is closed right now."};
message(invalid_email) -> {422, ~"Enter a valid email address."};
message(unique) -> {422, ~"This email is already registered. Try signing in."};
message(weak_password) -> {422, ~"Use at least 8 characters for your password."};
message(wrong_key) -> {422, ~"The email or recovery key is incorrect."};
message(_) -> {503, ~"Couldn’t access your account. Please try again."}.

password(#{state := #{form := Fields}} = Ctx) ->
    Result = ledger_guard:work(fun() ->
        ledger_account:change_password(zev_session:get(identity, Ctx, undefined),
            field(~"current", Fields), field(~"password", Fields))
    end),
    case {Result, maps:get(~"response", Fields, undefined)} of
        {{ok, Identity, Key}, ~"page"} ->
            with_key(Identity, Key, zev_http:redirect(~"/recovery-key"));
        {{error, Reason}, ~"page"} ->
            {_, Message} = ledger_web:message(Reason),
            zev_session:put(password_error, Message, zev_http:redirect(~"/"));
        {{ok, Identity, Key}, _} ->
            with_key(Identity, Key, zev_http:json(#{location => ~"/recovery-key"}));
        {{error, Reason}, _} -> ledger_web:error_response(Reason)
    end;
password(_) -> ledger_web:error_response(unauthorized).

with_key(Identity, Key, Response) ->
    zev_session:renew(#{identity => Identity, key => Key}, Response).

key(#{state := #{form := _}}) ->
    zev_session:delete(key, zev_http:redirect(~"/"));
key(Ctx) ->
    case zev_session:get(key, Ctx, undefined) of
        undefined -> zev_http:redirect(~"/");
        Value -> zev:render(Ctx, ~"key", #{key => Value})
    end.

logout(_) -> zev_session:clear(zev_http:redirect(~"/login")).
