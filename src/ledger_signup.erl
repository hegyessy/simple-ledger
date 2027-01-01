-module(ledger_signup).
-export([invite_only/0, check/2]).

%% Every code allowed here must survive the form's single-line, 128-character input.
-define(CODE, ~S"^[ -~]{16,128}\z").

%% Only `zev server` sets this flag, so a release is invite-only by default.
-spec invite_only() -> boolean().
invite_only() ->
    application:get_env(zev, development_server, false) =/= true.

-spec check(Email :: binary(), Code :: binary()) -> ok | {error, not_invited | signup_closed}.
check(Email, Code) ->
    case invite_only() of
        false -> ok;
        true ->
            Expected = string:trim(setting("SIGNUP_CODE")),
            case {emails(setting("SIGNUP_EMAILS")), re:run(Expected, ?CODE, [{capture, none}])} of
                {[_ | _] = Emails, match} -> invited(Email, Code, Emails, Expected);
                _ ->
                    logger:warning("Sign-up is closed. Set SIGNUP_EMAILS and a SIGNUP_CODE "
                                   "of 16 to 128 plain characters."),
                    {error, signup_closed}
            end
    end.

invited(Email, Code, Emails, Expected) ->
    Listed = case ledger_account:address(Email) of
        {ok, Address} -> lists:member(Address, Emails);
        _ -> false
    end,
    Matches = crypto:hash_equals(digest(Expected), digest(string:trim(Code))),
    case Listed and Matches of
        true -> ok;
        false -> {error, not_invited}
    end.

emails(Text) ->
    [Address || Part <- binary:split(Text, ~",", [global]),
                {ok, Address} <- [ledger_account:address(Part)]].

%% hash_equals needs inputs of equal length.
digest(Code) -> crypto:hash(sha256, Code).

setting(Name) ->
    case unicode:characters_to_binary(os:getenv(Name, "")) of
        Value when is_binary(Value) -> Value;
        _ -> <<>>
    end.
