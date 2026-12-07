defmodule Eab.RunsTest do
  use ExUnit.Case, async: false
  alias Eab.{Runs, Store}

  setup do
    keys = [:data_dir, :runner, :cleanup, :memory_monitor]
    old = Map.new(keys, &{&1, Application.get_env(:eab, &1)})
    Supervisor.terminate_child(Eab.Supervisor, Runs)
    root = Path.join(System.tmp_dir!(), "eab-run-test-#{System.unique_integer([:positive])}")
    Application.put_env(:eab, :data_dir, root)
    Application.put_env(:eab, :cleanup, fn _ -> :ok end)
    Supervisor.restart_child(Eab.Supervisor, Runs)

    on_exit(fn ->
      Runs.subscribe()
      Runs.stop()
      await_cleanup()
      Supervisor.terminate_child(Eab.Supervisor, Runs)

      for {k, v} <- old do
        if v == nil, do: Application.delete_env(:eab, k), else: Application.put_env(:eab, k, v)
      end

      Supervisor.restart_child(Eab.Supervisor, Runs)
      File.rm_rf!(root)
    end)

    :ok
  end

  test "memory collection starts before work and finalizes on completion, error and cancellation" do
    parent = self()
    Runs.subscribe()

    Application.put_env(:eab, :memory_monitor,
      hosts: ["fixture"],
      target: "fixture",
      collector: "fixture",
      known_hosts: "fixture",
      executable: "/opt/pi/node",
      args: ["test/support/memory_collector.mjs", "normal"]
    )

    endpoint = %{
      "url" => "http://fixture:8414",
      "backend" => "strata",
      "model" => "fixture",
      "context" => 262_144,
      "profile" => %{"model_path" => "/models/fixture-Q4_K_M.gguf"}
    }

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:started, self(), run})

      receive do
        {:finish, result} -> result
      end
    end)

    for {status, result} <- [
          {"completed", :ok},
          {"error", {:error, "fixture error"}},
          {"cancelled", :stop}
        ] do
      {:ok, id} = Runs.start(endpoint, "", %{})
      assert_receive {:started, worker, run}, 3000
      assert run["memory"]["sample_count"] == 1
      if result == :stop, do: Runs.stop(), else: send(worker, {:finish, result})
      await_terminal(id)
      await_cleanup()
      saved = Store.run(id)
      assert saved["status"] == status
      assert saved["memory"]["status"] == "complete"
      assert saved["memory"]["sample_count"] == 2
      assert File.read!(Store.path("runs/#{id}/report.md")) =~ "Sampled model-service memory"
    end

    config = Application.get_env(:eab, :memory_monitor)

    Application.put_env(
      :eab,
      :memory_monitor,
      Keyword.put(config, :args, ["test/support/memory_collector.mjs", "startup_error"])
    )

    assert {:error, message} = Runs.start(endpoint, "", %{})
    assert message =~ "Memory collection could not start"
    refute_receive {:started, _, _}
    assert Runs.snapshot().active == nil
  end

  defp endpoint, do: %{"model" => "fixture", "context" => 32768}

  defp stub_preparation do
    parent = self()
    on_exit(fn -> Application.delete_env(:eab, :qualification) end)

    Application.put_env(:eab, :qualification, fn emit, opts ->
      send(parent, {:preparing, self(), emit, opts})

      receive do
        {:finish, result} -> result
      end
    end)
  end

  defp await_preparation(condition, attempts \\ 100) do
    preparation = Runs.snapshot().preparation

    cond do
      condition.(preparation) ->
        preparation

      attempts == 0 ->
        flunk("Preparation did not reach the expected state: #{inspect(preparation)}")

      true ->
        Process.sleep(10)
        await_preparation(condition, attempts - 1)
    end
  end

  test "preparing every case excludes runs and reports each finished case" do
    stub_preparation()
    assert :ok = Runs.prepare_all()
    assert_receive {:preparing, worker, emit, opts}, 3000
    assert String.starts_with?(opts[:id], "preparation-")
    assert {:error, message} = Runs.prepare_all()
    assert message =~ "Wait for the active work"
    assert {:error, message} = Runs.start(endpoint(), "", %{})
    assert message =~ "Preparation is running"
    assert {:error, message} = Runs.resume("any", endpoint(), "", %{})
    assert message =~ "Preparation is running"

    emit.("first: preparing")
    await_preparation(&(&1["message"] == "first: preparing"))
    opts[:on_result].("first", %{"status" => "qualified"})
    opts[:on_result].("second", %{"status" => "error", "error" => String.duplicate("x", 5000)})

    running = await_preparation(&(&1["finished"] == 2))
    assert running["status"] == "running"
    assert Map.keys(running["errors"]) == ["second"]
    assert String.length(running["errors"]["second"]) == 2000

    send(worker, {:finish, %{"status" => "error"}})
    finished = await_preparation(&(&1["status"] == "error"))
    assert finished["message"] =~ "could not be prepared"
    assert :ok = Runs.prepare_all()
    assert_receive {:preparing, worker, _, _}, 3000
    send(worker, {:finish, %{"status" => "qualified"}})
    assert await_preparation(&(&1["status"] == "qualified"))["errors"] == %{}
  end

  test "a failed preparation job reports its error and allows another attempt" do
    on_exit(fn -> Application.delete_env(:eab, :qualification) end)
    Application.put_env(:eab, :qualification, fn _, _ -> raise "Cache removal is active" end)
    assert :ok = Runs.prepare_all()
    finished = await_preparation(&(&1["status"] == "error"))
    assert finished["message"] == "Cache removal is active"
    assert :ok = Runs.prepare_all()
    await_preparation(&(&1["status"] == "error"))
  end

  test "stopping preparation releases its work and allows a run" do
    parent = self()
    Runs.subscribe()
    stub_preparation()
    assert :ok = Runs.prepare_all()
    assert_receive {:preparing, worker, _, opts}, 3000
    assert Eab.Retention.lease(opts[:id])
    monitor = Process.monitor(worker)
    assert :ok = Runs.stop_preparation()
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 3000
    await_cleanup()
    assert Eab.Retention.leased_runs() == []
    stopped = Runs.snapshot().preparation
    assert stopped["status"] == "cancelled"
    assert stopped["message"] =~ "Finished cases stay prepared"

    Application.put_env(:eab, :runner, fn _, _, _ ->
      send(parent, :run_started)
      :ok
    end)

    assert {:ok, id} = Runs.start(endpoint(), "", %{})
    assert_receive :run_started, 3000
    await_terminal(id)
    await_cleanup()
  end

  test "offline mode refuses a run with unprepared cases before any work starts" do
    on_exit(fn -> Application.delete_env(:eab, :offline) end)
    Application.put_env(:eab, :offline, true)
    Application.put_env(:eab, :runner, fn _, _, _ -> flunk("offline run started") end)
    assert {:error, message} = Runs.start(endpoint(), "", %{})
    assert message =~ "Offline mode:"
    assert message =~ "Prepare all cases"
    assert Runs.snapshot().active == nil
    assert Store.runs() == []
  end

  test "error retries are fresh, bounded to errors, preserve the source and have no full score" do
    parent = self()
    Runs.subscribe()
    {source, [passed, _failed, error_a, error_b | _]} = partial_source()
    settings = source["settings"]

    original = source_files()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:retry, run, Eab.Checkpoints.plan(run)})

      receive do
        :finish -> :ok
      end
    end)

    assert {:ok, id} = Runs.retry_errors("source", "")
    assert id != "source"
    assert_receive {:retry, run, plan}, 3000
    assert run["cases"] == [error_a, error_b]
    assert plan.restart == [error_a, error_b]
    assert plan.retained == %{} and plan.submissions == %{}
    assert run["settings"] == settings and run["model"] == endpoint()
    assert run["selection"]["source_run"] == "source"
    assert run["experiment_id"] != source["experiment_id"]
    assert :ok = Eab.Checkpoints.validate_run!(run, endpoint(), settings)

    for changed <- [
          Map.put(run, "cases", [passed]),
          put_in(run, ["selection", "source_run"], "changed")
        ] do
      assert_raise RuntimeError, fn ->
        Eab.Checkpoints.validate_run!(changed, endpoint(), settings)
      end
    end

    assert {:error, _} = Runs.retry_errors("source", "")
    assert {:error, _} = Runs.start(endpoint(), "", %{})
    assert source_files() == original

    complete =
      Map.merge(run, %{
        "status" => "completed",
        "attempts" =>
          Map.new(run["cases"], &{&1, %{"status" => "completed", "grade" => %{"passed" => true}}})
      })

    assert Eab.Runner.score(complete)["passed"] == 2
    assert Eab.Runner.score(complete)["score_percent"] == nil
    Eab.Report.write(complete)
    assert File.read!(Store.path("runs/#{id}/report.md")) =~ "Unavailable: partial run"
    Runs.stop()
    await_cleanup()

    for case_id <- [error_a, error_b],
        do: Store.write("runs/source/#{case_id}/attempt.json", %{"status" => "interrupted"})

    assert {:error, message} = Runs.retry_errors("source", "")
    assert message =~ "No evaluation errors"
  end

  test "a case runs again on the connected model with the source settings but no caps" do
    parent = self()
    Runs.subscribe()
    {source, [_passed, failed | _]} = partial_source()

    capped =
      source
      |> put_in(["settings", "response_tokens"], 8192)
      |> put_in(["settings", "max_tokens"], 65_536)

    Store.write("runs/source/run.json", capped)
    original = source_files()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:rerun, run, Eab.Checkpoints.plan(run)})

      receive do
        :finish -> :ok
      end
    end)

    assert {:error, message} = Runs.rerun_case("source", "unknown", endpoint(), "")
    assert message =~ "Choose a case"

    other = Map.put(endpoint(), "context", 16_384)
    assert {:error, _} = Runs.rerun_case("source", failed, other, "")

    other = put_in(endpoint(), ["profile"], %{"chat_template" => "{{ other }}"})
    assert {:error, message} = Runs.rerun_case("source", failed, other, "")
    assert message =~ "connected model differs from that run's (chat template sha256)"

    assert {:ok, id} = Runs.rerun_case("source", failed, endpoint(), "")
    assert_receive {:rerun, run, plan}, 3000
    assert run["id"] == id and run["cases"] == [failed] and plan.restart == [failed]
    assert run["selection"]["kind"] == "case_rerun"
    assert run["selection"]["source_run"] == "source"
    # A local attempt has neither a per-reply cap nor a generation budget (ADRs 0015, 0016).
    assert is_nil(run["settings"]["response_tokens"])
    assert is_nil(run["settings"]["max_tokens"])

    assert Map.drop(run["settings"], ~w(response_tokens max_tokens)) ==
             Map.drop(source["settings"], ~w(response_tokens max_tokens))

    assert :ok = Eab.Checkpoints.validate_run!(run, endpoint(), run["settings"])
    assert {:error, _} = Runs.rerun_case("source", failed, endpoint(), "")
    assert source_files() == original

    Eab.Report.write(run)
    assert File.read!(Store.path("runs/#{id}/report.md")) =~ "Rerun of #{failed} from source"
    Runs.stop()
    await_cleanup()
  end

  test "a case of a published series runs again without the run in this history" do
    parent = self()
    Runs.subscribe()
    collect_memory("model-host")
    page = Path.join(System.tmp_dir!(), "eab-rerun-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(page)

    for file <- ~w(index.html styles.css theme.js app.js),
        do: File.cp!(Path.join(Eab.Results.root(), file), Path.join(page, file))

    previous = Application.get_env(:eab, :results_page_root)
    Application.put_env(:eab, :results_page_root, page)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:eab, :results_page_root, previous),
        else: Application.delete_env(:eab, :results_page_root)

      File.rm_rf!(page)
    end)

    model = %{
      "model" => "alias",
      "backend" => "llama_cpp",
      "url" => "http://model-host:8080",
      "context" => 262_144,
      "profile" => %{
        "model_path" => "/srv/Swift-27B-Q4_K_M.gguf",
        "build_info" => "b1",
        "total_slots" => 1,
        "chat_template" => "{{ messages }}",
        "default_generation_settings" => %{
          "n_ctx" => 262_144,
          "params" => %{"temperature" => 0.6, "seed" => 4_294_967_295}
        }
      }
    }

    inventory = Eab.Inventory.definition()
    [cut | _] = cases = inventory["cases"]
    settings = model |> Eab.Model.settings(%{"seed" => 101}) |> Map.put("response_tokens", 8192)

    published = %{
      "id" => "published-elsewhere",
      "created_at" => "2026-11-11T23:27:01Z",
      "status" => "completed",
      "release_id" => String.duplicate("a", 64),
      "model" => model,
      "cases" => cases,
      "protocol" => %{
        "inventory" => inventory,
        "agent" => Eab.Pi.identity(),
        "implementation" => String.duplicate("b", 64),
        "fixtures" => Map.new(cases, &{&1, Eab.Results.fixture_hashes(&1)})
      },
      "settings" => settings,
      "attempts" =>
        Map.new(cases, fn id ->
          {id,
           %{
             "status" => "completed",
             "grade" => %{"passed" => id != cut},
             "stop_reason" => if(id == cut, do: "response_budget", else: "agent_completed")
           }}
        end)
    }

    assert Eab.Results.publish!(published, page_root: page) == :added
    series = Eab.Series.id(published)
    assert is_nil(Store.run("published-elsewhere"))

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:rerun, run})

      receive do
        :finish -> :ok
      end
    end)

    source = {:series, series, "published-elsewhere"}

    assert {:error, message} = Runs.rerun_case({:series, series, "other"}, cut, model, "")
    assert message =~ "is not in series"

    other = put_in(model, ["profile", "chat_template"], "{{ other }}")
    assert {:error, message} = Runs.rerun_case(source, cut, other, "")
    assert message =~ "connected model differs"

    # Another server build may serve the same model, as within a series.
    connected = put_in(model, ["profile", "build_info"], "b2")
    assert {:ok, id} = Runs.rerun_case(source, cut, connected, "")
    assert_receive {:rerun, run}, 3000
    assert run["id"] == id and run["cases"] == [cut]
    assert run["settings"]["seed"] == 101 and is_nil(run["settings"]["response_tokens"])

    assert run["selection"] == %{
             "kind" => "case_rerun",
             "source_series" => series,
             "source_run" => "published-elsewhere",
             "source_release" => String.duplicate("a", 64),
             "cases" => [cut]
           }

    assert :ok = Eab.Checkpoints.validate_run!(run, connected, run["settings"])
    Eab.Report.write(run)

    assert File.read!(Store.path("runs/#{id}/report.md")) =~
             "from published run published-elsewhere"

    Runs.stop()
    await_cleanup()
  end

  test "explicit repeats run only selected completed cases from scratch and retain every prior outcome" do
    parent = self()
    Runs.subscribe()
    {source, [passed, failed | _]} = partial_source()
    source = Map.put(source, "status", "completed")
    Store.write("runs/source/run.json", source)
    Store.index_run(source)
    original = source_files()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:repeat, run, Eab.Checkpoints.plan(run)})

      receive do
        :finish -> :ok
      end
    end)

    for cases <- [[], [passed, passed], ["unknown"], nil] do
      assert {:error, message} = Runs.repeat_cases("source", cases, "")
      assert message =~ "Choose distinct cases"
    end

    assert {:ok, id} = Runs.repeat_cases("source", [failed, passed], "")
    assert_receive {:repeat, run, plan}, 3000
    assert run["cases"] == [passed, failed]
    assert plan.restart == [passed, failed]
    assert plan.retained == %{} and plan.submissions == %{}
    assert run["selection"]["kind"] == "case_repeat"

    assert run["selection"]["source_run_hash"] ==
             Eab.Inventory.hash_file(Store.path("runs/source/run.json"))

    assert run["model"] == source["model"] and run["settings"] == source["settings"]
    assert :ok = Eab.Checkpoints.validate_run!(run, endpoint(), source["settings"])
    assert {:error, _} = Runs.repeat_cases("source", [passed], "")
    assert source_files() == original

    Eab.Report.write(run)
    assert File.read!(Store.path("runs/#{id}/report.md")) =~ "Selected-case repeat of source"
    Runs.stop()
    await_cleanup()
    assert source_files() == original
    assert {:ok, ^id} = Runs.resume(id, endpoint(), "", source["settings"])
    assert_receive {:repeat, resumed, resumed_plan}, 3000
    assert resumed["cases"] == [passed, failed]
    assert resumed_plan.restart == [passed, failed]
    assert source_files() == original
  end

  test "chosen cases of any outcome rerun inside their run with its seed; the rest stay" do
    parent = self()
    Runs.subscribe()
    {source, [passed, failed, error_a, error_b | _]} = partial_source()
    source = Map.put(source, "status", "completed")
    Store.write("runs/source/run.json", source)
    Store.index_run(source)

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:rerun, run, Eab.Checkpoints.plan(run)})

      receive do
        :finish -> :ok
      end
    end)

    assert {:error, message} = Runs.rerun_cases("source", [], endpoint(), "")
    assert message =~ "Choose at least one"

    for cases <- [["unknown"], [error_a, error_a]] do
      assert {:error, message} = Runs.rerun_cases("source", cases, endpoint(), "")
      assert message =~ "Choose distinct cases"
    end

    other = Map.put(endpoint(), "model", "another")
    assert {:error, message} = Runs.rerun_cases("source", [error_a], other, "")
    assert message =~ "differ"

    # A run on the results page keeps the outcomes published with it.
    page = Path.join(System.tmp_dir!(), "eab-rerun-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(page, "speed"))
    File.write!(Path.join([page, "speed", "source.json"]), "{}")
    Application.put_env(:eab, :results_page_root, page)

    try do
      assert {:error, message} = Runs.rerun_cases("source", [error_a], endpoint(), "")
      assert message =~ "results page"
    after
      Application.delete_env(:eab, :results_page_root)
      File.rm_rf!(page)
    end

    assert {:ok, "source"} = Runs.rerun_cases("source", [passed, error_a], endpoint(), "")
    assert_receive {:rerun, run, plan}, 3000
    assert run["id"] == "source" and run["settings"] == source["settings"]
    assert run["message"] =~ "Rerunning 2 cases"
    assert passed in plan.restart and error_a in plan.restart
    refute failed in plan.restart or error_b in plan.restart
    assert Map.keys(plan.retained) |> Enum.sort() == Enum.sort([failed, error_b])
    refute Map.has_key?(run["attempts"], passed) or Map.has_key?(run["attempts"], error_a)
    assert run["generations"][passed] == 2 and run["generations"][error_a] == 2

    history = Map.new(run["attempt_history"], &{&1["case"], &1})
    assert %{"generation" => 1, "status" => "completed", "passed" => true} = history[passed]
    assert %{"status" => "error", "error" => "server_is_overloaded"} = history[error_a]

    # The passed case's evidence and completion receipt are kept together, out of the way.
    archived = Store.path("runs/source/#{history[passed]["artifacts"]}")
    assert File.read!(Path.join(archived, "model.patch")) == "original patch"
    assert File.exists?(Path.join(archived, "checkpoint.json"))
    refute File.exists?(Store.path("runs/source/checkpoints/#{passed}.json"))
    assert File.exists?(Store.path("runs/source/checkpoints/#{failed}.json"))

    assert File.read!(Store.path("runs/source/#{history[error_a]["artifacts"]}/model.patch")) ==
             "original partial patch"

    assert :ok = Eab.Checkpoints.validate_run!(run, endpoint(), source["settings"])
    Runs.stop()
    await_cleanup()
  end

  defp partial_source do
    release = Eab.Release.freeze()
    cases = release["protocol"]["inventory"]["cases"]
    [passed, failed, error_a, error_b | _] = cases
    settings = Eab.Model.settings(endpoint())

    source = %{
      "id" => "source",
      "created_at" => "2026-01-01",
      "status" => "error",
      "cleanup_pending" => false,
      "model" => endpoint(),
      "settings" => settings,
      "cases" => cases,
      "protocol" => release["protocol"],
      "release_id" => release["id"],
      "experiment_id" => Eab.Release.experiment(release["id"], endpoint(), settings),
      "attempts" => %{}
    }

    Store.write("runs/source/run.json", source)
    Store.index_run(source)

    for id <- [passed, failed] do
      Store.write("runs/source/#{id}/runtime.json", %{"image" => "synthetic", "services" => %{}})
      {record, _} = Eab.Checkpoints.submit("source", id, %{"case" => id}, "original patch", "")
      grade = Eab.Evidence.save("source", id, %{"passed" => id == passed}, "")

      Eab.Checkpoints.complete(
        "source",
        id,
        Map.merge(record, %{"status" => "completed", "grade" => grade}),
        ""
      )
    end

    for id <- [error_a, error_b] do
      Store.write("runs/source/#{id}/attempt.json", %{
        "status" => "error",
        "error" => "server_is_overloaded"
      })

      Store.write_text("runs/source/#{id}/model.patch", "original partial patch")
    end

    {source, cases}
  end

  defp source_files do
    Store.path("runs/source/**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Map.new(&{&1, File.read!(&1)})
  end

  test "concurrent starts admit one run; cancellation preserves history and stops the worker" do
    parent = self()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      id = hd(run["cases"])
      Store.write("runs/#{run["id"]}/#{id}/attempt.json", %{"status" => "running", "case" => id})
      Store.write_text("runs/#{run["id"]}/#{id}/model.patch", "saved work")
      send(parent, {:worker, self()})

      receive do
        :finish -> :ok
      end
    end)

    replies = for _ <- 1..2, do: Task.async(fn -> Runs.start(endpoint(), "", %{}) end)
    replies = Enum.map(replies, &Task.await/1)
    assert Enum.count(replies, &match?({:ok, _}, &1)) == 1
    assert Enum.count(replies, &match?({:error, _}, &1)) == 1
    assert_receive {:worker, worker}
    ref = Process.monitor(worker)
    assert :ok = Runs.stop()
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    [saved] = Store.runs()
    assert saved["status"] == "cancelled"
    assert saved["score"]["score_percent"] == nil
    report = File.read!(Store.path("runs/#{saved["id"]}/report.md"))
    assert report =~ "Status: cancelled"
    assert report =~ "Unavailable: run incomplete or contains errors"
    id = hd(saved["cases"])
    assert saved["attempts"][id]["status"] == "cancelled"
    assert Store.read("runs/#{saved["id"]}/#{id}/attempt.json")["status"] == "cancelled"
    assert File.read!(Store.path("runs/#{saved["id"]}/#{id}/model.patch")) == "saved work"
  end

  # A runner that reports its start and waits to be told how the run ends, after reporting
  # the given case results.
  defp stub_runner do
    parent = self()

    Application.put_env(:eab, :runner, fn run, _, progress ->
      send(parent, {:started, self(), run})

      receive do
        {:finish, result, events} ->
          Enum.each(events, progress)
          result
      end
    end)
  end

  defp finished(run),
    do: %{
      "case_result" =>
        {hd(run["cases"]), %{"status" => "completed", "grade" => %{"passed" => true}}}
    }

  defp await_queue(condition, attempts \\ 300) do
    snapshot = Runs.snapshot()

    cond do
      condition.(snapshot) ->
        snapshot

      attempts == 0 ->
        flunk("The row of runs did not reach the expected state: #{inspect(snapshot.queue)}")

      true ->
        Process.sleep(10) && await_queue(condition, attempts - 1)
    end
  end

  test "runs in a row start one after another, each with a random seed of its own" do
    stub_runner()
    Runs.subscribe()

    assert {:ok, first} = Runs.start(endpoint(), "", %{"seed" => ""}, runs: 3, pause_seconds: 0)

    assert_receive {:started, worker, run}, 3000
    assert run["id"] == first and is_integer(run["settings"]["seed"])
    [second_seed, third_seed] = Runs.snapshot().queue["seeds"]
    seeds = [run["settings"]["seed"], second_seed, third_seed]
    assert length(Enum.uniq(seeds)) == 3 and Enum.all?(seeds, &(&1 in 1..2_147_483_647))

    assert Runs.snapshot().queue == %{
             "total" => 3,
             "started" => 1,
             "remaining" => 2,
             "seeds" => [second_seed, third_seed],
             "pause_seconds" => 0,
             "next_at" => nil,
             "backend" => nil
           }

    # Never at once: the run in progress excludes another start.
    assert {:error, "A run is already active"} = Runs.start(endpoint(), "", %{})

    send(worker, {:finish, :ok, [finished(run)]})
    assert_receive {:started, worker, run}, 3000
    assert run["id"] != first and run["settings"]["seed"] == second_seed
    assert %{"started" => 2, "remaining" => 1, "seeds" => [^third_seed]} = Runs.snapshot().queue

    # A run that ended with an evaluation error still measured a case: the row goes on.
    send(worker, {:finish, {:error, "One case could not be evaluated"}, [finished(run)]})
    assert_receive {:started, worker, run}, 3000
    assert run["settings"]["seed"] == third_seed
    assert %{"started" => 3, "remaining" => 0, "seeds" => []} = Runs.snapshot().queue

    send(worker, {:finish, :ok, [finished(run)]})
    snapshot = await_queue(&(is_nil(&1.queue) and is_nil(&1.active)))
    assert snapshot.queue_note == nil
    refute_receive {:started, _, _}, 100
    await_cleanup()

    assert Store.runs() |> Enum.map(&{&1["settings"]["seed"], &1["status"]}) |> Enum.sort() ==
             Enum.sort([
               {hd(seeds), "completed"},
               {second_seed, "error"},
               {third_seed, "completed"}
             ])
  end

  test "a pause separates runs in a row, nothing else starts in it, and the rest can be cancelled" do
    stub_runner()
    stub_preparation()
    Runs.subscribe()

    assert {:ok, _} = Runs.start(endpoint(), "", %{}, runs: 2, pause_seconds: 3600)
    assert_receive {:started, worker, run}, 3000
    assert Runs.snapshot().queue["next_at"] == nil
    send(worker, {:finish, :ok, [finished(run)]})

    snapshot = await_queue(&((is_nil(&1.active) and &1.queue) && &1.queue["next_at"]))
    {:ok, next_at, 0} = DateTime.from_iso8601(snapshot.queue["next_at"])
    assert DateTime.diff(next_at, DateTime.utc_now()) in 3500..3600
    await_cleanup()
    refute_receive {:started, _, _}, 100

    waiting = "Runs in a row are waiting for their next start. Cancel the remaining runs first."
    assert {:error, ^waiting} = Runs.start(endpoint(), "", %{})
    assert {:error, ^waiting} = Runs.prepare_all()

    assert :ok = Runs.cancel_queue()
    snapshot = Runs.snapshot()
    assert snapshot.queue == nil
    assert snapshot.queue_note == "Cancelled. The 1 remaining run was not started."

    # A new start clears the note.
    assert {:ok, _} = Runs.start(endpoint(), "", %{})
    assert_receive {:started, worker, run}, 3000
    assert Runs.snapshot().queue_note == nil
    send(worker, {:finish, :ok, [finished(run)]})
  end

  test "stopping a run, or a run that finished no case, ends the row" do
    stub_runner()
    Runs.subscribe()

    assert {:ok, _} = Runs.start(endpoint(), "", %{}, runs: 3, pause_seconds: 0)
    assert_receive {:started, _, _}, 3000
    assert :ok = Runs.stop()
    snapshot = Runs.snapshot()
    assert snapshot.queue == nil
    assert snapshot.queue_note == "The run was stopped. The 2 remaining runs were not started."
    await_cleanup()
    refute_receive {:started, _, _}, 100

    # The model server was gone: nothing was measured, and its successors would fare no better.
    assert {:ok, _} = Runs.start(endpoint(), "", %{}, runs: 3, pause_seconds: 0)
    assert_receive {:started, worker, _}, 3000
    send(worker, {:finish, {:error, "The model endpoint did not answer"}, []})
    snapshot = await_queue(&(is_nil(&1.active) and is_nil(&1.queue)))

    assert snapshot.queue_note ==
             "Run 1 of 3 finished no case. The 2 remaining runs were not started."

    await_cleanup()
    refute_receive {:started, _, _}, 100
  end

  test "a row of runs is checked whole before its first run starts" do
    stub_runner()

    for {settings, opts, message} <- [
          {%{}, [runs: 4], "Runs in a row must be a whole number from 1 to 3"},
          {%{}, [runs: 0], "Runs in a row must be a whole number from 1 to 3"},
          {%{}, [runs: 2, pause_seconds: -1], "The pause between runs must be"},
          {%{}, [runs: 2, validation: true], "Runs in a row are for full runs"},
          {%{}, [runs: 2, speed: true], "Runs in a row are for full runs"}
        ] do
      assert {:error, error} = Runs.start(endpoint(), "", settings, opts)
      assert error =~ message
    end

    refute_receive {:started, _, _}, 100
    assert Store.runs() == []
    assert Runs.snapshot().queue == nil

    # An endpoint without seeds repeats its settings.
    claude = Eab.ClaudeCode.endpoint("claude-haiku-5-5")
    assert {:ok, _} = Runs.start(claude, "", %{}, runs: 2, pause_seconds: 0)
    assert_receive {:started, _, run}, 3000
    assert run["settings"]["seed"] == nil

    assert %{"remaining" => 1, "seeds" => [], "backend" => "claude_code"} =
             Runs.snapshot().queue
  end

  test "a local run needs its memory collected, and a contributed row must fit its series" do
    stub_runner()
    Runs.subscribe()
    page = Path.join(System.tmp_dir!(), "eab-fresh-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(page)

    for file <- ~w(index.html styles.css theme.js app.js),
        do: File.cp!(Path.join(Eab.Results.root(), file), Path.join(page, file))

    previous = Application.get_env(:eab, :results_page_root)
    Application.put_env(:eab, :results_page_root, page)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:eab, :results_page_root, previous),
        else: Application.delete_env(:eab, :results_page_root)

      File.rm_rf!(page)
    end)

    model = %{
      "model" => "alias",
      "backend" => "llama_cpp",
      "url" => "http://model-host:8080",
      "context" => 262_144,
      "profile" => %{
        "model_path" => "/srv/Swift-27B-Q4_K_M.gguf",
        "build_info" => "b1",
        "total_slots" => 1,
        "chat_template" => "{{ messages }}",
        "default_generation_settings" => %{
          "n_ctx" => 262_144,
          "params" => %{"temperature" => 0.6, "seed" => 4_294_967_295}
        }
      }
    }

    # Without memory collection on its host, a local model's run does not start.
    Application.delete_env(:eab, :memory_monitor)

    assert Runs.start(model, "", %{}) ==
             {:error,
              "Memory collection could not start: EAB_MEMORY is off. " <>
                "A local model's runs need memory collection."}

    collect_memory("model-host")
    config = Application.get_env(:eab, :memory_monitor)
    Application.put_env(:eab, :memory_monitor, Keyword.put(config, :hosts, ["other"]))
    assert {:error, error} = Runs.start(model, "", %{})
    assert error =~ "model-host is not in EAB_MEMORY_HOSTS"
    refute_receive {:started, _, _}, 100
    collect_memory("model-host")

    # A seed-102 run of this setup, whose collector read its files' hashes and maker.
    assert {:ok, id} = Runs.start(model, "", %{"seed" => "102"})
    assert_receive {:started, worker, run}, 3000
    send(worker, {:finish, :ok, [finished(run)]})
    await_terminal(id)
    await_cleanup()

    files = [%{"name" => "Swift-27B-Q4_K_M.gguf", "size_bytes" => 15}]

    session = %{
      "sample_count" => 1,
      "identity" => %{
        "model_artifact" => "Swift-27B-Q4_K_M.gguf",
        "backend" => "llama_cpp",
        "weight_files" => %{"size_bytes" => 15, "quantized_by" => "Unsloth", "files" => files}
      },
      "weight_hashes" => %{
        "status" => "hashed",
        "files" => [Map.put(hd(files), "sha256", String.duplicate("d", 64))]
      }
    }

    published =
      Store.run(id)
      |> Map.put("memory", %{"sessions" => [session]})
      |> Map.put(
        "attempts",
        Map.new(run["cases"], &{&1, %{"status" => "completed", "grade" => %{"passed" => true}}})
      )

    assert Eab.Results.publish!(published, page_root: page, resources: nil) == :added
    series = Eab.Series.id(published)

    assert {:error, error} = Runs.start(model, "", %{}, series: series, runs: 3)
    assert error =~ "needs 2 more runs, not 3"
    refute_receive {:started, _, _}, 100
    assert Runs.snapshot().active == nil and Runs.snapshot().queue == nil

    # A seed the series already has is no obstacle: a seed does not make a run repeat.
    assert {:ok, id} = Runs.start(model, "", %{"seed" => "102"}, series: series)
    assert_receive {:started, worker, run}, 3000
    assert run["series"] == series and run["settings"]["seed"] == 102
    send(worker, {:finish, :ok, [finished(run)]})
    await_terminal(id)
    await_cleanup()
  end

  # A stand-in collector for the model host; a local model's run needs one.
  defp collect_memory(host) do
    Application.put_env(:eab, :memory_monitor,
      hosts: [host],
      target: host,
      collector: "fixture",
      known_hosts: "fixture",
      executable:
        if(File.exists?("/opt/pi/node"), do: "/opt/pi/node", else: System.find_executable("node")),
      args: ["test/support/memory_collector.mjs", "normal"]
    )
  end

  test "restart marks persisted active work interrupted without resuming" do
    Store.write("runs/old/run.json", %{
      "id" => "old",
      "created_at" => "2026-01-01",
      "status" => "running",
      "phase" => "running",
      "cases" => ["a"],
      "attempts" => %{}
    })

    Store.write("runs/old/a/attempt.json", %{"status" => "running", "case" => "a"})

    Supervisor.terminate_child(Eab.Supervisor, Runs)
    Supervisor.restart_child(Eab.Supervisor, Runs)
    assert Store.read("runs/old/run.json")["status"] == "interrupted"
    assert Store.read("runs/old/a/attempt.json")["status"] == "interrupted"
    assert Store.read("runs/old/run.json")["attempts"]["a"]["status"] == "interrupted"
    assert Runs.snapshot().active == nil
  end

  test "restart recovers orphan leases without overwriting corrupt run evidence" do
    parent = self()
    Runs.subscribe()
    Application.put_env(:eab, :cleanup, fn id -> send(parent, {:cleaned, id}) end)
    Eab.Retention.lease("orphan")
    Eab.Retention.lease("damaged")
    Store.write_text("runs/damaged/run.json", "corrupt original")
    Supervisor.terminate_child(Eab.Supervisor, Runs)
    Supervisor.restart_child(Eab.Supervisor, Runs)
    assert_receive {:cleaned, "orphan"}, 3000
    assert_receive {:cleaned, "damaged"}, 3000
    await_cleanup()
    assert Eab.Retention.leased_runs() == []
    assert File.read!(Store.path("runs/damaged/run.json")) == "corrupt original"
    refute File.exists?(Store.path("runs/orphan/run.json"))
  end

  test "Claude Code validation runs record their harness and are never publishable" do
    parent = self()
    Runs.subscribe()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:started, run})

      # The first attempt's Claude Code version becomes the run's.
      if run["harness"]["name"] == "claude_code",
        do: File.write!(Store.path("runs/#{run["id"]}/claude-code-version.txt"), "2.1.308")

      :ok
    end)

    endpoint = Eab.ClaudeCode.endpoint("claude-opus-5-5")
    assert {:ok, id} = Runs.start(endpoint, "", %{}, validation: true)
    assert_receive {:started, run}, 3000
    assert run["validation"] == true
    assert run["harness"]["name"] == "claude_code"
    assert run["harness"]["agent"] == "eab-opus-5-5-xhigh"
    assert run["settings"]["budget_policy"] == "declared_not_enforced"
    assert run["code_versions"] == [run["protocol"]["implementation"]]
    await_terminal(id)
    await_cleanup()
    saved = Store.run(id)
    assert saved["harness"]["claude_code_version"] == "2.1.308"
    assert File.read!(Store.path("runs/#{id}/report.md")) =~ "never published or scored"

    assert_raise ArgumentError, ~r/never published/, fn ->
      Eab.Results.export!(Map.put(saved, "status", "completed"))
    end

    assert {:ok, pi} = Runs.start(endpoint(), "", %{})
    assert_receive {:started, run}, 3000
    assert run["harness"]["name"] == "pi" and is_nil(run["validation"])
    await_terminal(pi)
  end

  test "dry attempts and escape tests run one case, unscored and unpublishable" do
    parent = self()
    Runs.subscribe()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:started, run})
      :ok
    end)

    endpoint = Eab.ClaudeCode.endpoint("claude-opus-5-5")
    [first, second | _] = Eab.Inventory.all()

    for {kind, id} <- [{"escape_test", first}, {"dry_attempt", second}] do
      assert {:ok, run_id} = Runs.start(endpoint, "", %{}, check: {kind, id})
      assert_receive {:started, run}, 3000
      assert run["cases"] == [id] and run["validation"] == true
      assert run["selection"] == %{"kind" => kind, "cases" => [id]}
      assert :ok = Eab.Checkpoints.validate_run!(run, endpoint, run["settings"])
      await_terminal(run_id)
      await_cleanup()
      assert Store.run(run_id)["score"]["score_percent"] == nil
      assert File.read!(Store.path("runs/#{run_id}/report.md")) =~ "Unscored"
    end

    assert {:error, message} = Runs.start(endpoint(), "", %{}, check: {"escape_test", first})
    assert message =~ "Claude Code"
    assert {:error, _} = Runs.start(endpoint, "", %{}, check: {"dry_attempt", "unknown-case"})
  end

  test "worker errors are saved without the API credential" do
    Application.put_env(:eab, :runner, fn _, _, _ -> raise "echoed secret-key" end)
    Runs.subscribe()
    assert {:ok, id} = Runs.start(endpoint(), "secret-key", %{})
    await_terminal(id)
    run = Store.read("runs/#{id}/run.json")
    assert run["status"] == "error"
    refute Jason.encode!(run) =~ "secret-key"
    assert run["message"] =~ "[REDACTED]"
    refute File.read!(Store.path("runs/#{id}/report.md")) =~ "secret-key"
  end

  test "background progress cannot replace active Pi or regress a case phase" do
    parent = self()

    Application.put_env(:eab, :runner, fn _, _, _ ->
      send(parent, {:worker, self()})

      receive do
        :finish -> :ok
      end
    end)

    assert {:ok, id} = Runs.start(endpoint(), "", %{})
    assert_receive {:worker, _}
    [a, b, c | _] = Runs.snapshot().active["cases"]

    progress = fn case_id, phase, message ->
      send(
        Runs,
        {:progress, id,
         %{"case_phase" => %{"case" => case_id, "phase" => phase, "message" => message}}}
      )
    end

    progress.(a, "running", "Pi editing")
    progress.(b, "qualifying", "Checking next case")
    progress.(c, "preparing", "Building later case")
    run = Runs.snapshot().active
    assert run["current_case"] == a
    assert run["message"] == "Pi editing"
    assert run["case_phases"][b] == "qualifying"
    assert run["case_phases"][c] == "preparing"

    progress.(a, "grading", "Grading submitted patch")
    progress.(b, "running", "Pi editing next case")
    progress.(b, "ready", "Delayed earlier event")
    run = Runs.snapshot().active
    assert run["current_case"] == b
    assert run["case_phases"][a] == "grading"
    assert run["case_phases"][b] == "running"
    assert run["case_messages"][b] == "Pi editing next case"

    send(
      Runs,
      {:progress, id,
       %{"case_result" => {a, %{"status" => "completed", "grade" => %{"passed" => true}}}}}
    )

    progress.(a, "grading", "Delayed grader event")
    assert Runs.snapshot().active["case_phases"][a] == "completed"
  end

  test "restart finalizes submitted and grading attempts as interrupted" do
    Store.write("runs/handoff/run.json", %{
      "id" => "handoff",
      "created_at" => "2026-01-01",
      "status" => "running",
      "cases" => ["a", "b"],
      "attempts" => %{}
    })

    for {id, status} <- [{"a", "submitted"}, {"b", "grading"}] do
      Store.write("runs/handoff/#{id}/attempt.json", %{"case" => id, "status" => status})
      Store.write_text("runs/handoff/#{id}/model.patch", "saved #{id}")
    end

    Supervisor.terminate_child(Eab.Supervisor, Runs)
    Supervisor.restart_child(Eab.Supervisor, Runs)

    for id <- ["a", "b"] do
      assert Store.read("runs/handoff/#{id}/attempt.json")["status"] == "interrupted"
      assert File.read!(Store.path("runs/handoff/#{id}/model.patch")) == "saved #{id}"
    end

    assert Store.read("runs/handoff/run.json")["score"]["score_percent"] == nil
  end

  test "stop drains all pipeline workers before installation container cleanup" do
    parent = self()

    Application.put_env(:eab, :runner, fn _, _, _ ->
      Eab.Pipeline.run(["a", "b"], %{
        prepare: fn
          "a" ->
            :ready

          "b" ->
            send(parent, {:preparing, self()})

            receive do
              :never -> :ready
            end
        end,
        workspace: fn _, use -> use.(:box) end,
        attempt: fn _, _, _ ->
          send(parent, {:pi, self()})

          receive do
            :never -> :submission
          end
        end
      })
    end)

    Application.put_env(:eab, :cleanup, fn id -> send(parent, {:cleanup, id}) end)
    assert {:ok, id} = Runs.start(endpoint(), "", %{})
    assert_receive {:pi, pi}, 3000
    assert_receive {:preparing, preparing}, 3000
    Runs.stop()
    assert_receive {:cleanup, ^id}, 3000
    refute Process.alive?(pi)
    refute Process.alive?(preparing)
    assert Store.read("runs/#{id}/run.json")["status"] == "cancelled"
  end

  defp await_terminal(id) do
    if Store.read("runs/#{id}/run.json")["status"] == "running" do
      receive do
        :runs_changed -> await_terminal(id)
      after
        2000 -> flunk("Worker did not finish")
      end
    end
  end

  defp await_cleanup do
    if Runs.snapshot().cleaning do
      receive do
        :runs_changed -> await_cleanup()
      after
        3000 -> flunk("Cleanup did not finish")
      end
    end
  end

  test "resume keeps completed failures and saved submissions, archives partial attempts, and rejects changed settings" do
    parent = self()
    Runs.subscribe()

    Application.put_env(:eab, :runner, fn run, _, _ ->
      [done, saved, partial | _] = run["cases"]

      for id <- [done, saved],
          do:
            Store.write("runs/#{run["id"]}/#{id}/runtime.json", %{
              "image" => "synthetic",
              "services" => %{}
            })

      {record, _} =
        Eab.Checkpoints.submit(run["id"], done, %{"case" => done}, "completed patch", "")

      grade = Eab.Evidence.save(run["id"], done, %{"passed" => false}, "")

      Eab.Checkpoints.complete(
        run["id"],
        done,
        Map.merge(record, %{"status" => "completed", "grade" => grade}),
        ""
      )

      Eab.Checkpoints.submit(
        run["id"],
        saved,
        %{"case" => saved, "calls" => 9},
        "saved patch",
        ""
      )

      Store.write("runs/#{run["id"]}/#{partial}/attempt.json", %{
        "status" => "running",
        "calls" => 2
      })

      Store.write("runs/#{run["id"]}/#{partial}/agent-progress.json", %{
        "calls" => 3,
        "generated_tokens" => 51
      })

      send(parent, {:ready, done, saved, partial})

      receive do
        :wait -> :ok
      end
    end)

    assert {:ok, id} = Runs.start(endpoint(), "", %{})
    assert_receive {:ready, done, saved, partial}, 3000
    Runs.stop()
    await_cleanup()
    assert {:error, mismatch} = Runs.resume(id, endpoint(), "", %{"seed" => "102"})
    assert mismatch =~ "settings differ"

    Application.put_env(:eab, :runner, fn run, _, _ ->
      send(parent, {:resumed, run, Eab.Checkpoints.plan(run)})

      receive do
        :wait -> :ok
      end
    end)

    assert {:ok, ^id} = Runs.resume(id, endpoint(), "", %{})
    assert_receive {:resumed, resumed, plan}, 3000
    assert resumed["attempts"][done]["grade"]["passed"] == false
    assert plan.submissions[saved] |> elem(1) == "saved patch"
    assert resumed["generations"][partial] == 2
    assert hd(resumed["attempt_history"])["generated_tokens"] == 51
    assert resumed["resume_count"] == 1
  end
end
