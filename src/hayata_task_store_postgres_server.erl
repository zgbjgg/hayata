-module(hayata_task_store_postgres_server).

-behaviour(gen_server).

-export([
    start/1,
    stop/0,
    call/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-ifdef(TEST).
-export([
    test_claim_task/3,
    test_save_task_result/3
]).
-endif.

%% epgsql is an optional runtime dependency.
-ignore_xref([
    {epgsql, connect, 1},
    {epgsql, close, 1},
    {epgsql, squery, 2},
    {epgsql, equery, 3},
    {epgsql, with_transaction, 3}
]).

-record(state, {
    connection
}).

-define(SERVER, ?MODULE).

%%%===================================================================
%%% API
%%%===================================================================

-spec start(map()) -> gen_server:start_ret().
start(Options) ->
    gen_server:start(
        {local, ?SERVER},
        ?MODULE,
        Options,
        []
    ).

-spec stop() -> ok.
stop() ->
    gen_server:call(?SERVER, stop, infinity).

-spec call(term()) -> term().
call(Request) ->
    gen_server:call(?SERVER, Request, infinity).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init(Options) ->
    case ensure_epgsql_available() of
        ok ->
            initialize_connection(Options);
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(stop, _From, State) ->
    {stop, normal, ok, State};

handle_call(
    Request,
    _From,
    State = #state{connection = Connection}
) ->
    Reply = execute(Request, Connection),
    {reply, Reply, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{connection = Connection}) ->
    close_connection(Connection).

code_change(_OldVersion, State, _Extra) ->
    {ok, State}.

%%%===================================================================
%%% Connection
%%%===================================================================

-spec connect(map()) -> {ok, pid()} | {error, term()}.
connect(Options) when is_map(Options) ->
    Defaults = #{
        host => "localhost",
        port => 5432,
        username => "postgres",
        password => "",
        database => "hayata",
        ssl => false,
        timeout => 5000
    },
    ConnectOptions = maps:merge(Defaults, Options),
    epgsql:connect(ConnectOptions);
connect(_Options) ->
    {error, invalid_postgres_options}.

-spec close_connection(pid()) -> ok.
close_connection(Connection) ->
    try epgsql:close(Connection) of
        _ ->
            ok
    catch
        _:_ ->
            ok
    end.

%%%===================================================================
%%% Schema
%%%===================================================================

-spec create_tables(pid()) -> ok | {error, term()}.
create_tables(Connection) ->
    Statements = [
        "CREATE TABLE IF NOT EXISTS hayata_invocations ("
        "agent_id BYTEA NOT NULL,"
        "invocation_id BYTEA NOT NULL,"
        "status TEXT NOT NULL,"
        "updated_at BIGINT NOT NULL,"
        "checkpoint BYTEA NOT NULL,"
        "PRIMARY KEY (agent_id, invocation_id)"
        ")",

        "CREATE INDEX IF NOT EXISTS hayata_invocations_active_idx "
        "ON hayata_invocations (agent_id, updated_at DESC) "
        "WHERE status = 'running'",

        "CREATE TABLE IF NOT EXISTS hayata_tasks ("
        "task_key BYTEA PRIMARY KEY,"
        "status TEXT NOT NULL,"
        "updated_at BIGINT NOT NULL,"
        "checkpoint BYTEA NOT NULL"
        ")"
    ],
    execute_schema(Statements, Connection).

execute_schema([], _Connection) ->
    ok;
execute_schema([Statement | Rest], Connection) ->
    case epgsql:squery(Connection, Statement) of
        {ok, _Columns, _Rows} ->
            execute_schema(Rest, Connection);
        {ok, _Count} ->
            execute_schema(Rest, Connection);
        {error, Reason} ->
            {error, {postgres_schema_query_failed, Reason}};
        Other ->
            {error, {unexpected_postgres_response, Other}}
    end.

%%%===================================================================
%%% Operation dispatch
%%%===================================================================

execute(
    {create_invocation, AgentId, Checkpoint},
    Connection
) ->
    create_invocation(AgentId, Checkpoint, Connection);

execute(
    {get_invocation, AgentId, InvocationId},
    Connection
) ->
    get_invocation(AgentId, InvocationId, Connection);

execute({save_invocation, Checkpoint}, Connection) ->
    save_invocation(Checkpoint, Connection);

execute({get_active_invocation, AgentId}, Connection) ->
    get_active_invocation(AgentId, Connection);

execute({get_task, Key}, Connection) ->
    get_task(Key, Connection);

execute({claim_task, Key, Metadata}, Connection) ->
    claim_task(Key, Metadata, Connection);

execute({save_task_result, Key, Result}, Connection) ->
    save_task_result(Key, Result, Connection);

execute(Request, _Connection) ->
    {error, {unsupported_request, Request}}.

-ifdef(TEST).

test_claim_task(Key, Metadata, Connection) ->
    claim_task(Key, Metadata, Connection).

test_save_task_result(Key, Result, Connection) ->
    save_task_result(Key, Result, Connection).

-endif.

%%%===================================================================
%%% Invocation operations
%%%===================================================================

create_invocation(AgentId, Checkpoint, Connection) ->
    case maps:find(invocation_id, Checkpoint) of
        error ->
            {error, missing_invocation_id};
        {ok, InvocationId} ->
            Timestamp = timestamp(),
            StoredCheckpoint = Checkpoint#{
                agent_id => AgentId,
                status => running,
                updated_at => Timestamp,
                version => 1
            },
            Sql =
                "INSERT INTO hayata_invocations "
                "(agent_id, invocation_id, status, updated_at, checkpoint) "
                "VALUES ($1::bytea, $2::bytea, $3, $4, $5::bytea) "
                "ON CONFLICT (agent_id, invocation_id) DO NOTHING "
                "RETURNING agent_id",
            Params = [
                encode(AgentId),
                encode(InvocationId),
                "running",
                Timestamp,
                encode(StoredCheckpoint)
            ],
            case query(Connection, Sql, Params) of
                {ok, [_]} ->
                    {ok, created};
                {ok, []} ->
                    {ok, existing};
                {error, _} = Error ->
                    Error
            end
    end.

