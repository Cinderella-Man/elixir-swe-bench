defmodule EabWeb.ModelStudioTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint EabWeb.Endpoint
  @key "sk-singapore-ui-test"

  test "Frankfurt defaults, switching deployments and disconnecting never reuse a key across workspaces" do
    parent = self()
    host = "ws-test123.eu-central-1.maas.aliyuncs.com"
    Eab.ModelStudio.Workspace.configure!("global", host)
    Eab.ModelStudio.Budget.initialize!(5000, ~U[2099-01-01 00:00:00Z])

    on_exit(fn ->
      Application.delete_env(:eab, :http_request)
      File.rm_rf!(Eab.Store.path("model-studio"))
    end)

    Application.put_env(:eab, :http_request, fn opts ->
      params = URI.decode_query(URI.parse(opts[:url]).query)
      id = params["model"]

      send(
        parent,
        {:request, opts[:method], URI.parse(opts[:url]).host, params["service_site"], id}
      )

      model = %{
        "model" => id,
        "features" => ["function-calling"],
        "model_info" => %{"context_window" => 1_000_000},
        "prices" => [
          %{
            "prices" => [
              %{"type" => "input_token", "price" => "0.05", "price_unit" => "per million tokens"},
              %{"type" => "output_token", "price" => "0.30", "price_unit" => "per million tokens"}
            ]
          }
        ]
      }

      {:ok, %{status: 200, body: %{"success" => true, "output" => %{"models" => [model]}}}}
    end)

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#provider-choice", provider: "model_studio") |> render_change()
    assert has_element?(view, "#studio-site option[value=global][selected]")

    assert has_element?(
             view,
             "#studio-connection a[href$='/eu-central-1/model/logs/auditLog']",
             "Model logs"
           )

    assert has_element?(view, "#studio-connection", "Connect checks the model catalog")
    assert has_element?(view, "#studio-host[value='#{host}']")
    assert has_element?(view, "#studio-model option[value='glm-5.3']")
    view |> form("#studio-key-form", host: "example.com", key: @key) |> render_submit()
    assert render_async(view, 5000) =~ "Enter the Frankfurt API Host"
    refute_received {:request, _, _, _, _}

    view |> form("#studio-key-form", host: host, key: @key) |> render_submit()
    refute render_async(view, 5000) =~ @key
    assert_received {:request, :get, ^host, "global", "qwen4-35b-a3b"}
    assert has_element?(view, "#studio-budget", "$0.34")
    assert has_element?(view, "#provider-panel", "$0.339")
    view |> form("#studio-model-form", model: "glm-5.3") |> render_change()
    render_async(view, 5000)
    assert_received {:request, :get, ^host, "global", "glm-5.3"}
    refute has_element?(view, "#studio-effort option[value=off]")
    assert has_element?(view, "#studio-effort option[value=max]")

    view |> form("#studio-site-form", site: "european-union") |> render_change()
    render_async(view, 5000)
    assert has_element?(view, "#studio-key-form")
    assert has_element?(view, "#studio-host[value='']")
    refute has_element?(view, "#studio-model option[value='glm-5.3']")
    assert has_element?(view, "#studio-model option[value='qwen3.8-flash'][selected]")
    view |> form("#studio-site-form", site: "international") |> render_change()
    render_async(view, 5000)
    refute has_element?(view, "#studio-host")

    assert has_element?(
             view,
             "#studio-connection a[href$='/ap-southeast-1/model/logs/auditLog']",
             "Model logs"
           )

    assert has_element?(view, "#studio-budget", "$50.00")
    refute_received {:request, _, _, _, _}
    refute File.read!(Eab.Store.path("model-studio/default-workspace.json")) =~ @key
  end

  test "model choices, budget and effort follow the connected key and a pilot starts one case" do
    parent = self()
    reset = Map.new([:runner, :cleanup, :http_request], &{&1, Application.get_env(:eab, &1)})

    on_exit(fn ->
      Eab.Runs.stop()

      Enum.find(1..500, fn _ ->
        snapshot = Eab.Runs.snapshot()
        (is_nil(snapshot.active) and not snapshot.cleaning) || Process.sleep(10)
      end)

      for {k, v} <- reset do
        if v == nil, do: Application.delete_env(:eab, k), else: Application.put_env(:eab, k, v)
      end

      File.rm_rf!(Eab.Store.path("model-studio"))
    end)

    Application.put_env(:eab, :cleanup, fn _ -> :ok end)

    Application.put_env(:eab, :runner, fn run, key, _ ->
      send(parent, {:started, run, key})

      receive do
        :finish -> :ok
      end
    end)

    Application.put_env(:eab, :http_request, fn opts ->
      assert opts[:method] == :get
      assert opts[:headers] == [{"authorization", "Bearer " <> @key}]
      id = URI.decode_query(URI.parse(opts[:url]).query)["model"]

      model = %{
        "model" => id,
        "model_info" => %{"context_window" => 1_000_000},
        "features" => ["function-calling"],
        "prices" => [
          %{
            "prices" => [
              %{"type" => "input_token", "price" => "0.15", "price_unit" => "per million tokens"},
              %{"type" => "output_token", "price" => "0.47", "price_unit" => "per million tokens"}
            ]
          }
        ]
      }

      {:ok, %{status: 200, body: %{"success" => true, "output" => %{"models" => [model]}}}}
    end)

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#provider-choice", provider: "model_studio") |> render_change()
    assert has_element?(view, "#studio-budget", "Generation is disabled")
    assert has_element?(view, "#studio-effort option[value=high][selected]")
    refute has_element?(view, "#speed-form")
    refute has_element?(view, "#parallel-form")
    Eab.ModelStudio.Budget.initialize!(5000, ~U[2099-01-01 00:00:00Z])
    send(view.pid, :poll_log)
    assert has_element?(view, "#studio-budget", "$50.00")
    view |> form("#studio-model-form", model: "qwen3.8-flash") |> render_change()
    assert has_element?(view, "#studio-effort option[value=xhigh][selected]")
    refute has_element?(view, "#studio-effort option[value=high]")
    view |> form("#settings", settings: %{reasoning_effort: "medium"}) |> render_change()
    view |> form("#studio-key-form", key: @key) |> render_submit()
    refute render_async(view, 5000) =~ @key
    assert has_element?(view, "#studio-budget", "$0.47")
    assert has_element?(view, "#run[disabled]")
    id = hd(Eab.Inventory.all())
    view |> form("#studio-scope", case: id) |> render_change()
    assert has_element?(view, "#run", "Run one case")

    Eab.ModelStudio.Budget.charge!(49_600_000_000, fn ->
      send(view.pid, :poll_log)
      assert has_element?(view, "#studio-budget", "$0.40")
      assert has_element?(view, "#run[disabled]")
      assert has_element?(view, "#studio-budget", "cannot cover")
      {:ok, 1}
    end)

    send(view.pid, :poll_log)
    refute has_element?(view, "#run[disabled]")
    view |> element("#run") |> render_click()
    assert_receive {:started, run, @key}, 15_000
    assert run["model"]["backend"] == "model_studio"
    assert run["settings"]["reasoning_effort"] == "medium"
    assert run["cases"] == [id]
    assert run["parallel_attempts"] == 1
    assert run["selection"]["kind"] == "dry_attempt"
    assert Eab.Series.setup(run)["model"]["api_model"] == "qwen3.8-flash"
    refute Jason.encode!(run) =~ @key
    view |> form("#provider-choice", provider: "local") |> render_change()
    refute render_async(view, 5000) =~ @key
  end
end
