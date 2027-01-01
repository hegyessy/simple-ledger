-module(ledger_signup).
-export([access/0, check/2, warn_if_closed/0]).

%% Every code allowed here must survive the form's single-line, 128-character input.
-define(CODE, ~S"^[!-~]{16,128}\z").

%% Only `zev server` sets this flag, so a release is invite-only by default.
-spec access() -> open | closed | {invite, Emails :: [binary()], Code :: binary()}.
access() ->
    case application:get_env(zev, development_server, false) of
        true -> open;
        _ ->
            Code = setting("SIGNUP_CODE"),
            case {emails(setting("SIGNUP_EMAILS")), re:run(Code, ?CODE, [{capture, none}])} of
                {[_ | _] = Emails, match} -> {invite, Emails, Code};
                _ -> closed
            end
    end.

-spec warn_if_closed() -> ok.
warn_if_closed() ->
    case access() of
        closed -> logger:warning("Sign-up is closed. Set SIGNUP_EMAILS and a SIGNUP_CODE "
                                 "of 16 to 128 letters, numbers or symbols, without spaces.");
        _ -> ok
    end.

-spec check(Email :: binary(), Code :: binary()) -> ok | {error, not_invited | signup_closed}.
check(Email, Code) ->
    case access() of
        open -> ok;
        closed -> {error, signup_closed};
        {invite, Emails, Expected} -> invited(Email, Code, Emails, Expected)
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
                {ok, Address} <- [ledger_account:address(string:trim(Part))]].

%% hash_equals needs inputs of equal length.
digest(Code) -> crypto:hash(sha256, Code).

setting(Name) ->
    case unicode:characters_to_binary(os:getenv(Name, "")) of
        Value when is_binary(Value) -> Value;
        _ -> <<>>
    end.
