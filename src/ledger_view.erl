-module(ledger_view).
-export([data/1, detail/1, schedule/2, progress/2]).

data(#{main := Safe, total := Total, allocated := Allocated, banks := Banks,
       categories := Cats, today := Today, schedules := Rules} = Ledger) ->
    Common = #{revision => maps:get(revision, Ledger), today => ledger_schedule:iso(Today),
               safe => ledger_money:display(Safe), negative => Safe < 0,
               total => ledger_money:display(Total), total_negative => Total < 0,
               allocated => ledger_money:display(Allocated), allocated_negative => Allocated < 0,
               has_categories => Cats =/= []},
    case Ledger of
        #{detail := {Kind, _} = Target, history := History, more := More} ->
            Relevant = [schedule(S, Ledger) || S <- Rules, ledger_schedule:target(S) =:= Target],
            Common#{detail => detail(Ledger), Kind => true, rules => Relevant,
                    activity => [entry(E) || E <- History], more => More};
        _ ->
            Common#{home => true, accounts => [item(B, Today) || B <- Banks],
                    categories => [item(C, Today) || C <- Cats],
                    paused => lists:any(fun(#{paused := P}) -> P end, Rules)}
    end.

detail(#{detail := {Kind, Id}, today := Today} = Ledger) ->
    item(row(Kind, Id, Ledger), Today).

row(bank, Id, #{banks := Banks}) -> lookup(Id, Banks);
row(category, Id, #{categories := Cats}) -> lookup(Id, Cats).

lookup(Id, Rows) ->
    [Row] = [R || #{id := I} = R <- Rows, I =:= Id],
    Row.

item(#{cents := N} = Row, Today) ->
    Base = Row#{display => ledger_money:display(N), value => ledger_money:decimal(N),
                negative => N < 0},
    case Row of
        #{icon := _} -> Base#{savings => progress(Row, Today)};
        _ -> Base#{icon => ~"bank"}
    end.

progress(#{goal := null}, _) -> false;
progress(#{goal := G, cents := N, goal_date := Date, stop_at_goal := Stop}, Today) ->
    Base = #{target => ledger_money:display(G), value => ledger_money:decimal(G),
             stop => Stop, percent => max(0, min(100, N * 100 div G)),
             complete => N >= G, stopped => Stop andalso N >= G},
    case Date of
        null -> Base;
        _ ->
            Dated = Base#{date => ledger_schedule:iso(Date), deadline => pretty(Date)},
            Days = calendar:date_to_gregorian_days(Date) - calendar:date_to_gregorian_days(Today),
            if
                N >= G -> Dated;
                Days > 0 -> Dated#{daily => ledger_money:display((G - N + Days - 1) div Days)};
                Days =:= 0 -> Dated#{status => ~"Due today"};
                true -> Dated#{status => ~"Past due"}
            end
    end.

schedule(#{bank_id := B, frequency := F, due := D, cents := N} = Rule, Ledger) ->
    #{name := Name} = row(bank, B, Ledger),
    {Kind, Id} = ledger_schedule:target(Rule),
    Amount = ledger_schedule:amount(row(Kind, Id, Ledger), N),
    Weekday = element(calendar:day_of_the_week(D), {~"Mon",~"Tue",~"Wed",~"Thu",~"Fri",~"Sat",~"Sun"}),
    Rule#{source => Name, date => ledger_schedule:iso(D), next => <<Weekday/binary, ", ", (pretty(D))/binary>>,
          repeat => proplists:get_value(F, ledger_schedule:intervals()),
          value => ledger_money:decimal(N), display => ledger_money:display(Amount)}.

entry(#{cents := N, posted := D} = Row) ->
    Amount = ledger_money:display(N),
    Signed = case N > 0 of true -> <<"+", Amount/binary>>; false -> Amount end,
    Row#{display => Signed, date => pretty(D), negative => N < 0}.

pretty({Y, M, D}) ->
    Month = element(M, {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"}),
    iolist_to_binary(io_lib:format("~s ~B, ~B", [Month, D, Y])).
