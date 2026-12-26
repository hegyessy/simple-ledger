-module(ledger_money).
-export([parse/1, decimal/1, display/1, maximum/0]).

%% A ledger may contain up to $999,999,999.99 in total.
maximum() -> 99999999999.

parse(Value) when is_binary(Value), byte_size(Value) =< 16 ->
    case re:run(Value, ~S"^(?:[0-9]{1,9}(?:\.[0-9]{0,2})?|\.[0-9]{1,2})\z", [{capture, none}]) of
        match ->
            [Whole | Tail] = binary:split(Value, ~"."),
            Fraction = case Tail of [D] -> D; [] -> <<>> end,
            <<Pennies:2/binary, _/binary>> = <<Fraction/binary, "00">>,
            {ok, binary_to_integer(<<$0, Whole/binary, Pennies/binary>>)};
        nomatch -> {error, invalid_amount}
    end;
parse(_) -> {error, invalid_amount}.

decimal(Cents) ->
    iolist_to_binary([integer_to_binary(Cents div 100), fraction(Cents)]).

display(Cents) ->
    iolist_to_binary([$$, grouped(Cents div 100), fraction(Cents)]).

fraction(Cents) -> [$., $0 + (Cents div 10 rem 10), $0 + (Cents rem 10)].

grouped(Dollars) when Dollars < 1000 -> integer_to_binary(Dollars);
grouped(Dollars) ->
    [grouped(Dollars div 1000), $,, io_lib:format("~3..0B", [Dollars rem 1000])].
