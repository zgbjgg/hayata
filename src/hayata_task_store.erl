
-module(hayata_task_store).

-export([
    ensure_started/0,
    force_start_backend/0,
    stop/0,
    create_invocation/2,
    get_invocation/2,
    save_invocation/1,
    get_task/1,
    save_task_result/2,
    claim_task/2,
    get_active_invocation/1,
    inspect_task/1
]).

-define(DEFAULT_BACKEND, hayata_task_store_mnesia).

-type checkpoint() :: map().
-type task_key() :: term().

%% @doc Initializes the configured task store backend once.
-spec ensure_started() -> ok | {error, term()}.
ensure_started() ->
    with_backend_lock(fun initialize_backend_locked/0).

%% @doc Terminates the configured backend and releases its reference.
-spec stop() -> ok | {error, term()}.
stop() ->
    with_backend_lock(fun terminate_backend/0).

%% @doc Creates an invocation checkpoint.
-spec create_invocation(term(), checkpoint()) ->
    {ok, created | existing} | {error, term()}.
create_invocation(AgentId, Checkpoint) ->
    call_backend(create_invocation, [AgentId, Checkpoint]).

%% @doc Retrieves an invocation checkpoint.
-spec get_invocation(term(), term()) ->
    {ok, checkpoint()} | {error, term()}.
get_invocation(AgentId, InvocationId) ->
    call_backend(get_invocation, [AgentId, InvocationId]).

%% @doc Persists an updated invocation checkpoint.
-spec save_invocation(checkpoint()) -> ok | {error, term()}.
save_invocation(Checkpoint) ->
    call_backend(save_invocation, [Checkpoint]).

%% @doc Retrieves a task checkpoint.
-spec get_task(task_key()) ->
    {ok, checkpoint()} | {error, term()}.
get_task(Key) ->
    call_backend(get_task, [Key]).

%% @doc Atomically claims a task.
-spec claim_task(term(), map()) ->
    {ok, execute | {completed, term()}}
    | {error, term()}.
claim_task(Key, Metadata) ->
    call_backend(claim_task, [Key, Metadata]).

%% @doc Persists a completed task result.
-spec save_task_result(task_key(), term()) ->
    ok | {error, term()}.
save_task_result(Key, Result) ->
    call_backend(save_task_result, [Key, Result]).

%% @doc Retrieves the most recently updated running invocation.
-spec get_active_invocation(term()) ->
    {ok, checkpoint()} | {error, term()}.
get_active_invocation(AgentId) ->
    call_backend(get_active_invocation, [AgentId]).

%% @doc Classifies a persisted task without executing or modifying it.
-spec inspect_task(task_key()) ->
    {ok, not_started | {completed, term()}}
    | {error, term()}.
inspect_task(Key) ->
    case get_task(Key) of
        {ok, Checkpoint} ->
            case maps:get(status, Checkpoint, undefined) of
                completed ->
                    case maps:find(result, Checkpoint) of
                        {ok, Result} ->
                            {ok, {completed, Result}};
                        error ->
                            {error, task_execution_uncertain}
                    end;
                running ->
                    {error, task_execution_uncertain};
                _Status ->
                    {error, task_execution_uncertain}
            end;
        {error, not_found} ->
            {ok, not_started};
        {error, Reason} ->
            {error, Reason}
    end.

