# Hayata from Elixir

This guide documents the Elixir integration provided by Hayata: the agent API, the declarative DSL, invocation handling, streaming, and the capabilities exposed to node functions.

Hayata's execution engine remains implemented in Erlang/OTP. The Elixir integration is a thin interface over that runtime; it does not introduce a separate execution engine or change the Erlang contracts.

## Requirements

- Elixir 1.11 or later.
- An Erlang/OTP release supported by Hayata.
- Mix.

The Elixir integration uses the same OTP application and runtime as the Erlang API.

## Installation

For local development from a Hayata checkout, add it as a path dependency:

```elixir
defp deps do
  [
    {:hayata, path: "../hayata"}
  ]
end
```

Then run:

```sh
mix deps.get
mix compile
```

## Application supervision

When using Hayata from an Elixir application with the Ecto task store backend, add `Hayata` to the application's supervision tree immediately after the configured Ecto Repo.

For example:

```elixir
def start(_type, _args) do
  children = [
    MyApp.Repo,
    Hayata ## Add this
  ]

  Supervisor.start_link(
    children,
    strategy: :one_for_one,
    name: MyApp.Supervisor
  )
end
```

Configure the Ecto backend in your application:

```elixir
config :hayata, :backend_store, %{
  backend: Hayata.TaskStore.Ecto,
  options: %{repo: MyApp.Repo}
}
```

`Hayata` is a GenServer that initializes the configured Ecto task store after the Repo has started. It forces the initialization of deferred backends so that the Ecto Repo is available when Hayata creates its storage tables.

The Ecto backend uses deferred initialization (`start_mode/0` returns `:deferred`). This prevents it from being initialized during Hayata's automatic OTP application startup, before the consumer's Repo is available.

When a backend other than Ecto is configured, the `Hayata` child does nothing. The regular backend initialization behavior remains unchanged.

The application owns and supervises its Ecto Repo. Hayata never starts or stops the Repo.

## Define an agent

Use `Hayata.Agent` to import the `agent/1` DSL macro into a module:

```elixir
defmodule MyApp.SupportAgent do
  use Hayata.Agent

  agent do
    id "support_agent"

    state %{
      messages: []
    }

    node "answer", context do
      %{
        answer: "Hello from Hayata",
        received_input: context.input
      }
    end

    decision do
      on_step 0, context do
        next "answer", input: context.input
      end

      on_step 1, context do
        finish context.state
      end
    end

    max_steps 10
    execution_timeout 30_000
  end
end
```

The DSL supports:

| Expression | Purpose |
|---|---|
| `id` | Required agent identifier. |
| `state` | Initial shared state; defaults to an empty map. |
| `node` | Declares a node function. At least one node is required. |
| `decision` | Declares the decision policy. Required. |
| `max_steps` | Maximum node executions; runtime default is 10. |
| `execution_timeout` | Invocation timeout in milliseconds; runtime default is 30,000. |
| `llm` | LLM adapter and model configuration. |
| `conversation_memory` | Retains the `messages` state entry between invocations. |
| `conversation` | Configures global Conversation Management options. |
| `rag_config` | Configures the RAG retriever. |

Node identifiers must be string literals in the DSL. They are converted to atoms at compile time; do not construct them from runtime input.

### Node functions

A node receives one context map and must return a map of state updates. The context contains `input`, the current application-defined shared-state fields, and optional capabilities injected by the Erlang runtime.

```elixir
node "answer", context do
  %{
    answer: context.input,
    processed: true
  }
end
```

Nodes do not mutate shared state directly. Hayata merges each successful returned map into shared state: returned values replace matching keys, while omitted keys remain unchanged.

### Decision policy

The decision context contains `agent_id`, `state`, the original invocation `input`, `step`, `max_steps`, and `parallel_results` (which is `undefined` when no parallel results are available).

```elixir
decision do
  on_step 0, context do
    next "answer", input: context.input
  end

  on_step 1, context do
    finish context.state
  end
end
```

Supported decisions mirror the Erlang contract:

- `next "node_id", input: value` schedules one node.
- `parallel ["node_a", "node_b"], input: value` schedules multiple nodes.
- `finish value` completes the invocation and returns the value.

Parallel nodes receive the same input and shared state. Their results remain independent and are exposed through `parallel_results` in the order of the requested node identifiers.

The DSL supports pattern matching on the decision context:

```elixir
decision do
  on_step _, %{state: %{status: :pending}} = context do
    next "process", input: context.input
  end

  on_step _, %{state: %{status: :completed}} = context do
    finish context.state
  end
end
```

Duplicate literal node identifiers and duplicate literal numeric steps are rejected when the DSL is compiled.

