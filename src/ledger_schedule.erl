-module(ledger_schedule).
-behaviour(zev_model).
-export([schema/0, intervals/0, due/2, amount/2, next/1, target/1, parse_date/1, iso/1]).

%% A null category denotes a deposit. A transfer only changes the category.
schema() ->
    #{table => schedules,
      fields => #{owner_id => #{type => integer, required => true, references => ledger_account},
                  bank_id => #{type => integer, required => true, references => ledger_bank},
                  category_id => #{type => integer, references => ledger_category},
                  cents => #{type => integer, required => true},
                  frequency => #{type => text, required => true},
                  anchor_day => #{type => integer, required => true},
                  due => #{type => date, required => true},
                  paused => #{type => boolean, required => true, default => false}},
      indexes => [#{on => [owner_id, due, id]}]}.

intervals() -> [{~"weekly", ~"Weekly"}, {~"biweekly", ~"Every 2 weeks"},
                {~"monthly", ~"Monthly"}, {~"yearly", ~"Yearly"}].

target(#{category_id := null, bank_id := Id}) -> {bank, Id};
target(#{category_id := Id}) -> {category, Id}.

%% Process oldest dates first, deposits before transfers, then creation order.
due(Rows, Today) ->
    lists:sort([{D, C =/= null, Id, S} ||
        #{id := Id, category_id := C, due := D, paused := false} = S <- Rows, D =< Today]).

amount(#{goal := G, stop_at_goal := true, cents := Balance}, N) when is_integer(G) ->
    min(N, max(0, G - Balance));
amount(_, N) -> N.

next(#{frequency := ~"weekly", due := Date}) -> add_days(Date, 7);
next(#{frequency := ~"biweekly", due := Date}) -> add_days(Date, 14);
next(#{frequency := F, due := {Y, M, _}, anchor_day := D}) ->
    %% Clamp short months without letting February shift subsequent dates.
    {Year, Month} = case {F, M} of
        {~"yearly", _} -> {Y + 1, M};
        {~"monthly", 12} -> {Y + 1, 1};
        {~"monthly", _} -> {Y, M + 1}
    end,
    {Year, Month, min(D, calendar:last_day_of_the_month(Year, Month))}.

add_days(Date, N) ->
    calendar:gregorian_days_to_date(calendar:date_to_gregorian_days(Date) + N).

parse_date(Text) ->
    case zev_iso8601:parse(date, Text) of
        {ok, Date} -> {ok, Date};
        error -> {error, invalid_date}
    end.

iso(null) -> <<>>;
iso(Date) -> zev_iso8601:format(Date).