get_invocation(AgentId, InvocationId, Connection) ->
    Sql =
        "SELECT checkpoint FROM hayata_invocations "
        "WHERE agent_id = $1::bytea "
        "AND invocation_id = $2::bytea",
    Params = [
        encode(AgentId),
        encode(InvocationId)
    ],
    case query(Connection, Sql, Params) of
        {ok, [Binary]} ->
            {ok, decode(Binary)};
        {ok, []} ->
            {error, not_found};
        {error, _} = Error ->
            Error
    end.

save_invocation(Checkpoint, Connection) ->
    case {
        maps:find(agent_id, Checkpoint),
        maps:find(invocation_id, Checkpoint)
    } of
        {{ok, AgentId}, {ok, InvocationId}} ->
            Timestamp = timestamp(),
            UpdatedCheckpoint = Checkpoint#{
                updated_at => Timestamp,
                version => 1
            },
            Sql =
                "INSERT INTO hayata_invocations "
                "(agent_id, invocation_id, status, updated_at, checkpoint) "
                "VALUES ($1::bytea, $2::bytea, $3, $4, $5::bytea) "
                "ON CONFLICT (agent_id, invocation_id) DO UPDATE SET "
                "status = EXCLUDED.status, "
                "updated_at = EXCLUDED.updated_at, "
                "checkpoint = EXCLUDED.checkpoint",
            Params = [
                encode(AgentId),
                encode(InvocationId),
                status_text(UpdatedCheckpoint),
                Timestamp,
                encode(UpdatedCheckpoint)
            ],
            execute_ok(query(Connection, Sql, Params));
        _ ->
            {error, missing_invocation_identity}
    end.

get_active_invocation(AgentId, Connection) ->
    Sql =
        "SELECT checkpoint FROM hayata_invocations "
        "WHERE agent_id = $1::bytea "
        "AND status = 'running' "
        "ORDER BY updated_at DESC LIMIT 1",
    case query(Connection, Sql, [encode(AgentId)]) of
        {ok, [Binary]} ->
            {ok, decode(Binary)};
        {ok, []} ->
            {error, not_found};
        {error, _} = Error ->
            Error
    end.

%%%===================================================================
%%% Task operations
%%%===================================================================

get_task(Key, Connection) ->
    Sql =
        "SELECT checkpoint FROM hayata_tasks "
        "WHERE task_key = $1::bytea",
    case query(Connection, Sql, [encode(Key)]) of
        {ok, [Binary]} ->
            {ok, decode(Binary)};
        {ok, []} ->
            {error, not_found};
        {error, _} = Error ->
            Error
    end.

claim_task(Key, Metadata, Connection) ->
    transaction(
        Connection,
        fun(Conn) ->
            claim_task_transaction(Key, Metadata, Conn)
        end
    ).

claim_task_transaction(Key, Metadata, Connection) ->
    Timestamp = timestamp(),
    Checkpoint = Metadata#{
        status => running,
        started_at => Timestamp,
        updated_at => Timestamp,
        version => 1
    },
    InsertSql =
        "INSERT INTO hayata_tasks "
        "(task_key, status, updated_at, checkpoint) "
        "VALUES ($1::bytea, 'running', $2, $3::bytea) "
        "ON CONFLICT (task_key) DO NOTHING "
        "RETURNING task_key",
    InsertParams = [
        encode(Key),
        Timestamp,
        encode(Checkpoint)
    ],
    case transaction_query(
        Connection,
        InsertSql,
        InsertParams
    ) of
        {ok, [_]} ->
            {ok, execute};
        {ok, []} ->
            ExistingSql =
                "SELECT checkpoint FROM hayata_tasks "
                "WHERE task_key = $1::bytea FOR UPDATE",
            case transaction_query(
                Connection,
                ExistingSql,
                [encode(Key)]
            ) of
                {ok, [Binary]} ->
                    Existing = decode(Binary),
                    case Existing of
                        #{status := completed, result := Result} ->
                            {ok, {completed, Result}};
                        _ ->
                            {error, task_execution_uncertain}
                    end;
                {ok, []} ->
                    {error, task_execution_uncertain}
            end
    end.

