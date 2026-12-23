%% Folders for the programs that Lyn starts (a component's demo, a task of Studio's Run now): in the system's temporary
%% folder, for this user only, and named after the server that made them. So whoever comes next can remove those of a server
%% that was killed.

-module(lyn_temp_ffi).

-include_lib("kernel/include/file.hrl").

-export([folder/1, in_use/1, place/0, sweep/0, sweep/1]).

%% A program that was just started may still have to read its folder, although its server is gone
-define(YOUNG_SECONDS, 60).
%% How often the folder of a long run is made young again
-define(USE_MS, 20000).

%% {ok, Dir}, or {error, Why}
folder(Kind) ->
    Dir = filename:join(base(), lists:flatten(["lyn-", Kind, "-", os:getpid(), "-", server(), "-", hex(12)])),
    case file:make_dir(Dir) of
        ok ->
            ok = file:change_mode(Dir, 8#700),
            {ok, Dir};
        {error, Why} ->
            {error, unicode:characters_to_binary(["The folder for temporary files can't be written: ", file:format_error(Why)])}
    end.

%% A run that takes long says so now and then. The process number isn't enough: a server in another container that has the
%% same folder for temporary files can't see this one, or has its number. (Sends `in_use` to the caller for the next time)
in_use(Dir) ->
    _ = file:write_file_info(Dir, #file_info{mtime = erlang:system_time(second)}, [{time, posix}]),
    _ = erlang:send_after(persistent_term:get({?MODULE, use_ms}, ?USE_MS), self(), in_use),
    ok.

%% The folder for temporary files, as text
place() -> unicode:characters_to_binary(base()).

base() -> filename:absname(case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end).

%% Tells this server from an earlier one that had the same process number, as in a container
server() ->
    case persistent_term:get(?MODULE, undefined) of
        undefined ->
            %% Of two that ask at once, one gives the mark. (persistent_term:put_new/2 isn't in OTP 27)
            global:trans({?MODULE, self()}, fun() ->
                case persistent_term:get(?MODULE, undefined) of
                    undefined -> New = hex(4), persistent_term:put(?MODULE, New), New;
                    Given -> Given
                end
            end, [node()]);
        Mark -> Mark
    end.

hex(Bytes) -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(Bytes), lowercase)).

%% When a server starts, and before each run: the folders of servers that have ended
sweep() -> sweep(?YOUNG_SECONDS).

%% Only those older than so many seconds
sweep(Seconds) ->
    Base = base(),
    Names = case file:list_dir(Base) of {ok, L} -> L; _ -> [] end,
    Before = erlang:system_time(second) - Seconds,
    Old = [{filename:join(Base, N), Pid}
           || N <- Names,
              {match, [Pid, Mark]} <- [re:run(N, "^lyn-(?:run-now|demo)-([0-9]{1,10})-([0-9a-f]{8})-[0-9a-f]{24}$", [{capture, all_but_first, list}])],
              Mark =/= server(),
              {ok, #file_info{type = directory, mtime = At}} <- [file:read_link_info(filename:join(Base, N), [{time, posix}])],
              At =< Before],
    Running = maps:from_list([{Pid, runs(Pid)} || Pid <- lists:usort([P || {_, P} <- Old])]),
    [begin
         %% (a demo's is closed while it runs)
         _ = file:change_mode(Dir, 8#700),
         file:del_dir_r(Dir)
     end || {Dir, Pid} <- Old, Pid =:= os:getpid() orelse not maps:get(Pid, Running)],
    nil.

%% (one of another user counts as ended, and its folder can't be removed)
runs(Pid) -> string:trim(os:cmd("kill -0 " ++ Pid ++ " 2>/dev/null && echo runs")) =:= "runs".
