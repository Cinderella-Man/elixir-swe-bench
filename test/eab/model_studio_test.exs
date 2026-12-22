defmodule Eab.ModelStudioTest do
  use ExUnit.Case, async: false
  alias Eab.{Command, Model, ModelStudio, Pi, PiGateway, Store}
  alias Eab.ModelStudio.{Budget, Catalog, Workspace}

  @key "sk-singapore-test-only"
  @model "qwen4-max"
  @fr_host "ws-test123.eu-central-1.maas.aliyuncs.com"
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

  defp mock(post, output \\ "4.50", site \\ "international", input \\ "0.05") do
    origin =
      if site == "international",
        do: "https://dashscope-intl.aliyuncs.com",
        else: "https://" <> @fr_host

    Application.put_env(:eab, :http_request, fn opts ->
      assert opts[:retry] == false and opts[:redirect] == false
      assert opts[:headers] == [{"authorization", "Bearer " <> @key}]

      case opts[:method] do
        :get ->
          assert String.starts_with?(
                   opts[:url],
                   origin <> "/api/v1/models?"
                 )

          params = URI.decode_query(URI.parse(opts[:url]).query)
          assert params["service_site"] == site

          model = %{
            "model" => params["model"],
            "features" => ["function-calling"],
            "model_info" => %{"context_window" => 1_000_000},
            "prices" => [
              %{
                "prices" => [
                  %{
                    "type" => "input_token",
                    "price" => input,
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
                   origin <> "/compatible-mode/v1/chat/completions"

          post.(opts)
      end
    end)
  end

  defp state(prefix) do
    endpoint = ModelStudio.discover(@model, @key)
    Pi.state(endpoint, @key, Model.settings(endpoint), prefix, fn _ -> :ok end, false)
  end

  defp prices(entries) do
    for {type, price} <- entries do
      %{"type" => type, "price" => price, "price_unit" => "Per 1M tokens"}
    end
  end

  defp flash_prices do
    prices([
      {"input_token", "0.113"},
      {"output_token", "0.382"},
      {"input_token_cache", "0.014"},
      {"input_token_cache_creation_5m", "0.177"},
      {"input_token_cache_read", "0.014"}
    ])
  end

  defp quote_global(tiers, post) do
    mock(post, "0.382", "global", "0.113")
    transport = Application.fetch_env!(:eab, :http_request)

    Application.put_env(:eab, :http_request, fn opts ->
      case opts[:method] do
        :get ->
          {:ok, response} = transport.(opts)
          prices = Enum.map(tiers, &%{"prices" => &1})
          {:ok, put_in(response, [:body, "output", "models", Access.at(0), "prices"], prices)}

        :post ->
          transport.(opts)
      end
    end)
  end

  test "Frankfurt Qwen4 Max accepts its six price rows and rechecks them before generation" do
    rates =
      prices([
        {"input_token", "1.413"},
        {"output_token", "4.24"},
        {"input_token_cache", "0.071"},
        {"input_token_cache_creation_5m", "1.767"},
        {"input_token_cache_creation_1h", "2.827"},
        {"input_token_cache_read", "0.071"}
      ])

    reject = fn _ -> flunk("unexpected generation") end
    quote_global([rates], reject)
    endpoint = ModelStudio.discover(@model, @key, "global", @fr_host)
    assert ModelStudio.maximum(endpoint) == 4_240_000_000
    assert :ok = ModelStudio.unchanged!(endpoint, @key)

    for {invalid, reason} <- [
          {put_in(rates, [Access.at(4), "price"], "0"), ~r/invalid or increased/},
          {put_in(rates, [Access.at(4), "type"], "input_token_cache_creation_2h"),
           ~r/unrecognized billing category input_token_cache_creation_2h/},
          {put_in(rates, [Access.at(4), "type"], "arbitrary text"),
           ~r/unrecognized billing category\)/},
          {put_in(rates, [Access.at(5), "price"], "1.4131"), ~r/invalid or increased/}
        ] do
      quote_global([invalid], reject)

      assert_raise RuntimeError, reason, fn ->
        ModelStudio.unchanged!(endpoint, @key)
      end
    end
  end

  test "Qwen4 requests cannot opt into automatic or manual explicit cache writes" do
    mock(fn _ -> flunk("generation") end, "4.24", "global")
    endpoint = ModelStudio.discover(@model, @key, "global", @fr_host)
    settings = Model.settings(endpoint)
    opts = %{"mode" => "implicit", "ttl" => "1h"}
    body = Map.put(@body, "prompt_cache_options", opts)
    refute Map.has_key?(ModelStudio.payload(body, endpoint, settings), "prompt_cache_options")

    block = %{
      "type" => "text",
      "text" => "hello",
      "prompt_cache_breakpoint" => %{"mode" => "explicit"}
    }

    marked = put_in(body, ["messages", Access.at(0), "content"], [block])

    assert_raise RuntimeError, ~r/only text/, fn ->
      ModelStudio.payload(marked, endpoint, settings)
    end
  end

  test "only Omni Flash may quote its input and output as Omni tokens" do
    rates =
      prices([
        {"omni_input_token", "0.113"},
        {"omni_output_token", "0.382"},
        {"omni_input_token_cache", "0.014"}
      ])

    reject = fn _ -> flunk("unexpected generation") end
    quote_global([rates], reject)
    endpoint = ModelStudio.discover("qwen3.8-omni-flash", @key, "global", @fr_host)
    assert ModelStudio.maximum(endpoint) == 382_000_000

    assert_raise RuntimeError, ~r/prices rejected/, fn ->
      ModelStudio.discover("qwen3.8-flash", @key, "global", @fr_host)
    end

    for invalid <- [
          put_in(rates, [Access.at(1), "type"], "output_token"),
          put_in(rates, [Access.at(1), "price"], "0.383"),
          put_in(rates, [Access.at(2), "price"], "0.114")
        ] do
      quote_global([invalid], reject)

      assert_raise RuntimeError, ~r/prices rejected/, fn ->
        ModelStudio.unchanged!(endpoint, @key)
      end
    end
  end

  test "Frankfurt Flash accepts the live cache price table and counts cached input at full price",
       %{prefix: prefix} do
    Budget.initialize!(5000, @future)

    quote_global([flash_prices()], fn opts ->
      refute Jason.encode!(opts[:json]) =~ "cache_control"
      assert Budget.status().held == "$0.47"
      {:ok, %{status: 200, body: String.replace(stream(true), @model, "qwen3.8-flash")}}
    end)

    endpoint = ModelStudio.discover("qwen3.8-flash", @key, "global", @fr_host)
    state = Pi.state(endpoint, @key, Model.settings(endpoint), prefix, fn _ -> :ok end, false)
    assert {%{"status" => 200}, _} = PiGateway.request(@frame, state)

    assert %{"cache_read_input_tokens" => 8000, "cost_upper_bound_nanos" => 1_970_000} =
             Store.read("#{prefix}/usage-0000.json")

    assert Budget.status().held == "$0.00"
  end

  test "a second price tier with an unexpected charge still blocks the request", %{prefix: prefix} do
    Budget.initialize!(5000, @future)
    reject = fn _ -> flunk("unexpected generation") end
    mock(reject, "0.382", "global", "0.113")
    endpoint = ModelStudio.discover("qwen3.8-flash", @key, "global", @fr_host)
    state = Pi.state(endpoint, @key, Model.settings(endpoint), prefix, fn _ -> :ok end, false)
    prices = flash_prices()

    for invalid <- [
          tl(prices),
          List.delete_at(prices, 1),
          put_in(prices, [Access.at(0), "price_unit"], "Per 1K tokens"),
          put_in(prices, [Access.at(1), "price"], "0.382000000001"),
          put_in(prices, [Access.at(2), "price"], "0.114"),
          put_in(prices, [Access.at(2), "type"], "input_token_cache_surcharge"),
          put_in(prices, [Access.at(3), "price"], nil),
          put_in(prices, [Access.at(4), "price_unit"], "per hour")
        ] do
      quote_global([prices, invalid], reject)
      {_, blocked} = PiGateway.request(@frame, state)
      assert blocked.error =~ "prices"
      assert Budget.status().remaining == "$50.00"
    end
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
          %{"tool_choice" => %{"cache_control" => %{"type" => "ephemeral"}}},
          %{"messages" => [%{"role" => "user", "content" => [%{"type" => "image_url"}]}]},
          %{"messages" => [%{"role" => "user", "content" => "text", "cache_control" => %{}}]}
        ] do
      assert_raise RuntimeError, fn ->
        ModelStudio.payload(Map.merge(@body, extra), endpoint, Model.settings(endpoint))
      end
    end
  end

  test "a Frankfurt workspace cannot send a key to another region or an arbitrary origin" do
    Application.put_env(:eab, :http_request, fn _ -> flunk("key left controller") end)

    for invalid <- [
          "",
          "sk-a-secret",
          "ws-test123.invalid",
          "ws-test123.ap-southeast-1.maas.aliyuncs.com",
          "https://#{@fr_host}.example.com",
          "https://#{@fr_host}@example.com",
          "https://user@#{@fr_host}",
          "http://#{@fr_host}",
          "#{@fr_host}:443",
          "#{@fr_host}?test",
          "#{@fr_host}/api/v1/models",
          "#{@fr_host}/#test",
          "ws-test123..eu-central-1.maas.aliyuncs.com"
        ] do
      assert_raise ArgumentError, fn -> ModelStudio.discover(@model, @key, "global", invalid) end
    end

    assert_raise ArgumentError, fn ->
      ModelStudio.discover(@model, @key, "international", @fr_host)
    end

    assert_raise ArgumentError, fn ->
      ModelStudio.discover(@model, @key, "european-union", @fr_host)
    end

    assert_raise ArgumentError, fn -> ModelStudio.discover(@model, @key, "fake", @fr_host) end

    assert Workspace.new!("global", "llm-myproject").origin ==
             "https://llm-myproject.eu-central-1.maas.aliyuncs.com"

    for valid <- [
          "ws-test123",
          @fr_host,
          "https://#{@fr_host}/",
          "https://#{@fr_host}/compatible-mode/v1",
          "#{@fr_host}/api/v1/"
        ] do
      assert Workspace.new!("global", valid).host == @fr_host
    end

    mock(fn _ -> flunk("generation") end, "4.24", "global")
    endpoint = ModelStudio.discover(@model, @key, "global", @fr_host)
    Application.put_env(:eab, :http_request, fn _ -> flunk("key left controller") end)

    assert_raise ArgumentError, fn ->
      Model.unchanged!(Map.put(endpoint, "url", "https://example.com/compatible-mode/v1"), @key)
    end

    assert_raise RuntimeError, fn ->
      Model.unchanged!(put_in(endpoint, ["profile", "region"], "ap-southeast-1"), @key)
    end
  end

  test "each Frankfurt model accepts its advertised efforts with the right provider fields" do
    assert "qwen3.8-flash" in ModelStudio.models("european-union")
    assert "qwen4-max" in ModelStudio.models("global")
    refute "qwen4-max" in ModelStudio.models("european-union")
    assert ModelStudio.efforts("glm-5.3", "global") == ~w(max high low)
    assert ModelStudio.efforts("kimi-k3.1-pro", "global") == ~w(max high medium low off)
    assert ModelStudio.efforts("deepseek-v4-pro", "global") == ~w(high max off)

    for site <- ["global", "european-union"] do
      ids = ModelStudio.models(site)
      assert ids == Enum.uniq(ids)

      for id <- ids do
        {_, choices, input, output} = Catalog.spec!(site, id)
        price = fn rate -> :erlang.float_to_binary(rate / 1000, decimals: 3) end
        mock(fn _ -> flunk("generation") end, price.(output), site, price.(input))
        endpoint = ModelStudio.discover(id, @key, site, @fr_host)
        assert endpoint["profile"]["region"] == "eu-central-1"
        assert endpoint["profile"]["service_site"] == site
        assert ModelStudio.maximum(endpoint) >= output * 1_000_000

        assert_raise ArgumentError, fn ->
          Model.settings(endpoint, %{"reasoning_effort" => "unknown"})
        end

        for effort <- choices do
          settings = Model.settings(endpoint, %{"reasoning_effort" => effort})
          payload = ModelStudio.payload(@body, endpoint, settings)
          assert payload["model"] == id
          assert payload["reasoning_effort"] == if(effort in ~w(on off), do: nil, else: effort)

          if length(choices) > 1 and "off" in choices do
            assert payload["enable_thinking"] == (effort != "off")
          else
            refute Map.has_key?(payload, "enable_thinking")
          end
        end
      end
    end
  end

  test "a Frankfurt completion and Singapore compete for the same persisted allowance", %{
    prefix: prefix
  } do
    Budget.initialize!(451, @future)

    mock(
      fn opts ->
        assert opts[:json]["reasoning_effort"] == "xhigh"
        assert Budget.status().held == "$4.24"
        {:ok, %{status: 200, body: stream(true)}}
      end,
      "4.240",
      "global",
      "1.413"
    )

    endpoint = ModelStudio.discover(@model, @key, "global", @fr_host)
    settings = Model.settings(endpoint, %{"reasoning_effort" => "xhigh"})
    state = Pi.state(endpoint, @key, settings, prefix, fn _ -> :ok end, false)
    assert {%{"status" => 200}, _} = PiGateway.request(@frame, state)
    assert Store.read("#{prefix}/usage-0000.json")["cost_upper_bound_nanos"] == 18_370_000
    assert Budget.status().remaining == "$4.49"
    assert Budget.status().held == "$0.00"
    mock(fn _ -> flunk("second allowance") end)
    {_, blocked} = PiGateway.request(@frame, state(prefix))
    assert blocked.error =~ "cannot cover"
    mock(fn _ -> flunk("quote increase") end, "4.241", "global")
    {_, blocked} = PiGateway.request(@frame, state)
    assert blocked.error =~ "prices"
    assert Budget.status().remaining == "$4.49"
  end

  test "the workspace determines series identity by deployment and both Frankfurt rates are covered" do
    endpoints =
      for site <- ["global", "european-union", "international"] do
        mock(fn _ -> flunk("generation") end, "0.382", site)
        host = if site == "international", do: "", else: @fr_host
        endpoint = ModelStudio.discover("qwen3.8-flash", @key, site, host)
        assert ModelStudio.maximum(endpoint) == 470_000_000
        assert endpoint["profile"]["input_nanos"] == 150
        setup = Eab.Series.setup(%{"model" => endpoint})
        refute Jason.encode!(setup) =~ "ws-test123"
        setup["model"]
      end

    assert length(Enum.uniq(endpoints)) == 3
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

  test "a streamed 403 explains the provider denial without disclosing the key", %{prefix: prefix} do
    Budget.initialize!(5000, @future)

    mock(
      fn opts ->
        response = %{status: 403, private: %{}, headers: %{"x-request-id" => ["req-403"]}}
        into = opts[:into]

        {:cont, acc} =
          into.({:data, ~s({"error":{"code":"AccessDenied.Unpurchased",)}, {nil, response})

        {:cont, {_, reply}} =
          into.({:data, ~s("message":"Access to model denied. #{@key}"}})}, acc)

        {:ok, reply}
      end,
      "4.24",
      "global"
    )

    endpoint = ModelStudio.discover(@model, @key, "global", @fr_host)
    s = Pi.state(endpoint, @key, Model.settings(endpoint), prefix, fn _ -> :ok end, false)
    {reply, failed} = PiGateway.request(@frame, s)
    assert reply["status"] == 502
    assert failed.error =~ "HTTP 403"
    assert failed.error =~ "AccessDenied.Unpurchased"
    assert failed.error =~ "activation"
    assert failed.error =~ "Access to model denied."
    refute reply["body"] =~ @key

    assert %{"request_id" => "req-403", "code" => "AccessDenied.Unpurchased", "status" => 403} =
             details = Store.read("#{prefix}/provider-error.json")

    assert details == Store.read("#{prefix}/provider-error-0000.json")
    refute File.read!(Store.path("#{prefix}/provider-error.json")) =~ @key
    assert Budget.status().held == "$4.24"
  end

  test "catalog errors use DashScope fields and leave the budget alone" do
    Budget.initialize!(5000, @future)

    Application.put_env(:eab, :http_request, fn opts ->
      assert opts[:method] == :get

      {:ok,
       %{
         status: 403,
         body: %{
           "code" => "Model.AccessDenied",
           "message" => "Denied #{@key}",
           "request_id" => "req-42"
         }
       }}
    end)

    error = assert_raise Eab.ModelStudio.Error, fn -> ModelStudio.discover(@model, @key) end
    assert error.message =~ "Model.AccessDenied"
    assert error.message =~ "Denied [REDACTED]"
    assert error.request_id == "req-42"
    refute inspect(error) =~ @key
    assert Budget.status().held == "$0.00"
  end

  test "a non-JSON rejection keeps its HTTP status and does not echo the response", %{
    prefix: prefix
  } do
    Budget.initialize!(5000, @future)
    mock(fn _ -> {:ok, %{status: 403, body: "<html>private #{@key}</html>"}} end)
    {reply, failed} = PiGateway.request(@frame, state(prefix))
    assert failed.error =~ "HTTP 403"
    refute reply["body"] =~ "private"
    refute File.read!(Store.path("#{prefix}/provider-error.json")) =~ @key
    assert Budget.status().held == "$4.50"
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
