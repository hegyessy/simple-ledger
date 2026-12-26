-module(ledger_category).
-behaviour(zev_model).
-export([schema/0, icons/0]).

schema() ->
    #{table => categories,
      fields => #{owner_id => #{type => integer, required => true, references => ledger_account},
                  name => #{type => text, required => true},
                  icon => #{type => text, required => true},
                  goal => integer, goal_date => date,
                  stop_at_goal => #{type => boolean, required => true, default => true},
                  cents => #{type => integer, required => true}},
      indexes => [#{on => [owner_id, id]}]}.

icons() ->
    [~"cart", ~"home", ~"food", ~"car", ~"plane", ~"heart",
     ~"bag", ~"bolt", ~"music", ~"gift", ~"bank", ~"tag"].