## Start and supervise an agent

A DSL module provides an OTP child specification and can be supervised like any other child:

```elixir
children = [MyApp.SupportAgent]

{:ok, supervisor_pid} =
  Supervisor.start_link(children, strategy: :one_for_one)
```

The public `Hayata.Agent` functions accept the PID of the agent supervision tree, not the internal coordinator PID. The API resolves the coordinator through the Erlang supervision tree.

For a standalone agent:

```elixir
{:ok, agent_supervisor_pid} =
  Hayata.Agent.start_link(MyApp.SupportAgent.config())
```

## Agent API

| Function | Description |
|---|---|
| `child_spec(config)` | Builds an OTP child specification. |
| `start_link(config)` | Starts an agent supervision tree. |
| `coordinator(agent_supervisor_pid)` | Returns the internal coordinator PID. |
| `run(agent_supervisor_pid, input, options \\ %{})` | Starts an asynchronous invocation. |
| `result(agent_supervisor_pid)` | Returns the most recent invocation result, if available. |
| `state(agent_supervisor_pid)` | Returns the current shared state. |
| `info(agent_supervisor_pid)` | Returns operational information. |
| `recover(agent_supervisor_pid)` | Attempts recovery of an invocation that requires recovery. |
| `stop(agent_supervisor_pid)` | Stops the agent and its complete supervision tree. |
| `stream(agent_supervisor_pid, input, options \\ [])` | Starts invocation and returns a lazy Elixir stream of invocation events. |
| `pending_interventions(agent_supervisor_pid)` | Returns pending interventions keyed by intervention ID. |
| `resume(agent_supervisor_pid, intervention_id, response)` | Resumes a node after a human response. |

Start an invocation and subscribe to its terminal result:

```elixir
{:ok, invocation_id} =
  Hayata.Agent.run(agent_supervisor_pid, %{question: "How does Hayata work?"},
    subscriber: self()
  )

receive do
  {:hayata_agent_result, ^invocation_id, {:ok, result}} -> result
  {:hayata_agent_result, ^invocation_id, {:error, reason}} -> {:error, reason}
end
```

Invocations are asynchronous. `Hayata.Agent.result/1` returns `{:error, :no_result}` before a result is available.

## Streaming

Streaming forwards the Erlang runtime's events directly to the subscriber PID. Elixir does not create a receiver process or an intermediate streaming layer.

```elixir
{:ok, invocation_id} =
  Hayata.Agent.run(
    agent_supervisor_pid,
    %{question: "Explain the execution model"},
    stream: true,
    subscriber: self()
  )
```

The subscriber receives:

```elixir
{:hayata_agent_event, invocation_id, event}
```

Each event is a map containing `type`, `sequence` (monotonically increasing within the invocation), and `data`. Lifecycle event types include `invocation_started`, `node_started`, `node_partial_result`, `node_completed`, `invocation_completed`, and `invocation_failed`.

Streaming requires `subscriber` and is disabled by default. Stream events do not replace the terminal `hayata_agent_result` notification; both are delivered. Events from parallel nodes may interleave, so use `node_id` and `execution_id` in event data to associate them with an execution.

### Enumerable streaming API

Hayata also provides `Hayata.Agent.stream/3`, which exposes
agent events as a lazy Elixir stream.

```elixir
agent_sup_pid
|> Hayata.Agent.stream(%{input: "Hello"}, timeout: 30_000)
|> Enum.each(fn event ->
  IO.inspect(event)
end)
```

The invocation starts when the stream is enumerated.

The stream yields the same event maps produced by the Erlang runtime,
including the terminal `:invocation_completed` or `:invocation_failed`
event.

The `:timeout` option controls the maximum inactivity period between
events. It defaults to 30 seconds and is reset whenever an event
arrives. Use `timeout: :infinity` to disable it.

```elixir
events =
  agent_sup_pid
  |> Hayata.Agent.stream(%{input: "Hello"}, timeout: 10_000)
  |> Enum.to_list()
```

The stream uses an isolated receiver process for each enumeration.
This keeps the consumer mailbox clean when enumeration is halted
early, for example with `Enum.take/2`.

`Hayata.Agent.StreamError` is raised when the invocation fails,
the receiver terminates unexpectedly, or the inactivity timeout
expires.

The manual subscriber API (`run/3` with `subscriber` and `stream`)
remains available and unchanged.

## Human-in-the-loop (HITL)

A node can pause an invocation and request a human decision by
returning `{:interrupt, request}`. The request can be any term meaningful
to the application. Hayata persists the intervention before emitting
the `:human_intervention_required` event.

