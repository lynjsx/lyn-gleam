%% The system's limits on a demo of the Online Explorer, without the language's own: another Erlang, started as a demo's
%% is (lyn_sandbox_ffi), runs any code here. On a system without a sandbox no demo runs; then this has nothing to try.
-module(lyn_demo_limits_test).

-include_lib("eunit/include/eunit.hrl").

folder(Name) ->
    Dir = filename:absname(filename:join(["build", "bench", Name ++ " " ++ os:getpid()])),
    ok = filelib:ensure_path(Dir),
    Dir.

outside(Code, Command) ->
    Dir = folder("confined demo"),
    ok = file:write_file(filename:join(Dir, "demo.lyngl"), <<"the demo's own source">>),
    {ok, Program, Args0} = Command(Dir),
    %% (its last arguments say which function to start)
    ["child", "lyn_sandbox_ffi", "-s" | Before] = lists:reverse(Args0),
    Args = lists:reverse(Before) ++ ["-eval", "io:format(user, \"~0tp\", [try " ++ Code ++ " catch C:R -> {C, R} end]), halt()."],
    try
        collect(open_port({spawn_executable, Program}, [{args, Args}, {cd, Dir}, {env, lyn_sandbox_ffi:environment(Dir, "mark")}, exit_status, stderr_to_stdout, in, hide]), [])
    after file:del_dir_r(Dir)
    end.

collect(Port, Said) ->
    receive
        {Port, {data, D}} -> collect(Port, [Said | D]);
        {Port, {exit_status, S}} -> {S, lists:flatten(Said)}
    after 20000 -> {timeout, lists:flatten(Said)}
    end.

confined(Dir) -> lyn_sandbox_ffi:command(os:type(), Dir, 10000).

%% The same without its sandbox
open(Dir) ->
    {ok, Sh, ["-c", _ | Args]} = confined(Dir),
    {ok, Sh, ["-c", "exec \"$0\" \"$@\"" | lists:dropwhile(fun(A) -> A =/= lyn_erl_ffi:program() end, last_program(Args))]}.

%% (Linux's command names Erlang's program twice: once as one that may run)
last_program(Args) ->
    case lists:dropwhile(fun(A) -> A =/= "--" end, Args) of [] -> Args; After -> After end.

sandbox_test_() ->
    {timeout, 20, fun() ->
        case confined(filename:absname("build")) of
            {ok, _, _} -> tried();
            {error, Why} -> ?assertMatch({_, _}, binary:match(Why, <<"C compiler">>))
        end
    end}.