%% @doc Forces starting backend.
-spec force_start_backend() -> ok | {error, term()}.
force_start_backend() ->
    case application:get_env(hayata, backend_store) of
        {ok, Configuration} ->
            case {
                maps:get(backend, Configuration, undefined),
                maps:get(options, Configuration, #{})
            } of
                {Backend, Options} when is_atom(Backend), is_map(Options) ->
                    initialize_backend_module(Backend, Options);
                {error, _Reason} = Error ->
                    Error
            end;
        {error, _Reason} ->
            {error, invalid_backend_store_configuration}
    end.

%% Internal functions.

initialize_backend(Configuration) when is_map(Configuration) ->
    case {
        maps:get(backend, Configuration, undefined),
        maps:get(options, Configuration, #{})
    } of
        {Backend, Options} when is_atom(Backend), is_map(Options) ->
            start_backend(Backend, Options);
        _ ->
            {error, invalid_backend_store_configuration}
    end;
initialize_backend(_Configuration) ->
    {error, invalid_backend_store_configuration}.

-spec default_configuration() -> map().
default_configuration() ->
    #{
        backend => ?DEFAULT_BACKEND,
        options => #{}
    }.

-spec initialize_backend_locked() -> ok | {error, term()}.
initialize_backend_locked() ->
    case persistent_term:get({?MODULE, backend}, undefined) of
        undefined ->
            initialize_backend_from_config();
        _Backend ->
            ok
    end.

-spec initialize_backend_from_config() -> ok | {error, term()}.
initialize_backend_from_config() ->
    case application:get_env(hayata, backend_store) of
        {ok, Configuration} ->
            initialize_backend(Configuration);
        undefined ->
            initialize_backend(default_configuration())
    end.

-spec start_backend(module(), map()) -> ok | {error, term()}.
start_backend(Backend, Options) ->
    case code:ensure_loaded(Backend) of
        {module, Backend} ->
            case validate_backend(Backend) of
                ok ->
                    case erlang:function_exported(Backend, start_mode, 0) of
                        true ->
                            case Backend:start_mode() of
                                eager ->
                                    initialize_backend_module(Backend, Options);
                                deferred ->
                                    ok;
                                Mode ->
                                    {error, {invalid_backend_start_mode, Backend, Mode}}
                            end;
                        false ->
                            initialize_backend_module(Backend, Options)
                    end;
                {error, _Reason} = Error ->
                    Error
            end;
        {error, Reason} ->
            {error, {backend_not_available, Backend, Reason}}
    end.

-spec validate_backend(module()) -> ok | {error, term()}.
validate_backend(Backend) ->
    RequiredCallbacks = [
        {init, 1},
        {terminate, 0},
        {create_invocation, 2},
        {get_invocation, 2},
        {save_invocation, 1},
        {get_active_invocation, 1},
        {get_task, 1},
        {claim_task, 2},
        {save_task_result, 2}
    ],
    MissingCallbacks = lists:filter(
        fun({Function, Arity}) ->
            not erlang:function_exported(Backend, Function, Arity)
        end,
        RequiredCallbacks
    ),
    case MissingCallbacks of
        [] ->
            ok;
        _ ->
            {error, {invalid_backend, Backend, {missing_callbacks, MissingCallbacks}}}
    end.

-spec initialize_backend_module(module(), map()) ->
    ok | {error, term()}.
initialize_backend_module(Backend, Options) ->
    case Backend:init(Options) of
        ok ->
            persistent_term:put({?MODULE, backend}, Backend),
            ok;
        {error, Reason} ->
            {error, {backend_init_failed, Backend, Reason}};
        Other ->
            {error, {invalid_backend_init_result, Backend, Other}}
    end.

-spec call_backend(atom(), list()) -> term().
call_backend(Function, Arguments) ->
    case persistent_term:get({?MODULE, backend}, undefined) of
        undefined ->
            {error, backend_not_started};
        Backend ->
            apply(Backend, Function, Arguments)
    end.

-spec with_backend_lock(fun(() -> term())) -> term().
with_backend_lock(Function) ->
    Lock = {{?MODULE, backend_lifecycle}, self()},
    case global:trans(Lock, Function) of
        aborted ->
            {error, backend_lock_failed};
        Result ->
            Result
    end.

-spec terminate_backend() -> ok | {error, term()}.
terminate_backend() ->
    case persistent_term:get({?MODULE, backend}, undefined) of
        undefined ->
            ok;
        Backend ->
            terminate_backend_module(Backend)
    end.

-spec terminate_backend_module(module()) -> ok | {error, term()}.
terminate_backend_module(Backend) ->
    try Backend:terminate() of
        ok ->
            persistent_term:erase({?MODULE, backend}),
            ok;
        Other ->
            persistent_term:erase({?MODULE, backend}),
            {error, {invalid_backend_terminate_result, Backend, Other}}
    catch
        Class:Reason:Stacktrace ->
            persistent_term:erase({?MODULE, backend}),
            {error, {
                backend_terminate_failed,
                Backend,
                Class,
                Reason,
                Stacktrace
            }}
    end.