When the node is resumed, it runs again with the reserved
`context.hayata_intervention` value containing the `:intervention_id`,
`:request`, and `:response`:

```elixir
node "approval", context do
  case Map.get(context, :hayata_intervention) do
    nil ->
      {:interrupt,
       %{
         kind: :purchase_order_approval,
         message: "A human must approve this purchase order",
         document: context.input
       }}

    %{response: response} ->
      %{
        approval: response,
        document: context.input,
        processed: true
      }
  end
end
```

The first execution returns the request. After a response is submitted,
Hayata re-executes only this node; previously completed nodes are not
repeated.

### Sequential HITL with Hayata.Agent.stream/3

The stream is lazy: the invocation starts when it is enumerated. Handle
the intervention event inside the enumeration and call
`Hayata.Agent.resume/3` before continuing. This keeps the same stream
enumeration—and therefore the same invocation—alive while the
interrupted node resumes.

```elixir
def run(supervisor, input) do
  supervisor
  |> Hayata.Agent.stream(input, timeout: :infinity)
  |> Enum.reduce_while({:ok, nil}, fn event, _acc ->
    IO.inspect(event, label: "Agent event")

    case event.type do
      :human_intervention_required ->
        intervention = event.data
        IO.inspect(intervention.request, label: "Approval required")

        response = %{
          approved: true,
          comment: "Approved by a human"
        }

        case Hayata.Agent.resume(
               supervisor,
               intervention.intervention_id,
               response
             ) do
          {:ok, execution_id} ->
            IO.inspect(execution_id, label: "Resumed execution")
            {:cont, {:ok, nil}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end

      :invocation_completed ->
        {:halt, {:ok, event.data}}

      :invocation_failed ->
        {:halt, {:error, event.data}}

      _ ->
        {:cont, {:ok, nil}}
    end
  end)
end
```

The example uses an automatic response to keep the flow self-contained;
replace it with a UI interaction, message queue, or other application
mechanism for collecting the human decision. `timeout: :infinity`
disables the stream's inactivity timeout while waiting for the response.
The agent's `execution_timeout` is a separate runtime setting.

Do not halt the stream when the intervention event arrives. Resume the
intervention from inside the callback and return `{:cont, accumulator}`
so enumeration can receive events produced by the resumed node.
Do not enumerate the same stream a second time: each enumeration starts
a new invocation.

### Parallel HITL with Hayata.Agent.stream/3

The same consumer pattern works for parallel transitions. In this
example, the approval branch pauses for a human response while the
enrichment branch runs independently. The reducer handles the approval
event and continues consuming the same stream; the runtime performs
fan-in after both branches have completed.

```elixir
defmodule ParallelApproval.Agent do
  use Hayata.Agent

  agent do
    id "parallel_approval_example"
    state %{}

    node "approval", context do
      case Map.get(context, :hayata_intervention) do
        nil ->
          {:interrupt,
           %{
             type: :document_approval,
             message: "Please approve this document",
             document_id: context.input.document_id
           }}

        %{response: response} ->
          %{
            approval: response,
            document_id: context.input.document_id
          }
      end
    end

    node "enrichment", context do
      %{
        document_id: context.input.document_id,
        metadata: %{
          source: "automatic_enrichment",
          enriched: true
        }
      }
    end

    decision do
      on_step 0, context do
        parallel ["approval", "enrichment"], input: context.input
      end

      on_step 2, context do
        [approval, enrichment] = context.parallel_results
        finish %{approval: approval, enrichment: enrichment}
      end
    end

    max_steps 5
    execution_timeout 60_000
  end
end

defmodule ParallelApproval do
  def run do
    input = %{
      document_id: "DOC-001",
      document: "Document awaiting approval"
    }

    with {:ok, supervisor} <-
           Hayata.Agent.start_link(ParallelApproval.Agent.config()) do
      try do
        stream =
          Hayata.Agent.stream(
            supervisor,
            input,
            timeout: :infinity
          )

        consume(stream, supervisor)
      after
        Hayata.Agent.stop(supervisor)
      end
    end
  end

  defp consume(stream, supervisor) do
    Enum.reduce_while(stream, {:ok, nil}, fn event, _acc ->
      IO.inspect(event, label: "Agent event")

      case event.type do
        :human_intervention_required ->
          intervention = event.data
          IO.inspect(intervention.request, label: "Approval required")

          response = %{
            approved: true,
            comment: "Approved by a human"
          }

          case Hayata.Agent.resume(
                 supervisor,
                 intervention.intervention_id,
                 response
               ) do
            {:ok, execution_id} ->
              IO.inspect(execution_id, label: "Resumed execution")
              {:cont, {:ok, nil}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end

        :invocation_completed ->
          {:halt, {:ok, event.data}}

        :invocation_failed ->
          {:halt, {:error, event.data}}

        _ ->
          {:cont, {:ok, nil}}
      end
    end)
  end
end
```

