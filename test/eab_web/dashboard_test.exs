defmodule EabWeb.DashboardTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint EabWeb.Endpoint

  test "saved presets and synthetic durations appear in case details and indexed history" do
    id = "thinking-duration-ui"
    case_id = "synthetic-case"
    settings = Eab.Thinking.settings(%{}, %{"reasoning_effort" => "off"})

    attempt = %{
      "status" => "completed",
      "grade" => %{"passed" => true},
      "measurement" => %{"attempt_ms" => 1234}
    }

    run = %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => [case_id],
      "attempts" => %{case_id => attempt},
      "settings" => settings,
      "model" => %{"model" => "fixture"}
    }

    Eab.Store.write("runs/#{id}/run.json", run)
    Eab.Store.write("runs/#{id}/#{case_id}/attempt.json", attempt)
    Eab.Store.index_run(run)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, "#run-thinking", "Thinking: Off")
    assert has_element?(view, ".history-row", "Thinking: Off")
    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#case-time", "Case time: 1.234 s")
  end

  test "panels the reader opens stay open when an update reaches them" do
    id = "reader-panels-ui"
    case_id = "synthetic-case"
    attempt = %{"status" => "completed", "grade" => %{"passed" => true}}

    run = %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => [case_id],
      "attempts" => %{case_id => attempt},
      "settings" => %{},
      "model" => %{"model" => "fixture"}
    }

    Eab.Store.write("runs/#{id}/run.json", run)
    Eab.Store.write("runs/#{id}/#{case_id}/attempt.json", attempt)
    Eab.Store.index_run(run)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")
    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#run-evidence", "Run settings and evidence")

    # The server opens these itself when it has something to show in them.
    reader_panels =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("details:not(#comparison, #run-series, #cache-controls)")

    assert Enum.count(reader_panels) >= 4

    # The browser keeps the reader's `open` (LiveView's JS.ignore_attributes/1).
    for panel <- reader_panels do
      assert [js] = LazyHTML.attribute(panel, "phx-mounted")
      assert Jason.decode!(js) == [["ignore_attrs", %{"attrs" => ["open"]}]]
    end
  end

  test "a case says plainly whether it ran out of tokens or finished on its own" do
    id = "token-outcome-ui"

    attempt = fn stop, tokens ->
      %{
        "status" => "completed",
        "grade" => %{"passed" => false},
        "stop_reason" => stop,
        "generated_tokens" => tokens
      }
    end

    attempts = %{
      "full-case" => attempt.("context_budget", 148_366),
      "done-case" => Map.put(attempt.("agent_completed", 52_000), "peak_context_tokens", 118_400)
    }

    run = %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => Map.keys(attempts),
      "attempts" => attempts,
      "settings" => %{"window_tokens" => 262_144, "max_tokens" => nil},
      "model" => %{"model" => "fixture", "backend" => "llama_cpp"}
    }

    Eab.Store.write("runs/#{id}/run.json", run)
    for {case_id, a} <- attempts, do: Eab.Store.write("runs/#{id}/#{case_id}/attempt.json", a)
    Eab.Store.index_run(run)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")

    view |> element("#case-full-case") |> render_click()
    assert has_element?(view, "#case-token-outcome", "Ran out of context.")
    assert has_element?(view, "#case-token-outcome", "262,144-token context limit")
    assert has_element?(view, "#case-tokens", "Generated tokens: 148,366")

    view |> element("#case-done-case") |> render_click()
    assert has_element?(view, "#case-token-outcome", "Did not run out.")
    assert has_element?(view, "#case-peak-context", "Peak context: 118,400 tokens")
  end

  test "a retired case in a saved run still shows and follows its command output" do
    id = "live-log-test"
    case_id = "plausible-pr-6300"

    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "running",
      "phase" => "qualifying",
      "message" => "Checking tests",
      "current_case" => case_id,
      "cases" => [case_id],
      "attempts" => %{},
      "settings" => %{},
      "model" => %{"model" => "synthetic"}
    })

    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", "$ mix test\nCompiling project\n")
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, "#case-#{case_id}[aria-expanded=false]")
    refute has_element?(view, "#case-log")
    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#case-#{case_id}[aria-expanded=true]")
    assert has_element?(view, "#case-panel-#{case_id} #case-log", "Compiling project")
    assert has_element?(view, "#case-log", "$ mix test")

    Eab.Store.write_text(
      "runs/#{id}/#{case_id}/activity.log",
      "$ mix test\nCompiling project\nTests finished\n"
    )

    send(view.pid, :poll_log)
    assert render(view) =~ "Tests finished"

    assert has_element?(
             view,
             "#case-log-download[href='/artifacts/#{id}/#{case_id}/activity.log']"
           )

    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#case-#{case_id}[aria-expanded=false]")
    refute has_element?(view, "#case-panel-#{case_id}")
    send(view.pid, :poll_log)
    refute has_element?(view, "#case-log")
    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#case-panel-#{case_id} #case-log", "Tests finished")
  end

  defp log_note(text), do: "\n[10:00:00 UTC] #{text}\n"

  defp log_test_run(states, code) do
    command =
      Enum.map_join(
        ~w(docker exec -w /workspace eab-1 timeout -k 5 300 bash -lc) ++
          [Eab.TestAdapter.command("exunit", "mix test test/a_test.exs", [])],
        " ",
        &Eab.Command.quote/1
      )

    log_note("$ " <> command) <>
      Enum.map_join(states, fn state ->
        id = Base.encode64(state)

        "\nEAB_TEST:#{state}:#{id}\n" <>
          if(state == "failed", do: "\nEAB_FAILURE_PHASE:#{id}:test\n", else: "")
      end) <>
      "\nEAB_SUITE_FINISHED:#{length(states)}\n" <>
      log_note("Process exited with code #{code}")
  end

  defp log_run(id, case_id, status, log) do
    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => status,
      "phase" => status,
      "message" => "Synthetic",
      "current_case" => case_id,
      "cases" => [case_id],
      "attempts" => %{},
      "settings" => %{},
      "model" => %{"model" => "synthetic"}
    })

    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", log)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
  end

  test "a finished case's log opens as one collapsed accordion per stage" do
    id = "log-sections-test"
    case_id = "plausible-pr-6300"

    log_run(
      id,
      case_id,
      "cancelled",
      log_note("Preparing #{case_id}") <>
        "build output\n" <>
        log_note("Starting Pi for #{case_id}") <>
        "model output\n" <>
        log_note("Grading #{case_id}") <>
        log_test_run(["passed"], 0) <>
        log_test_run(["passed", "failed"], 2) <>
        log_test_run(["passed"], 0) <>
        log_test_run(["passed", "failed"], 2)
    )

    {:ok, view, _} = live(build_conn(), "/")
    view |> element("#case-#{case_id}") |> render_click()

    panel = "#case-panel-#{case_id} #case-log"
    assert has_element?(view, panel, "Preparation")
    assert has_element?(view, panel, "Pi attempt")
    assert has_element?(view, panel, "Grading · Submitted tests")
    assert has_element?(view, panel, "Grading · Preservation")

    # Each outcome reads from the header, so nothing has to be opened to see it.
    assert has_element?(view, "#{panel} .case-status.passed", "1 test, 0 failed")
    assert has_element?(view, "#{panel} .case-status.failed", "2 tests, 1 failed")
    assert has_element?(view, "#{panel} .case-status.passed", "1 of 2 tests catches the bug")
    assert has_element?(view, "#{panel} .log-section-note", "Here a failing test is good")

    refute has_element?(view, "#{panel} pre")
    refute render(view) =~ "build output"

    toggle = "#log-section-toggle-#{case_id}-0"
    assert has_element?(view, "#{toggle}[aria-expanded=false]")
    view |> element(toggle) |> render_click()
    assert has_element?(view, "#{toggle}[aria-expanded=true]")
    assert has_element?(view, "#log-section-#{case_id}-0", "build output")
    refute render(view) =~ "model output"

    send(view.pid, :poll_log)
    assert has_element?(view, "#log-section-#{case_id}-0", "build output")

    view |> element(toggle) |> render_click()
    refute has_element?(view, "#{panel} pre")
  end

  test "following a running case moves to each new section and leaves opened ones alone" do
    id = "log-follow-test"
    case_id = "plausible-pr-6300"
    log = log_note("Preparing #{case_id}") <> "build output\n"
    log_run(id, case_id, "running", log)

    {:ok, view, _} = live(build_conn(), "/")
    view |> element("#case-#{case_id}") |> render_click()
    assert has_element?(view, "#log-section-#{case_id}-0", "build output")

    log = log <> log_note("Starting workspace and services for #{case_id}") <> "workspace up\n"
    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", log)
    send(view.pid, :poll_log)
    assert has_element?(view, "#log-section-#{case_id}-1", "workspace up")
    refute has_element?(view, "#log-section-#{case_id}-0")

    view |> element("#log-section-toggle-#{case_id}-0") |> render_click()
    assert has_element?(view, "#log-section-#{case_id}-0", "build output")

    log = log <> log_note("Starting Pi for #{case_id}") <> "model output\n"
    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", log)
    send(view.pid, :poll_log)
    assert has_element?(view, "#log-section-#{case_id}-2", "model output")
    assert has_element?(view, "#log-section-#{case_id}-0", "build output")
    refute has_element?(view, "#log-section-#{case_id}-1")

    # A section closed by hand stays closed while its output keeps growing.
    view |> element("#log-section-toggle-#{case_id}-2") |> render_click()
    log = log <> "more model output\n"
    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", log)
    send(view.pid, :poll_log)
    refute has_element?(view, "#log-section-#{case_id}-2")

    view |> element("button[phx-click=follow_output]") |> render_click()
    log = log <> log_note("Grading #{case_id}") <> "grading\n"
    Eab.Store.write_text("runs/#{id}/#{case_id}/activity.log", log)
    send(view.pid, :poll_log)
    refute has_element?(view, "#log-section-#{case_id}-3")
  end

  test "local setup page shows current PR cases and waits for a model connection" do
    {:ok, view, html} = live(build_conn(), "/")
    assert html =~ "Benchmark dashboard"
    assert html =~ "Model and tool calls are unlimited."
    refute has_element?(view, "input[name='settings[max_calls]']")
    assert has_element?(view, "input[name='settings[reasoning_effort]'][value='']")
    assert has_element?(view, "#thinking-presets option[value='on']")
    assert has_element?(view, "#thinking-presets option[value='max']")
    assert has_element?(view, "#case-timing-status", "Case timing is always recorded")
    assert has_element?(view, "#run[disabled]")
    assert html =~ "plausible-pr-5939"
    refute html =~ "plausible-pr-6300"
    refute html =~ "plausible-pr-6763"
    refute html =~ "plausible-pr-6441"
    ids = Eab.Inventory.all()
    assert has_element?(view, ".inventory-summary strong", "#{length(ids)} cases")

    for id <- ids, do: assert(has_element?(view, ".case-inventory article .eyebrow", id))
  end

  test "offline readiness lists what is missing and preparation can be started and stopped" do
    parent = self()
    cleanup = Application.get_env(:eab, :cleanup)
    Application.put_env(:eab, :cleanup, fn _ -> :ok end)

    on_exit(fn ->
      Application.delete_env(:eab, :qualification)

      if cleanup,
        do: Application.put_env(:eab, :cleanup, cleanup),
        else: Application.delete_env(:eab, :cleanup)
    end)

    Application.put_env(:eab, :qualification, fn emit, _ ->
      emit.("first: preparing")
      send(parent, :preparing)

      receive do
        :finish -> %{"status" => "qualified"}
      end
    end)

    {:ok, view, _} = live(build_conn(), "/")
    total = length(Eab.Inventory.all())
    assert render_async(view) =~ "0 of #{total} cases are ready."
    assert has_element?(view, "#readiness-summary li", "plausible-pr-5939: needs source check")
    assert has_element?(view, "#readiness-summary", "Stay online and prepare the rest.")

    view |> element("#prepare-all") |> render_click()
    assert_receive :preparing, 3000
    assert has_element?(view, "#stop-preparation")
    refute has_element?(view, "#prepare-all")
    assert has_element?(view, "#run[disabled]")
    assert render(view) =~ "0 of #{total} cases finished."

    view |> element("#stop-preparation") |> render_click()
    assert has_element?(view, "#preparation-status", "Finished cases stay prepared")
    assert has_element?(view, "#prepare-all")

    Enum.find(1..200, fn _ ->
      Process.sleep(10)
      not Eab.Runs.snapshot().cleaning
    end)
  end

  test "offline mode says so and keeps prepared state from being removed" do
    on_exit(fn -> Application.delete_env(:eab, :offline) end)
    Application.put_env(:eab, :offline, true)
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, "#offline-mode", "Nothing is downloaded or built")
    assert has_element?(view, "#cache-preview button[disabled]", "Preview removal")
  end

  test "completed runs can be added from the dashboard and viewed without exporting a file" do
    run = publication_run()
    page = publication_page(run)
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, "#add-result:not([disabled])", "Add to results page")
    view |> element("#add-result") |> render_click()
    assert render_async(view) =~ "Added to the local results page"
    assert has_element?(view, "#add-result[disabled]", "Added to results page")
    assert has_element?(view, "#result-publication a[href='/results/']")
    assert render(view) =~ "Push the result file to GitHub"

    # The run's full logs are saved with it (ADR 0023).
    logs = Path.join(page, "verification/runs/run-#{run["id"]}")
    assert has_element?(view, "#result-logs", "verification/runs/run-#{run["id"]}/")
    assert File.regular?(Path.join(logs, "manifest.json"))
    assert Eab.Results.read!(Path.join(logs, "run-summary.json"))["run_id"] == run["id"]
    refute File.read!(Path.join(logs, "run-summary.json")) =~ "private-host"

    [public] = Eab.Results.load!(Path.join(page, "results"))
    assert public == Eab.Results.export!(run, inventory: run["protocol"]["inventory"])
    current = fn payload -> Enum.find(payload["releases"], & &1["current"])["results"] end
    [built] = current.(Eab.Results.read!(Path.join(page, "dist/results.json")))
    assert built["score_percent"] == 100.0 and built["run_count"] == 1
    assert built["total"] == length(run["cases"])
    assert Enum.map(hd(built["runs"])["cases"], & &1["id"]) == run["cases"]
    assert built["model"]["quantization"] == "Q4_K_M"
    refute Jason.encode!(built) =~ "private-host"

    # A repeated event and a reloaded tab cannot add another copy.
    render_click(view, "add_result")
    render_async(view)
    assert length(Eab.Results.load!(Path.join(page, "results"))) == 1
    {:ok, reloaded, _} = live(build_conn(), "/")
    assert has_element?(reloaded, "#add-result[disabled]")

    assert redirected_to(get(build_conn(), "/results")) == "/results/"
    assert html_response(get(build_conn(), "/results/"), 200) =~ "Elixir SWE Bench"
    response = get(build_conn(), "/results/results.json")
    assert current.(json_response(response, 200)) == [built]

    for script <- ~w(app.js results.js) do
      conn = build_conn() |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
      assert get(conn, "/results/#{script}").status == 200
    end

    assert get(build_conn(), "/results/README.md").status == 404
    assert get(build_conn(), "/results/results/#{run["id"]}.json").status == 404
  end

  test "a run already on the page can still have its logs saved, and a failure can be retried" do
    run = publication_run()
    page = publication_page(run)
    assert Eab.Results.publish!(run, page_root: page) == :added
    [record] = Path.wildcard(Path.join(page, "results/*.json"))
    published = File.read!(record)

    # Nowhere to keep them: the result stays, and the button says what is owed.
    File.rmdir!(Path.join(page, "verification"))
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, "#add-result:not([disabled])", "Save run logs")
    assert has_element?(view, "#result-logs-missing")
    view |> element("#add-result") |> render_click()
    render_async(view)
    assert has_element?(view, "#result-publication-error", "its logs were not saved")
    assert has_element?(view, "#add-result:not([disabled])", "Retry saving logs")

    File.mkdir_p!(Path.join(page, "verification"))
    view |> element("#add-result") |> render_click()
    render_async(view)
    refute has_element?(view, "#result-publication-error")
    assert has_element?(view, "#add-result[disabled]", "Added to results page")
    assert has_element?(view, "#result-logs")
    assert Eab.RunLogs.saved?(run["id"])
    # The published record was not written again.
    assert File.read!(record) == published
  end

  test "publication rejects unfinished or selected-case runs, including forged events" do
    source = publication_run()
    page = publication_page(source)

    for run <- [
          Map.put(source, "status", "running"),
          Map.put(source, "selection", %{"kind" => "case_repeat"})
        ] do
      Eab.Store.write("runs/#{run["id"]}/run.json", run)
      {:ok, view, _} = live(build_conn(), "/")
      refute has_element?(view, "#add-result")
      render_click(view, "add_result")
      render_async(view)
      assert has_element?(view, "#result-publication-error", "Could not add result")
      assert Eab.Results.load!(Path.join(page, "results")) == []
    end
  end

  test "publication failure is visible and the user can retry after fixing the page" do
    run = publication_run()
    page = publication_page(run)
    source = File.read!(Path.join(page, "app.js"))
    File.rm!(Path.join(page, "app.js"))
    {:ok, view, _} = live(build_conn(), "/")
    view |> element("#add-result") |> render_click()
    render_async(view)
    assert has_element?(view, "#result-publication-error", "Could not add result")
    assert has_element?(view, "#add-result:not([disabled])")
    assert Path.wildcard(Path.join(page, "results/*.json")) == []
    File.write!(Path.join(page, "app.js"), source)
    view |> element("#add-result") |> render_click()
    render_async(view)
    assert has_element?(view, "#result-publication")
    refute has_element?(view, "#result-publication-error")
  end

  test "run summary separates failed repairs from evaluation errors" do
    id = "score-summary-test"
    [a, b, c | _] = Eab.Inventory.all()

    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => [a, b, c],
      "attempts" => %{
        a => %{"status" => "completed", "grade" => %{"passed" => true}},
        b => %{"status" => "completed", "grade" => %{"passed" => false}},
        c => %{"status" => "error", "error" => "Endpoint unavailable"}
      },
      "settings" => %{},
      "model" => %{"model" => "synthetic"}
    })

    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")
    assert has_element?(view, ".metric.passed strong", "1")
    assert has_element?(view, ".metric.failed strong", "1")
    assert has_element?(view, ".metric.error strong", "1")
    assert has_element?(view, ".metric.final-score strong", "—")
    assert has_element?(view, "[role=progressbar][aria-valuenow='2'][aria-valuemax='3']")
    view |> element("#case-#{c}") |> render_click()
    assert has_element?(view, "#case-panel-#{c}", "Endpoint unavailable")
    assert has_element?(view, "#case-panel-#{c} #case-verdict", "Evaluation error")
  end

  test "a stopped run's case can be run again, and needs a connected model" do
    id = "case-rerun-test"
    [a, b | _] = Eab.Inventory.all()

    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cleanup_pending" => false,
      "cases" => [a, b],
      "attempts" => %{
        a => %{"status" => "completed", "grade" => %{"passed" => true}},
        b => %{"status" => "completed", "grade" => %{"passed" => false}}
      },
      "settings" => %{},
      "model" => %{"model" => "synthetic"}
    })

    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")
    view |> element("#case-#{b}") |> render_click()
    assert has_element?(view, "#case-panel-#{b} #rerun-#{b}", "Run this case again")
    view |> element("#rerun-#{b}") |> render_click()
    assert has_element?(view, "#case-rerun [role=alert]", "Connect the model this run used")
  end

  test "any case of a stopped run can be ticked and rerun, and needs a connected model" do
    id = "case-pick-test"
    [a, b, c | _] = Eab.Inventory.all()

    run = %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "error",
      "cleanup_pending" => false,
      "release_id" => String.duplicate("a", 64),
      "experiment_id" => String.duplicate("e", 64),
      "cases" => [a, b, c],
      "attempts" => %{
        a => %{"status" => "completed", "grade" => %{"passed" => true}},
        b => %{"status" => "error", "error" => "Prompt count differs from generation accounting"},
        c => %{"status" => "completed", "grade" => %{"passed" => false}}
      },
      "settings" => %{"seed" => 193_788_723},
      "model" => %{"model" => "synthetic"}
    }

    Eab.Store.write("runs/#{id}/run.json", run)
    Eab.Store.index_run(run)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")

    for case_id <- [a, b, c], do: assert(has_element?(view, "#pick-#{case_id}"))
    assert has_element?(view, "#rerun-cases[disabled]", "Rerun 0 selected")

    view |> element("#pick-#{a}") |> render_click()
    view |> element("#pick-#{b}") |> render_click()
    assert has_element?(view, "#pick-#{a}[checked]")
    refute has_element?(view, "#pick-#{c}[checked]")
    assert has_element?(view, "#rerun-cases:not([disabled])", "Rerun 2 selected")
    view |> element("#pick-#{a}") |> render_click()
    assert has_element?(view, "#rerun-cases", "Rerun 1 selected")

    view |> element("#rerun-cases") |> render_click()
    assert has_element?(view, "[role=alert]", "Connect the model this run used")

    # A running run has nothing to tick.
    Eab.Store.write("runs/#{id}/run.json", Map.put(run, "status", "running"))
    Eab.Store.index_run(Map.put(run, "status", "running"))
    {:ok, view, _} = live(build_conn(), "/")
    refute has_element?(view, "#pick-#{a}")
    refute has_element?(view, "#rerun-cases")
  end

  test "a published series offers its cut-off cases to run again first" do
    run = publication_run()
    [first, cut | _] = run["cases"]
    run = put_in(run, ["attempts", cut, "stop_reason"], "response_budget")
    page = publication_page(run)
    assert Eab.Results.publish!(run, page_root: page) == :added
    series = Eab.Series.id(run)
    {:ok, view, _} = live(build_conn(), "/")
    view |> element("button[phx-click='series']") |> render_click()
    assert has_element?(view, "#series-#{series} option:first-child", "#{cut} · run")
    assert has_element?(view, "#series-#{series} option", "#{first} · run")
    assert has_element?(view, "#series-#{series} option:first-child", "reply cut off")

    view
    |> form("#series-#{series} form", %{"pick" => "#{run["id"]}/#{cut}"})
    |> render_submit()

    assert has_element?(
             view,
             "#series-#{series} [role=alert]",
             "Connect the model this series used"
           )
  end

  test "concurrent case stages and selected background messages remain visible" do
    id = "concurrent-progress-test"
    [a, b, c | _] = Eab.Inventory.all()

    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "running",
      "phase" => "running",
      "message" => "Pi editing",
      "current_case" => a,
      "cases" => [a, b, c],
      "attempts" => %{},
      "settings" => %{},
      "model" => %{"model" => "synthetic"},
      "case_phases" => %{a => "running", b => "qualifying", c => "grading"},
      "case_messages" => %{
        a => "Pi editing",
        b => "Checking upcoming fixture",
        c => "Grading prior patch"
      }
    })

    Eab.Store.write_text("runs/#{id}/#{b}/activity.log", "qualification output")
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, html} = live(build_conn(), "/")
    assert html =~ "Pi running"
    assert html =~ "Qualifying baseline"
    assert html =~ "Grading"
    view |> element("#case-#{b}") |> render_click()
    assert render(view) =~ "Checking upcoming fixture"
    assert has_element?(view, "#case-panel-#{b} #case-log", "qualification output")
    view |> element("button[phx-click=follow_output]") |> render_click()
    assert has_element?(view, "#case-log[data-follow=false]")
    view |> element("#case-#{a}") |> render_click()
    refute has_element?(view, "#case-panel-#{b}")
    assert has_element?(view, "#case-#{b}[aria-expanded=false]")
    assert has_element?(view, "#case-panel-#{a}", "Pi editing")
    assert has_element?(view, "#case-log[data-follow=true]")
  end

  test "a connected model enables Run without host configuration" do
    Application.put_env(:eab, :http_request, fn opts ->
      body =
        case URI.parse(opts[:url]).path do
          "/health" ->
            %{"status" => "ok"}

          "/v1/models" ->
            %{"data" => [%{"id" => "test-model"}]}

          "/props" ->
            %{"model_alias" => "test-model", "default_generation_settings" => %{"n_ctx" => 32768}}
        end

      {:ok, %{status: 200, body: body}}
    end)

    on_exit(fn -> Application.delete_env(:eab, :http_request) end)
    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#connection", connection: %{url: "http://fixture", key: ""}) |> render_change()
    assert render_async(view) =~ "test-model"
    assert has_element?(view, "#run:not([disabled])")
  end

  test "a local model needs its source declared before Run, and the source is looked up" do
    Application.put_env(:eab, :http_request, fn opts ->
      body =
        case URI.parse(opts[:url]).path do
          "/health" ->
            %{"status" => "ok"}

          "/v1/models" ->
            %{"data" => [%{"id" => "test-model"}]}

          "/props" ->
            %{
              "model_alias" => "test-model",
              "model_path" => "/models/Qwen3.8-27B-UD-Q6_K_L.gguf",
              "default_generation_settings" => %{"n_ctx" => 32768}
            }
        end

      {:ok, %{status: 200, body: body}}
    end)

    commit = String.duplicate("3", 40)

    Application.put_env(:eab, :hugging_face_request, fn opts ->
      body =
        if opts[:method] == :get,
          do: %{"sha" => commit, "lastModified" => "2026-11-12T08:00:00.000Z"},
          else: [
            %{
              "path" => "Qwen3.8-27B-UD-Q6_K_L.gguf",
              "lfs" => %{"oid" => String.duplicate("e", 64), "size" => 24_170_553_344},
              "lastCommit" => %{"id" => commit, "date" => "2026-11-10T00:00:00.000Z"}
            }
          ]

      {:ok, %{status: 200, body: body}}
    end)

    on_exit(fn ->
      Application.delete_env(:eab, :http_request)
      Application.delete_env(:eab, :hugging_face_request)
      File.rm(Eab.Store.path("model-sources.json"))
    end)

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#connection", connection: %{url: "http://fixture", key: ""}) |> render_change()
    render_async(view)
    view |> element("#run") |> render_click()
    assert render(view) =~ "Declare where the model file came from first"

    url = "https://huggingface.co/unsloth/Qwen3.8-27B-GGUF/blob/main/Qwen3.8-27B-UD-Q6_K_L.gguf"

    view
    |> form("#model-source", source: %{url: "https://huggingface.co/unsloth", release_label: ""})
    |> render_submit()

    assert has_element?(view, "#source-error", "Link the model file itself")

    view
    |> form("#model-source", source: %{url: url, release_label: "v3.1"})
    |> render_submit()

    html = render_async(view)
    assert html =~ "Qwen3.8-27B · UD-Q6_K_L · v3.1"
    assert has_element?(view, "#declared-source", commit)
    assert has_element?(view, "#declared-source", "unsloth")
    refute has_element?(view, "#source-name-warning")

    # The next connection to this file offers the same source again, to be looked up anew.
    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#connection", connection: %{url: "http://fixture", key: ""}) |> render_change()
    render_async(view)
    assert has_element?(view, "#source-url[value='#{url}']")
    assert has_element?(view, "#source-release[value='v3.1']")
    refute has_element?(view, "#declared-source")
  end

  test "the per-token Claude API is not offered, and its address is not contacted" do
    parent = self()
    Application.put_env(:eab, :http_request, fn opts -> send(parent, {:request, opts}) end)
    on_exit(fn -> Application.delete_env(:eab, :http_request) end)
    {:ok, view, _} = live(build_conn(), "/")
    refute has_element?(view, "#provider-choice input[value=claude]")
    assert has_element?(view, "#provider-choice input[value=claude_code]")

    html =
      view
      |> form("#connection", connection: %{url: "https://api.anthropic.com", key: "sk-ant-x"})
      |> render_change()

    assert html =~ "Per-token Claude API runs are not offered"
    refute_received {:request, _}
    assert has_element?(view, "#run[disabled]")
  end

  test "Claude Code runs start on the website, can be validation runs and show the solver" do
    parent = self()
    old = Map.new([:runner, :cleanup], &{&1, Application.get_env(:eab, &1)})
    Application.put_env(:eab, :cleanup, fn _ -> :ok end)

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:started, run})

      receive do
        :finish -> :ok
      end
    end)

    on_exit(fn ->
      Eab.Runs.stop()

      # Cleanup runs asynchronously; keep the stub until it has finished.
      Enum.find(1..1000, fn _ ->
        snapshot = Eab.Runs.snapshot()
        (is_nil(snapshot.active) and not snapshot.cleaning) || Process.sleep(10)
      end)

      for {k, v} <- old do
        if v == nil, do: Application.delete_env(:eab, k), else: Application.put_env(:eab, k, v)
      end
    end)

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#provider-choice", provider: "claude_code") |> render_change()
    assert has_element?(view, "#provider-panel[aria-label='Claude Code settings']")
    # The broker is application-wide; other tests may already have reported a kit.
    assert has_element?(view, "#solver-status", "Solver")
    assert has_element?(view, "#run[disabled]")
    refute has_element?(view, "#case-timing-status")

    view |> form("#claude-code-model-form", model: "claude-opus-5-5") |> render_change()
    assert render(view) =~ "CLAUDE CODE"
    assert has_element?(view, "#provider-panel dd", "eab-opus-5-5-xhigh")
    view |> form("#validation-form", validation: "true") |> render_change()
    assert has_element?(view, "#validation-run[checked]")

    # Parallel attempts accepts 1 to 8 and ignores anything else.
    assert has_element?(view, "#parallel-attempts[value='1']")
    view |> form("#parallel-form", parallel: "9") |> render_change()
    assert has_element?(view, "#parallel-attempts[value='1']")
    view |> form("#parallel-form", parallel: "2") |> render_change()
    assert has_element?(view, "#parallel-attempts[value='2']")

    view |> element("#run") |> render_click()
    assert_receive {:started, run}, 15_000
    assert run["parallel_attempts"] == 2
    assert has_element?(view, "#run-harness", "Parallel attempts: 2")
    assert run["validation"] == true and run["harness"]["name"] == "claude_code"
    assert run["model"]["model"] == "claude-opus-5-5"
    assert has_element?(view, "#run-harness", "Validation run, never published or scored")

    view |> element("#run-series button", "Load run series") |> render_click()
    assert has_element?(view, "#run-series")

    # Stop asks first; No, Escape and the backdrop all keep the run going.
    view |> element("#stop-run") |> render_click()
    assert has_element?(view, "#stop-confirm[role=dialog]", "Are you sure?")
    assert Eab.Runs.snapshot().active
    view |> element("#stop-confirm-no") |> render_click()
    refute has_element?(view, "#stop-confirm")
    view |> element("#stop-run") |> render_click()
    render_keydown(view, "cancel_stop", %{"key" => "Escape"})
    refute has_element?(view, "#stop-confirm")
    view |> element("#stop-run") |> render_click()
    view |> element(".modal-backdrop") |> render_click()
    refute has_element?(view, "#stop-confirm")
    assert Eab.Runs.snapshot().active

    # Only Yes stops it.
    view |> element("#stop-run") |> render_click()
    view |> element("#stop-confirm-yes") |> render_click()
    refute has_element?(view, "#stop-confirm")
    refute Eab.Runs.snapshot().active

    Enum.find(1..1000, fn _ ->
      snapshot = Eab.Runs.snapshot()
      (is_nil(snapshot.active) and not snapshot.cleaning) || Process.sleep(10)
    end)

    # The page learns of the finished cleanup by broadcast; wait for it, not only the server.
    Enum.find(1..500, fn _ -> has_element?(view, "#run:not([disabled])") || Process.sleep(10) end)

    # An escape test runs the frozen probe in one case's workspace.
    id = hd(Eab.Inventory.all())
    view |> form("#claude-code-scope", scope: %{kind: "escape_test"}) |> render_change()
    view |> form("#claude-code-scope", scope: %{kind: "escape_test", case: id}) |> render_change()
    html = view |> element("#run") |> render_click()
    refute html =~ "notice error"
    assert_receive {:started, run}, 15_000
    assert run["selection"] == %{"kind" => "escape_test", "cases" => [id]}
  end

  # Polls until `condition` holds. (`cond || Process.sleep(10)` inside Enum.find does not
  # wait: sleep returns :ok, which ends the search at once.)
  defp eventually(condition, attempts \\ 1000) do
    cond do
      condition.() -> true
      attempts == 0 -> flunk("The expected state was not reached")
      true -> Process.sleep(10) && eventually(condition, attempts - 1)
    end
  end

  test "runs in a row are started from the dashboard, shown while they last and can be cancelled" do
    parent = self()
    old = Map.new([:runner, :cleanup], &{&1, Application.get_env(:eab, &1)})
    Application.put_env(:eab, :cleanup, fn _ -> :ok end)

    Application.put_env(:eab, :runner, fn run, _, progress ->
      send(parent, {:started, self(), run})

      receive do
        :finish ->
          progress.(%{
            "case_result" =>
              {hd(run["cases"]), %{"status" => "completed", "grade" => %{"passed" => true}}}
          })

          :ok
      end
    end)

    idle = fn ->
      eventually(fn ->
        snapshot = Eab.Runs.snapshot()
        is_nil(snapshot.active) and not snapshot.cleaning
      end)
    end

    on_exit(fn ->
      Eab.Runs.cancel_queue()
      Eab.Runs.stop()
      idle.()

      for {k, v} <- old do
        if v == nil, do: Application.delete_env(:eab, k), else: Application.put_env(:eab, k, v)
      end
    end)

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#provider-choice", provider: "claude_code") |> render_change()
    view |> form("#claude-code-model-form", model: "claude-haiku-5-5") |> render_change()

    # One run by default; the pause shows only when there is something to pause between.
    assert has_element?(view, "#runs-in-row[value='1']")
    refute has_element?(view, "#runs-pause")
    assert has_element?(view, "#run", "Run benchmark")
    view |> form("#runs-in-row-form", runs: "4") |> render_change()
    assert has_element?(view, "#runs-in-row[value='1']")
    view |> form("#runs-in-row-form", runs: "2") |> render_change()
    assert has_element?(view, "#runs-pause[value='60']")
    assert has_element?(view, "#run", "Run benchmark 2 times")
    view |> form("#runs-in-row-form", runs: "2", pause: "0") |> render_change()
    assert has_element?(view, "#runs-pause[value='0']")

    view |> element("#run") |> render_click()
    assert_receive {:started, worker, first}, 15_000
    assert has_element?(view, "#run-queue", "run 1 of 2 is running")
    assert has_element?(view, "#run-queue", "The next starts right after it ends.")
    assert has_element?(view, "#cancel-queue")

    send(worker, :finish)
    assert_receive {:started, worker, second}, 15_000
    assert second["id"] != first["id"]

    eventually(fn -> has_element?(view, "#run-queue", "run 2 of 2") end)

    assert has_element?(view, "#run-queue", "run 2 of 2 is running. It is the last.")
    refute has_element?(view, "#cancel-queue")
    send(worker, :finish)
    idle.()
    eventually(fn -> has_element?(view, "#run:not([disabled])") end)
    refute has_element?(view, "#run-queue")
    refute has_element?(view, "#run-queue-note")

    # Cancelling the rest lets the run in progress finish alone.
    view |> form("#runs-in-row-form", runs: "3", pause: "120") |> render_change()
    view |> element("#run") |> render_click()
    assert_receive {:started, worker, _}, 15_000
    assert has_element?(view, "#run-queue", "The next starts 2 minutes after it ends.")
    view |> element("#cancel-queue") |> render_click()
    refute has_element?(view, "#run-queue")
    assert has_element?(view, "#run-queue-note", "The 2 remaining runs were not started.")
    assert Eab.Runs.snapshot().active
    send(worker, :finish)
    idle.()
    refute_receive {:started, _, _}, 200
  end

  test "clearing an endpoint cancels pending discovery and cannot restore its stale model" do
    parent = self()

    Application.put_env(:eab, :http_request, fn _ ->
      send(parent, {:discovering, self()})

      receive do
        :release -> {:error, :unavailable}
      end
    end)

    on_exit(fn -> Application.delete_env(:eab, :http_request) end)
    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#connection", connection: %{url: "http://fixture", key: ""}) |> render_change()
    assert_receive {:discovering, pid}
    ref = Process.monitor(pid)
    view |> form("#connection", connection: %{url: "", key: ""}) |> render_change()
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    html = render_async(view)
    refute html =~ "Reading model details"
    refute html =~ "Model discovery stopped"
    assert has_element?(view, "#run[disabled]")
  end

  test "entering server credentials recovers from Strata's authentication error" do
    Application.put_env(:eab, :http_request, fn opts ->
      if URI.parse(opts[:url]).path == "/health" or
           {"authorization", "Bearer synthetic-key"} in opts[:headers] do
        body =
          case URI.parse(opts[:url]).path do
            "/health" ->
              %{"status" => "ok", "service" => "strata", "loaded" => true}

            "/v1/models" ->
              %{"data" => [%{"id" => "test-model"}]}

            "/props" ->
              %{
                "model_alias" => "test-model",
                "default_generation_settings" => %{"n_ctx" => 32768}
              }
          end

        {:ok, %{status: 200, body: body}}
      else
        {:ok, %{status: 401, body: %{"error" => %{"message" => "missing or wrong API key"}}}}
      end
    end)

    on_exit(fn -> Application.delete_env(:eab, :http_request) end)
    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#connection", connection: %{url: "http://fixture", key: ""}) |> render_change()
    assert render_async(view) =~ "requires an API key (HTTP 401)"
    assert has_element?(view, "#run[disabled]")

    view
    |> form("#connection", connection: %{url: "http://fixture", key: "synthetic-key"})
    |> render_change()

    assert render_async(view) =~ "CONNECTED · STRATA"
    refute has_element?(view, "[role=alert]")
    assert has_element?(view, "#run:not([disabled])")
  end

  test "a large synthetic inventory is paginated and failures explain named checks before raw logs" do
    id = "large-inventory-test"
    cases = for n <- 1..500, do: "synthetic-#{n}"

    grade =
      Eab.Evidence.summarize(%{
        "passed" => false,
        "hidden" => %{
          "passed" => false,
          "completed" => true,
          "test_results" => %{"required behavior" => "failed"},
          "output" => "  1) required behavior\nAssertion failed"
        }
      })

    Eab.Store.write("runs/#{id}/run.json", %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "cancelled",
      "phase" => "cancelled",
      "cases" => cases,
      "attempts" => %{"synthetic-1" => %{"status" => "completed", "grade" => grade}},
      "settings" => %{},
      "model" => %{"model" => "fixture"}
    })

    Eab.Store.write("runs/#{id}/synthetic-1/grade.json", %{"full" => "output"})
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, html} = live(build_conn(), "/")
    assert html =~ "/500"
    assert has_element?(view, "#case-synthetic-25")
    refute has_element?(view, "#case-synthetic-26")
    view |> element("#case-synthetic-1") |> render_click()
    assert has_element?(view, "#case-panel-synthetic-1 #case-verdict", "Acceptance did not pass")
    assert has_element?(view, "#case-verdict", "required behavior")
    assert has_element?(view, "#case-verdict a[href='/artifacts/#{id}/synthetic-1/grade.json']")
    view |> element("button[phx-click='case_page'][phx-value-direction='next']") |> render_click()
    assert has_element?(view, "#case-synthetic-26")
    refute has_element?(view, "#case-synthetic-1")
    refute has_element?(view, "#case-log")
  end

  test "comparison keeps choices across history pages and paginates case outcomes" do
    cases = for n <- 1..26, do: "synthetic-#{n}"
    ids = for n <- 1..21, do: "comparison-ui-#{n}"
    on_exit(fn -> Enum.each(ids, &File.rm_rf!(Eab.Store.path("runs/#{&1}"))) end)

    for {id, n} <- Enum.with_index(ids, 1) do
      Eab.Store.write("runs/#{id}/run.json", %{
        "id" => id,
        "created_at" => "9999-01-#{String.pad_leading(to_string(n), 2, "0")}T00:00:00Z",
        "status" => "completed",
        "cases" => cases,
        "attempts" =>
          Map.new(cases, &{&1, %{"status" => "completed", "grade" => %{"passed" => n == 21}}}),
        "settings" => %{"max_tokens" => 65536},
        "release_id" => String.duplicate("a", 64),
        "experiment_id" => String.duplicate("b", 64),
        "model" => %{"model" => "Synthetic #{n}"}
      })
    end

    {:ok, view, _} = live(build_conn(), "/")
    view |> form("#compare-runs", comparison: %{ids: ["comparison-ui-21"]}) |> render_change()

    view
    |> element("button[phx-click='history_page'][phx-value-direction='next']")
    |> render_click()

    view |> form("#compare-runs", comparison: %{ids: ["comparison-ui-1"]}) |> render_change()
    view |> form("#compare-runs", comparison: %{ids: ["comparison-ui-1"]}) |> render_submit()
    assert has_element?(view, "table[aria-label='Selected model runs']", "Synthetic 21")
    assert has_element?(view, "table[aria-label='Selected model runs']", "Synthetic 1")
    assert has_element?(view, "table[aria-label='Case outcomes across models']", "Passed")
    assert has_element?(view, "table[aria-label='Case outcomes across models']", "Failed")
    refute has_element?(view, "table[aria-label='Case outcomes across models']", "synthetic-26")

    view
    |> element("button[phx-click='comparison_page'][phx-value-direction='next']")
    |> render_click()

    assert has_element?(view, "table[aria-label='Case outcomes across models']", "synthetic-26")

    view
    |> element("button[phx-click='history_page'][phx-value-direction='previous']")
    |> render_click()

    assert has_element?(view, "input[value='comparison-ui-21'][checked]")
  end

  defp publication_run do
    inventory = Eab.Inventory.definition()

    %{
      "id" => "publish-button-test",
      "experiment_id" => String.duplicate("b", 64),
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => inventory["cases"],
      "attempts" =>
        Map.new(
          inventory["cases"],
          &{&1, %{"status" => "completed", "grade" => %{"passed" => true}}}
        ),
      "settings" => %{"max_tokens" => 65536},
      "release_id" => String.duplicate("a", 64),
      "protocol" => %{
        "inventory" => inventory,
        "fixtures" => Map.new(inventory["cases"], &{&1, Eab.Results.fixture_hashes(&1)})
      },
      "model" => %{
        "model" => "alias",
        "backend" => "llama_cpp",
        "url" => "http://private-host",
        "profile" => %{"model_path" => "/private/Fixture-Q4_K_M.gguf"}
      }
    }
  end

  defp publication_page(run) do
    page = Path.join(System.tmp_dir!(), "eab-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(page)

    for file <- ~w(index.html styles.css theme.js app.js),
        do: File.cp!(Path.join(Eab.Results.root(), file), Path.join(page, file))

    previous = Application.get_env(:eab, :results_page_root)
    Application.put_env(:eab, :results_page_root, page)
    logs = Application.get_env(:eab, :run_logs_root)
    File.mkdir_p!(Path.join(page, "verification"))
    Application.put_env(:eab, :run_logs_root, Path.join(page, "verification/runs"))
    Eab.Store.write("runs/#{run["id"]}/run.json", run)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:eab, :results_page_root, previous),
        else: Application.delete_env(:eab, :results_page_root)

      Application.put_env(:eab, :run_logs_root, logs)
      File.rm_rf!(page)
      File.rm_rf!(Eab.Store.path("runs/#{run["id"]}"))
    end)

    page
  end

  test "under a token allowance a case says whether the agent finished inside it" do
    id = "token-allowance-ui"

    attempt = fn stop, tokens ->
      %{
        "status" => "completed",
        "grade" => %{"passed" => false, "patch_passed" => true},
        "stop_reason" => stop,
        "generated_tokens" => tokens
      }
    end

    attempts = %{
      "stopped-case" => attempt.("token_budget", 20_000),
      "over-case" => attempt.("agent_completed", 31_500),
      "inside-case" => attempt.("agent_completed", 9000)
    }

    run = %{
      "id" => id,
      "created_at" => "9999-01-01T00:00:00Z",
      "status" => "completed",
      "cases" => Map.keys(attempts),
      "attempts" => attempts,
      "settings" => %{"window_tokens" => 262_144, "max_tokens" => nil},
      "model" => %{"model" => "fixture", "backend" => "llama_cpp"},
      "protocol" => %{
        "inventory" => %{
          "cases" => Map.keys(attempts),
          "allowance" => %{
            "validator" => "Fixture validator",
            "multiple" => 2,
            "minimum_tokens" => 16_384,
            "validator_tokens" => Map.new(Map.keys(attempts), &{&1, [10_000]})
          }
        }
      }
    }

    Eab.Store.write("runs/#{id}/run.json", run)
    for {case_id, a} <- attempts, do: Eab.Store.write("runs/#{id}/#{case_id}/attempt.json", a)
    Eab.Store.index_run(run)
    on_exit(fn -> File.rm_rf!(Eab.Store.path("runs/#{id}")) end)
    {:ok, view, _} = live(build_conn(), "/")

    view |> element("#case-stopped-case") |> render_click()
    assert has_element?(view, "#case-token-outcome", "Stopped at its token allowance.")
    assert has_element?(view, "#case-token-outcome", "allowance of 20,000 tokens")
    assert has_element?(view, "#case-token-outcome", "counts as failed")
    refute has_element?(view, "#case-tokens")

    view |> element("#case-over-case") |> render_click()
    assert has_element?(view, "#case-token-outcome", "Went over its token allowance.")

    assert has_element?(
             view,
             "#case-token-outcome",
             "31,500 tokens against an allowance of 20,000"
           )

    view |> element("#case-inside-case") |> render_click()
    assert has_element?(view, "#case-token-outcome", "Finished inside its token allowance.")
    assert has_element?(view, "#case-token-outcome", "9,000 of 20,000 allowed tokens")
    refute has_element?(view, "#case-peak-context")
  end
end
