-module(ledger_account).
-behaviour(zev_model).
-export([schema/0, create/2, sign_in/2, reset/3, change_password/3, current/2, address/1]).

schema() ->
    #{table => accounts, fields => #{
        email => #{type => text, unique => true, required => true},
        credential => #{type => text, required => true},
        recovery_hash => #{type => text, required => true},
        generation => #{type => integer, required => true, default => 1},
        main_cents => #{type => integer, required => true, default => 0}}}.

create(Email, Password) ->
    maybe
        {ok, Address} ?= address(Email),
        {ok, Credentials, Key} ?= credentials(Password),
        {ok, Row} ?= zev_pool:run(ledger_db, fun(Db) ->
            zev_store:create(Db, ?MODULE, Credentials#{email => Address})
        end),
        ok = ledger_guard:forget(Address),
        {ok, identity(Row), Key}
    end.

%% Only this pair enters the session. Resetting a password retires all
%% existing sessions, including sessions in other browsers.
identity(#{id := Id, generation := Generation}) -> {Id, Generation}.

current(Db, {Id, Generation}) ->
    case zev_store:get(Db, ?MODULE, Id) of
        {ok, #{generation := Generation}} = Result -> Result;
        {error, _} = Error -> Error;
        _ -> {error, unauthorized}
    end;
current(_, _) -> {error, unauthorized}.

sign_in(Email, Password) ->
    case find(Email) of
        {ok, Row} ->
            case verify(Password, Row) of
                true -> {ok, identity(Row)};
                false -> {error, wrong_login};
                Busy -> Busy
            end;
        not_found ->
            maybe
                {ok, _} ?= derive(Password, <<0:128>>),
                {error, wrong_login}
            end;
        Error -> Error
    end.

reset(Email, Key, NewPassword) ->
    case find(Email) of
        {ok, #{recovery_hash := Hash} = Row} ->
            case crypto:hash_equals(Hash, recovery_hash(Key)) of
                true -> replace(Row, NewPassword);
                false -> {error, wrong_key}
            end;
        not_found -> {error, wrong_key};
        Error -> Error
    end.

change_password(Identity, Password, NewPassword) ->
    maybe
        {ok, Row} ?= zev_pool:run(ledger_db, fun(Db) -> current(Db, Identity) end),
        case verify(Password, Row) of
            true -> replace(Row, NewPassword);
            false -> {error, wrong_password};
            Busy -> Busy
        end
    end.

replace(#{generation := Gen, email := Address} = Row, Password) ->
    maybe
        {ok, Fields, Key} ?= credentials(Password),
        {ok, Updated} ?= zev_pool:run(ledger_db, fun(Db) ->
            zev_store:update(Db, Row, Fields#{generation => Gen + 1})
        end),
        ok = ledger_guard:forget(Address),
        {ok, identity(Updated), Key}
    end.

find(Email) ->
    case address(Email) of
        {ok, Address} ->
            zev_pool:run(ledger_db, fun(Db) ->
                case zev_store:all(Db, ?MODULE, #{where => #{email => Address}}) of
                    {ok, [Row]} -> {ok, Row};
                    {ok, []} -> not_found;
                    Error -> Error
                end
            end);
        _ -> not_found
    end.

address(Email) when byte_size(Email) =< 254 ->
    case zev_model:valid(text, Email) andalso
         re:run(string:trim(Email), ~S"^[^@\s]+@[^@\s]+\.[^@\s]+\z", [{capture, none}]) =:= match of
        true -> {ok, string:casefold(string:trim(Email))};
        false -> {error, invalid_email}
    end;
address(_) -> {error, invalid_email}.

%% Hash passwords outside the pool lease. Recovery keys are random 128-bit
%% secrets. Only their digest is stored after the user dismisses the key.
credentials(Password) ->
    case byte_size(Password) =< 512 andalso zev_model:valid(text, Password)
         andalso string:length(Password) >= 8 andalso string:trim(Password) =/= <<>> of
        true ->
            Salt = crypto:strong_rand_bytes(16),
            maybe
                {ok, Hash} ?= derive(Password, Salt),
                Encoded = base64:encode(<<Salt/binary, Hash/binary>>),
                Key = iolist_to_binary(lists:join($-, [binary:encode_hex(B)
                     || <<B:4/binary>> <= crypto:strong_rand_bytes(16)])),
                {ok, #{credential => <<"pbkdf2-sha256$600000$", Encoded/binary>>,
                       recovery_hash => recovery_hash(Key)}, Key}
            end;
        false -> {error, weak_password}
    end.

verify(Password, #{credential := <<"pbkdf2-sha256$600000$", Encoded/binary>>})
        when byte_size(Password) =< 512 ->
    <<Salt:16/binary, Expected:32/binary>> = base64:decode(Encoded),
    maybe
        {ok, Hash} ?= derive(Password, Salt),
        crypto:hash_equals(Expected, Hash)
    end;
verify(_, _) -> false.

derive(Password, Salt) ->
    ledger_guard:hash(fun() -> crypto:pbkdf2_hmac(sha256, Password, Salt, 600000, 32) end).

recovery_hash(Key) ->
    Hex = << <<C>> || <<C>> <= Key, C =/= $-, C =/= $\s >>,
    binary:encode_hex(crypto:hash(sha256, string:uppercase(Hex))).
