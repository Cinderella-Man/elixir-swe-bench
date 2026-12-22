defmodule Eab.ModelStudioTest do
  use ExUnit.Case, async: false
  alias Eab.{Command, Model, ModelStudio, Pi, PiGateway, Store}
  alias Eab.ModelStudio.Budget

  @key "sk-singapore-test-only"
  @model "qwen4-max"
  @body %{"messages" => [%{"role" => "user", "content" => "hello"}]}
  @frame %{"id" => "1", "method" => "POST", "path" => "/v1/chat/completions", "body" => @body}
  @future ~U[2099-01-01 00:00:00Z]

  setup do
    prefix = "runs/studio-#{System.unique_integer([:positive])}/test"
    Store.write("#{prefix}/attempt.json", %{})

    on_exit(fn ->
      Application.delete_env(:eab, :http_request)
      File.rm_rf!(Store.path(Path.dirname(prefix)))
      File.rm_rf!(Store.path("model-studio"))
    end)

    %{prefix: prefix}
  end

  defp mock(post, output \\ "4.50") do
    Application.put_env(:eab, :http_request, fn opts ->
      assert opts[:retry] == false and opts[:redirect] == false
      assert opts[:headers] == [{"authorization", "Bearer " <> @key}]

      case opts[:method] do
        :get ->
          assert String.starts_with?(
                   opts[:url],
                   "https://dashscope-intl.aliyuncs.com/api/v1/models?"
                 )

          params = URI.decode_query(URI.parse(opts[:url]).query)
          assert params["service_site"] == "international"

          model = %{
            "model" => params["model"],
            "features" => ["function-calling"],
            "model_info" => %{"context_window" => 1_000_000},
            "prices" => [
              %{
                "prices" => [
                  %{
                    "type" => "input_token",
                    "price" => "0.05",
                    "price_unit" => "per million tokens"
                  },
                  %{
                    "type" => "output_token",
                    "price" => output,
                    "price_unit" => "per million tokens"
                  }
                ]
              }
            ]
          }

          {:ok, %{status: 200, body: %{"success" => true, "output" => %{"models" => [model]}}}}

        :post ->
          assert opts[:url] ==
                   "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions"

          post.(opts)
      end
    end)
  end

  defp state(prefix) do
    endpoint = ModelStudio.discover(@model, @key)
    Pi.state(endpoint, @key, Model.settings(endpoint), prefix, fn _ -> :ok end, false)
  end

  test "discovery never generates and model-specific efforts are frozen", %{prefix: prefix} do
    mock(fn _ -> flunk("unexpected generation") end, "0.3")
    endpoint = state(prefix).endpoint
    refute Model.local?(endpoint)
    assert Model.settings(endpoint)["reasoning_effort"] == "high"
    assert Model.settings(endpoint)["seed"] == nil
    assert ModelStudio.efforts(@model) == ~w(high low xhigh off)
    assert ModelStudio.efforts("qwen3.8-flash") == ~w(xhigh medium low off)
    assert ModelStudio.efforts("qwen3.7-plus") == ~w(on off)
    assert ModelStudio.efforts("qwen3-coder-flash") == ["off"]

    for id <- ModelStudio.models(), effort <- ModelStudio.efforts(id) do
      endpoint = ModelStudio.discover(id, @key)
      settings = Model.settings(endpoint, %{"reasoning_effort" => effort})

      body =
        Map.merge(@body, %{
          "model" => "other",
          "max_tokens" => 123,
          "n" => 50,
          "enable_search" => true,
          "thinking_budget" => 5,
          "reasoning_effort" => "max"
        })

      payload = ModelStudio.payload(body, endpoint, settings)
      assert payload["model"] == id
      assert payload["stream_options"] == %{"include_usage" => true}
      assert Map.take(payload, ~w(enable_search n thinking_budget max_tokens)) == %{}
      assert payload["reasoning_effort"] == if(effort in ~w(on off), do: nil, else: effort)

      unless id == "qwen3-coder-flash",
        do: assert(payload["enable_thinking"] == (effort != "off"))
    end

    assert_raise ArgumentError, fn ->
      Model.settings(endpoint, %{"reasoning_effort" => "medium"})
    end

    assert_raise ArgumentError, fn -> ModelStudio.discover("unknown", @key) end

    assert_raise RuntimeError, ~r/Token Plan/, fn ->
      ModelStudio.discover(@model, "sk-sp-test")
    end

    assert_raise RuntimeError, ~r/Singapore endpoint/, fn ->
      Model.unchanged!(Map.put(endpoint, "url", "https://example.org"), @key)
    end

    for extra <- [
          %{"tools" => [%{"type" => "web_search"}]},
          %{"messages" => [%{"role" => "user", "content" => [%{"type" => "image_url"}]}]},
          %{"messages" => [%{"role" => "user", "content" => "text", "cache_control" => %{}}]}
        ] do
      assert_raise RuntimeError, fn ->
        ModelStudio.payload(Map.merge(@body, extra), endpoint, Model.settings(endpoint))
      end
    end
  end

  test "a missing, exhausted, expired or corrupt budget never sends a POST", %{prefix: prefix} do
    mock(fn _ -> flunk("unexpected generation") end)
    s = state(prefix)
    {_, blocked} = PiGateway.request(@frame, s)
    assert blocked.error =~ "Missing"
    Budget.initialize!(450, @future)
    assert_raise RuntimeError, ~r/already exists/, fn -> Budget.initialize!(5000, @future) end
    Budget.charge!(4_500_000_000, fn -> {:ok, 4_500_000_000} end)
    {_, blocked} = PiGateway.request(@frame, s)
    assert blocked.error =~ "cannot cover"
    File.rm!(Store.path("model-studio/budget.json"))
    Budget.initialize!(5000, ~U[2020-01-01 00:00:00Z])
    {_, blocked} = PiGateway.request(@frame, s)
    assert blocked.error =~ "closed"
    Store.write("model-studio/budget.json", %{"spent" => -1})
    {_, blocked} = PiGateway.request(@frame, s)
    assert blocked.error =~ "invalid"
  end

  test "price increases, missing quotes and invalid units cannot create a charge", %{
    prefix: prefix
  } do
    Budget.initialize!(5000, @future)
    mock(fn _ -> flunk("unexpected generation") end)
    s = state(prefix)

    for price <- ["4.500000000001", "USD", nil, "-1", ""] do
      mock(fn _ -> flunk("unexpected generation") end, price)
      {_, blocked} = PiGateway.request(@frame, s)
      assert blocked.error =~ "prices"
      assert Budget.status().remaining == "$50.00"
    end
  end

  test "reservations serialize attempts and survive worker cancellation" do
    Budget.initialize!(5000, @future)
    parent = self()

    job =
      spawn(fn ->
        Budget.charge!(30_000_000_000, fn ->
          send(parent, :reserved)

          receive do
            :continue -> {:ok, 1}
          end
        end)
      end)

    assert_receive :reserved, 3000
    assert Budget.status().remaining == "$20.00"

    assert_raise RuntimeError, ~r/cannot cover/, fn ->
      Budget.charge!(20_000_000_001, fn -> flunk("double spent") end)
    end

    ref = Process.monitor(job)
    Process.exit(job, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert Budget.status().held == "$30.00"
    Budget.charge!(20_000_000_000, fn -> {:ok, 10_000_000_001} end)
    assert Budget.status().remaining == "$9.99"
    assert_raise RuntimeError, fn -> Budget.check!(10_000_000_000) end
  end

  test "reconnecting with a new key cannot spend a previous call's allowance", %{prefix: prefix} do
    Budget.initialize!(451, @future)
    mock(fn _ -> {:ok, %{status: 200, body: stream(true)}} end)
    s = state(prefix)
    assert {%{"status" => 200}, _} = PiGateway.request(@frame, s)
    assert Budget.status().remaining == "$4.49"
    assert Budget.status(ModelStudio.maximum(s.endpoint)).error =~ "cannot cover"

    Application.put_env(:eab, :http_request, fn _ -> flunk("budget check must run first") end)
    other = Pi.state(s.endpoint, "sk-second-test-key", s.settings, prefix, fn _ -> :ok end, false)
    {_, blocked} = PiGateway.request(@frame, other)
    assert blocked.error =~ "cannot cover"
    assert Budget.status().held == "$0.00"
  end

  test "failed and ambiguous generations are never retried or refunded", %{prefix: prefix} do
    parent = self()
    Budget.initialize!(5000, @future)

    for response <- [
          {:error, %Req.TransportError{reason: :timeout}},
          {:ok, %{status: 429, body: @key}},
          {:ok, %{status: 200, body: String.replace(stream(true), "[DONE]", "")}},
          {:ok, %{status: 200, body: String.replace(stream(true), "total_tokens", "other")}},
          {:ok, %{status: 200, body: String.replace(stream(true), @model, "unexpected-model")}},
          {:ok, %{status: 200, body: stream(true) <> "data: [DONE]\n\n"}},
          {:ok, %{status: 200, body: "data: [DONE]\n\n"}}
        ] do
      mock(fn _ ->
        send(parent, :post)
        response
      end)

      {reply, failed} = PiGateway.request(@frame, state(prefix))
      assert reply["status"] == 502 and is_binary(failed.error)
      refute reply["body"] =~ @key
      PiGateway.request(@frame, failed)
      assert_received :post
      refute_received :post
    end

    assert Budget.status().held == "$31.50"
    assert Budget.status().remaining == "$18.50"
  end

  test "real Pi keeps Qwen reasoning and function history and bills cached input once", %{
    prefix: prefix
  } do
    parent = self()
    Budget.initialize!(5000, @future)

    mock(fn opts ->
      payload = opts[:json]
      assert Budget.status().held == "$4.50"
      send(parent, {:post, payload})
      done = Enum.any?(payload["messages"], &(&1["role"] == "tool"))

      response =
        stream(done)
        |> String.graphemes()
        |> Enum.chunk_every(57)
        |> Enum.reduce(%Req.Response{status: 200}, fn chars, response ->
          {:cont, {_, resp}} = opts[:into].({:data, Enum.join(chars)}, {nil, response})
          resp
        end)

      {:ok, response}
    end)

    s = state(prefix)
    workspace = Store.path("#{prefix}/workspace")
    File.mkdir_p!(workspace)

    config =
      Pi.config(
        s.endpoint,
        s.settings,
        "Write repaired.txt containing fixed.",
        "Use the write tool."
      )

    Store.write("#{prefix}/config.json", config)

    result =
      Command.exchange(
        "/opt/pi/node",
        ["/opt/pi/bridge.mjs", Store.path("#{prefix}/config.json")],
        s,
        &Pi.handle/2,
        cd: workspace,
        timeout: 45
      )

    assert %{
             "calls" => 2,
             "generated_tokens" => 2000,
             "peak_context_tokens" => 11_000,
             "stop_reason" => "agent_completed",
             "measurement" => %{"not_measured" => _}
           } = Pi.finish(result)

    assert File.read!(Path.join(workspace, "repaired.txt")) == "fixed"
    assert_receive {:post, first}
    assert first["reasoning_effort"] == "high"
    assert_receive {:post, second}
    assistant = Enum.find(second["messages"], &(&1["role"] == "assistant"))
    assert assistant["reasoning_content"] == "Use the write tool"
    assert [%{"id" => "call_1"}] = assistant["tool_calls"]

    assert %{
             "cache_read_input_tokens" => 8000,
             "reasoning_tokens" => 500,
             "cost_upper_bound_nanos" => 19_500_000
           } = Store.read("#{prefix}/usage-0001.json")

    assert Budget.status().remaining == "$49.96"
    assert Budget.status().held == "$0.00"

    for file <- Path.wildcard(Store.path("#{prefix}/*")),
        File.regular?(file),
        do: refute(File.read!(file) =~ @key)
  end

  defp stream(done) do
    delta =
      if done do
        %{content: "Done"}
      else
        %{
          tool_calls: [
            %{
              index: 0,
              id: "call_1",
              type: "function",
              function: %{
                name: "write",
                arguments: Jason.encode!(%{path: "repaired.txt", content: "fixed"})
              }
            }
          ]
        }
      end

    chunk = fn data, reason ->
      %{model: @model, choices: [%{index: 0, delta: data, finish_reason: reason}]}
    end

    chunks = [
      chunk.(%{role: "assistant", reasoning_content: "Use the write tool"}, nil),
      chunk.(delta, nil),
      chunk.(%{}, if(done, do: "stop", else: "tool_calls")),
      %{
        model: @model,
        choices: [],
        usage: %{
          prompt_tokens: 10_000,
          completion_tokens: 1000,
          total_tokens: 11_000,
          prompt_tokens_details: %{cached_tokens: 8000},
          completion_tokens_details: %{reasoning_tokens: 500}
        }
      }
    ]

    Enum.map_join(chunks, fn data -> "data: #{Jason.encode!(data)}\n\n" end) <> "data: [DONE]\n\n"
  end
end