For multiple interrupted branches, the consumer receives one
`:human_intervention_required` event per intervention. Call `resume/3`
with each event's own `intervention_id`; resolving one intervention
does not resolve the others.

### Inspecting pending interventions

`Hayata.Agent.pending_interventions/1` returns a map keyed by
intervention ID. `Hayata.Agent.info/1` also exposes
`pending_interventions` and the agent's `:waiting_for_input` status.

```elixir
pending = Hayata.Agent.pending_interventions(supervisor)

Enum.each(pending, fn {intervention_id, intervention} ->
  IO.inspect({intervention_id, intervention.request})
end)
```

A new invocation is rejected while interventions are pending.
`Hayata.Agent.resume/3` returns `{:ok, execution_id}` when the
interrupted node execution is restarted, or an error tuple if the
intervention cannot be found or resumed.

## Node capabilities

The Erlang runtime injects capabilities into a node's context when the relevant agent configuration or invocation option is enabled. A node uses a capability by accessing the function in `context` and calling it with the arguments defined by its Erlang contract.

No additional Elixir registry, wrapper module, or agent-level tool configuration is required.

### LLM generation

Configure an adapter and model in the DSL:

```elixir
llm %{
  adapter: MyApp.LLMAdapter,
  model: "my-model"
}
```

When configured, `context.hayata_llm` is a function that accepts one normalized request map and returns the normalized result tuple. The request must contain a `messages` list.

```elixir
node "generate", context do
  request = %{
    messages: [
      %{role: :user, content: [%{type: :text, text: "Summarize the report"}]}
    ]
  }

  case context.hayata_llm.(request) do
    {:ok, response} -> %{response: response}
    {:error, reason} -> %{llm_error: reason}
  end
end
```

The configured model and provider adapter are selected by the agent's `llm` configuration. Provider-specific request formats belong in the adapter, not in the Elixir DSL.

### LLM streaming

When an LLM is configured, `context.hayata_llm_stream` is also available. It accepts a normalized request and uses the invocation's streaming configuration. Invocation streaming must be enabled and a subscriber must be supplied. Otherwise the capability returns an `unsupported_capability` error for streaming. LLM stream events use the same invocation subscriber.

### Tool-calling loop

When an LLM is configured, `context.hayata_tool_loop` is a function with three arguments:

```elixir
context.hayata_tool_loop.(request, tools, max_iterations)
```

The node supplies the tools for that call. Each tool map contains `name` (non-empty binary), `description`, `parameters` (object schema), and `handler` (function receiving the validated argument map).

```elixir
node "assistant", context do
  search_tool = %{
    name: "search_products",
    description: "Search the product catalog",
    parameters: %{
      type: :object,
      properties: %{query: %{type: :string}},
      required: ["query"]
    },
    handler: fn arguments ->
      MyApp.Products.search(Map.fetch!(arguments, "query"))
    end
  }

  request = %{
    messages: [
      %{role: :user, content: [%{type: :text, text: "Find vintage robot toys"}]}
    ]
  }

  case context.hayata_tool_loop.(request, [search_tool], 5) do
    {:ok, result} -> %{response: result.response, messages: result.messages}
    {:error, reason} -> %{tool_error: reason}
  end
end
```

The tool loop validates definitions and arguments, calls the LLM, executes requested handlers, adds tool results to the conversation, and continues until a final response or the iteration limit. Tools are supplied by the node for each call; Hayata does not register them globally on the agent.

### RAG retrieval

Configure a retriever function of arity two, or a `{Module, Function}` pair that exports an arity-two function:

```elixir
rag_config %{
  retrieve: fn query, options ->
    MyApp.KnowledgeBase.search(query, options)
  end
}
```

The retriever receives a non-empty binary query and an options map. It must return `{:ok, %{documents: documents}}` or `{:error, reason}`. Each document requires a non-empty binary `id`, binary `content`, and map `metadata`; an optional `score` must be numeric.

```elixir
{:ok,
 %{
   documents: [
     %{
       id: "document-1",
       content: "Relevant document content",
       metadata: %{source: "knowledge-base"},
       score: 0.92
     }
   ]
 }}
```

When `rag_config` is provided, `context.hayata_rag` is a function with two arguments:

```elixir
context.hayata_rag.("How does recovery work?", %{limit: 5})
```

