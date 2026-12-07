defmodule Eab.PiTest do
  use ExUnit.Case, async: false
  alias Eab.{Command, Model, Pi, PiGateway, Store}

  setup do
    prefix = "runs/pi-test-#{System.unique_integer([:positive])}/case"
    Store.write("#{prefix}/attempt.json", %{})
    Application.put_env(:eab, :http_retry_sleep, fn _ -> :ok end)

    on_exit(fn ->
      Application.delete_env(:eab, :http_request)
      Application.delete_env(:eab, :http_retry_sleep)
      File.rm_rf!(Store.path(Path.dirname(prefix)))
    end)

    %{prefix: prefix}
  end

  defp endpoint(backend),
    do: %{
      "url" => "http://synthetic",
      "backend" => backend,
      "model" => "synthetic-model",
      "context" => 32768
    }

  test "fresh Pi sessions send identical initial prompts and tools", %{prefix: prefix} do
    workspace = Store.path("#{prefix}/workspace")
    File.mkdir_p!(workspace)
    model = %{"backend" => "openai_subscription", "model" => "frozen-model"}
    settings = Eab.OpenAI.settings(%{})

    inputs =
      for attempt <- 1..2 do
        config = Pi.config(model, settings, "Repair the reported defect.", "Preserve behavior.")
        path = "#{prefix}/fresh-#{attempt}.json"
        Store.write(path, config)

        handler = fn
          %{"type" => "request"} = frame, [] ->
            reply = %{
              "id" => frame["id"],
              "status" => 400,
              "content_type" => "application/json",
              "body" => Jason.encode!(%{"error" => %{"message" => "Input captured"}})
            }

            {reply, [Map.take(frame["body"], ~w(model input instructions tools))]}

          %{"type" => "request"}, _ ->
            flunk("Input capture must not retry")

          _, state ->
            {nil, state}
        end

        result =
          Command.exchange(
            "/opt/pi/node",
            ["/opt/pi/bridge.mjs", Store.path(path)],
            [],
            handler,
            cd: workspace,
            timeout: 45
          )

        [input] = result["state"]
        assert Jason.encode!(input) =~ "Repair the reported defect."
        assert input["tools"] != []
        input
      end

    assert Enum.at(inputs, 0) == Enum.at(inputs, 1)
  end

  test "real Pi reconnects during token counting and finishes using each native adapter",
       %{prefix: prefix} do
    parent = self()

    for backend <- ["llama_cpp", "strata", "maya"] do
      model = endpoint(backend)
      settings = Model.settings(model)
      path = "#{prefix}/#{backend}"
      workspace = Store.path("#{path}/workspace")
      File.mkdir_p!(workspace)

      config =
        Pi.config(
          model,
          settings,
          "Write repaired.txt containing fixed, then summarize.",
          "Use the write tool."
        )

      Store.write("#{path}/config.json", config)
      counts = :counters.new(1, [])

      Application.put_env(:eab, :http_request, fn opts ->
        payload = opts[:json]

        if String.ends_with?(opts[:url], "tokens") do
          :counters.add(counts, 1, 1)

          if :counters.get(counts, 1) == 1,
            do: {:error, %Req.TransportError{reason: :timeout}},
            else: {:ok, %{status: 200, body: count_reply(backend, 42)}}
        else
          send(parent, {:generation, backend, payload})

          tool_done =
            Enum.any?(payload["messages"], fn message ->
              message["role"] == "tool" or
                (is_list(message["content"]) and
                   Enum.any?(message["content"], &(&1["type"] == "tool_result")))
            end)

          {:ok, %{status: 200, body: response(backend, tool_done)}}
        end
      end)

      state = Pi.state(model, "secret", settings, path, fn _ -> :ok end)

      run_id = prefix |> String.split("/") |> Enum.at(1)

      result =
        Eab.Activity.with_case(run_id, backend, "secret", fn ->
          Command.exchange(
            "/opt/pi/node",
            ["/opt/pi/bridge.mjs", Store.path("#{path}/config.json")],
            state,
            &Pi.handle/2,
            cd: workspace,
            timeout: 45
          )
        end)

      assert Pi.finish(result) == %{
               "calls" => 2,
               "generated_tokens" => 24,
               # Each call: a 42-token prompt and a 12-token reply.
               "peak_context_tokens" => 54,
               "stop_reason" => "agent_completed",
               "measurement" => %{"attempt_ms" => 0}
             }

      assert File.read!(Path.join(workspace, "repaired.txt")) == "fixed"
      activity = File.read!(Store.path("runs/#{run_id}/#{backend}/activity.log"))
      assert activity =~ "write"
      assert activity =~ "repaired.txt"
      assert activity =~ "Model call 1"
      assert activity =~ "retry 1/5 in 1s"
      assert :counters.get(counts, 1) == 3
      assert_receive {:generation, ^backend, first}

      if backend == "strata" do
        refute Map.has_key?(first, "thinking")
        refute Map.has_key?(first, "output_config")
        refute Map.has_key?(first, "reasoning_budget_tokens")
      end

      if backend == "maya" do
        # Maya's loop guard stays on, and with only the context bounding the reply Maya sizes it.
        refute Map.has_key?(first, "loop_guard")
        refute Map.has_key?(first, "max_tokens")
      end

      assert Jason.encode!(first["messages"]) =~ "Write repaired.txt"
      refute Jason.encode!(first["messages"]) =~ "echo with value ready"
      assert_receive {:generation, ^backend, second}
      assert Jason.encode!(second["messages"]) =~ "repaired.txt"
      assert Jason.encode!(second["messages"]) =~ "Investigating the ticket"
      refute_receive {:generation, ^backend, _}
      assert File.read!(Store.path("#{path}/pi-events.jsonl")) =~ "tool_execution_end"
      refute File.read!(Store.path("#{path}/config.json")) =~ "secret"
    end
  end

  test "cancelling a Pi exchange drains a pending connection retry", %{prefix: prefix} do
    parent = self()
    model = endpoint("strata")
    state = Pi.state(model, "", Model.settings(model), prefix, fn _ -> :ok end)

    Application.put_env(:eab, :http_request, fn _ ->
      send(parent, :request)
      {:error, %Req.TransportError{reason: :timeout}}
    end)

    Application.put_env(:eab, :http_retry_sleep, fn _ ->
      send(parent, {:retry_wait, self()})

      receive do
        :continue -> :ok
      after
        10_000 -> raise "Retry cancellation test watchdog expired"
      end
    end)

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}]}
    }

    script = "printf '%s\\n' " <> Command.quote(Jason.encode!(frame)) <> "; read reply"

    {owner, monitor} =
      spawn_monitor(fn ->
        Command.exchange("sh", ["-c", script], state, &Pi.handle/2, timeout: 15)
      end)

    on_exit(fn ->
      Process.exit(owner, :kill)
      Command.await_scope(owner)
    end)

    assert_receive :request, 3000
    assert_receive {:retry_wait, callback}, 3000
    callback_monitor = Process.monitor(callback)
    Process.exit(owner, :kill)
    Command.await_owner(owner)
    Command.await_scope(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 3000
    assert_receive {:DOWN, ^callback_monitor, :process, ^callback, _}, 3000
    refute_receive :request
  end

  test "real Pi stops at the token budget without retrying and keeps the edited file", %{
    prefix: prefix
  } do
    model = endpoint("llama_cpp")
    settings = Model.settings(model, %{"max_tokens" => 12})
    workspace = Store.path("#{prefix}/workspace")
    File.mkdir_p!(workspace)

    Store.write(
      "#{prefix}/config.json",
      Pi.config(model, settings, "Repair the file.", "Use write.")
    )

    Application.put_env(:eab, :http_request, fn opts ->
      body =
        if String.ends_with?(opts[:url], "tokens"),
          do: %{"input_tokens" => 42},
          else: response("llama_cpp", false)

      {:ok, %{status: 200, body: body}}
    end)

    opts = [cd: workspace, timeout: 45]

    result =
      Command.exchange(
        "/opt/pi/node",
        ["/opt/pi/bridge.mjs", Store.path("#{prefix}/config.json")],
        Pi.state(model, "", settings, prefix, fn _ -> :ok end),
        &Pi.handle/2,
        opts
      )

    assert Pi.finish(result)["stop_reason"] == "token_budget"
    assert Pi.finish(result)["calls"] == 1
    assert Pi.finish(result)["generated_tokens"] == 12
    assert File.read!(Path.join(workspace, "repaired.txt")) == "fixed"
  end

  # A reply may fill the context window, and its stream is far larger than its text: one
  # reply of 155,225 tokens streamed 35 MB and once ended an attempt as an evaluation error.
  test "real Pi receives a reply whose stream is larger than 16 MiB", %{prefix: prefix} do
    parent = self()
    model = endpoint("llama_cpp")
    settings = Model.settings(model)
    workspace = Store.path("#{prefix}/workspace")
    File.mkdir_p!(workspace)
    Store.write("#{prefix}/config.json", Pi.config(model, settings, "Repair the file.", ""))
    # Servers repeat these fields in every chunk; together they make the stream's size.
    padding = String.duplicate("0", 2048)

    Application.put_env(:eab, :http_request, fn opts ->
      if String.ends_with?(opts[:url], "tokens") do
        {:ok, %{status: 200, body: %{"input_tokens" => 42}}}
      else
        allowance = opts[:json]["max_tokens"]

        chunk = fn delta, finish ->
          %{
            "id" => "synthetic",
            "system_fingerprint" => padding,
            "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]
          }
        end

        thinking = for _ <- 1..9000, do: chunk.(%{"reasoning_content" => "Still thinking. "}, nil)

        last =
          chunk.(%{"reasoning_content" => "End of the long reply."}, "length")
          |> Map.put("usage", %{"prompt_tokens" => 42, "completion_tokens" => allowance})

        body =
          sse([chunk.(%{"role" => "assistant"}, nil) | thinking] ++ [last]) <> "data: [DONE]\n\n"

        send(parent, {:reply_bytes, byte_size(body)})
        {:ok, %{status: 200, body: body}}
      end
    end)

    result =
      Command.exchange(
        "/opt/pi/node",
        ["/opt/pi/bridge.mjs", Store.path("#{prefix}/config.json")],
        Pi.state(model, "", settings, prefix, fn _ -> :ok end, false),
        &Pi.handle/2,
        cd: workspace,
        timeout: 120
      )

    assert_receive {:reply_bytes, bytes}
    assert bytes > 16 * 1024 * 1024
    refute_receive {:reply_bytes, _}
    # The reply fills the window, so the attempt ends as a context cutoff and is graded.
    assert Pi.finish(result)["stop_reason"] == "context_budget"
    assert Pi.finish(result)["calls"] == 1
    assert File.read!(Store.path("#{prefix}/pi-events.jsonl")) =~ "End of the long reply."
  end

  test "a final reply cut at its allowance records which budget ended the attempt", %{
    prefix: prefix
  } do
    model = endpoint("llama_cpp")
    settings = Model.settings(model, %{"max_tokens" => 100})

    finish = fn last_stop, generated, bound ->
      start = %{
        Pi.state(model, "", settings, prefix, fn _ -> :ok end, false)
        | calls: 3,
          generated_tokens: generated,
          reply_bound: bound
      }

      state =
        Enum.reduce(
          [
            %{
              "type" => "event",
              "event" => %{
                "type" => "message_end",
                "message" => %{"role" => "assistant", "stopReason" => last_stop}
              }
            },
            %{"type" => "event", "event" => %{"type" => "agent_settled", "aborted" => false}},
            %{"type" => "exit", "code" => 0}
          ],
          start,
          fn frame, state -> elem(Pi.handle(frame, state), 1) end
        )

      Pi.finish(%{"state" => state, "returncode" => 0})["stop_reason"]
    end

    assert finish.("stop", 60, "generation") == "agent_completed"
    assert finish.("length", 60, "generation") == "token_budget"
    assert finish.("length", 60, "context") == "context_budget"
    assert finish.("length", 60, "response") == "response_budget"
    # Attempts recorded before the gateway named the bound fall back to the budget used.
    assert finish.("length", 60, nil) == "response_budget"
    assert finish.("length", 100, nil) == "token_budget"
  end

  test "a run made with a generation budget may use what is left of it and of the context", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("llama_cpp")
    settings = Model.settings(model, %{"max_tokens" => 1000})
    assert is_nil(settings["response_tokens"])
    window = settings["window_tokens"]

    assert Pi.config(model, settings, "", "")["models"]["providers"]["benchmark"]["models"]
           |> hd()
           |> Map.fetch!("maxTokens") == 1000

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/chat/completions",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    # The server counts the prompt, then streams a reply cut at its allowance.
    serve = fn count ->
      Application.put_env(:eab, :http_request, fn opts ->
        if String.ends_with?(opts[:url], "tokens") do
          {:ok, %{status: 200, body: %{"input_tokens" => count}}}
        else
          allowance = opts[:json]["max_tokens"]
          send(parent, {:allowance, allowance})

          body =
            sse([
              %{
                "id" => "synthetic",
                "choices" => [
                  %{
                    "index" => 0,
                    "delta" => %{"role" => "assistant", "reasoning_content" => "Still thinking"},
                    "finish_reason" => "length"
                  }
                ],
                "usage" => %{"prompt_tokens" => count, "completion_tokens" => min(allowance, 10)}
              }
            ]) <> "data: [DONE]\n\n"

          {:ok, %{status: 200, body: body}}
        end
      end)
    end

    state = Pi.state(model, "", settings, prefix, fn _ -> :ok end, false)

    serve.(42)
    {reply, state} = PiGateway.request(frame, state)
    assert reply["status"] == 200
    assert_receive {:allowance, 1000}
    assert state.reply_bound == "generation"

    # A long prompt leaves less room in the window than the generation budget left.
    serve.(window - 508)
    {reply, state} = PiGateway.request(frame, state)
    assert reply["status"] == 200
    assert_receive {:allowance, 500}
    assert state.reply_bound == "context"
    assert Store.read("#{prefix}/request-0001.json")["max_tokens"] == 500

    # The model is stopped before a call only when the prompt leaves no room at all.
    serve.(window - 8)
    {reply, stopped} = PiGateway.request(frame, state)
    assert reply["status"] == 429
    assert stopped.stop_reason == "context_budget"
    assert stopped.calls == 2
    refute_receive {:allowance, _}
  end

  test "a local run has no generation budget: only the context window ends a reply", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("llama_cpp")
    settings = Model.settings(model)
    assert is_nil(settings["max_tokens"])
    assert is_nil(settings["response_tokens"])
    window = settings["window_tokens"]

    config = Pi.config(model, settings, "", "")
    # Pi needs a number for its bookkeeping; the gateway sets each reply's real limit.
    assert hd(config["models"]["providers"]["benchmark"]["models"])["maxTokens"] == window
    # The bridge delivers a reply in one piece, so Pi must not time a whole reply out.
    assert config["settings"]["httpIdleTimeoutMs"] == 0

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/chat/completions",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    serve = fn count ->
      Application.put_env(:eab, :http_request, fn opts ->
        if String.ends_with?(opts[:url], "tokens") do
          {:ok, %{status: 200, body: %{"input_tokens" => count}}}
        else
          allowance = opts[:json]["max_tokens"]
          send(parent, {:allowance, allowance})

          body =
            sse([
              %{
                "id" => "synthetic",
                "choices" => [
                  %{
                    "index" => 0,
                    "delta" => %{"role" => "assistant", "reasoning_content" => "Still thinking"},
                    "finish_reason" => "length"
                  }
                ],
                "usage" => %{"prompt_tokens" => count, "completion_tokens" => allowance}
              }
            ]) <> "data: [DONE]\n\n"

          {:ok, %{status: 200, body: body}}
        end
      end)
    end

    # However much the attempt has generated, the next reply gets all the room left.
    state = Pi.state(model, "", settings, prefix, fn _ -> :ok end, false)
    state = %{state | generated_tokens: 5_000_000}

    serve.(42)
    {reply, state} = PiGateway.request(frame, state)
    assert reply["status"] == 200
    assert_receive {:allowance, allowance}
    assert allowance == window - 42 - 8
    assert state.reply_bound == "context"
    assert state.generated_tokens == 5_000_000 + allowance
    # The call's prompt and reply together are the attempt's peak context so far (ADR 0022).
    assert state.peak_context == 42 + allowance
    assert Store.read("#{prefix}/agent-progress.json")["peak_context_tokens"] == 42 + allowance
    assert Store.read("#{prefix}/request-0000.json")["max_tokens"] == allowance

    # A reply cut there ends the attempt as a context cutoff, never a generation one.
    cut = %{state | settled: true, assistant: true, last_stop: "length", exit_code: 0}
    assert Pi.finish(%{"state" => cut, "returncode" => 0})["stop_reason"] == "context_budget"

    serve.(window - 8)
    {reply, stopped} = PiGateway.request(frame, state)
    assert reply["status"] == 429
    assert stopped.stop_reason == "context_budget"
    refute_receive {:allowance, _}

    # The agent is told the one limit it has, and what happens to edits outside its area.
    spec = Eab.Inventory.spec(hd(Eab.Inventory.all()))
    instructions = Eab.Agent.instructions(spec, settings)
    assert instructions =~ "The only limit is the context window: #{window} tokens"
    assert instructions =~ "When the context window is full, the current patch is graded."
    assert instructions =~ "Changes anywhere else are discarded before grading."
    refute instructions =~ "generated tokens total"

    budgeted = Eab.Agent.instructions(spec, Model.settings(model, %{"max_tokens" => 65_536}))
    assert budgeted =~ "Limits: 65536 generated tokens total and #{window} context tokens."
    assert budgeted =~ "If a budget is exhausted, the current patch is graded."

    # Under a case allowance (ADR 0021) the agent is told it, and that running out fails.
    release = %{
      "cases" => [spec["id"]],
      "allowance" => %{
        "validator" => "Fixture validator",
        "multiple" => 2,
        "minimum_tokens" => 16_384,
        "validator_tokens" => %{spec["id"] => [19_000]}
      }
    }

    allowed = Eab.Allowance.settings(settings, release, spec["id"])
    limited = Eab.Agent.instructions(spec, allowed)
    assert limited =~ "This task has an allowance of 38000 generated tokens in total"
    assert limited =~ "The context window is #{window} tokens for the whole conversation"
    assert limited =~ "counts as failed, whatever its patch"
    refute limited =~ "the current patch is graded"

    # The gateway stops the attempt there without calling the model.
    Application.put_env(:eab, :http_request, fn _ ->
      flunk("The allowance must prevent network access")
    end)

    spent = %{state | settings: allowed, generated_tokens: 38_000, stop_reason: nil}
    {reply, stopped} = PiGateway.request(frame, spent)
    assert reply["status"] == 429
    assert stopped.stop_reason == "token_budget"
  end

  test "the bash watchdog kills a command that never exits and Pi continues", %{prefix: prefix} do
    parent = self()
    model = endpoint("llama_cpp")
    settings = Model.settings(model)
    workspace = Store.path("#{prefix}/workspace")
    File.mkdir_p!(workspace)
    config = Pi.config(model, settings, "Run the check.", "Use bash.")
    assert config["settings"]["shellPath"] == "/opt/pi/bash-watchdog.mjs"
    assert config["bash_timeout_seconds"] == 1200
    Store.write("#{prefix}/config.json", %{config | "bash_timeout_seconds" => 3})
    marker = "eab-watchdog-#{System.unique_integer([:positive])}"
    # The livebook-pr-2800 stall: a VM without halt() leaves head waiting for more lines.
    command =
      "echo started; erl -noshell -eval 'io:format(\"ready~n\")' -extra #{marker} | head -5"

    Application.put_env(:eab, :http_request, fn opts ->
      messages = opts[:json]["messages"] || []

      body =
        cond do
          String.ends_with?(opts[:url], "tokens") ->
            %{"input_tokens" => 42}

          tool = Enum.find(messages, &(&1["role"] == "tool")) ->
            send(parent, {:tool_result, Jason.encode!(tool["content"])})
            response("llama_cpp", true)

          true ->
            bash_call(command)
        end

      {:ok, %{status: 200, body: body}}
    end)

    result =
      Command.exchange(
        "/opt/pi/node",
        ["/opt/pi/bridge.mjs", Store.path("#{prefix}/config.json")],
        Pi.state(model, "", settings, prefix, fn _ -> :ok end),
        &Pi.handle/2,
        cd: workspace,
        timeout: 45
      )

    assert Pi.finish(result)["stop_reason"] == "agent_completed"
    assert_receive {:tool_result, output}
    assert output =~ "started"
    assert output =~ "Command timed out after 3 seconds"

    survivors =
      for pid <- File.ls!("/proc"),
          {:ok, cmdline} <- [File.read("/proc/#{pid}/cmdline")],
          cmdline =~ marker,
          do: pid

    assert survivors == []
  end

  test "each adapter continues past 32 calls and stops exactly at the generation budget", %{
    prefix: prefix
  } do
    parent = self()

    for backend <- ["llama_cpp", "strata", "maya"] do
      model = endpoint(backend)
      settings = Model.settings(model, %{"max_tokens" => 473, "response_tokens" => 12})

      frame = %{
        "type" => "request",
        "id" => "1",
        "method" => "POST",
        "path" => if(backend == "strata", do: "/v1/messages", else: "/v1/chat/completions"),
        "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
      }

      Application.put_env(:eab, :http_request, fn opts ->
        if String.ends_with?(opts[:url], "tokens") do
          {:ok, %{status: 200, body: count_reply(backend, 42)}}
        else
          allowance = opts[:json]["max_tokens"]
          send(parent, {:allowance, allowance})
          {:ok, %{status: 200, body: response(backend, false, allowance)}}
        end
      end)

      state = Pi.state(model, "", settings, "#{prefix}/#{backend}", fn _ -> :ok end)

      state =
        Enum.reduce(1..40, state, fn call, state ->
          {reply, state} = PiGateway.request(frame, state)
          assert reply["status"] == 200
          assert state.calls == call
          assert state.stop_reason == nil
          assert_receive {:allowance, allowance}
          assert allowance == if(call == 40, do: 5, else: 12)
          state
        end)

      assert state.generated_tokens == 473

      Application.put_env(:eab, :http_request, fn _ ->
        flunk("Exhausted generation budget must prevent network access")
      end)

      {reply, stopped} = PiGateway.request(frame, state)
      assert reply["status"] == 429
      assert stopped.calls == 40
      assert stopped.stop_reason == "token_budget"
    end
  end

  test "Maya's own prompt count is the record when its loop guard edits a counted prompt", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("maya")

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/chat/completions",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    # The guard added a note after the count: Maya reads 57 tokens where 42 were counted.
    Application.put_env(:eab, :http_request, fn opts ->
      if String.ends_with?(opts[:url], "/api/tokens") do
        {:ok, %{status: 200, body: count_reply("maya", 42)}}
      else
        send(parent, {:generation, opts[:json]})

        {:ok,
         %{
           status: 200,
           body:
             sse([
               %{
                 "id" => "synthetic",
                 "choices" => [
                   %{"index" => 0, "delta" => %{"content" => "Done."}, "finish_reason" => nil}
                 ]
               },
               %{
                 "id" => "synthetic",
                 "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}],
                 "usage" => %{"prompt_tokens" => 57, "completion_tokens" => 3}
               }
             ]) <> "data: [DONE]\n\n"
         }}
      end
    end)

    state = Pi.state(model, "", Model.settings(model), "#{prefix}/maya", fn _ -> :ok end)
    {reply, state} = PiGateway.request(frame, state)
    assert reply["status"] == 200
    assert_receive {:generation, payload}
    refute Map.has_key?(payload, "loop_guard")
    refute Map.has_key?(payload, "max_tokens")
    refute Map.has_key?(Store.read("#{prefix}/maya/request-0000.json"), "max_tokens")
    usage = Store.read("#{prefix}/maya/usage-0000.json")
    assert usage["input_tokens"] == 57
    assert usage["counted_input_tokens"] == 42
    assert state.peak_context == 60

    # A window smaller than Maya's context keeps the reply limit: Maya's room is larger.
    settings = Model.settings(model, %{"window_tokens" => 16384})
    state = Pi.state(model, "", settings, "#{prefix}/maya-window", fn _ -> :ok end)
    {reply, _} = PiGateway.request(frame, state)
    assert reply["status"] == 200
    assert_receive {:generation, payload}
    assert payload["max_tokens"] == 16384 - 42 - settings["safety_tokens"]
  end

  test "a server that reads more than it counted keeps the attempt going and leaves that room", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("strata")
    settings = Model.settings(model)

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    # Strata counts 40 tokens but its generation reports reading 42, as Strata 0.2 did past
    # 85% of its context (2026-12-05).
    Application.put_env(:eab, :http_request, fn opts ->
      if String.ends_with?(opts[:url], "/count_tokens") do
        {:ok, %{status: 200, body: count_reply("strata", 40)}}
      else
        send(parent, {:allowance, opts[:json]["max_tokens"]})
        {:ok, %{status: 200, body: response("strata", false)}}
      end
    end)

    run_id = prefix |> String.split("/") |> Enum.at(1)
    state = Pi.state(model, "", settings, "#{prefix}/strata", fn _ -> :ok end)

    state =
      Eab.Activity.with_case(run_id, "strata", "", fn ->
        {reply, state} = PiGateway.request(frame, state)
        assert reply["status"] == 200
        assert state.error == nil
        room = settings["window_tokens"] - 40 - settings["safety_tokens"]
        assert_receive {:allowance, ^room}
        usage = Store.read("#{prefix}/strata/usage-0000.json")
        assert usage["input_tokens"] == 42 and usage["counted_input_tokens"] == 40
        assert state.count_shortfall == 2

        # The next reply leaves room for the 2 tokens the server read beyond its count.
        {reply, state} = PiGateway.request(frame, state)
        assert reply["status"] == 200
        shorter = room - 2
        assert_receive {:allowance, ^shorter}
        state
      end)

    assert state.calls == 2

    assert File.read!(Store.path("runs/#{run_id}/strata/activity.log")) =~
             "The server read 42 prompt tokens where 40 were counted"
  end

  test "a Strata run whose thinking is on asks for it, so Strata keeps it near a full context", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("strata")

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{
        "messages" => [%{"role" => "user", "content" => "ticket"}],
        "tools" => [],
        "thinking" => %{"type" => "enabled", "budget_tokens" => 1024}
      }
    }

    Application.put_env(:eab, :http_request, fn opts ->
      route = if String.ends_with?(opts[:url], "/count_tokens"), do: :count, else: :generation
      send(parent, {route, opts[:json]})

      if route == :count,
        do: {:ok, %{status: 200, body: count_reply("strata", 42)}},
        else: {:ok, %{status: 200, body: response("strata", true)}}
    end)

    for {declared, sent} <- [{"on", %{}}, {"xhigh", %{}}, {"off", nil}, {nil, nil}] do
      settings = Model.settings(model, %{"reasoning_effort" => declared})
      state = Pi.state(model, "", settings, "#{prefix}/thinking-#{declared}", fn _ -> :ok end)
      {reply, _} = PiGateway.request(frame, state)
      assert reply["status"] == 200

      # The count reads the same request, so it renders the same prompt.
      assert_receive {:count, counted}
      assert_receive {:generation, generated}
      assert counted["thinking"] == sent and generated["thinking"] == sent
      refute Map.has_key?(generated, "output_config")
    end
  end

  test "a server that refuses a prompt for a full context ends the attempt as a full context", %{
    prefix: prefix
  } do
    model = endpoint("strata")
    settings = Model.settings(model)

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    refusal = %{
      "type" => "error",
      "error" => %{
        "type" => "invalid_request_error",
        "message" => "prompt is too long: 42 tokens"
      }
    }

    Application.put_env(:eab, :http_request, fn opts ->
      if String.ends_with?(opts[:url], "/count_tokens"),
        do: {:ok, %{status: 200, body: count_reply("strata", 42)}},
        else: {:ok, %{status: 400, body: Jason.encode!(refusal)}}
    end)

    state = Pi.state(model, "", settings, "#{prefix}/full", fn _ -> :ok end)
    {reply, stopped} = PiGateway.request(frame, state)
    assert reply["status"] == 429
    assert Jason.decode!(reply["body"])["error"]["type"] == "budget_exhausted"
    assert stopped.stop_reason == "context_budget"
    assert stopped.error == nil
    assert stopped.calls == 0
    assert Store.read("#{prefix}/full/agent-progress.json")["stop_reason"] == "context_budget"

    # A count refused the same way ends it too.
    Application.put_env(:eab, :http_request, fn _ ->
      {:ok, %{status: 400, body: Jason.encode!(refusal)}}
    end)

    {reply, stopped} = PiGateway.request(frame, state)
    assert reply["status"] == 429 and stopped.stop_reason == "context_budget"
  end

  test "budgets stop forwarding, count exact Pi requests and retain endpoint errors", %{
    prefix: prefix
  } do
    model = endpoint("llama_cpp")
    settings = Model.settings(model)
    assert is_nil(settings["max_tokens"])

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/chat/completions",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}], "tools" => []}
    }

    state = Pi.state(model, "private-key", settings, prefix, fn _ -> :ok end)

    Application.put_env(:eab, :http_request, fn _ ->
      flunk("Budget must prevent network access")
    end)

    # A run made with a generation budget keeps it, as when it is resumed.
    budgeted = %{state | settings: Model.settings(model, %{"max_tokens" => 100})}
    {reply, stopped} = PiGateway.request(frame, %{budgeted | generated_tokens: 100})

    assert reply["status"] == 429
    assert stopped.stop_reason == "token_budget"

    Application.put_env(:eab, :http_request, fn opts ->
      assert String.ends_with?(opts[:url], "input_tokens")
      {:ok, %{status: 200, body: %{"input_tokens" => settings["window_tokens"]}}}
    end)

    {_, stopped} = PiGateway.request(frame, state)
    assert stopped.stop_reason == "context_budget"
    assert stopped.calls == 0

    Application.put_env(:eab, :http_request, fn _ -> raise "server failure private-key" end)
    {reply, failed} = PiGateway.request(frame, state)
    assert reply["status"] == 502
    assert failed.error == "server failure [REDACTED]"
    assert Store.read("#{prefix}/agent-progress.json")["error"] == failed.error
  end

  test "exhausted token-count retries retain the cause without starting generation", %{
    prefix: prefix
  } do
    parent = self()
    model = endpoint("strata")
    state = Pi.state(model, "private-key", Model.settings(model), prefix, fn _ -> :ok end)

    Application.put_env(:eab, :http_request, fn opts ->
      send(parent, {:request, opts[:url]})
      {:error, %Req.TransportError{reason: :timeout}}
    end)

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}]}
    }

    {reply, failed} = PiGateway.request(frame, state)
    assert reply["status"] == 502
    assert failed.error =~ "count_tokens: timeout"
    refute failed.error =~ "private-key"
    assert failed.calls == 0
    assert failed.generated_tokens == 0
    assert Store.read("#{prefix}/agent-progress.json")["error"] == failed.error
    assert Jason.decode!(reply["body"])["error"]["message"] == failed.error

    for _ <- 1..6,
        do: assert_receive({:request, "http://synthetic/v1/messages/count_tokens"})

    refute_receive {:request, _}

    # Pi cannot retry past exhausted transport retries and start a generation.
    {_, failed_again} = PiGateway.request(frame, failed)
    assert failed_again == failed
    refute_receive {:request, _}
  end

  test "a recovered token count continues the same Pi call and records retries", %{prefix: prefix} do
    parent = self()
    attempts = :counters.new(1, [])
    model = endpoint("strata")
    state = Pi.state(model, "private-key", Model.settings(model), prefix, fn _ -> :ok end)

    Application.put_env(:eab, :http_request, fn opts ->
      send(parent, {:request, opts[:url]})

      if String.ends_with?(opts[:url], "count_tokens") do
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) == 1,
          do: {:error, %Req.TransportError{reason: :timeout}},
          else: {:ok, %{status: 200, body: %{"input_tokens" => 42}}}
      else
        {:ok, %{status: 200, body: response("strata", true)}}
      end
    end)

    frame = %{
      "type" => "request",
      "id" => "1",
      "method" => "POST",
      "path" => "/v1/messages",
      "body" => %{"messages" => [%{"role" => "user", "content" => "ticket"}]}
    }

    run_id = prefix |> String.split("/") |> Enum.at(1)

    {reply, recovered} =
      Eab.Activity.with_case(run_id, "case", "private-key", fn ->
        PiGateway.request(frame, state)
      end)

    assert reply["status"] == 200
    assert recovered.error == nil
    assert recovered.calls == 1
    assert recovered.generated_tokens == 12
    assert Store.read("#{prefix}/agent-progress.json")["error"] == nil
    assert_receive {:request, "http://synthetic/v1/messages/count_tokens"}
    assert_receive {:request, "http://synthetic/v1/messages/count_tokens"}
    assert_receive {:request, "http://synthetic/v1/messages"}
    refute_receive {:request, _}
    activity = File.read!(Store.path("#{prefix}/activity.log"))
    assert activity =~ "count_tokens: timeout; retry 1/5 in 1s"
    refute activity =~ "private-key"
  end

  test "Pi config cannot inherit credentials, compaction, retries or extra tools" do
    config =
      Pi.config(endpoint("strata"), Model.settings(endpoint("strata")), "ticket", "instructions")

    refute Jason.encode!(config) =~ "http://synthetic"
    assert config["settings"]["compaction"]["enabled"] == false
    assert config["settings"]["retry"]["enabled"] == false
    assert config["settings"]["retry"]["provider"]["maxRetries"] == 0
    assert config["models"]["providers"]["benchmark"]["api"] == "anthropic-messages"
  end

  defp sse(events), do: Enum.map_join(events, fn e -> "data: " <> Jason.encode!(e) <> "\n\n" end)

  defp count_reply("maya", tokens),
    do: %{"tokens" => tokens, "images" => 0, "approximate" => false}

  defp count_reply(_backend, tokens), do: %{"input_tokens" => tokens}

  defp response(backend, done, tokens \\ 12)

  # Project Maya answers in the OpenAI dialect, as llama.cpp does.
  defp response("maya", done, tokens), do: response("llama_cpp", done, tokens)

  defp response("llama_cpp", done, tokens) do
    delta =
      if done,
        do: %{"role" => "assistant", "content" => "Done."},
        else: %{
          "role" => "assistant",
          "tool_calls" => [
            %{
              "index" => 0,
              "id" => "call_1",
              "type" => "function",
              "function" => %{
                "name" => "write",
                "arguments" => Jason.encode!(%{"path" => "repaired.txt", "content" => "fixed"})
              }
            }
          ]
        }

    sse([
      %{
        "id" => "synthetic",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"reasoning_content" => "Investigating the ticket"},
            "finish_reason" => nil
          }
        ]
      },
      %{
        "id" => "synthetic",
        "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => nil}]
      },
      %{
        "id" => "synthetic",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{},
            "finish_reason" => if(done, do: "stop", else: "tool_calls")
          }
        ],
        "usage" => %{"prompt_tokens" => 42, "completion_tokens" => tokens}
      }
    ]) <> "data: [DONE]\n\n"
  end

  defp response("strata", done, tokens) do
    block =
      if done,
        do: %{"type" => "text", "text" => ""},
        else: %{"type" => "tool_use", "id" => "call_1", "name" => "write", "input" => %{}}

    delta =
      if done,
        do: %{"type" => "text_delta", "text" => "Done."},
        else: %{
          "type" => "input_json_delta",
          "partial_json" => Jason.encode!(%{"path" => "repaired.txt", "content" => "fixed"})
        }

    events = [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "synthetic",
          "type" => "message",
          "role" => "assistant",
          "content" => [],
          "model" => "synthetic-model",
          "usage" => %{"input_tokens" => 42, "output_tokens" => 0}
        }
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => "", "signature" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "Investigating the ticket"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "content_block_start", "index" => 1, "content_block" => block},
      %{"type" => "content_block_delta", "index" => 1, "delta" => delta},
      %{"type" => "content_block_stop", "index" => 1},
      %{
        "type" => "message_delta",
        "delta" => %{
          "stop_reason" => if(done, do: "end_turn", else: "tool_use"),
          "stop_sequence" => nil
        },
        "usage" => %{
          "input_tokens" => 32,
          "cache_read_input_tokens" => 10,
          "output_tokens" => tokens
        }
      },
      %{"type" => "message_stop"}
    ]

    Enum.map_join(events, fn e -> "event: " <> e["type"] <> "\n" <> sse([e]) end)
  end

  defp bash_call(command) do
    call = %{
      "index" => 0,
      "id" => "call_1",
      "type" => "function",
      "function" => %{"name" => "bash", "arguments" => Jason.encode!(%{"command" => command})}
    }

    sse([
      %{
        "id" => "synthetic",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"role" => "assistant", "tool_calls" => [call]},
            "finish_reason" => nil
          }
        ]
      },
      %{
        "id" => "synthetic",
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}],
        "usage" => %{"prompt_tokens" => 42, "completion_tokens" => 12}
      }
    ]) <> "data: [DONE]\n\n"
  end
end
