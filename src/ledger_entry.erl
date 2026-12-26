-module(ledger_entry).
-behaviour(zev_model).
-export([schema/0, record/5, history/3]).

%% Keep a snapshot of the description even if a funding account is renamed.
schema() ->
    #{table => entries,
      fields => #{owner_id => #{type => integer, required => true, references => ledger_account},
                  kind => #{type => text, required => true},
                  target_id => #{type => integer, required => true},
                  posted => #{type => date, required => true},
                  description => #{type => text, required => true},
                  cents => #{type => integer, required => true}},
      indexes => [#{on => [owner_id, kind, target_id, posted, id]}]}.

record(Db, {Kind, Id}, Date, Description, Delta) ->
    maybe
        {ok, _} ?= zev_store:create(Db, ?MODULE,
            #{kind => atom_to_binary(Kind), target_id => Id, posted => Date,
              description => Description, cents => Delta}),
        ok
    end.

history(Db, {Kind, Id}, Limit) ->
    zev_store:all(Db, ?MODULE, #{where => #{kind => atom_to_binary(Kind), target_id => Id},
        order_by => [{posted, desc}, {id, desc}], limit => Limit}).
