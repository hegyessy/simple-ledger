-module(ledger_signup).
-export([invite_only/0, allowed/2]).

%% The form and ledger_auth:field/2 must accept the longest code allowed here.
-define(MIN_CODE_BYTES, 16).
-define(MAX_CODE_BYTES, 128).

%% Only `zev server` sets this flag, so a release is invite-only by default.
-spec invite_only() -> boolean().
invite_only() ->
    application:get_env(zev, development_server, false) =/= true.

-spec allowed(Email :: binary(), Code :: binary()) -> boolean().
allowed(Email, Code) ->
    case invite_only() of
        false -> true;
        true -> invited(Email, Code, emails(setting("SIGNUP_EMAILS")), string:trim(setting("SIGNUP_CODE")))
    end.

invited(Email, Code, [_ | _] = Emails, Expected)
        when byte_size(Expected) >= ?MIN_CODE_BYTES, byte_size(Expected) =< ?MAX_CODE_BYTES ->
    Listed = case ledger_account:address(Email) of
        {ok, Address} -> lists:member(Address, Emails);
        _ -> false
    end,
    Matches = crypto:hash_equals(digest(Expected), digest(string:trim(Code))),
    Listed and Matches;
invited(_, _, _, _) ->
    logger:warning("Sign-up is closed. Set SIGNUP_EMAILS and a SIGNUP_CODE of ~B to ~B bytes.",
                   [?MIN_CODE_BYTES, ?MAX_CODE_BYTES]),
    false.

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
