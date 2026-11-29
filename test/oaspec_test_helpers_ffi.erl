-module(oaspec_test_helpers_ffi).

%% Test-only helpers for capturing side effects from Gleam closures.
%% pdict_get / pdict_reset use the process dictionary so each test process
%% gets isolated state without plumbing a `Subject` through the function
%% under test.

-export([pdict_get/1, pdict_reset/1, capture_panic/1, unique_suffix_in_new_vm/0, os_pid/0, run_oaspec/2]).

%% Wrap erlang:get/1 so the Gleam side sees `Result(value, Nil)`.
%% Returning a Result keeps the call site free of dynamic-typing
%% boilerplate at the cost of one extra call, which is negligible
%% in tests.
-spec pdict_get(term()) -> {ok, term()} | {error, nil}.
pdict_get(Key) ->
    case erlang:get(Key) of
        undefined -> {error, nil};
        Value -> {ok, Value}
    end.

%% Reset a key by erasing it. Returns nil so the Gleam-facing type
%% is uniform with `pdict_get` callers that throw away the result.
-spec pdict_reset(term()) -> nil.
pdict_reset(Key) ->
    erlang:erase(Key),
    nil.

%% Run a thunk and report `{Panicked, Message}` to the caller, so a test
%% can exercise a function that panics on invalid input (e.g. transport
%% header validation) without aborting the test process.
-spec capture_panic(fun(() -> any())) -> {boolean(), binary()}.
capture_panic(Thunk) ->
    try Thunk() of
        _ -> {false, <<"">>}
    catch
        error:#{gleam_error := panic, message := Message} ->
            Bin = case is_binary(Message) of
                true -> Message;
                false -> unicode:characters_to_binary(io_lib:format("~p", [Message]))
            end,
            {true, Bin};
        error:Reason ->
            Bin = unicode:characters_to_binary(io_lib:format("~p", [Reason])),
            {true, Bin};
        throw:Thrown ->
            Bin = unicode:characters_to_binary(io_lib:format("~p", [Thrown])),
            {true, Bin};
        exit:Exit ->
            Bin = unicode:characters_to_binary(io_lib:format("~p", [Exit])),
            {true, Bin}
    end.

%% The OS process id of this VM.
-spec os_pid() -> binary().
os_pid() ->
    list_to_binary(os:getpid()).

%% Call oaspec_ffi:unique_suffix/0 in a second Erlang VM, started with the
%% code path of this one, and return {OsPid, Suffix} from that VM. A test
%% compares it with the value from this VM, as two concurrent oaspec runs
%% would.
-spec unique_suffix_in_new_vm() -> {binary(), binary()}.
unique_suffix_in_new_vm() ->
    {0, Output} = run_erl(".", [
        "-eval",
        "io:format(\"~s ~s\", [os:getpid(), oaspec_ffi:unique_suffix()]), erlang:halt(0)."
    ]),
    [Pid, Suffix] = binary:split(string:trim(Output), <<" ">>),
    {Pid, Suffix}.

%% Run `oaspec Arguments...` in a new Erlang VM with Directory as its
%% working directory, and return {ExitStatus, Output} with stderr merged
%% into stdout. The CLI halts the VM on failure, so it cannot run in the
%% test VM itself. The new VM gets the project's compiled modules.
-spec run_oaspec(binary(), list(binary())) -> {integer(), binary()}.
run_oaspec(Directory, Arguments) ->
    run_erl(Directory, [
        "-eval",
        "{ok, _} = application:ensure_all_started(oaspec), oaspec:main(), erlang:halt(0).",
        "-extra" | [unicode:characters_to_list(A) || A <- Arguments]
    ]).

%% Run `erl -noshell` with the project's compiled modules on the code path
%% and Arguments after them, in Directory, and return {ExitStatus, Output}.
run_erl(Directory, Arguments) ->
    Erl = os:find_executable("erl"),
    Paths = [filename:absname(P) || P <- code:get_path(),
                                    string:find(P, "build") =/= nomatch],
    Args = ["-noshell" | lists:append([["-pa", P] || P <- Paths])] ++ Arguments,
    Port = open_port({spawn_executable, Erl},
                     [{args, Args}, {cd, unicode:characters_to_list(Directory)},
                      exit_status, stderr_to_stdout, binary, use_stdio, hide]),
    collect_output(Port, []).

collect_output(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect_output(Port, [Data | Acc]);
        {Port, {exit_status, Status}} ->
            {Status, iolist_to_binary(lists:reverse(Acc))}
    end.
