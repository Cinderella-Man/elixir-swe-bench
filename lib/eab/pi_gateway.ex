defmodule Eab.PiGateway do
  @moduledoc "Forwards Pi's native model requests and enforces attempt budgets; never executes tools."
  alias Eab.{Activity, ContextSize, Model, ModelSpeed, Store}

  def request(frame, state) do
    route =
      case state.endpoint["backend"] do
        "openai_subscription" -> "/v1/responses"
        backend when backend in ["strata", "anthropic"] -> "/v1/messages"
        _ -> "/v1/chat/completions"
      end

    unless frame["method"] == "POST" and frame["path"] == route and is_map(frame["body"]),
      do: raise("Pi requested an unsupported endpoint route")

    cond do
      state.error ->
        error_reply(frame, state, state.error)

      state.stop_reason ->
        stopped(frame, state, state.stop_reason)

      # Local runs have no generation budget (ADR 0016); hosted runs and older local
      # runs stop here once theirs is spent.
      is_integer(state.settings["max_tokens"]) and
          state.generated_tokens >= state.settings["max_tokens"] ->
        stopped(frame, state, "token_budget")

      true ->
        exchange(frame, state)
    end
  rescue
    # A count the server refuses for a full context ends the attempt as the gateway's would.
    error in Model.ContextFull ->
      Activity.note("The server refused to count the next prompt: #{Exception.message(error)}")
      stopped(frame, state, "context_budget")

    error ->
      error_reply(frame, state, Store.redact(Exception.message(error), state.key))
  end

  defp exchange(frame, %{endpoint: %{"backend" => "openai_subscription"}} = state) do
    payload = Eab.OpenAI.payload(frame["body"], state.endpoint, state.settings)
    step = state.calls |> Integer.to_string() |> String.pad_leading(4, "0")
    Store.write("#{state.prefix}/request-#{step}.json", payload)
    state = %{state | calls: state.calls + 1}
    persist(state)

    try do
      Activity.note(
        "Model call #{state.calls}: ChatGPT subscription; provider-enforced context. Generated so far: #{state.generated_tokens}/#{state.settings["max_tokens"]} tokens (soft threshold). Waiting for model response…"
      )

      response = Eab.OpenAI.stream(state.endpoint, payload)
      body = response.body
      Store.write_text("#{state.prefix}/response-#{step}.sse", body)
      usage = Eab.OpenAI.usage(response)
      Store.write("#{state.prefix}/usage-#{step}.json", usage)

      state = %{
        state
        | generated_tokens: state.generated_tokens + usage["output_tokens"],
          peak_context: ContextSize.peak(state.peak_context, usage)
      }

      persist(state)
      stream = make_ref()
      Activity.model_chunk(stream, body)
      Activity.model_end(stream)
      state.emit.("Pi: call #{state.calls}, #{state.generated_tokens} generated tokens")
      {reply(frame, 200, "text/event-stream", body), state}
    rescue
      error in Eab.OpenAI.Error ->
        Eab.OpenAI.pause_for(state.endpoint["account_id"], error)

        details = Eab.OpenAI.error_details(error)
        Store.write("#{state.prefix}/provider-error-#{step}.json", details)
        Store.write("#{state.prefix}/provider-error.json", details)

        error_reply(frame, state, Exception.message(error))

      error ->
        error_reply(frame, state, Exception.message(error))
    end
  end

  defp exchange(frame, %{endpoint: %{"backend" => "anthropic"}} = state) do
    payload = Eab.Anthropic.payload(frame["body"], state.endpoint, state.settings)
    step = state.calls |> Integer.to_string() |> String.pad_leading(4, "0")
    Store.write("#{state.prefix}/request-#{step}.json", payload, state.key)
    state = %{state | calls: state.calls + 1}
    persist(state)

    try do
      Activity.note(
        "Model call #{state.calls}: Claude API; provider-enforced context. Generated so far: #{state.generated_tokens}/#{state.settings["max_tokens"]} tokens (soft threshold). Waiting for model response…"
      )

      body = Eab.Anthropic.stream(state.endpoint, state.key, payload)
      Store.write_text("#{state.prefix}/response-#{step}.sse", body, state.key)
      usage = Eab.Anthropic.usage(body)
      Store.write("#{state.prefix}/usage-#{step}.json", usage, state.key)

      state = %{
        state
        | generated_tokens: state.generated_tokens + usage["output_tokens"],
          peak_context: ContextSize.peak(state.peak_context, usage)
      }

      persist(state)
      state.emit.("Pi: call #{state.calls}, #{state.generated_tokens} generated tokens")
      {reply(frame, 200, "text/event-stream", body), state}
    rescue
      error in Eab.Anthropic.Error ->
        details = Eab.Anthropic.error_details(error)
        Store.write("#{state.prefix}/provider-error-#{step}.json", details, state.key)
        Store.write("#{state.prefix}/provider-error.json", details, state.key)
        error_reply(frame, state, Store.redact(Exception.message(error), state.key))

      error ->
        error_reply(frame, state, Store.redact(Exception.message(error), state.key))
    end
  end

  defp exchange(frame, %{endpoint: %{"backend" => "model_studio"}} = state) do
    step = state.calls |> Integer.to_string() |> String.pad_leading(4, "0")

    files = %{
      request: "#{state.prefix}/request-#{step}.json",
      response: "#{state.prefix}/response-#{step}.sse"
    }

    Activity.note("Checking Model Studio pricing and budget for call #{state.calls + 1}")

    {body, usage} =
      Eab.ModelStudio.generate(state.endpoint, state.key, state.settings, frame["body"], files)

    Store.write("#{state.prefix}/usage-#{step}.json", usage, state.key)

    state = %{
      state
      | calls: state.calls + 1,
        generated_tokens: state.generated_tokens + usage["output_tokens"],
        peak_context: ContextSize.peak(state.peak_context, usage)
    }

    persist(state)
    state.emit.("Pi: call #{state.calls}, #{state.generated_tokens} generated tokens")
    {reply(frame, 200, "text/event-stream", body), state}
  rescue
    error in Eab.ModelStudio.Error ->
      step = state.calls |> Integer.to_string() |> String.pad_leading(4, "0")
      details = Map.take(error, [:message, :status, :code, :request_id])
      Store.write("#{state.prefix}/provider-error-#{step}.json", details, state.key)
      Store.write("#{state.prefix}/provider-error.json", details, state.key)
      error_reply(frame, state, Store.redact(Exception.message(error), state.key))

    error ->
      message = Store.redact(Exception.message(error), state.key)
      Store.write("#{state.prefix}/provider-error.json", %{"message" => message}, state.key)
      error_reply(frame, state, message)
  end

  defp exchange(frame, state) do
    budget = state.settings["max_tokens"]
    remaining = if is_integer(budget), do: budget - state.generated_tokens
    cap = state.settings["response_tokens"]

    # Preserve Pi's complete messages/tools. Freeze only declared generation settings. The
    # reply limit is provisional until the prompt is counted: the context window bounds it.
    payload =
      frame["body"]
      |> Map.drop([
        "max_completion_tokens",
        "temperature",
        "top_p",
        "top_k"
      ])
      |> Map.merge(%{
        "model" => state.endpoint["model"],
        "stream" => true,
        "max_tokens" =>
          Enum.min(Enum.filter([cap, remaining, state.settings["window_tokens"]], & &1)),
        "seed" => state.settings["seed"]
      })
      |> Eab.Thinking.payload(state.settings)

    payload =
      if state.endpoint["backend"] == "strata",
        do: payload |> Map.delete("tool_choice") |> keep_strata_thinking(state.settings),
        else: Map.put(payload, "stream_options", %{"include_usage" => true})

    step = state.calls |> Integer.to_string() |> String.pad_leading(4, "0")
    Store.write("#{state.prefix}/request-#{step}.json", payload, state.key)
    Activity.note("Counting prompt tokens for model call #{state.calls + 1}")
    count = Model.count(state.endpoint, state.key, payload)
    # Once a server has read more than it counted, later replies leave room for that much more.
    {allowance, bound} = reply_limit(state.settings, remaining, count + state.count_shortfall)
    # nil: the request names no reply limit and the server fills the context's room itself.
    limit =
      if Model.server_sizes_reply?(state.endpoint, state.settings, bound),
        do: nil,
        else: allowance

    payload =
      cond do
        allowance < 1 or payload["max_tokens"] == limit ->
          payload

        true ->
          payload =
            if limit,
              do: %{payload | "max_tokens" => limit},
              else: Map.delete(payload, "max_tokens")

          Store.write("#{state.prefix}/request-#{step}.json", payload, state.key)
          payload
      end

    if allowance < 1 do
      stopped(frame, state, "context_budget")
    else
      state = %{state | calls: state.calls + 1, reply_bound: bound}
      persist(state)

      try do
        Activity.note(
          "Model call #{state.calls}: #{count} prompt tokens " <>
            "(context limit #{state.settings["window_tokens"]}). " <>
            "Generated so far: #{state.generated_tokens}" <>
            if(is_integer(budget), do: "/#{budget}", else: "") <>
            " tokens. Waiting for model response…"
        )

        {body, timing} = Model.stream(state.endpoint, state.key, payload)
        Store.write_text("#{state.prefix}/response-#{step}.sse", body, state.key)
        usage = Model.stream_usage(state.endpoint, body, count, limit)

        if usage["counted_input_tokens"],
          do:
            Activity.note(
              "The server read #{usage["input_tokens"]} prompt tokens where #{count} were " <>
                "counted; its own figure is this call's record" <>
                if(state.endpoint["backend"] == "maya",
                  do: " (Project Maya's loop guard may change a prompt after it is counted)",
                  else: ""
                )
            )

        # Speed is recorded only while elapsed time is (ADR 0014).
        speed = if is_map(state.measurement), do: ModelSpeed.call(state.endpoint, body, timing)
        usage = if speed, do: Map.put(usage, "speed", speed), else: usage
        Store.write("#{state.prefix}/usage-#{step}.json", usage, state.key)

        state = %{
          state
          | generated_tokens: state.generated_tokens + usage["output_tokens"],
            peak_context: ContextSize.peak(state.peak_context, usage),
            speed: ModelSpeed.add(state.speed, speed),
            count_shortfall: max(state.count_shortfall, usage["input_tokens"] - count)
        }

        persist(state)
        state.emit.("Pi: call #{state.calls}, #{state.generated_tokens} generated tokens")
        {reply(frame, 200, "text/event-stream", body), state}
      rescue
        # The server found no room for an answer: the context is full, as when the gateway's
        # count leaves none, so the current patch is graded. The refused call generated nothing.
        error in Model.ContextFull ->
          Activity.note(
            "The server refused model call #{state.calls}: #{Exception.message(error)}"
          )

          stopped(frame, %{state | calls: state.calls - 1}, "context_budget")

        error ->
          error_reply(frame, state, Store.redact(Exception.message(error), state.key))
      end
    end
  end

  # Past 85% of its context Strata renders a request that does not ask for thinking again with
  # thinking off (its issue #6460, for Claude Code's summaries): Inkling thought in 94 of 194
  # calls below that and in none of 50 above it (2026-12-07). An empty thinking object asks for
  # thinking and changes nothing else: the server's own level, budget and shared settings still
  # apply, as with no thinking field. Only a run whose thinking is declared on, or at a level,
  # sends it; one that is off, unknown or the server's default keeps the request as it was.
  @thinking_unasked ~w(off none no_think disabled false 0 unknown unsupported default)
  defp keep_strata_thinking(payload, settings) do
    if settings["reasoning_effort"] in [nil | @thinking_unasked],
      do: payload,
      else: Map.put(payload, "thinking", %{})
  end

  # A reply may use the room the prompt leaves in the context window (ADRs 0015 and 0016);
  # the model is stopped only when the prompt leaves no room. A run made with a generation
  # budget is also bounded by what is left of it. Runs made with a per-reply cap keep it and
  # still reserve room for a full capped reply before a call. The bound names the limit that
  # ends the reply if it stops for length.
  defp reply_limit(%{"response_tokens" => cap} = settings, remaining, count)
       when is_integer(cap) do
    allowance = if is_integer(remaining), do: min(cap, remaining), else: cap

    cond do
      count + allowance + settings["safety_tokens"] > settings["window_tokens"] -> {0, "context"}
      is_integer(remaining) and remaining <= cap -> {allowance, "generation"}
      true -> {allowance, "response"}
    end
  end

  defp reply_limit(settings, remaining, count) do
    room = settings["window_tokens"] - count - settings["safety_tokens"]

    if is_integer(remaining) and remaining <= room,
      do: {remaining, "generation"},
      else: {room, "context"}
  end

  defp stopped(frame, state, reason) do
    Activity.note("Pi stopped: #{reason}")
    state = %{state | stop_reason: reason}
    persist(state)

    {reply(
       frame,
       429,
       "application/json",
       Jason.encode!(%{
         "error" => %{"message" => "Benchmark #{reason} reached", "type" => "budget_exhausted"}
       })
     ), state}
  end

  defp error_reply(frame, state, message) do
    Activity.note("Model error: #{message}")
    state = %{state | error: message}
    persist(state)

    {reply(
       frame,
       502,
       "application/json",
       Jason.encode!(%{"error" => %{"message" => message, "type" => "endpoint_error"}})
     ), state}
  end

  defp reply(frame, status, type, body),
    do: %{"id" => frame["id"], "status" => status, "content_type" => type, "body" => body}

  def persist(state, measurement \\ nil) do
    Store.write(
      "#{state.prefix}/agent-progress.json",
      %{
        "calls" => state.calls,
        "generated_tokens" => state.generated_tokens,
        "peak_context_tokens" => state.peak_context,
        "stop_reason" => state.stop_reason,
        "error" => state.error,
        "measurement" =>
          measurement ||
            ModelSpeed.attach(Eab.Measurement.finish(state.measurement), state.speed)
      },
      state.key
    )
  end
end