save_task_result(Key, Result, Connection) ->
    transaction(
        Connection,
        fun(Conn) ->
            save_task_result_transaction(Key, Result, Conn)
        end
    ).

save_task_result_transaction(Key, Result, Connection) ->
    Timestamp = timestamp(),

    InsertSql =
        "INSERT INTO hayata_tasks "
        "(task_key, status, updated_at, checkpoint) "
        "VALUES ($1::bytea, 'running', $2, $3::bytea) "
        "ON CONFLICT (task_key) DO NOTHING",

    InsertParams = [
        encode(Key),
        Timestamp,
        encode(#{})
    ],

    case transaction_query(
        Connection,
        InsertSql,
        InsertParams
    ) of
        {ok, _} ->
            SelectSql =
                "SELECT checkpoint FROM hayata_tasks "
                "WHERE task_key = $1::bytea FOR UPDATE",

            case transaction_query(
                Connection,
                SelectSql,
                [encode(Key)]
            ) of
                {ok, [Binary]} ->
                    Existing = decode(Binary),

                    CompletedAt = timestamp(),
                    UpdatedCheckpoint = maps:merge(
                        Existing,
                        #{
                            status => completed,
                            result => Result,
                            completed_at => CompletedAt,
                            updated_at => CompletedAt,
                            version => 1
                        }
                    ),

                    UpdateSql =
                        "UPDATE hayata_tasks SET "
                        "status = 'completed', "
                        "updated_at = $2, "
                        "checkpoint = $3::bytea "
                        "WHERE task_key = $1::bytea",

                    UpdateParams = [
                        encode(Key),
                        maps:get(updated_at, UpdatedCheckpoint),
                        encode(UpdatedCheckpoint)
                    ],

                    case transaction_query(
                        Connection,
                        UpdateSql,
                        UpdateParams
                    ) of
                        {ok, _} ->
                            ok
                    end;

                {ok, []} ->
                    {error, task_row_not_found}
            end
    end.

%%%===================================================================
%%% Transactions
%%%===================================================================

transaction(Connection, Fun) ->
    try epgsql:with_transaction(
        Connection,
        fun(Conn) ->
            case Fun(Conn) of
                {error, Reason} ->
                    throw({store_error, Reason});
                Result ->
                    Result
            end
        end,
        #{
            reraise => false,
            ensure_committed => true
        }
    ) of
        {rollback, {store_error, Reason}} ->
            {error, Reason};
        {rollback, Reason} ->
            {error, {postgres_transaction_failed, Reason}};
        Result ->
            Result
    catch
        Class:Reason ->
            {error, {
                postgres_transaction_exception,
                Class,
                Reason
            }}
    end.

transaction_query(Connection, Sql, Params) ->
    case query(Connection, Sql, Params) of
        {ok, Rows} ->
            {ok, Rows};
        {error, Reason} ->
            throw({store_error, Reason})
    end.

%%%===================================================================
%%% Query helpers
%%%===================================================================

query(Connection, Sql, Params) ->
    case epgsql:equery(Connection, Sql, Params) of
        {ok, _Count, _Columns, Rows} ->
            {ok, first_column(Rows)};
        {ok, _Columns, Rows} ->
            {ok, first_column(Rows)};
        {ok, _Count} ->
            {ok, []};
        {error, Reason} ->
            {error, {postgres_query_failed, Reason}};
        Other ->
            {error, {unexpected_postgres_response, Other}}
    end.

first_column(Rows) ->
    [Value || {Value} <- Rows].

execute_ok({ok, _Rows}) ->
    ok;
execute_ok({error, _} = Error) ->
    Error.

%%%===================================================================
%%% Serialization
%%%===================================================================

encode(Term) ->
    term_to_binary(Term).

decode(Binary) ->
    binary_to_term(Binary).

%%%===================================================================
%%% Optional dependency
%%%===================================================================

-spec ensure_epgsql_available() -> ok | {error, term()}.
ensure_epgsql_available() ->
    case code:ensure_loaded(epgsql) of
        {module, epgsql} ->
            ok;
        {error, Reason} ->
            {error, {
                missing_dependency,
                epgsql,
                Reason
            }}
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

initialize_connection(Options) ->
    case connect(Options) of
        {ok, Connection} ->
            case create_tables(Connection) of
                ok ->
                    {ok, #state{connection = Connection}};
                {error, Reason} ->
                    close_connection(Connection),
                    {stop, {schema_initialization_failed, Reason}}
            end;
        {error, Reason} ->
            {stop, {postgres_connection_failed, Reason}}
    end.

status_text(#{status := Status}) when is_atom(Status) ->
    atom_to_list(Status);
status_text(#{status := Status}) when is_binary(Status) ->
    binary_to_list(Status);
status_text(_) ->
    "running".

timestamp() ->
    erlang:system_time(millisecond).
