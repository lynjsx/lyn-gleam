%% The process of `lyngl lsp` that checks open files in the background (lyn_lsp_ffi): it writes the diagnostics of the last
%% text of each file only, in order, one check at a time, and goes on after a check that fails or takes too long.
-module(lyn_lsp_checker_test).

-include_lib("eunit/include/eunit.hrl").

%% Starts a checker whose check of a text writes "Uri:Text;" (after Text's number of milliseconds if it starts with
%% "sleep"; "boom" raises), runs Steps, and returns what it wrote.
run(Timeout, Steps) ->
    Io = lyn_test_ffi:fake_stdio(<<>>),
    Before = group_leader(),
    group_leader(Io, self()),
    Me = self(),
    try
        Check = fun(Uri, Text) ->
            Me ! {checked, Uri, Text},
            case Text of
                <<"sleep", Ms/binary>> -> timer:sleep(binary_to_integer(Ms));
                <<"boom">> -> error(boom);
                _ -> ok
            end,
            <<Uri/binary, ":", Text/binary, ";">>
        end,
        nil = lyn_lsp_ffi:start(Check, fun(Uri) -> <<"clear:", Uri/binary, ";">> end, Timeout),
        Steps(),
        nil = lyn_lsp_ffi:wait_idle(10000),
        exit(whereis(lyn_lsp_checker), kill),
        lyn_test_ffi:stdio_contents(Io)
    after
        group_leader(Before, self())
    end.

checks() ->
    receive {checked, U, T} -> [{U, T} | checks()] after 0 -> [] end.

only_the_last_text_of_a_change_is_checked_test() ->
    checks(),
    Out = run(5000, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"1">>, 100),
        lyn_lsp_ffi:check(<<"a">>, <<"2">>, 100),
        lyn_lsp_ffi:check(<<"a">>, <<"3">>, 100)
    end),
    ?assertEqual(<<"a:3;">>, Out),
    ?assertEqual([{<<"a">>, <<"3">>}], checks()).

a_result_for_an_older_text_is_dropped_test() ->
    Out = run(5000, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"sleep300">>, 0),
        timer:sleep(50),
        % (checked while the first one runs)
        lyn_lsp_ffi:check(<<"a">>, <<"new">>, 0)
    end),
    ?assertEqual(<<"a:new;">>, Out).

files_are_checked_one_at_a_time_in_the_order_they_came_test() ->
    Out = run(5000, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"sleep100">>, 0),
        lyn_lsp_ffi:check(<<"b">>, <<"x">>, 0),
        lyn_lsp_ffi:check(<<"c">>, <<"y">>, 0)
    end),
    ?assertEqual(<<"a:sleep100;b:x;c:y;">>, Out).

closing_a_file_clears_it_and_drops_its_check_test() ->
    Out = run(5000, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"sleep200">>, 0),
        lyn_lsp_ffi:check(<<"b">>, <<"later">>, 5000),
        timer:sleep(50),
        lyn_lsp_ffi:close(<<"a">>),
        lyn_lsp_ffi:close(<<"b">>),
        % (a file that was never opened)
        lyn_lsp_ffi:close(<<"c">>)
    end),
    ?assertEqual(<<"clear:a;clear:b;clear:c;">>, Out).

a_check_that_takes_too_long_is_stopped_and_the_next_one_runs_test() ->
    Out = run(100, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"sleep5000">>, 0),
        lyn_lsp_ffi:check(<<"b">>, <<"x">>, 0)
    end),
    ?assertEqual(<<"b:x;">>, Out).

a_check_that_fails_writes_nothing_and_the_next_one_runs_test() ->
    Out = run(5000, fun() ->
        lyn_lsp_ffi:check(<<"a">>, <<"boom">>, 0),
        timer:sleep(50),
        lyn_lsp_ffi:check(<<"a">>, <<"fixed">>, 0),
        lyn_lsp_checker ! something_else,
        % (the time of a text that has a newer one since)
        lyn_lsp_checker ! {due, <<"a">>, 0}
    end),
    ?assertEqual(<<"a:fixed;">>, Out).

waiting_ends_at_its_time_limit_and_without_a_checker_test() ->
    Io = lyn_test_ffi:fake_stdio(<<>>),
    Before = group_leader(),
    group_leader(Io, self()),
    try
        nil = lyn_lsp_ffi:start(fun(_, _) -> timer:sleep(2000), <<>> end, fun(_) -> <<>> end, 5000),
        % (nothing to wait for)
        ?assertEqual(nil, lyn_lsp_ffi:wait_idle(1000)),
        % (a new checker replaces the one before)
        nil = lyn_lsp_ffi:start(fun(_, _) -> timer:sleep(2000), <<>> end, fun(_) -> <<>> end, 5000),
        lyn_lsp_ffi:check(<<"a">>, <<"x">>, 0),
        T0 = erlang:monotonic_time(millisecond),
        nil = lyn_lsp_ffi:wait_idle(100),
        ?assert(erlang:monotonic_time(millisecond) - T0 < 1500),
        % (the checker goes away while it is waited for)
        Checker = whereis(lyn_lsp_checker),
        spawn(fun() -> timer:sleep(50), exit(Checker, kill) end),
        T1 = erlang:monotonic_time(millisecond),
        nil = lyn_lsp_ffi:wait_idle(5000),
        ?assert(erlang:monotonic_time(millisecond) - T1 < 1500),
        timer:sleep(20),
        ?assertEqual(undefined, whereis(lyn_lsp_checker)),
        ?assertEqual(nil, lyn_lsp_ffi:wait_idle(100)),
        ?assertEqual(nil, lyn_lsp_ffi:check(<<"a">>, <<"x">>, 0)),
        ?assertEqual(nil, lyn_lsp_ffi:close(<<"a">>))
    after
        group_leader(Before, self()),
        lyn_test_ffi:stdio_contents(Io)
    end.
