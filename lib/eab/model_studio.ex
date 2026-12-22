defmodule Eab.ModelStudio do
  @moduledoc """
  Model Studio through Pi's OpenAI Chat Completions transport.
  Discovery and generation use the same validated origin. Pi never receives the key.
  """
  alias Eab.{Activity, Model, Store}
  alias Eab.ModelStudio.{Budget, Catalog, Error, Workspace}

  def models(site \\ "international"), do: Catalog.models(site)
  def efforts(id, site \\ "international"), do: elem(Catalog.spec!(site, id), 1)

  def discover(id, key, site \\ "international", host \\ "") do
    workspace = Workspace.new!(site, host)
    {_, efforts, input, output} = Catalog.spec!(site, id)
    validate_key!(key)
    query = URI.encode_query(language: "en-US", service_site: site, model: id)
    url = workspace.origin <> "/api/v1/models?" <> query
    response = request!(key, method: :get, url: url, receive_timeout: 30_000)

    with %{"success" => true, "output" => %{"models" => [%{"model" => ^id} = row]}} <- response,
         true <- row["service_site"] in [nil, site],
         true <- row["inference_provider"] in [nil, "alibaba-cloud-modelstudio", "aliyun-bailian"],
         true <- "function-calling" in (row["features"] || []),
         %{"context_window" => context} when is_integer(context) and context > 0 <-
           row["model_info"] do
      verify_rates!(row["prices"], id, input, output)
      {ceiling_in, ceiling_out} = Catalog.ceilings(site, id)
      singapore = site == "international"
      label = if singapore, do: "Singapore", else: Workspace.label(site)
      deployment = if singapore, do: %{}, else: %{"service_site" => site}

      %{
        "backend" => "model_studio",
        "model" => id,
        "url" => workspace.url,
        "context" => context,
        "profile" =>
          Map.merge(deployment, %{
            "billing" => "model_studio",
            "transport" => "chat_completions",
            "region" => Workspace.region(site),
            "snapshot" => row["equivalent_snapshot"],
            "efforts" => efforts,
            "input_nanos" => ceiling_in,
            "output_nanos" => ceiling_out
          }),
        "identity" => %{
          "version" => 1,
          "name" => id,
          "source" => "reported_name",
          "quantization" => nil,
          "artifact" => nil,
          "size_bytes" => nil,
          "parameter_count" => nil
        },
        "identity_note" => "Alibaba Cloud Model Studio model ID, #{label}."
      }
    else
      _ ->
        raise "Model Studio did not confirm #{id} with function calling and a context limit in #{Workspace.label(site)}"
    end
  end

  # The API and its documentation use different names for the same unit.
  @million_token_units ["per million tokens", "Per 1M tokens"]

  defp verify_rates!(tiers, id, input, output) do
    unless is_list(tiers) and tiers != [], do: reject_prices!("missing price tiers")

    Enum.each(tiers, fn
      %{"prices" => prices} when is_list(prices) ->
        prices = normalize_prices(id, prices)

        unless Enum.any?(prices, &match?(%{"type" => "input_token"}, &1)) and
                 Enum.any?(prices, &match?(%{"type" => "output_token"}, &1)),
               do: reject_prices!("missing input or output rate")

        Enum.each(prices, &verify_rate!(&1, input, output))

      _ ->
        reject_prices!("invalid price tier")
    end)
  end

  # Omni Flash quotes all three text rates under distinct names. Never
  # combine an Omni rate with a different schedule to complete a tier.
  @omni_rates %{
    "omni_input_token" => "input_token",
    "omni_output_token" => "output_token",
    "omni_input_token_cache" => "input_token_cache"
  }

  defp normalize_prices("qwen3.8-omni-flash", prices) do
    if Enum.all?(prices, &match?(%{"type" => t} when is_map_key(@omni_rates, t), &1)) do
      Enum.map(prices, fn row -> %{row | "type" => @omni_rates[row["type"]]} end)
    else
      prices
    end
  end

  defp normalize_prices(_, prices), do: prices

  defp verify_rate!(%{"type" => type, "price_unit" => unit, "price" => price}, input, output)
       when unit in @million_token_units do
    limit =
      case type do
        "input_token" -> input
        "output_token" -> output
        # Cache hits replace regular input billing. We reserve the full input rate.
        "input_token_cache" -> input
        "input_token_cache_read" -> input
        # Both explicit cache lifetimes are advertised even without a write.
        # payload/3 drops top-level options and rejects embedded breakpoints.
        "input_token_cache_creation_5m" -> :disabled
        "input_token_cache_creation_1h" -> :disabled
        _ -> reject_category!(type)
      end

    unless within_price?(price, limit),
      do: reject_prices!("invalid or increased #{type} rate")
  end

  defp verify_rate!(_, _, _), do: reject_prices!("invalid price or unsupported unit")

  defp reject_category!(type) do
    # Show provider field names for diagnosis without echoing arbitrary response data.
    if is_binary(type) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, type),
      do: reject_prices!("unrecognized billing category #{type}"),
      else: reject_prices!("unrecognized billing category")
  end

  defp reject_prices!(reason),
    do: raise("Model Studio prices rejected (#{reason}). Generation blocked.")

  # Compare decimal strings without rounding a higher quote down.
  defp within_price?(value, limit) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{1,6}(?:\.[0-9]{1,12})?\z/, value) do
      parts = String.split(value, ".")
      numerator = String.to_integer(Enum.join(parts))
      decimals = byte_size(Enum.at(parts, 1, ""))

      numerator > 0 and
        (limit == :disabled or numerator * 1000 <= limit * Integer.pow(10, decimals))
    else
      false
    end
  end

  defp within_price?(_, _), do: false

  def unchanged!(endpoint, key) do
    workspace = Workspace.from_endpoint!(endpoint)

    unless endpoint == discover(endpoint["model"], key, workspace.site, workspace.host),
      do: raise("Model Studio model, snapshot or context changed. Reconnect before running.")

    :ok
  end

  defp validate_key!(key) do
    unless is_binary(key) and String.starts_with?(key, "sk-") and byte_size(key) > 3 and
             not String.starts_with?(key, "sk-sp-") and not String.match?(key, ~r/\s/),
           do:
             raise(
               "Enter a standard Model Studio key for the selected region. Token Plan and Coding Plan keys cannot be used."
             )
  end

  def settings(endpoint, input) do
    workspace = Workspace.from_endpoint!(endpoint)
    choices = efforts(endpoint["model"], workspace.site)
    effort = input["reasoning_effort"] || hd(choices)
    unless effort in choices, do: raise(ArgumentError, "Unsupported Model Studio thinking level")

    %{
      "max_tokens" => Model.integer(input, "max_tokens", 262_144, 1, 10_000_000),
      "response_tokens" => nil,
      "window_tokens" => endpoint["context"],
      "budget_policy" => "response_boundary_soft_limit",
      "context_policy" => "provider_enforced",
      "seed" => nil,
      "compaction" => false,
      "reasoning_effort" => effort,
      "reasoning_effort_source" => "provider_request",
      "thinking_policy" => "provider_request"
    }
  end

  def payload(body, endpoint, settings) do
    effort = settings(endpoint, settings)["reasoning_effort"]
    messages = body["messages"]
    tools = body["tools"] || []

    unless is_list(messages) and messages != [] and Enum.all?(messages, &text_message?/1) and
             is_list(tools) and
             Enum.all?(tools, &match?(%{"type" => "function", "function" => %{}}, &1)) and
             not cache_control?([messages, tools, body["tool_choice"]]),
           do: raise("Model Studio accepts only text history and local function tools")

    # Allowlist the request fields. Never pass through provider tools, web search,
    # explicit cache blocks, multiple completions or arbitrary billing options.
    payload =
      Map.merge(Map.take(body, ~w(messages tools tool_choice)), %{
        "model" => endpoint["model"],
        "stream" => true,
        "stream_options" => %{"include_usage" => true}
      })

    case {endpoint["model"], effort} do
      {"qwen3-coder-flash" <> _, "off"} -> payload
      {"kimi-k2.7-code", "on"} -> payload
      {id, level} when id in ["glm-5.3", "glm-5.4"] -> Map.put(payload, "reasoning_effort", level)
      {_, "off"} -> Map.put(payload, "enable_thinking", false)
      {_, "on"} -> Map.put(payload, "enable_thinking", true)
      {_, level} -> Map.merge(payload, %{"enable_thinking" => true, "reasoning_effort" => level})
    end
  end

  defp text_message?(%{"role" => role} = msg) when role in ~w(system user assistant tool) do
    case msg["content"] do
      nil ->
        role == "assistant" and is_list(msg["tool_calls"])

      text when is_binary(text) ->
        true

      parts when is_list(parts) ->
        Enum.all?(parts, &match?(%{"type" => "text", "text" => s} when is_binary(s), &1))

      _ ->
        false
    end
  end

  defp text_message?(_), do: false

  defp cache_control?(list) when is_list(list), do: Enum.any?(list, &cache_control?/1)

  defp cache_control?(map) when is_map(map) do
    Enum.any?(map, fn {key, value} ->
      key in ~w(cache_control prompt_cache_breakpoint prompt_cache_options) or
        cache_control?(value)
    end)
  end

  defp cache_control?(_), do: false

  # The context window includes the entire prompt and the complete reply.
  # Price every position as output for admission, irrespective of Pi's estimates.
  defp rates(endpoint) do
    workspace = Workspace.from_endpoint!(endpoint)
    Catalog.ceilings(workspace.site, endpoint["model"])
  end

  def maximum(endpoint) do
    {input, output} = rates(endpoint)
    endpoint["context"] * max(input, output)
  end

  def check!(endpoint, key) do
    validate_key!(key)
    Budget.check!(maximum(endpoint))
  end

  def generate(endpoint, key, settings, body, prefix) do
    payload = payload(body, endpoint, settings)
    check!(endpoint, key)
    unchanged!(endpoint, key)
    Store.write(prefix.request, payload, key)

    Budget.charge!(maximum(endpoint), fn ->
      stream = make_ref()
      activity = Activity.context()

      into = fn {:data, data}, {req, response} ->
        if response.status == 200 do
          Activity.inherit(activity, fn -> Activity.model_chunk(stream, data) end)
        end

        chunks = [data | Map.get(response.private, :eab_chunks, [])]
        {:cont, {req, %{response | private: Map.put(response.private, :eab_chunks, chunks)}}}
      end

      response =
        try do
          request!(key,
            method: :post,
            url: endpoint["url"] <> "/chat/completions",
            json: payload,
            into: into,
            decode_body: false,
            receive_timeout: 1_200_000
          )
        after
          Activity.model_end(stream)
        end

      Store.write_text(prefix.response, response, key)
      usage = usage!(response, endpoint)
      {{response, usage}, usage["cost_upper_bound_nanos"]}
    end)
  end

  defp usage!(body, endpoint) do
    events = Model.events(body)
    last = List.last(events)
    counts = last && last["usage"]
    choices = Enum.flat_map(events, &(&1["choices"] || []))
    input = counts && counts["prompt_tokens"]
    output = counts && counts["completion_tokens"]
    cached = get_in(counts, ["prompt_tokens_details", "cached_tokens"]) || 0
    reasoning = get_in(counts, ["completion_tokens_details", "reasoning_tokens"]) || 0

    allowed = [endpoint["model"], endpoint["profile"]["snapshot"]] |> Enum.reject(&is_nil/1)

    unless Regex.match?(~r/(?:^|\n)data: *\[DONE\]\s*\z/, body) and
             length(Regex.scan(~r/^data: *\[DONE\]\s*$/m, body)) == 1 and
             Enum.all?(events, &(&1["model"] in allowed)) and
             Enum.count(events, &is_map(&1["usage"])) == 1 and
             not Enum.any?(events, &(&1["error"] || &1["code"])) and
             Enum.all?(choices, &(&1["index"] == 0)) and
             (List.last(choices) || %{})["finish_reason"] in ~w(stop length tool_calls) and
             is_integer(input) and input > 0 and is_integer(output) and output > 0 and
             input + output == counts["total_tokens"] and input + output <= endpoint["context"] and
             is_integer(cached) and cached in 0..input and is_integer(reasoning) and
             reasoning in 0..output,
           do: raise("Incomplete or invalid Model Studio usage. The full reservation stays held.")

    {in_rate, out_rate} = rates(endpoint)
    # Both cache hits and reasoning are already included in their respective totals.
    %{
      "input_tokens" => input,
      "uncached_input_tokens" => input - cached,
      "cache_read_input_tokens" => cached,
      "output_tokens" => output,
      "reasoning_tokens" => reasoning,
      "cost_upper_bound_nanos" => input * in_rate + output * out_rate
    }
  end

  defp request!(key, options) do
    transport = Application.get_env(:eab, :http_request, &Req.request/1)

    options =
      options ++
        [
          headers: [{"authorization", "Bearer " <> key}],
          retry: false,
          redirect: false,
          connect_options: [timeout: 10_000]
        ]

    case transport.(options) do
      {:ok, %{status: status} = response} ->
        body =
          case response do
            %{private: %{eab_chunks: chunks}} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
            _ -> Map.get(response, :body)
          end

        if status == 200 do
          Store.scrub(body, key)
        else
          raise Error.from_response(status, body, Map.get(response, :headers), key)
        end

      _ ->
        raise "Model Studio connection failed. The request was not replayed."
    end
  end
end
