-module(ledger_bank).
-behaviour(zev_model).
-export([schema/0]).

schema() ->
    #{table => banks,
      fields => #{owner_id => #{type => integer, required => true, references => ledger_account},
                  name => #{type => text, required => true},
                  cents => #{type => integer, required => true}},
      indexes => [#{on => [owner_id, id]}]}.
