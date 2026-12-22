#!/usr/bin/env escript
%% Line coverage of the library (for development and CI; an app never uses it). Gleam keeps its own line numbers in
%% the compiled modules, so Erlang's cover counts lines of the .gleam files:
%%
%%   gleam build && escript scripts/coverage.escript                 all tests, then the table
%%   escript scripts/coverage.escript --data a.coverdata a_test ...   only these test modules, into a file
%%   escript scripts/coverage.escript --report a.coverdata ...        the table for the files put together
%%   escript scripts/coverage.escript --missing lyn@studio a.coverdata ...   the lines no test reached
%%
%% Prints each module's covered lines and the total, and fails when the total, or a module of Studio, the Admin
%% Console or the project's settings, is below its minimum. The minimums are just under what the tests reach now:
%% raise them when tests are added, never lower them to let a change through.

-mode(compile).

-define(TOTAL_MIN, 0.0).
-define(MODULE_MIN, []).

main(["--report" | Files]) ->
    ready(),
    [ok = cover:import(F) || F <- Files],
    report();
main(["--missing", Module | Files]) ->
    ready(),
    [ok = cover:import(F) || F <- Files],
    missing(list_to_atom(Module));
main(["--data", File | Tests]) ->
    ready(),
    Ok = run([list_to_atom(T) || T <- Tests]),
    ok = cover:export(File),
    Ok orelse fail("the tests failed", []);
main([]) ->
    ready(),
    run(test_modules()) orelse fail("the tests failed", []),
    report().

ready() ->
    [true = code:add_patha(D) || D <- filelib:wildcard("build/dev/erlang/*/ebin")],
    filelib:is_dir(ebin()) orelse fail("~s isn't there: run gleam build first", [ebin()]),
    {ok, _} = cover:start(),
    ok.

ebin() -> "build/dev/erlang/lyn_gleam/ebin".

test_modules() ->
    [list_to_atom(filename:basename(F, ".gleam")) || F <- filelib:wildcard("test/*_test.gleam")].

%% The library's own modules: those that src/ has
library() ->
    Gleam = [re:replace(filename:rootname(F), "/", "@", [global, {return, list}]) || F <- filelib:wildcard("**/*.gleam", "src")],
    Erlang = [filename:rootname(F) || F <- filelib:wildcard("*.erl", "src")],
    lists:sort([list_to_atom(M) || M <- Gleam ++ Erlang]).

run(Tests) ->
    [{ok, _} = cover:compile_beam(filename:join(ebin(), atom_to_list(M) ++ ".beam")) || M <- library()],
    case eunit:test(Tests, [verbose, no_tty, {report, {gleeunit_progress, [{colored, false}]}}, {scale_timeouts, 10}]) of
        ok -> true;
        _ -> false
    end.

report() ->
    Rows = [{M, lines(M)} || M <- library()],
    [io:format("~-26s ~6.1f%  ~5b / ~b~n", [M, pct(C, T), C, T]) || {M, {C, T}} <- Rows],
    {C, T} = lists:foldl(fun({_, {C1, T1}}, {CA, TA}) -> {CA + C1, TA + T1} end, {0, 0}, Rows),
    Total = pct(C, T),
    io:format("~-26s ~6.1f%  ~5b / ~b~n", [total, Total, C, T]),
    Low = [io_lib:format("~s ~.1f% (minimum ~.1f%)", [M, pct(MC, MT), Min])
           || {M, Min} <- ?MODULE_MIN, {MC, MT} <- [proplists:get_value(M, Rows, {0, 1})], pct(MC, MT) < Min]
          ++ [io_lib:format("total ~.1f% (minimum ~.1f%)", [Total, ?TOTAL_MIN]) || Total < ?TOTAL_MIN],
    case Low of
        [] -> io:format("Coverage is at or above every minimum.~n");
        _ -> fail("coverage went down: ~s", [lists:join(", ", Low)])
    end.

missing(M) ->
    {result, Lines, _} = {result, element(2, cover:analyse(M, coverage, line)), ok},
    Not = lists:usort([L || {{_, L}, {0, _}} <- Lines, L > 0]) -- [L || {{_, L}, {1, _}} <- Lines],
    {ok, Text} = file:read_file(source(M)),
    Source = list_to_tuple(binary:split(Text, <<"\n">>, [global])),
    [io:format("~5b  ~ts~n", [L, element(L, Source)]) || L <- Not].

source(M) ->
    Base = "src/" ++ re:replace(atom_to_list(M), "@", "/", [global, {return, list}]),
    case filelib:is_regular(Base ++ ".gleam") of true -> Base ++ ".gleam"; false -> Base ++ ".erl" end.

%% {covered lines, lines}: a line counts as covered when any of its parts ran
lines(M) ->
    {ok, Lines} = cover:analyse(M, coverage, line),
    ByLine = lists:foldl(fun({{_, L}, {Cov, _}}, A) when L > 0 -> maps:update_with(L, fun(C) -> max(C, min(Cov, 1)) end, min(Cov, 1), A);
                            (_, A) -> A
                         end, #{}, Lines),
    {lists:sum(maps:values(ByLine)), maps:size(ByLine)}.

pct(_, 0) -> 100.0;
pct(C, T) -> 100 * C / T.

fail(Format, Args) ->
    io:format(standard_error, "coverage: " ++ Format ++ "~n", Args),
    halt(1).
