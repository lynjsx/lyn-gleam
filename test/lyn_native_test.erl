%% The C programs of the package are made on the computer they run on: once, and again when their source is newer. What
%% happens there without a compiler, or where nothing can be written.
-module(lyn_native_test).

-include_lib("eunit/include/eunit.hrl").

in_folder(Test) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "lyn-gleam-native-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(6)))),
    ok = file:make_dir(Dir),
    try Test(filename:join(Dir, "program"))
    after
        file:change_mode(Dir, 8#700),
        file:del_dir_r(Dir)
    end.

source(Program, Answer) -> ok = file:write_file(Program ++ ".c", ["#include <stdio.h>\nint main(void) { puts(\"", Answer, "\"); return 0; }\n"]).

%% (an absolute path stands for itself)
built(Program) -> lyn_native_ffi:built(Program, [], <<"no compiler">>, <<"not built">>).

files(Program) -> lists:sort(filelib:wildcard("*", filename:dirname(Program))).

made_once_and_again_for_a_newer_source_test() ->
    in_folder(fun(Program) ->
        source(Program, "one"),
        ?assertEqual({ok, Program}, built(Program)),
        ?assertEqual("one\n", os:cmd(Program)),
        %% (a source that is older isn't looked at)
        source(Program, "two"),
        ok = file:change_time(Program ++ ".c", {{2020, 1, 1}, {0, 0, 0}}),
        ?assertEqual({ok, Program}, built(Program)),
        ?assertEqual("one\n", os:cmd(Program)),
        ok = file:change_time(Program, {{2019, 1, 1}, {0, 0, 0}}),
        ?assertEqual({ok, Program}, built(Program)),
        ?assertEqual("two\n", os:cmd(Program)),
        ?assertEqual(["program", "program.c"], files(Program))
    end).

what_does_not_compile_test() ->
    in_folder(fun(Program) ->
        ok = file:write_file(Program ++ ".c", "int main(void) { return nothing_of_the_kind; }\n"),
        {error, Why} = built(Program),
        ?assertMatch({match, _}, re:run(Why, "\\Anot built:\n(?s:.*)nothing_of_the_kind")),
        ?assertEqual(["program.c"], files(Program))
    end).

without_a_compiler_test() ->
    Path = os:getenv("PATH"),
    in_folder(fun(Program) ->
        source(Program, "one"),
        os:putenv("PATH", filename:dirname(Program)),
        try ?assertEqual({error, <<"no compiler">>}, built(Program))
        after os:putenv("PATH", Path)
        end,
        ?assertEqual(["program.c"], files(Program)),
        %% (one that was made elsewhere needs none)
        ?assertEqual({ok, Program}, built(Program)),
        os:putenv("PATH", filename:dirname(Program)),
        try ?assertEqual({ok, Program}, built(Program))
        after os:putenv("PATH", Path)
        end
    end).
