%% Line coverage of the library (`src/`) while the tests run: the same tests as `gleam test`, with the modules of `src/`
%% compiled for Erlang's `cover`. The lines are those of the `.gleam` and `.erl` files (Gleam keeps them in the code it
%% compiles to). What runs in another program (the tests that start `bin/lyngl`) isn't counted.
%%
%%   gleam build && erl -noshell -pa build/dev/erlang/*/ebin -eval 'lyn_cover:main(["90"])'
%%
%% Prints the coverage of each file and of all of them, writes `build/cover/lcov.info`, and stops with 1 when a test fails
%% or the total is under the floor given (a whole percent; none: no floor).
-module(lyn_cover).

-export([main/1]).

main(Args) ->
    Floor = case Args of
        [F | _] -> list_to_integer(F);
        [] -> 0
    end,
    Ebin = "build/dev/erlang/lyn_gleam/ebin",
    %% (these two only declare functions of the .erl files: Gleam calls those directly, never its own copies)
    Src = [module_of(F) || F <- filelib:wildcard("src/**/*.{gleam,erl}"), F =/= "src/lyn/ffi.gleam", F =/= "src/lyn/mask.gleam"],
    Tests = [module_of(F) || F <- filelib:wildcard("test/**/*.{gleam,erl}")],
    {ok, _} = cover:start(),
    [{ok, _} = cover:compile_beam(filename:join(Ebin, atom_to_list(M) ++ ".beam")) || M <- Src],
    Passed = eunit:test(Tests -- [?MODULE], [no_tty, {report, {gleeunit_progress, [{colored, false}]}}, {scale_timeouts, 10}]),
    Rows = lists:sort([row(M) || M <- Src]),
    report(Rows),
    {Covered, Lines} = lists:foldl(fun({_, C, L, _}, {AC, AL}) -> {AC + C, AL + L} end, {0, 0}, Rows),
    Total = percent(Covered, Lines),
    io:format("~ntotal: ~.2f% (~p of ~p lines)~n", [Total, Covered, Lines]),
    Code = if
        Passed =/= ok -> io:format("a test failed~n"), 1;
        Total < Floor -> io:format("under the floor of ~p%~n", [Floor]), 1;
        true -> 0
    end,
    halt(Code).

module_of(Path) ->
    Rel = case Path of
        "src/" ++ R -> R;
        "test/" ++ R -> R
    end,
    case filename:extension(Rel) of
        ".erl" -> list_to_atom(filename:basename(Rel, ".erl"));
        ".gleam" -> list_to_atom(lists:flatten(string:replace(filename:rootname(Rel), "/", "@", all)))
    end.

%% {File, covered lines, lines, [{Line, Calls}]}
row(M) ->
    {ok, Calls} = cover:analyse(M, calls, line),
    PerLine = lists:foldl(
        fun({{_, 0}, _}, Acc) -> Acc;
           ({{_, L}, N}, Acc) -> maps:update_with(L, fun(O) -> O + N end, N, Acc)
        end, #{}, Calls),
    Lines = lists:sort(maps:to_list(PerLine)),
    Covered = length([x || {_, N} <- Lines, N > 0]),
    {source_of(M), Covered, length(Lines), Lines}.

source_of(M) ->
    case lists:keyfind(source, 1, M:module_info(compile)) of
        {source, S} ->
            %% (an .erl file of src/ is compiled from a copy)
            case string:find(S, "/_gleam_artefacts/") of
                nomatch -> relative(S);
                _ -> "src/" ++ filename:basename(S)
            end;
        false ->
            %% (a Gleam module: lyn@cli is src/lyn/cli.gleam)
            "src/" ++ lists:flatten(string:replace(atom_to_list(M), "@", "/", all)) ++ ".gleam"
    end.

relative(S) ->
    {ok, Cwd} = file:get_cwd(),
    case string:prefix(S, Cwd ++ "/") of
        nomatch -> S;
        R -> R
    end.

percent(_, 0) -> 100.0;
percent(C, L) -> 100 * C / L.

report(Rows) ->
    io:format("~n~-40s ~8s ~12s~n", ["file", "lines", "covered"]),
    [io:format("~-40s ~8B ~11.2f%~n", [F, L, percent(C, L)]) || {F, C, L, _} <- Rows],
    ok = filelib:ensure_dir("build/cover/lcov.info"),
    Lcov = [["SF:", F, "\n", [io_lib:format("DA:~B,~B~n", [Ln, N]) || {Ln, N} <- Ls],
             io_lib:format("LF:~B~nLH:~B~nend_of_record~n", [L, C])] || {F, C, L, Ls} <- Rows],
    ok = file:write_file("build/cover/lcov.info", Lcov).