It returns the normalized document result or an error tuple. The application owns indexing, embeddings, storage, and retrieval; Hayata validates the retriever configuration and its results.

## Conversation memory

Enable conversation memory in the DSL:

```elixir
conversation_memory true
```

When enabled, Hayata carries the `messages` entry from the current shared state into the next invocation. Other state entries are reset to their configured initial values.

This is not a vector or semantic memory system and does not independently guarantee persistence across agent or VM restarts. The application remains responsible for building and updating `messages` in the format expected by its LLM adapter.

## Conversation Management

Conversation Management provides configurable handling of conversation messages when nodes invoke the LLM through `context.hayata_conversation` or `context.hayata_conversation_default`.

Configure it globally in the agent DSL:

```elixir
defmodule MyApp.SupportAgent do
  use Hayata.Agent

  agent do
    id "support_agent"

    llm %{
      adapter: MyApp.LLMAdapter,
      model: "my-model"
    }

    conversation_memory true

    conversation %{
      strategy: :summarize,
      max_turns: 10,
      budget: %{
        context_window_tokens: 128_000,
        max_output_tokens: 8_192,
        safety_margin_tokens: 1_024
      },
      max_tool_iterations: 5,
      tools: [],
      summarization: %{}
    }

    # Nodes and decision policy...
  end
end
```

The `conversation` expression is optional. Agents without it retain the existing behavior and do not receive the default two-argument conversation capability.

### Strategies

The `strategy` option controls how conversation history is managed:

| Strategy | Description |
|---|---|
| `:none` | Does not apply conversation history reduction. |
| `:sliding_window` | Retains the most recent conversation turns within the configured limits. |
| `:summarize` | Summarizes older conversation history while retaining recent messages. |

### Options

| Option | Description |
|---|---|
| `strategy` | History management strategy. |
| `max_turns` | Maximum number of recent conversation turns to retain. |
| `budget` | Token budget configuration for the conversation. |
| `max_tool_iterations` | Maximum number of tool-calling iterations. |
| `tools` | Default tool definitions available to the conversation. |
| `summarization` | Summarization configuration. |

The `budget` map requires:

| Field | Description |
|---|---|
| `context_window_tokens` | Model context window size in tokens. |
| `max_output_tokens` | Maximum tokens reserved for generated output. |
| `safety_margin_tokens` | Additional token allowance reserved as a safety margin. |

Token counting uses the adapter's count_tokens/2 callback when available. Otherwise, Hayata uses an internal token estimate.

### Using Conversation from a node

When an LLM and global conversation configuration are available, nodes receive `context.hayata_conversation` and `context.hayata_conversation_default`.

The default capability accepts the current messages and a normalized question:

```elixir
node "answer", context do
  messages = Map.get(context.state, :messages, [])

  question = %{
    role: :user,
    content: [
      %{type: :text, text: context.input}
    ]
  }

  context.hayata_conversation_default.(messages, question)
end
```

The conversation execution handles the LLM interaction and normalizes its result into a state-update map. The node can return that map directly; the runtime remains responsible for applying the updates to the agent state.

### Per-call overrides

A node can override global conversation options by using the three-argument capability:

```elixir
node "answer", context do
  messages = Map.get(context.state, :messages, [])

  question = %{
    role: :user,
    content: [
      %{type: :text, text: context.input}
    ]
  }

  context.hayata_conversation.(
    messages,
    question,
    %{
      strategy: :sliding_window,
      budget: %{
        max_output_tokens: 4_096
      }
    }
  )
end
```

Overrides are merged with the global configuration. Nested maps are merged recursively, and explicitly supplied override values take precedence over global values.

The current `conversation_summary` is obtained from the agent context and takes precedence over any summary supplied through configuration overrides.

The two-argument capability uses the global configuration. The three-argument capability accepts per-call overrides.

Conversation Management is opt-in: nodes decide when to invoke it and what messages and question to provide. It does not automatically intercept every LLM call or change the agent's decision policy.

## Build and test

Run the Elixir checks with Mix:

```sh
mix compile
mix test
```

The Erlang test suite remains independently available:

```sh
rebar3 compile
rebar3 eunit
```

Mix and Rebar3 both use `_build`. Remove the shared build directory when switching between the two build systems:

```sh
rm -rf _build
```

## Scope of the Elixir integration

The Elixir integration provides an OTP-compatible agent API, a declarative DSL, invocation and recovery functions, direct event delivery to subscriber PIDs, and access to the LLM, LLM streaming, tool-loop, and RAG capabilities through the node context.

Execution, supervision, persistence, recovery, validation, LLM adapters, tool execution, and RAG result normalization remain responsibilities of the Erlang/OTP core.
