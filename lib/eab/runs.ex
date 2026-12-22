defmodule Eab.Runs do
  use GenServer

  alias Eab.{
    Checkpoints,
    Inventory,
    MemoryMonitor,
    Model,
    Pipeline,
    Qualification,
    Readiness,
    Release,
    Runner,
    Sandbox,
    Store
  }

  @terminal ~w(completed error cancelled interrupted corrupt)
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(Eab.PubSub, "runs")
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)

  @doc """
  Starts a full run. `validation: true` marks an unpublishable case-validation run
  (ADR 0012); `series: id` contributes to a published run series and must match its setup.
  `parallel_attempts: n` (1 to 8, default 1) runs up to n cases at once (ADR 0014).
  `speed: true` runs only the benchmark's speed cases, one at a time, on a local model server:
  a speed run is published for its times and machine and never scored (ADR 0020).

  A model server's run without a seed draws a random one (ADR 0025). `runs: n` (1 to 3,
  default 1) makes n full runs in a row: each starts `pause_seconds` (default 60) after the
  one before ends, with a seed of its own. The runs still to start are held in memory only.
  """
  def start(endpoint, key, settings, opts \\ []),
    do: GenServer.call(__MODULE__, {:start, endpoint, key, settings, opts}, 30_000)

  def resume(id, endpoint, key, settings),
    do: GenServer.call(__MODULE__, {:resume, id, endpoint, key, settings, []}, 30_000)

  @doc """
  Runs the chosen cases of a stopped run again inside that run, whatever their outcome: each
  starts from scratch with the run's own settings and seed on the connected model, which must
  be the one the run used. The earlier attempt is archived beside the run, as an interrupted one
  is on resume, and the new one takes its place in the run's score. Unfinished cases resume with
  them. A run already on the results page is refused.
  """
  def rerun_cases(_id, [], _endpoint, _key), do: {:error, "Choose at least one case to rerun"}

  def rerun_cases(id, cases, endpoint, key),
    do: GenServer.call(__MODULE__, {:resume, id, endpoint, key, nil, cases}, 30_000)

  def retry_errors(id, key),
    do: GenServer.call(__MODULE__, {:partial, id, :errors, key}, 30_000)

  def repeat_cases(id, cases, key),
    do: GenServer.call(__MODULE__, {:partial, id, {:selected, cases}, key}, 30_000)

  @doc """
  Runs one case again, from scratch, on the connected endpoint. The source is a stopped run
  in this installation's history, or `{:series, series_id, run_id}`: a run of a published
  series, which any checkout has. The model, harness, case files and settings must match the
  source's, and its seed is reused, but the new attempt has no per-reply cap and, on a local
  server, no generation budget (ADRs 0015 and 0016). The
  result is a separate, unpublishable partial run, so its outcome is merged by hand.
  """
  def rerun_case(source, case_id, endpoint, key),
    do: GenServer.call(__MODULE__, {:rerun_case, source, case_id, endpoint, key}, 30_000)

  def stop, do: GenServer.call(__MODULE__, :stop, 10_000)

  @doc "Drops the runs in a row that have not started; the run in progress carries on."
  def cancel_queue, do: GenServer.call(__MODULE__, :cancel_queue)
  def retry_cleanup, do: GenServer.call(__MODULE__, :retry_cleanup)

  @doc "Prepares and checks every case with no model, so a later run needs no internet."
  def prepare_all, do: GenServer.call(__MODULE__, :prepare_all, 30_000)
  def stop_preparation, do: GenServer.call(__MODULE__, :stop_preparation, 10_000)

  @impl true
  def init(_) do
    Sandbox.installation()
    history = Store.runs()
    interrupted = Enum.reject(history, &(&1["status"] in @terminal))
    pending = Enum.filter(history, &(&1["cleanup_pending"] == true or &1 in interrupted))
    pending_ids = Enum.uniq(Enum.map(pending, & &1["id"]) ++ Eab.Retention.leased_runs())

    for run <- interrupted,
        do:
          persist(
            Map.merge(run, %{
              "status" => "interrupted",
              "phase" => "interrupted",
              "memory" => MemoryMonitor.recover(run["id"]),
              "message" =>
                "Application restarted. Reconnect the same model to resume unfinished cases."
            })
          )

    # Reap owned containers in the background, never block website startup.
    task =
      if pending_ids != [],
        do:
          Task.Supervisor.async_nolink(Eab.Tasks, fn ->
            Enum.each(pending_ids, &cleanup/1)
          end)

    {:ok,
     %{
       active: nil,
       worker: nil,
       memory_monitor: nil,
       cleanup: task,
       cleanup_error: nil,
       preparing: nil,
       preparation: nil,
       # Runs in a row still to start, and why the last such row ended early.
       queue: nil,
       queue_note: nil
     }}
  end

  @impl true
  def handle_call(:snapshot, _from, state),
    do:
      {:reply,
       %{
         active: state.active,
         history: Store.run_page().items,
         cleanup_error: state.cleanup_error,
         cleaning: state.cleanup != nil,
         preparation: state.preparation,
         queue: public_queue(state.queue),
         queue_note: state.queue_note
       }, state}

  def handle_call(:cancel_queue, _from, %{queue: nil} = state), do: {:reply, :ok, state}

  def handle_call(:cancel_queue, _from, state) do
    state = drop_queue(state, "Cancelled. #{unstarted(state.queue)} not started.")
    broadcast()
    {:reply, :ok, state}
  end

  # Between two runs in a row nothing is active, but the next start is already due.
  def handle_call(request, _from, %{queue: queue, active: nil} = state)
      when not is_nil(queue) and
             (request == :prepare_all or
                (is_tuple(request) and
                   elem(request, 0) in [:start, :partial, :rerun_case, :resume])),
      do:
        {:reply,
         {:error,
          "Runs in a row are waiting for their next start. Cancel the remaining runs first."},
         state}

  def handle_call(request, _from, %{preparing: preparing} = state)
      when not is_nil(preparing) and is_tuple(request) and
             elem(request, 0) in [:start, :partial, :rerun_case, :resume],
      do: {:reply, {:error, "Preparation is running; wait for it to finish or stop it"}, state}

  def handle_call(:prepare_all, _from, state)
      when not is_nil(state.active) or not is_nil(state.preparing) or not is_nil(state.cleanup) or
             not is_nil(state.cleanup_error),
      do: {:reply, {:error, "Wait for the active work and container cleanup to finish"}, state}

  def handle_call(:prepare_all, _from, state) do
    id = "preparation-#{System.system_time(:second)}"
    parent = self()
    qualification = Application.get_env(:eab, :qualification, &Qualification.run/2)

    task =
      Task.Supervisor.async_nolink(Eab.Tasks, fn ->
        try do
          qualification.(&send(parent, {:preparation, id, &1}),
            id: id,
            on_result: &send(parent, {:preparation_result, id, &1, &2})
          )
        rescue
          error -> %{"status" => "error", "error" => Exception.message(error)}
        end
      end)

    preparation = %{
      "id" => id,
      "status" => "running",
      "message" => "Starting preparation",
      "total" => length(Inventory.all()),
      "finished" => 0,
      "errors" => %{}
    }

    broadcast()
    {:reply, :ok, %{state | preparing: task, preparation: preparation}}
  end

  def handle_call(:stop_preparation, _from, %{preparing: nil} = state), do: {:reply, :ok, state}

  def handle_call(:stop_preparation, _from, state) do
    owner = state.preparing.pid
    Task.shutdown(state.preparing, :brutal_kill)
    state = end_preparation(state, "cancelled", "Stopped. Finished cases stay prepared.")
    {:reply, :ok, %{state | cleanup: preparation_cleanup(owner, state.preparation["id"])}}
  end

  def handle_call({:start, _, _, _, _}, _from, %{active: active} = state)
      when not is_nil(active),
      do: {:reply, {:error, "A run is already active"}, state}

  def handle_call({:start, _, _, _, _}, _from, %{cleanup: task} = state) when not is_nil(task),
    do: {:reply, {:error, "Previous containers are still being cleaned up"}, state}

  def handle_call({:start, _, _, _, _}, _from, %{cleanup_error: error} = state)
      when not is_nil(error),
      do: {:reply, {:error, "Container cleanup needs attention: #{error}"}, state}

  def handle_call({:start, endpoint, key, settings, opts}, _from, state) do
    settings = seeded(endpoint, settings)
    {opts, later, pause} = plan!(endpoint, settings, opts)

    case begin_run(endpoint, key, settings, opts, %{state | queue_note: nil}) do
      {:reply, {:ok, _}, started} = reply when later != [] ->
        queue = %{
          endpoint: endpoint,
          key: key,
          opts: opts,
          settings: later,
          total: length(later) + 1,
          started: 1,
          pause_ms: pause * 1000,
          token: nil,
          next_at: nil,
          due: false
        }

        put_elem(reply, 2, %{started | queue: queue})

      reply ->
        reply
    end
  rescue
    error -> {:reply, {:error, Exception.message(error)}, state}
  end

  def handle_call({:partial, _, _, _}, _from, state)
      when not is_nil(state.active) or not is_nil(state.cleanup) or
             not is_nil(state.cleanup_error),
      do: {:reply, {:error, "Wait for the active run and container cleanup to finish"}, state}

  def handle_call({:partial, id, mode, key}, _from, state) do
    source = Store.run(id) || raise "Run not found"

    allowed =
      if mode == :errors,
        do: ~w(error interrupted cancelled),
        else: ~w(completed error interrupted cancelled)

    unless source["status"] in allowed and
             source["cleanup_pending"] == false,
           do: raise("The source run must be stopped and cleaned up")

    previous = Release.read!(source["release_id"])
    Checkpoints.validate_cases!(source, previous)

    unless source["protocol"] == previous["protocol"] and
             source["experiment_id"] ==
               Release.experiment(
                 source["release_id"],
                 source["model"],
                 source["settings"],
                 source["selection"]
               ),
           do: raise("Source run identity changed")

    release = Release.freeze()

    unless Map.drop(previous["protocol"], ["implementation"]) ==
             Map.drop(release["protocol"], ["implementation"]),
           do: raise("Case inputs or agent changed; start a new full run")

    {kind, cases} = partial_cases(source, mode)
    Readiness.enforce!(cases)
    endpoint = source["model"]
    settings = source["settings"]
    unless Model.settings(endpoint, settings) == settings, do: raise("Model settings changed")

    selection = %{
      "kind" => kind,
      "source_run" => id,
      "source_release" => source["release_id"],
      "source_run_hash" => Eab.Inventory.hash_file(Store.path("runs/#{id}/run.json")),
      "cases" => cases
    }

    run =
      new_run(release, endpoint, settings)
      |> Map.put("cases", cases)
      |> Map.put("selection", selection)
      |> Map.put("validation", source["validation"] == true)
      |> Map.put("parallel_attempts", source["parallel_attempts"] || 1)
      |> Map.put("message", "Starting selected cases in a fresh partial run")
      |> Map.put(
        "experiment_id",
        Release.experiment(release["id"], endpoint, settings, selection)
      )

    launch(run, key, state)
  rescue
    error -> {:reply, {:error, Exception.message(error)}, state}
  end

  def handle_call({:rerun_case, _, _, _, _}, _from, state)
      when not is_nil(state.active) or not is_nil(state.cleanup) or
             not is_nil(state.cleanup_error),
      do: {:reply, {:error, "Wait for the active run and container cleanup to finish"}, state}

  def handle_call({:rerun_case, source, case_id, endpoint, key}, _from, state) do
    origin = rerun_origin(source, case_id)
    release = Release.freeze()

    unless origin.benchmark == release["protocol"]["inventory"]["id"],
      do: raise("That run belongs to another benchmark")

    unless origin.fixtures == release["protocol"]["fixtures"][case_id],
      do: raise("#{case_id} changed since that run; it cannot be run again for it")

    # New attempts have no cap of their own (ADRs 0015 and 0016); everything else matches
    # the source run.
    caps = caps(endpoint)
    settings = Model.settings(endpoint, Map.drop(origin.settings, caps))

    unless Map.drop(settings, caps) == Map.drop(origin.settings, caps),
      do: raise("This endpoint's settings differ from that run's; connect the same model")

    run = new_run(release, endpoint, settings)
    same_model!(run, origin.setup)
    selection = Map.merge(origin.selection, %{"kind" => "case_rerun", "cases" => [case_id]})

    run =
      Map.merge(run, %{
        "cases" => [case_id],
        "selection" => selection,
        "validation" => origin.validation,
        "parallel_attempts" => 1,
        "message" => "Running #{case_id} again from run #{selection["source_run"]}",
        "experiment_id" => Release.experiment(release["id"], endpoint, settings, selection)
      })

    Readiness.enforce!([case_id])
    launch(run, key, state)
  rescue
    error -> {:reply, {:error, Exception.message(error)}, state}
  end

  def handle_call({:resume, _, _, _, _, _}, _from, state)
      when not is_nil(state.active) or not is_nil(state.cleanup) or
             not is_nil(state.cleanup_error),
      do: {:reply, {:error, "Wait for the active run and container cleanup to finish"}, state}

  def handle_call({:resume, id, endpoint, key, settings, rerun}, _from, state) do
    run = Store.run(id) || raise "Run not found"

    unless run["status"] in ~w(interrupted cancelled error) or
             (rerun != [] and run["status"] == "completed"),
           do: raise("This run cannot be resumed")

    if run["cleanup_pending"] == true, do: raise("Container cleanup must finish before resume")

    if rerun != [] and Eab.Results.added?(id),
      do: raise("This run is on the results page; its cases cannot be rerun")

    # Cases rerun with the run's own settings, so its seed and thinking level carry over.
    settings = settings || run["settings"]
    # A local run's caps are no longer a choice (ADRs 0015 and 0016); a resumed run keeps its own.
    settings = Map.merge(settings, Map.take(run["settings"], caps(endpoint)))
    # Its seed was drawn at random (ADR 0025): a blank seed field means the run's own.
    settings =
      if settings["seed"] in [nil, ""],
        do: Map.put(settings, "seed", run["settings"]["seed"]),
        else: settings

    Checkpoints.validate_run!(run, endpoint, Model.settings(endpoint, settings))
    # Refuse an unfunded restart before archiving the previous attempts.
    check_provider!(run, key)
    plan = run |> Checkpoints.plan() |> rerun!(run, rerun)

    unless plan.restart != [] or map_size(plan.submissions) > 0,
      do:
        raise(
          "No unfinished cases to resume; completed failures and evaluation errors are preserved"
        )

    Readiness.enforce!(plan.restart ++ Map.keys(plan.submissions))
    run = Checkpoints.archive_unfinished(run, plan.restart)

    run =
      Map.merge(run, %{
        "status" => "running",
        "phase" => "resuming",
        "current_case" => nil,
        "message" =>
          if(rerun == [],
            do: "Resuming unfinished cases; completed outcomes are preserved",
            else: "Rerunning #{length(rerun)} case#{if length(rerun) == 1, do: "", else: "s"}"
          ),
        "attempts" =>
          Map.new(plan.retained, fn {id, record} -> {id, Eab.Evidence.compact(record)} end),
        "case_phases" => Map.new(plan.retained, fn {id, result} -> {id, result["status"]} end),
        "case_messages" => %{},
        "cleanup_pending" => true,
        "resume_count" => (run["resume_count"] || 0) + 1,
        "code_versions" =>
          Enum.uniq((run["code_versions"] || []) ++ [Inventory.implementation_hash()])
      })

    Store.event(id, %{
      "phase" => "resuming",
      "cases_rerun" => rerun,
      "completed_reused" => map_size(plan.retained),
      "saved_submissions" => map_size(plan.submissions),
      "fresh_attempts" => length(plan.restart)
    })

    launch(run, key, state)
  rescue
    error -> {:reply, {:error, Exception.message(error)}, state}
  end

  def handle_call(:stop, _from, %{active: nil} = state), do: {:reply, :ok, state}

  def handle_call(:retry_cleanup, _from, %{active: nil, preparing: nil, cleanup: nil} = state) do
    task =
      Task.Supervisor.async_nolink(Eab.Tasks, fn ->
        pending = Store.runs() |> Enum.filter(& &1["cleanup_pending"]) |> Enum.map(& &1["id"])
        Enum.uniq(pending ++ Eab.Retention.leased_runs()) |> Enum.each(&cleanup/1)
      end)

    {:reply, :ok, %{state | cleanup: task, cleanup_error: nil}}
  end

  def handle_call(:retry_cleanup, _from, state), do: {:reply, :ok, state}

  def handle_call(:stop, _from, state) do
    owner = state.worker.pid
    Task.shutdown(state.worker, :brutal_kill)

    memory = MemoryMonitor.finish(state.memory_monitor, state.active["id"], "cancelled")

    run =
      Map.merge(state.active, %{
        "status" => "cancelled",
        "phase" => "cancelled",
        "memory" => memory,
        "message" => "Stopped. This run remains incomplete."
      })

    persist(run)

    task =
      Task.Supervisor.async_nolink(Eab.Tasks, fn ->
        Pipeline.await_owner(owner)
        cleanup(run["id"])
      end)

    state = %{state | active: nil, worker: nil, memory_monitor: nil, cleanup: task}

    state =
      if state.queue && state.queue.settings != [],
        do: drop_queue(state, "The run was stopped. #{unstarted(state.queue)} not started."),
        else: %{state | queue: nil}

    broadcast()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:memory_updated, id, memory}, %{active: %{"id" => id}} = state) do
    run = Map.put(state.active, "memory", memory)
    persist(run)
    broadcast()
    {:noreply, %{state | active: run}}
  end

  def handle_info({:progress, id, event}, %{active: %{"id" => id}} = state) do
    log =
      case event do
        %{"case_result" => {case_id, result}} ->
          %{
            "case" => case_id,
            "status" => result["status"],
            "passed" => get_in(result, ["grade", "passed"])
          }

        _ ->
          Map.take(event, ["phase", "message", "current_case", "case_phase"])
      end

    Store.event(id, log)

    run =
      case event do
        %{"case_result" => {case_id, result}} ->
          state.active
          |> put_in(["attempts", case_id], Eab.Evidence.compact(result))
          |> case_progress(case_id, result["status"], result["error"] || "Case finished")
          |> foreground()

        %{"case_phase" => %{"case" => case_id, "phase" => phase, "message" => message}} ->
          state.active |> case_progress(case_id, phase, message) |> foreground()

        _ ->
          Map.merge(state.active, event)
      end

    run =
      if event["current_case"] && event["phase"] do
        phases = Map.put(run["case_phases"] || %{}, event["current_case"], event["phase"])
        Map.put(run, "case_phases", phases)
      else
        run
      end

    persist(run)
    broadcast()
    {:noreply, %{state | active: run}}
  end

  def handle_info({ref, result}, %{worker: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    {status, message} =
      case result do
        :ok -> {"completed", "Run finished"}
        {:error, error} -> {"error", error}
      end

    finish(state, status, message)
  end

  def handle_info({:DOWN, ref, :process, _, _reason}, %{worker: %{ref: ref}} = state),
    do: finish(state, "error", "Run worker stopped unexpectedly")

  def handle_info({:preparation, id, message}, %{preparation: %{"id" => id}} = state)
      when not is_nil(state.preparing) do
    broadcast()
    {:noreply, put_in(state.preparation["message"], message)}
  end

  def handle_info(
        {:preparation_result, id, case_id, result},
        %{preparation: %{"id" => id}} = state
      )
      when not is_nil(state.preparing) do
    preparation = Map.update!(state.preparation, "finished", &(&1 + 1))

    preparation =
      if result["status"] == "error",
        do: put_in(preparation, ["errors", case_id], log_tail(result["error"])),
        else: preparation

    broadcast()
    {:noreply, %{state | preparation: preparation}}
  end

  def handle_info({ref, result}, %{preparing: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    message =
      cond do
        result["error"] -> log_tail(result["error"])
        result["status"] == "qualified" -> "Every case is prepared and checked."
        true -> "Some cases could not be prepared. Fix them and try again."
      end

    {:noreply, end_preparation(state, result["status"], message)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{preparing: %{ref: ref}} = state) do
    state = end_preparation(state, "error", "Preparation stopped unexpectedly")
    {:noreply, %{state | cleanup: preparation_cleanup(pid, state.preparation["id"])}}
  end

  def handle_info({ref, _}, %{cleanup: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | cleanup: nil}
    # The next run in a row was due while the last one's containers were still being removed.
    state = if state.queue && state.queue.due, do: start_queued(state), else: state
    broadcast()
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{cleanup: %{ref: ref}} = state) do
    state = %{state | cleanup: nil, cleanup_error: inspect(reason)}

    state =
      if state.queue,
        do: drop_queue(state, "Container cleanup failed. #{unstarted(state.queue)} not started."),
        else: state

    broadcast()
    {:noreply, state}
  end

  def handle_info({:queued_run, token}, %{queue: %{token: token}} = state) do
    state =
      if is_nil(state.cleanup),
        do: start_queued(state),
        else: put_in(state.queue.due, true)

    broadcast()
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  # Moves the chosen cases, whatever their outcome, to the cases started afresh.
  defp rerun!(plan, _run, []), do: plan

  defp rerun!(plan, run, cases) do
    unless is_list(cases) and cases == Enum.uniq(cases) and
             Enum.all?(cases, &(&1 in run["cases"])),
           do: raise("Choose distinct cases from this run")

    %{
      plan
      | retained: Map.drop(plan.retained, cases),
        submissions: Map.drop(plan.submissions, cases),
        restart: Enum.filter(run["cases"], &(&1 in plan.restart or &1 in cases))
    }
  end

  defp partial_cases(source, :errors) do
    cases =
      Enum.filter(source["cases"], fn case_id ->
        record = Store.read("runs/#{source["id"]}/#{case_id}/attempt.json")
        record && record["status"] == "error" && is_nil(Checkpoints.completed(source, case_id))
      end)

    if cases == [], do: raise("No evaluation errors to retry; completed outcomes are preserved")
    {"error_retry", cases}
  end

  defp partial_cases(source, {:selected, cases}) do
    unless is_list(cases) and cases != [] and cases == Enum.uniq(cases) and
             Enum.all?(cases, &(&1 in source["cases"])),
           do: raise("Choose distinct cases from the source run")

    {"case_repeat", Enum.filter(source["cases"], &(&1 in cases))}
  end

  # The settings a new local attempt never takes: a per-reply cap (ADR 0015) and a generation
  # budget (ADR 0016). Hosted models keep their generated-token threshold, so only the
  # per-reply value is dropped for them.
  defp caps(endpoint),
    do: if(Model.local?(endpoint), do: ~w(response_tokens max_tokens), else: ~w(response_tokens))

  defp without_caps(endpoint, settings), do: Map.drop(settings, caps(endpoint))

  # What a case run again must match, from a run in this history or a published series run.
  defp rerun_origin({:series, series_id, run_id}, case_id) do
    record = Eab.Results.series!(series_id)

    run =
      Enum.find(record["runs"], &(&1["run_id"] == run_id)) ||
        raise "Run #{run_id} is not in series #{String.slice(series_id, 0, 12)}"

    unless Enum.any?(run["cases"], &(&1["id"] == case_id)),
      do: raise("Choose a case from that run")

    %{
      benchmark: record["benchmark"],
      fixtures: record["case_fixtures"][case_id],
      settings: Map.put(record["settings"], "seed", run["seed"]),
      setup: record["setup"],
      validation: false,
      selection: %{
        "source_series" => series_id,
        "source_run" => run_id,
        "source_release" => run["source_release_id"]
      }
    }
  end

  defp rerun_origin(id, case_id) do
    source = Store.run(id) || raise "Run not found"

    unless source["status"] in ~w(completed error interrupted cancelled) and
             source["cleanup_pending"] == false,
           do: raise("The source run must be stopped and cleaned up")

    unless case_id in (source["cases"] || []), do: raise("Choose a case from that run")

    %{
      benchmark: get_in(source, ["protocol", "inventory", "id"]),
      fixtures: get_in(source, ["protocol", "fixtures", case_id]),
      settings: source["settings"],
      setup: Eab.Series.setup(source),
      validation: source["validation"] == true,
      selection: %{
        "source_run" => id,
        "source_release" => source["release_id"],
        "source_run_hash" => Inventory.hash_file(Store.path("runs/#{id}/run.json"))
      }
    }
  end

  # A case run again must use the source's model and harness. Server build, slots and hardware
  # may differ, as within a run series (ADR 0011); the maker and hashes are read from the files
  # only later.
  defp same_model!(run, expected) do
    fields = ~w(harness server_type model chat_template_sha256 sampling_defaults)

    comparable = fn setup ->
      setup
      |> Map.take(fields)
      |> update_in(["model"], &Map.drop(&1 || %{}, ~w(quantized_by sha256)))
    end

    expected = comparable.(expected)
    actual = comparable.(Eab.Series.setup(run))
    differences = for field <- fields, expected[field] != actual[field], do: field

    if differences != [],
      do:
        raise(
          "The connected model differs from that run's (" <>
            Enum.map_join(differences, ", ", &String.replace(&1, "_", " ")) <>
            "); connect the model that run used"
        )
  end

  # Dry attempts and escape tests run one case, are unscored and never published.
  defp check(run, endpoint, settings, release, {kind, id}) do
    unless kind in ["dry_attempt", "escape_test"] and id in run["cases"],
      do: raise("Choose a case for the harness check")

    if kind == "escape_test" and not Eab.ClaudeCode.harness?(endpoint),
      do: raise("Escape tests are for the Claude Code harness")

    selection = %{"kind" => kind, "cases" => [id]}

    Map.merge(run, %{
      "cases" => [id],
      "selection" => selection,
      "validation" => true,
      "experiment_id" => Release.experiment(release["id"], endpoint, settings, selection)
    })
  end

  # Speed runs time a local model server one case at a time (ADRs 0014 and 0020).
  defp speed(run, endpoint, settings, release) do
    unless endpoint["backend"] in ~w(llama_cpp strata maya),
      do: raise("Speed runs are for a model served by llama.cpp, Strata or Project Maya")

    cases = Eab.Inventory.speed_cases(release["protocol"]["inventory"])
    selection = %{"kind" => "speed", "cases" => cases}

    Map.merge(run, %{
      "cases" => cases,
      "selection" => selection,
      "parallel_attempts" => 1,
      "message" => "Starting the #{length(cases)} speed cases",
      "experiment_id" => Release.experiment(release["id"], endpoint, settings, selection)
    })
  end

  defp parallel_attempts!(n) when is_integer(n) and n in 1..8, do: n
  defp parallel_attempts!(_), do: raise("Parallel attempts must be a whole number from 1 to 8")

  defp new_run(release, endpoint, settings) do
    id = DateTime.utc_now() |> Calendar.strftime("%Y%m%d-%H%M%S-")
    id = id <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    %{
      "id" => id,
      "created_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "status" => "running",
      "phase" => "starting",
      "message" => "Checking the model endpoint",
      "model" => endpoint,
      "settings" => settings,
      "cases" => release["protocol"]["inventory"]["cases"],
      "protocol" => release["protocol"],
      "release_id" => release["id"],
      "experiment_id" => Release.experiment(release["id"], endpoint, settings),
      "harness" => Eab.Harness.identity(endpoint),
      "code_versions" => [release["protocol"]["implementation"]],
      "case_metadata" => Release.case_metadata(release),
      "attempts" => %{},
      "cleanup_pending" => true
    }
  end

  # Each run of a model server gets a seed. Two machines starting runs of one model would
  # otherwise pick the same seeds, and a run series takes one run per seed (ADR 0025).
  defp seeded(endpoint, settings) do
    if Model.local?(endpoint) and (settings || %{})["seed"] in [nil, ""],
      do: Map.put(settings || %{}, "seed", Eab.Series.random_seed()),
      else: settings
  end

  # The settings of the runs that follow the first of `runs: n` in a row, and the pause
  # between them. A run series takes one run per seed, so each run draws a seed of its own.
  defp plan!(endpoint, settings, opts) do
    {count, opts} = Keyword.pop(opts, :runs, 1)
    {pause, opts} = Keyword.pop(opts, :pause_seconds, 60)

    unless is_integer(count) and count in 1..Eab.Series.required(),
      do: raise("Runs in a row must be a whole number from 1 to #{Eab.Series.required()}")

    unless is_integer(pause) and pause in 0..3600,
      do: raise("The pause between runs must be a whole number of seconds from 0 to 3600")

    if count > 1 and (opts[:check] || opts[:speed] || opts[:validation]),
      do: raise("Runs in a row are for full runs; start this kind of run one at a time")

    if opts[:series] && count > 1 do
      record = Eab.Results.series!(opts[:series])
      needed = Eab.Series.required() - length(record["runs"])

      if count > needed,
        do:
          raise(
            "Run series #{String.slice(opts[:series], 0, 12)} needs #{needed} more " <>
              "run#{if needed == 1, do: "", else: "s"}, not #{count}"
          )
    end

    later =
      case Model.settings(endpoint, without_caps(endpoint, settings))["seed"] do
        seed when is_integer(seed) ->
          {later, _} =
            Enum.map_reduce(2..count//1, [seed], fn _, taken ->
              next = Eab.Series.random_seed(taken)
              {Map.put(settings, "seed", next), [next | taken]}
            end)

          later

        _ ->
          List.duplicate(settings, count - 1)
      end

    # A contribution that does not match its series would only be refused hours later, at its
    # run's start.
    if opts[:series] do
      release = Release.freeze()

      for settings <- later do
        settings = Model.settings(endpoint, without_caps(endpoint, settings))
        Eab.Series.contribution!(new_run(release, endpoint, settings), opts[:series])
      end
    end

    {opts, later, pause}
  end

  defp begin_run(endpoint, key, settings, opts, state) do
    release = Release.freeze()

    settings = Model.settings(endpoint, without_caps(endpoint, settings))

    run =
      release
      |> new_run(endpoint, settings)
      |> Map.put("parallel_attempts", parallel_attempts!(opts[:parallel_attempts] || 1))

    run =
      cond do
        opts[:check] ->
          check(run, endpoint, settings, release, opts[:check])

        opts[:validation] ->
          Map.put(run, "validation", true)

        opts[:speed] && opts[:series] ->
          raise "A speed run joins no run series; cancel the contribution first"

        opts[:speed] ->
          speed(run, endpoint, settings, release)

        opts[:series] ->
          Eab.Series.contribution!(run, opts[:series])
          Map.put(run, "series", opts[:series])

        true ->
          run
      end

    Readiness.enforce!(run["cases"])
    launch(run, key, state)
  rescue
    error -> {:reply, {:error, Exception.message(error)}, state}
  end

  defp advance_queue(%{queue: nil} = state, _run), do: state
  defp advance_queue(%{queue: %{settings: []}} = state, _run), do: %{state | queue: nil}

  defp advance_queue(state, %{"model" => %{"backend" => "model_studio"}, "status" => "error"}),
    do: drop_queue(state, "Model Studio run failed. #{unstarted(state.queue)} not started.")

  defp advance_queue(%{queue: queue} = state, run) do
    # A run that ended with evaluation errors still measured its other cases, so the row goes
    # on. One that finished no case found nothing to run against: its successors would not either.
    finished? = Enum.any?(Map.values(run["attempts"] || %{}), &(&1["status"] == "completed"))

    if run["status"] == "completed" or (run["status"] == "error" and finished?) do
      token = make_ref()
      Process.send_after(self(), {:queued_run, token}, queue.pause_ms)
      next_at = DateTime.add(DateTime.utc_now(), queue.pause_ms, :millisecond)
      %{state | queue: %{queue | token: token, next_at: next_at, due: false}}
    else
      drop_queue(
        state,
        "Run #{queue.started} of #{queue.total} finished no case. #{unstarted(queue)} not started."
      )
    end
  end

  defp start_queued(%{queue: queue} = state) do
    [settings | later] = queue.settings

    queue = %{
      queue
      | settings: later,
        started: queue.started + 1,
        token: nil,
        next_at: nil,
        due: false
    }

    case begin_run(queue.endpoint, queue.key, settings, queue.opts, %{state | queue: queue}) do
      {:reply, {:ok, _id}, state} ->
        state

      {:reply, {:error, message}, state} ->
        drop_queue(
          state,
          "Run #{queue.started} of #{queue.total} could not start: #{message}. " <>
            unstarted(%{queue | settings: [settings | later]}) <> " not started."
        )
    end
  end

  # A timer already set finds no queue with its token and is ignored.
  defp drop_queue(state, note), do: %{state | queue: nil, queue_note: note}

  defp unstarted(%{settings: [_]}), do: "The 1 remaining run was"
  defp unstarted(%{settings: settings}), do: "The #{length(settings)} remaining runs were"

  defp public_queue(nil), do: nil

  defp public_queue(queue) do
    %{
      "total" => queue.total,
      "started" => queue.started,
      "remaining" => length(queue.settings),
      "pause_seconds" => div(queue.pause_ms, 1000),
      "next_at" => queue.next_at && DateTime.to_iso8601(queue.next_at),
      "backend" => queue.endpoint["backend"],
      "seeds" => for(s <- queue.settings, is_integer(s["seed"]), do: s["seed"])
    }
  end

  defp check_provider!(%{"model" => %{"backend" => "model_studio"} = endpoint} = run, key) do
    if (run["parallel_attempts"] || 1) != 1,
      do: raise("Model Studio runs one attempt at a time")

    Eab.ModelStudio.check!(endpoint, key)
  end

  defp check_provider!(_run, _key), do: :ok

  defp launch(run, key, state) do
    check_provider!(run, key)

    case MemoryMonitor.start(run, key) do
      {:ok, monitor, memory} ->
        launch_monitored(Map.put(run, "memory", memory), key, state, monitor)

      {:error, message} ->
        {:reply, {:error, "Memory collection could not start: #{message}"}, state}
    end
  end

  defp launch_monitored(run, key, state, monitor) do
    Eab.Retention.lease(run["id"])
    id = run["id"]
    parent = self()
    runner = Application.get_env(:eab, :runner, &Runner.execute/3)

    task =
      try do
        persist(run)

        Store.write("runs/#{id}/release.json", %{
          "id" => run["release_id"],
          "protocol" => run["protocol"]
        })

        Task.Supervisor.async_nolink(Eab.Tasks, fn ->
          try do
            runner.(run, key, &send(parent, {:progress, id, Store.scrub(&1, key)}))
          rescue
            error -> {:error, Store.redact(Exception.message(error), key)}
          end
        end)
      rescue
        error ->
          MemoryMonitor.finish(monitor, id, "Run could not start")
          Eab.Retention.release(id)
          reraise error, __STACKTRACE__
      end

    broadcast()
    {:reply, {:ok, id}, %{state | active: run, worker: task, memory_monitor: monitor}}
  end

  defp finish(state, status, message) do
    memory = MemoryMonitor.finish(state.memory_monitor, state.active["id"], status)

    run =
      Map.merge(state.active, %{
        "status" => status,
        "phase" => status,
        "message" => message,
        "memory" => memory
      })

    persist(run)
    owner = state.worker.pid

    task =
      Task.Supervisor.async_nolink(Eab.Tasks, fn ->
        Pipeline.await_owner(owner)
        cleanup(run["id"])
      end)

    state =
      advance_queue(%{state | active: nil, worker: nil, memory_monitor: nil, cleanup: task}, run)

    broadcast()
    {:noreply, state}
  end

  defp end_preparation(state, status, message) do
    preparation = Map.merge(state.preparation, %{"status" => status, "message" => message})
    broadcast()
    %{state | preparing: nil, preparation: preparation}
  end

  # A killed job skips its own cleanup, so its containers and lease are released here.
  defp preparation_cleanup(owner, id) do
    Task.Supervisor.async_nolink(Eab.Tasks, fn ->
      Pipeline.await_owner(owner)
      cleanup(id)
    end)
  end

  # Build failures carry their whole log, and the cause is at the end.
  defp log_tail(text), do: String.slice(text, max(String.length(text) - 2000, 0), 2000)

  defp persist(run) do
    run = if run["status"] in @terminal, do: finalize_attempts(run), else: run
    run = claude_code_version(run)
    run = Map.put(run, "score", Runner.score(run))
    Store.write("runs/#{run["id"]}/run.json", run)
    Store.index_run(run)
    if run["status"] in @terminal, do: Eab.Report.write(run)
  end

  # The first Claude Code attempt fixes the run's Claude Code version.
  defp claude_code_version(%{"harness" => %{"name" => "claude_code"} = harness} = run) do
    case Eab.ClaudeCode.Attempt.recorded_version(run["id"]) do
      nil -> run
      version -> Map.put(run, "harness", Map.put(harness, "claude_code_version", version))
    end
  end

  defp claude_code_version(run), do: run

  defp finalize_attempts(run) do
    attempts =
      Map.new(run["cases"], fn id ->
        path = "runs/#{run["id"]}/#{id}/attempt.json"

        record = final_record(run, id, path)

        record =
          if is_map(record) and record["status"] in ["running", "submitted", "grading"] do
            status = if run["status"] == "completed", do: "error", else: run["status"]

            record =
              Map.merge(record, %{
                "status" => status,
                "interrupted_stage" => record["status"],
                "error" => run["message"]
              })

            Store.write(path, record)
            record
          else
            record
          end

        {id, Eab.Evidence.compact(record)}
      end)
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    Map.put(run, "attempts", attempts)
  end

  defp final_record(run, id, path) do
    (run["experiment_id"] && Checkpoints.completed(run, id)) ||
      Store.read(path, get_in(run, ["attempts", id]))
  rescue
    error ->
      %{
        "case" => id,
        "status" => "error",
        "error" => "Saved evidence cannot be verified: #{Exception.message(error)}"
      }
  end

  defp broadcast, do: Phoenix.PubSub.broadcast(Eab.PubSub, "runs", :runs_changed)

  defp case_progress(run, id, phase, message) do
    phases =
      ~w(pending preparing prepared qualifying ready warming warm running submitted grading completed error)

    previous = get_in(run, ["case_phases", id]) || "pending"

    # Worker events may arrive after a later stage's event from another process.
    if Enum.find_index(phases, &(&1 == phase)) >= Enum.find_index(phases, &(&1 == previous)) do
      run
      |> Map.put("case_phases", Map.put(run["case_phases"] || %{}, id, phase))
      |> Map.put("case_messages", Map.put(run["case_messages"] || %{}, id, message))
    else
      run
    end
  end

  defp foreground(run) do
    priorities = ~w(running grading submitted warming qualifying preparing warm ready prepared)

    active =
      for id <- run["cases"],
          phase = get_in(run, ["case_phases", id]),
          phase in priorities,
          do: {Enum.find_index(priorities, &(&1 == phase)), id, phase}

    case Enum.min_by(active, &elem(&1, 0), fn -> nil end) do
      nil ->
        Map.merge(run, %{
          "current_case" => nil,
          "phase" => "waiting",
          "message" => "Finalizing results or waiting for the next case"
        })

      {_, id, phase} ->
        Map.merge(run, %{
          "current_case" => id,
          "phase" => phase,
          "message" => get_in(run, ["case_messages", id])
        })
    end
  end

  defp cleanup(id) do
    Application.get_env(:eab, :cleanup, &Sandbox.cleanup/1).(id)

    case Store.run(id) do
      nil -> :ok
      %{"status" => "corrupt"} -> :ok
      run -> persist(Map.put(run, "cleanup_pending", false))
    end

    Eab.Retention.release(id)
  end
end