tried() ->
    Dir = folder("not the demo's"),
    Secret = filename:join(Dir, "secret.txt"),
    ok = file:write_file(Secret, "a secret"),
    ok = file:change_mode(Dir, 8#777),
    {ok, Listening} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listening),
    P = integer_to_list(Port),
    New = filename:join(Dir, "new.txt"),
    try
        %% What works without the sandbox, and what it says with it
        [begin
             ?assertEqual({Code, {0, Works}}, {Code, outside(Code, fun open/1)}),
             {_, Said} = outside(Code, fun confined/1),
             ?assertEqual({Code, Said, true}, {Code, Said, lists:any(fun(No) -> string:find(Said, No) =/= nomatch end, ["eperm", "eacces", "badarg", "nouser"])})
         end || {Code, Works} <- [
            {"{ok, B} = file:read_file(\"" ++ Secret ++ "\"), binary_to_list(B)", "\"a secret\""},
            {"{ok, L} = file:list_dir(\"" ++ Dir ++ "\"), length(L)", "1"},
            {"{ok, S} = gen_tcp:connect({127,0,0,1}, " ++ P ++ ", []), gen_tcp:close(S)", "ok"},
            {"{ok, S} = gen_udp:open(0), gen_udp:close(S)", "ok"},
            {"{ok, S} = gen_tcp:listen(0, []), gen_tcp:close(S)", "ok"},
            {"P = open_port({spawn_executable, \"/bin/echo\"}, [exit_status, in]), (fun F() -> receive {P, {exit_status, 0}} -> started; {P, {exit_status, _}} -> eperm; {P, _} -> F() end end)()", "started"},
            {"ok = file:write_file(\"" ++ New ++ "\", <<>>), file:delete(\"" ++ New ++ "\")", "ok"},
            {"ok = file:change_mode(\"" ++ Secret ++ "\", 8#600)", "ok"},
            {"ok = file:write_file(\"" ++ Secret ++ "\", <<>>), ok = file:write_file(\"" ++ Secret ++ "\", \"a secret\")", "ok"}
        ]],
        ?assertEqual({ok, <<"a secret">>}, file:read_file(Secret)),
        %% Its own source and Lyn's page parts are there, and no program can be started through the shell either
        ?assertEqual({0, "\"the demo's own source\""}, outside("{ok, B} = file:read_file(\"demo.lyngl\"), binary_to_list(B)", fun confined/1)),
        ?assertEqual({0, "true"}, outside("{ok, B} = file:read_file(filename:join(lyn_beam_ffi:priv_dir(), \"runtime/lyn.js\")), byte_size(B) > 1000", fun confined/1)),
        {_, Cmd} = outside("os:cmd(\"echo \" ++ \"started\")", fun confined/1),
        ?assertEqual({Cmd, nomatch}, {Cmd, string:find(Cmd, "started")}),
        %% It can't become a node that others talk to
        {_, Node} = outside("net_kernel:start([demo, shortnames])", fun confined/1),
        ?assertEqual({Node, nomatch}, {Node, string:find(Node, "{ok,")})
    after
        gen_tcp:close(Listening),
        file:del_dir_r(Dir)
    end.

%% What Linux's filter refuses by its arguments: only C can ask for that. (1: done, 0: refused.)
filter_test_() ->
    {timeout, 20, fun() ->
        case {os:type(), os:find_executable("cc")} of
            {{unix, linux}, Cc} when Cc =/= false ->
                Dir = folder("filter"),
                [Source, Program] = [filename:join(Dir, F) || F <- ["ask.c", "ask"]],
                ok = file:write_file(Source, <<
                    "#define _GNU_SOURCE\n#include <fcntl.h>\n#include <signal.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <sys/syscall.h>\n#include <unistd.h>\n"
                    "int main(int argc, char **argv) {\n    int p[2], other = atoi(argv[argc - 1]), me = getpid();\n    if (pipe(p) != 0) return 1;\n"
                    "    printf(\"%d%d%d%d %d%d\\n\", kill(other, 0) == 0, syscall(SYS_tgkill, other, other, 0) == 0, fcntl(p[0], F_SETOWN, other) == 0,\n"
                    "           fcntl(p[0], F_SETSIG, SIGIO) == 0, syscall(SYS_tgkill, me, me, 0) == 0, fcntl(p[0], F_GETFL) >= 0);\n    return 0;\n}\n">>),
                try
                    ?assertEqual("", os:cmd("cc -o '" ++ Program ++ "' '" ++ Source ++ "'")),
                    {ok, _, ["-c", _, Confined | Args]} = confined(Dir),
                    Paths = lists:takewhile(fun(A) -> A =/= "-x" end, Args),
                    Run = fun(Exe, As) -> collect(open_port({spawn_executable, Exe}, [{args, As ++ [os:getpid()]}, exit_status, stderr_to_stdout, in, hide]), []) end,
                    ?assertEqual({0, "1111 11\n"}, Run(Program, [])),
                    ?assertEqual({0, "0000 11\n"}, Run(Confined, Paths ++ ["-x", Program, "--", Program]))
                after file:del_dir_r(Dir)
                end;
            _ -> ok
        end
    end}.

