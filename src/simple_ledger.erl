-module(simple_ledger).
-behaviour(zev_app).
-export([routes/0, config/0, database/0, children/0]).

routes() ->
    Ledger = #{~"ledger" => #{module => ledger_live, authorize => fun ledger_live:authorized/1}},
    Home = zev_live:components(Ledger, [
        {get, ~"/", fun ledger_web:home/1},
        {get, ~"/accounts/:bank_id", fun ledger_web:home/1},
        {get, ~"/categories/:id", fun ledger_web:home/1},
        {post, ~"/categories/:id", fun(C) -> ledger_web:change(edit, C) end}
    ]),
    zev_web:group([zev:browser()], Home ++ [
        {get, ~"/login", fun ledger_auth:login/1},
        {post, ~"/login", fun ledger_auth:login/1},
        {get, ~"/register", fun ledger_auth:register/1},
        {post, ~"/register", fun ledger_auth:register/1},
        {get, ~"/recover", fun ledger_auth:recover/1},
        {post, ~"/recover", fun ledger_auth:recover/1},
        {get, ~"/recovery-key", fun ledger_auth:key/1},
        {post, ~"/recovery-key", fun ledger_auth:key/1},
        {post, ~"/logout", fun ledger_auth:logout/1}
    ]) ++ zev_web:group([zev:browser(#{errors => json})], [
        {post, ~"/password", fun ledger_auth:password/1},
        {post, ~"/main", fun(C) -> ledger_web:change(main, C) end},
        {post, ~"/categories", fun(C) -> ledger_web:change(create, C) end},
        {post, ~"/categories/:id/delete", fun(C) -> ledger_web:change(delete, C) end},
        {post, ~"/transfer", fun(C) -> ledger_web:change(transfer, C) end}
    ]).

config() ->
    {ok, Ip} = inet:parse_address(os:getenv("BIND_IP", "127.0.0.1")),
    #{static => #{include => [fun zev_live:assets/0]}, ip => Ip,
      sessions => #{store => memory, origin => development},
      views => #{layout => ~"layouts/site"}, error_handler => #{404 => ~"404"}}.

database() ->
    {zev_store, #{models => [ledger_account, ledger_bank, ledger_category, ledger_schedule, ledger_entry],
                  database => os:getenv("ZEV_DATABASE", "data/ledger.sqlite3")}}.

children() ->
    ok = ledger_signup:warn_if_closed(),
    {zev_store, Options} = database(),
    [zev_pool:child_spec(ledger_db, Options), ledger_guard:child_spec()].
