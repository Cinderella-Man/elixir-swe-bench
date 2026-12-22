defmodule Eab.Model.ContextFull do
  @moduledoc """
  A model server refused a request because its prompt leaves no room for an answer in the
  context: the context is full, as when the gateway's own count leaves none.
  """
  defexception [:message]
end

defmodule Eab.Model do
  @moduledoc "Discovery and native request/accounting adapters for llama.cpp, stock Strata and Project Maya."
  @retry_delays [1_000, 2_000, 4_000, 8_000, 16_000]
  @connect_errors [:econnrefused, :nxdomain, :enetunreach, :ehostunreach]
  @transient_errors @connect_errors ++ [:timeout, :closed, :econnreset]
  @request_phase {__MODULE__, :request_phase}
  @stream_sent {__MODULE__, :stream_sent}

  @doc false
  def install_transport_observer do
    # One permanent handler avoids leaking per-request handlers when Stop kills
    # a worker. Only request phase is used; telemetry measurements are ignored.
    case :telemetry.attach_many(
           @request_phase,
           [[:finch, :connect, :stop], [:finch, :send, :start]],
           &__MODULE__.observe_transport/4,
           nil
         ) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  def observe_transport(event, _measurements, metadata, _config) do
    # Finch's synchronous HTTP/1 adapter emits these in the requesting process.
    # Other workers cannot authorize a retry here; unobserved adapters stay conservative.
    if Process.get(@request_phase) do
      phase =
        case event do
          [:finch, :connect, :stop] -> if metadata[:error], do: :connect_failed, else: :connected
          [:finch, :send, :start] -> :sent
        end

      Process.put(@request_phase, phase)
    end

    :ok
  end

  def discover(url, key \\ "") do
    url = normalize_url!(url)
    health = http(url, key, :get, "/health")
    models = http(url, key, :get, "/v1/models")
    props = http(url, key, :get, "/props")
    backend = Eab.ModelServer.kind(health, props)

    alias_name = props["model_alias"]

    unless is_binary(alias_name) and Enum.any?(models["data"] || [], &(&1["id"] == alias_name)),
      do: raise("Endpoint has no unambiguous active model")

    if health["loaded"] == false or health["status"] in ["loading", "error"],
      do: raise("Model is not ready")

    capacity = get_in(props, ["default_generation_settings", "n_ctx"]) || health["context_length"]

    unless is_integer(capacity) and capacity > 16,
      do: raise("Endpoint must report its active context capacity")

    profile =
      Map.take(
        props,
        [
          "model_alias",
          "model_path",
          "model_ftype",
          "build_info",
          "default_generation_settings",
          "chat_template",
          "chat_template_caps",
          "total_slots"
        ] ++ Eab.Thinking.profile_fields()
      )

    profile = if backend == "maya", do: maya_profile(profile, url, key, health), else: profile
    row = Enum.find(models["data"], &(&1["id"] == alias_name))

    %{
      "url" => url,
      "backend" => backend,
      "model" => alias_name,
      "context" => capacity,
      "profile" => profile,
      "metadata" => %{"model" => row, "props" => props},
      "identity_note" =>
        "Server-reported identity; artifact checksum and provenance are unverified."
    }
    |> Eab.ModelIdentity.attach()
    |> Eab.Store.scrub(key)
  end

  # Project Maya reports its run config's thinking level and sampling in /health, not /props.
  # It also applies the Chat settings it shares with every client to each request that leaves
  # them out. Its token count applies the run config's level but not a shared one, so a shared
  # level would make every count differ from the prompt Maya generates from.
  defp maya_profile(profile, url, key, health) do
    status = http(url, key, :get, "/v1/status")

    unless status["service"] == "maya",
      do: raise("Endpoint looks like Project Maya, but its /v1/status does not say so")

    shared = http(url, key, :get, "/settings")["defaults"] || %{}

    if Map.has_key?(shared, "reasoning_effort"),
      do:
        raise(
          "Project Maya's shared Chat settings set a thinking level, which its token count " <>
            "does not apply. Clear Maya's shared Chat settings, or set the level in its run " <>
            "config, and connect again."
        )

    # The gateway may leave a reply's limit for Maya to size (server_sizes_reply?/3); a shared
    # limit would fill it in and cut the reply short.
    if Map.has_key?(shared, "max_tokens"),
      do:
        raise(
          "Project Maya's shared Chat settings set a reply limit, which would cap the " <>
            "benchmark's replies. Clear Maya's shared Chat settings and connect again."
        )

    defaults = health["defaults"] || %{}

    profile
    |> Map.put("maya", %{
      "version" => health["version"],
      "model_label" => health["model_label"],
      "engine" => status["engine"],
      "defaults" => defaults,
      "shared_settings" => shared
    })
    |> then(fn profile ->
      if is_binary(defaults["reasoning_effort"]),
        do: Map.put(profile, "reasoning_effort", defaults["reasoning_effort"]),
        else: profile
    end)
  end

  @doc "The server build a profile records, or nil."
  def build(%{"maya" => %{"version" => version}} = profile) when is_binary(version),
    do: Enum.join(["Project Maya " <> version | List.wrap(profile["build_info"])], " · ")

  def build(profile), do: (profile || %{})["build_info"]

  def settings(endpoint, input \\ %{})
  def settings(%{"backend" => "openai_subscription"}, input), do: Eab.OpenAI.settings(input)

  def settings(%{"backend" => "model_studio"} = endpoint, input),
    do: Eab.ModelStudio.settings(endpoint, input)

  def settings(%{"backend" => "anthropic"} = endpoint, input),
    do: Eab.Anthropic.settings(endpoint, input)

  def settings(%{"backend" => "claude_code"} = endpoint, input),
    do: Eab.ClaudeCode.settings(endpoint, input)

  def settings(endpoint, input) do
    defaults = Eab.Inventory.definition()["defaults"]

    window =
      integer(
        input,
        "window_tokens",
        min(endpoint["context"], defaults["context_cap_tokens"]),
        32,
        endpoint["context"]
      )

    # The context window is a local attempt's only limit: no reply has a cap of its own
    # (ADR 0015) and the attempt has no generation budget (ADR 0016). Runs made with either
    # keep it, so their resumes reproduce it; Runs.start never passes one.
    response =
      if input["response_tokens"] in [nil, ""],
        do: nil,
        else: integer(input, "response_tokens", nil, 1, window - 9)

    budget =
      if input["max_tokens"] in [nil, ""],
        do: nil,
        else: integer(input, "max_tokens", nil, 1, 10_000_000)

    %{
      "window_tokens" => window,
      "response_tokens" => response,
      "safety_tokens" => 8,
      "max_tokens" => budget,
      "seed" => integer(input, "seed", defaults["seed"], 0, 2_147_483_647),
      "compaction" => false
    }
    |> Map.merge(Eab.Thinking.settings(endpoint, input))
  end

  @doc "A model server the gateway counts and limits itself: llama.cpp, Strata or Project Maya."
  def local?(endpoint),
    do: endpoint["backend"] not in ~w(openai_subscription anthropic claude_code model_studio)

  def count(endpoint, key, payload) do
    {route, field} =
      case endpoint["backend"] do
        "strata" -> {"/v1/messages/count_tokens", "input_tokens"}
        # Maya renders a chat request's prompt as its generation does, and runs nothing.
        "maya" -> {"/api/tokens", "tokens"}
        _ -> {"/v1/chat/completions/input_tokens", "input_tokens"}
      end

    reply = http(endpoint["url"], key, :post, route, payload)
    count = reply[field]

    # Maya counts a picture as its marker and says the count is then approximate.
    unless is_integer(count) and count > 0 and reply["approximate"] != true,
      do: raise("Endpoint did not return an exact prompt count")

    count
  end

  @doc """
  Returns the event stream and, for Strata, when its first and last token events arrived
  in milliseconds after the request was sent (nil when none arrived).
  """
  def stream(endpoint, key, payload) do
    route = if endpoint["backend"] == "strata", do: "/v1/messages", else: "/v1/chat/completions"
    http(endpoint["url"], key, :post, route, payload, 1_200_000, :stream)
  end

  @doc false
  def events(body) do
    body
    |> String.split(~r/\r?\n\r?\n/)
    |> Enum.flat_map(fn block ->
      data =
        for "data:" <> line <- String.split(block, ~r/\r?\n/), do: String.trim_leading(line)

      case Enum.join(data, "\n") do
        value when value in ["", "[DONE]"] -> []
        value -> [Jason.decode!(value)]
      end
    end)
  end

  @doc false
  def strata_usage(events) do
    Enum.reduce(events, %{}, fn event, acc ->
      Map.merge(acc, get_in(event, ["message", "usage"]) || event["usage"] || %{})
    end)
  end

  # Parse the server's actual usage, independently of Pi's display estimates.
  def stream_usage(endpoint, body, expected_input, allowance) do
    events = events(body)

    if Enum.any?(events, &(Map.has_key?(&1, "error") or &1["type"] == "error")),
      do: raise("Model stream reported an error")

    {usage, complete} =
      if endpoint["backend"] == "strata" do
        {strata_usage(events), Enum.any?(events, &(&1["type"] == "message_stop"))}
      else
        usage =
          Enum.reduce(events, %{}, fn event, acc -> Map.merge(acc, event["usage"] || %{}) end)

        {usage,
         String.contains?(body, "data: [DONE]") and
           Enum.any?(events, fn event ->
             Enum.any?(event["choices"] || [], &is_binary(&1["finish_reason"]))
           end)}
      end

    # Strata 0.2 reports a prompt as input_tokens 1 plus cache_creation_input_tokens
    # (Anthropic's split); its prompt size is the sum of all three fields.
    {input, output} =
      if endpoint["backend"] == "strata",
        do:
          {usage["input_tokens"]
           |> add_usage(usage["cache_creation_input_tokens"] || 0)
           |> add_usage(usage["cache_read_input_tokens"] || 0), usage["output_tokens"]},
        else: {usage["prompt_tokens"], usage["completion_tokens"]}

    unless complete, do: raise("Model stream ended without a completion marker")

    # The prompt a server says it read may differ from its count of the same request. Project
    # Maya's loop guard may add a note or leave repeated rounds out after the count, and past 85%
    # of its context Strata renders a request that does not ask for thinking again with thinking
    # off, which its count does not (88 to 370 tokens more, seen 2026-12-05). The server's own
    # figure for the prompt it read is then the call's record, with the gateway's count beside
    # it, and the attempt goes on.
    unless is_integer(input) and input > 0,
      do: raise("Model stream reported no prompt accounting")

    edited = input != expected_input

    # No reply limit was sent: the server filled the room the prompt it read left in its
    # context, less the same 8-token margin the gateway keeps.
    allowance = allowance || endpoint["context"] - input - 8

    unless is_integer(output) and output >= 0 and output <= allowance,
      do: raise("Missing or out-of-budget output accounting")

    reasoning = get_in(usage, ["completion_tokens_details", "reasoning_tokens"]) || 0

    unless is_integer(reasoning) and reasoning >= 0 and reasoning <= output,
      do: raise("Invalid reasoning-token accounting")

    usage = %{"input_tokens" => input, "output_tokens" => output}
    if edited, do: Map.put(usage, "counted_input_tokens", expected_input), else: usage
  end

  @doc """
  Whether a call's request leaves out its reply limit for the server to size. Project Maya's
  loop guard may lengthen a prompt after it was counted, so a limit that fills the context
  exactly would be refused. Where the whole server context bounds a reply, and nothing else
  does, Maya fills the room after the prompt it reads.
  """
  def server_sizes_reply?(endpoint, settings, bound),
    do:
      endpoint["backend"] == "maya" and bound == "context" and
        settings["window_tokens"] == endpoint["context"]

  def unchanged!(%{"backend" => "openai_subscription"} = endpoint, _key),
    do: Eab.OpenAI.unchanged!(endpoint)

  def unchanged!(%{"backend" => "model_studio"} = endpoint, key),
    do: Eab.ModelStudio.unchanged!(endpoint, key)

  def unchanged!(%{"backend" => "anthropic"} = endpoint, key),
    do: Eab.Anthropic.unchanged!(endpoint, key)

  def unchanged!(%{"backend" => "claude_code"} = endpoint, _key),
    do: Eab.ClaudeCode.unchanged!(endpoint)

  def unchanged!(endpoint, key) do
    current = discover(endpoint["url"], key)

    unless current["profile"] == endpoint["profile"] and current["backend"] == endpoint["backend"],
      do: raise("Serving model or configuration changed during this run")

    :ok
  end

  def normalize_url!(url) do
    uri = URI.parse(String.trim(url))

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.userinfo == nil and
             uri.query == nil and uri.fragment == nil,
           do:
             raise(
               ArgumentError,
               "Enter an HTTP endpoint without embedded credentials, query or fragment"
             )

    url = URI.to_string(%{uri | path: String.trim_trailing(uri.path || "", "/")})
    String.replace_suffix(url, "/v1", "")
  end

  def http(url, key, method, route, payload \\ nil, timeout \\ 30_000, format \\ :json) do
    headers =
      [{"anthropic-version", "2023-06-01"}] ++
        if(key == "", do: [], else: [{"authorization", "Bearer " <> key}, {"x-api-key", key}])

    opts = [
      method: method,
      url: url <> route,
      headers: headers,
      retry: false,
      redirect: false,
      receive_timeout: timeout,
      connect_options: [timeout: 10_000],
      decode_body: format != :stream
    ]

    opts = if payload, do: Keyword.put(opts, :json, payload), else: opts
    request = Application.get_env(:eab, :http_request, &Req.request/1)
    clock = Application.get_env(:eab, :measurement_clock, &monotonic_ms/0)
    activity = Eab.Activity.context()
    stream = make_ref()

    into = fn {:data, data}, {req, response} ->
      if response.status in 200..299 do
        Eab.Activity.inherit(activity, fn -> Eab.Activity.model_chunk(stream, data) end)
      end

      private =
        response.private
        |> Map.update(:eab_chunks, [data], &[data | &1])
        |> token_time(data, clock)

      {:cont, {req, %{response | private: private}}}
    end

    {request, opts} =
      if format == :stream do
        # Each connection attempt restarts the clock, so retry waits are excluded.
        timed = fn opts ->
          Process.put(@stream_sent, clock.())
          request.(opts)
        end

        {timed, Keyword.put(opts, :into, into)}
      else
        {request, opts}
      end

    result =
      try do
        request_with_retry(request, opts, route, key, @retry_delays)
      after
        Eab.Activity.model_end(stream)
      end

    sent = Process.delete(@stream_sent)

    result =
      case result do
        {:ok, %{private: %{eab_chunks: chunks}} = response} ->
          {:ok, %{response | body: chunks |> Enum.reverse() |> IO.iodata_to_binary()}}

        other ->
          other
      end

    case result do
      {:ok, %{status: code, body: body} = response}
      when code in 200..299 and (is_map(body) or (is_binary(body) and format == :stream)) ->
        if format == :stream, do: {body, token_timing(response, sent)}, else: body

      {:ok, %{status: 401}} when key == "" ->
        raise "Endpoint #{route} requires an API key (HTTP 401). Enter the server's API key under Server credentials and reconnect."

      {:ok, %{status: 401}} ->
        raise "Endpoint #{route} rejected the API key (HTTP 401). Check Server credentials and reconnect."

      {:ok, %{status: code}} when code in 200..299 ->
        expected = if format == :stream, do: "an event stream", else: "a JSON object"

        raise "Endpoint #{route} returned HTTP #{code} with an unexpected response format; expected #{expected}"

      {:ok, %{status: code} = response} ->
        reason = refusal(Map.get(response, :body), key)

        message =
          "Endpoint #{route} returned HTTP #{code}" <> if(reason, do: ": " <> reason, else: "")

        if code == 400 and context_full?(reason),
          do: raise(Eab.Model.ContextFull, message),
          else: raise(message)

      {:error, %Req.TransportError{} = error} ->
        detail = Eab.Store.redact(Exception.message(error), key)

        raise "Cannot reach endpoint #{route}: #{detail}. Check the server and network connection."

      {:error, _} ->
        raise "Cannot reach endpoint #{route}; check its address, readiness and credentials"
    end
  end

  # What a server said when it refused a request, shortened and without the API key.
  defp refusal(body, key) do
    text =
      cond do
        is_binary(body) -> body
        is_map(body) or is_list(body) -> Jason.encode!(body)
        true -> nil
      end

    if is_binary(text) and String.trim(text) != "",
      do: text |> String.trim() |> String.slice(0, 600) |> Eab.Store.redact(key)
  end

  # Strata and Project Maya refuse a prompt that leaves less room than an answer needs in
  # Anthropic's words (Strata answers this below 1,024 tokens of room); llama.cpp names its
  # exceed_context_size_error.
  @context_full [
    "prompt is too long",
    "exceed context limit",
    "exceed_context_size_error",
    "exceeds the available context size"
  ]
  defp context_full?(reason),
    do: is_binary(reason) and Enum.any?(@context_full, &String.contains?(reason, &1))

  @doc false
  # Shared connection-retry policy for hosted transports with their own status handling.
  def request(request, opts, route, key),
    do: request_with_retry(request, opts, route, key, @retry_delays)

  defp request_with_retry(request, opts, route, key, delays) do
    {result, phase} = request_once(request, opts)

    case {result, delays} do
      {{:error, %Req.TransportError{reason: reason} = error}, [delay | remaining]} ->
        if retryable?(reason, opts[:method], route, phase) do
          detail = Eab.Store.redact(Exception.message(error), key)
          detail = if phase == :connect_failed, do: detail <> " before request send", else: detail
          retry = length(@retry_delays) - length(remaining)

          Eab.Activity.note(
            "Endpoint #{route}: #{detail}; retry #{retry}/#{length(@retry_delays)} in #{div(delay, 1_000)}s"
          )

          # Remain in the caller so Stop run drains retries with the owning worker.
          sleep = Application.get_env(:eab, :http_retry_sleep, &Process.sleep/1)
          sleep.(delay)
          request_with_retry(request, opts, route, key, remaining)
        else
          if phase == :sent and route in ["/v1/messages", "/v1/chat/completions"] do
            Eab.Activity.note(
              "Endpoint #{route} failed after request send; generation may have started, so it was not replayed."
            )
          end

          result
        end

      _ ->
        result
    end
  end

  # Strata streams every generated token, including reasoning and tool input, as a
  # content_block_delta event. llama.cpp reports its own timings instead.
  defp token_time(private, data, clock) do
    if String.contains?(data, "content_block_delta") do
      now = clock.()
      private |> Map.put_new(:eab_first_token, now) |> Map.put(:eab_last_token, now)
    else
      private
    end
  end

  defp token_timing(response, sent) do
    case Map.get(response, :private, %{}) do
      %{eab_first_token: first, eab_last_token: last} when is_integer(sent) ->
        %{"first_token_ms" => first - sent, "last_token_ms" => last - sent}

      _ ->
        nil
    end
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp request_once(request, opts) do
    previous = Process.put(@request_phase, :unobserved)

    try do
      result = request.(opts)
      {result, Process.get(@request_phase)}
    after
      if previous,
        do: Process.put(@request_phase, previous),
        else: Process.delete(@request_phase)
    end
  end

  defp retryable?(reason, method, route, phase) do
    non_generating =
      method == :get or
        (method == :post and
           route in [
             "/v1/messages/count_tokens",
             "/v1/chat/completions/input_tokens",
             "/api/tokens"
           ])

    # A generation timeout/reset may follow a submitted request even before the
    # first response chunk. Only definite connection failures are safe to replay.
    if phase == :sent and not non_generating do
      false
    else
      reason in @connect_errors or
        ((non_generating or phase == :connect_failed) and reason in @transient_errors)
    end
  end

  @doc false
  def integer(input, key, default, min, max) do
    value =
      case input[key] do
        nil ->
          default

        "" ->
          default

        v when is_integer(v) ->
          v

        v ->
          case Integer.parse(v) do
            {n, ""} -> n
            _ -> nil
          end
      end

    unless is_integer(value) and value >= min and value <= max,
      do: raise(ArgumentError, "#{key} must be between #{min} and #{max}")

    value
  end

  defp add_usage(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp add_usage(_, _), do: nil
end