%% The command of each system, on every system: both name the sandbox before Erlang, and the folders it may read
commands_test() ->
    Erlang = lyn_erl_ffi:program(),
    {ok, "/bin/sh", ["-c", Script | Mac]} = lyn_sandbox_ffi:command({unix, darwin}, "/some/wh\"ere", 10000),
    ?assertMatch({match, _}, re:run(Script, "^ulimit -t 15; ulimit -f 0; ulimit -c 0; exec")),
    ["/usr/bin/sandbox-exec", "-p", Profile, Erlang | _] = Mac,
    ?assertMatch("(version 1)\n(deny default)\n" ++ _, Profile),
    [?assertNotEqual({P, nomatch}, {P, string:find(Profile, P)}) || P <- ["(subpath \"/some/wh\\\"ere\")", "(literal \"/some\")", "(literal \"" ++ Erlang ++ "\")"]],
    [?assertEqual({P, nomatch}, {P, string:find(Profile, P)}) || P <- ["network", "mach", "file-write*", "(allow default)", "(subpath \"/\")"]],
    ?assertEqual({error, <<"Demos run on macOS and Linux only: this system has no sandbox for them">>}, lyn_sandbox_ffi:command({win32, nt}, "C:/x", 10000)),
    case lyn_native_ffi:helper() of
        {error, Why} -> ?assertEqual({error, <<"Demos run only where the system can keep them from your files and the network: ", Why/binary>>}, lyn_sandbox_ffi:command({unix, linux}, "/x", 10000));
        {ok, Helper} ->
            {ok, "/bin/sh", ["-c", Script, Helper, "--confined" | Linux]} = lyn_sandbox_ffi:command({unix, linux}, "/some/where", 10000),
            {Before, ["--", Erlang | _]} = lists:splitwith(fun(A) -> A =/= "--" end, Linux),
            ?assert(lists:member("/some/where", Before)),
            ?assertNot(lists:member("/", Before)),
            %% A system that has no sandbox doesn't start the program
            ?assertEqual({unix, linux} =:= os:type(),
                         string:find(os:cmd("'" ++ Helper ++ "' --confined / -x /bin/echo -- /bin/echo started"), "started") =/= nomatch)
    end.

%% Where the helper can't be built (no C compiler), Linux has no demos, and the reason is said
no_helper_test() ->
    Key = {lyn_native_ffi, helper},
    Built = persistent_term:get(Key, undefined),
    persistent_term:put(Key, {error, <<"it needs a C compiler once">>}),
    try
        ?assertEqual({error, <<"Demos run only where the system can keep them from your files and the network: it needs a C compiler once">>},
                     lyn_sandbox_ffi:command({unix, linux}, "/some/where", 10000)),
        case os:type() of
            {unix, linux} -> ?assertMatch({error, <<"Demos run only where", _/binary>>}, lyn_sandbox_ffi:run(<<"/tmp">>, 1000, 1000));
            _ -> ok
        end
    after
        case Built of undefined -> persistent_term:erase(Key); _ -> persistent_term:put(Key, Built) end
    end.

%% What the other Erlang does with the code, seen from inside: what it prints goes nowhere, and an end is a message
alone_test() ->
    Usual = group_leader(),
    group_leader(self(), self()),
    Said = try lyn_sandbox_ffi:alone(fun() -> io:format("printed"), {ok, <<"page">>} end) after group_leader(Usual, self()) end,
    ?assertEqual({ok, <<"page">>}, Said),
    ?assertEqual(nothing, receive {io_request, _, _, _} -> printed after 0 -> nothing end),
    ?assertEqual({error, <<"why">>}, lyn_sandbox_ffi:alone(fun() -> {error, <<"why">>} end)),
    ?assertMatch({error, <<_, _/binary>>}, lyn_sandbox_ffi:alone(fun() -> error(boom) end)),
    ?assertEqual({error, <<"it needs too much memory">>},
                 lyn_sandbox_ffi:alone(fun() -> process_flag(max_heap_size, #{size => 100000, error_logger => false}), {ok, lists:seq(1, 10000000)} end)),
    ?assertEqual({error, <<"shutdown">>}, lyn_sandbox_ffi:alone(fun() -> spawn_link(fun() -> exit(shutdown) end), timer:sleep(5000), {ok, <<>>} end)).
