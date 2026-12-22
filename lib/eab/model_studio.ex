defmodule Eab.ModelStudio do
  @moduledoc """
  Singapore Model Studio, using Pi's OpenAI Chat Completions transport.
  Discovery and generation use fixed destinations. Pi never receives the key.
  """
  alias Eab.{Activity, Model, Store}
  alias Eab.ModelStudio.Budget

  @host "https://dashscope-intl.aliyuncs.com"
  @url @host <> "/compatible-mode/v1"
  # Singapore International list prices, 2026-12-22, in nano-USD per token.
  # Use the highest tier even for short prompts. Never budget promotional prices.
  @qwen4 ~w(high low xhigh off)
  @qwen38 ~w(xhigh medium low off)
  @switch ~w(on off)
  @models [
    {"qwen4-max", @qwen4, 1500, 4500},
    {"qwen4-35b-a3b", @qwen4, 60, 360},
    {"qwen3.8-max", @qwen38, 2000, 6000},
    {"qwen3.8-max-0902", @qwen38, 2000, 6000},
    {"qwen3.8-flash", @qwen38, 150, 470},
    {"qwen3.8-2.4t-a95b", @qwen38, 2000, 6000},
    {"qwen3.8-27b", @qwen38, 500, 3000},
    {"qwen3.7-max", @switch, 2500, 7500},
    {"qwen3.7-plus", @switch, 1200, 4800},
    {"qwen3.7-flash", @switch, 200, 800},
    {"qwen3.6-plus", @switch, 2000, 6000},
    {"qwen3.6-flash", @qwen38, 1000, 4000},
    {"qwen3.5-plus", @switch, 500, 3000},
    {"qwen3.5-flash", @switch, 100, 400},
    {"qwen3-coder-flash", ["off"], 1600, 9600}
  ]

  def models, do: Enum.map(@models, &elem(&1, 0))

  defp spec!(id) do
    List.keyfind(@models, id, 0) || raise ArgumentError, "Choose a supported Qwen model"
  end

  def efforts(id), do: elem(spec!(id), 1)

  def discover(id, key) do
    {_, efforts, input, output} = spec!(id)
    validate_key!(key)
    url = @host <> "/api/v1/models?language=en-US&service_site=international&model=" <> id
    response = request!(key, method: :get, url: url, receive_timeout: 30_000)

    with %{"success" => true, "output" => %{"models" => [%{"model" => ^id} = row]}} <- response,
         true <- row["inference_provider"] in [nil, "alibaba-cloud-modelstudio", "aliyun-bailian"],
         true <- "function-calling" in (row["features"] || []),
         %{"context_window" => context} when is_integer(context) and context > 0 <-
           row["model_info"] do
      verify_rates!(row["prices"], input, output)

      %{
        "backend" => "model_studio",
        "model" => id,
        "url" => @url,
        "context" => context,
        "profile" => %{
          "billing" => "model_studio",
          "transport" => "chat_completions",
          "region" => "ap-southeast-1",
          "snapshot" => row["equivalent_snapshot"],
          "efforts" => efforts,
          "input_nanos" => input,
          "output_nanos" => output
        },
        "identity" => %{
          "version" => 1,
          "name" => id,
          "source" => "reported_name",
          "quantization" => nil,
          "artifact" => nil,
          "size_bytes" => nil,
          "parameter_count" => nil
        },
        "identity_note" => "Alibaba Cloud Model Studio model ID, Singapore."
      }
    else
      _ ->
        raise "Model Studio did not confirm #{id} with function calling and a context limit in Singapore"
    end
  end

  # Do not silently adopt new prices or unrecognized billing dimensions.
  defp verify_rates!(tiers, input, output) do
    valid =
      is_list(tiers) and tiers != [] and
        Enum.all?(tiers, fn tier ->
          prices = tier["prices"]

          is_list(prices) and Enum.any?(prices, &(&1["type"] == "input_token")) and
            Enum.any?(prices, &(&1["type"] == "output_token")) and
            Enum.all?(prices, fn price ->
              limit =
                case price["type"] do
                  "input_token" -> input
                  "output_token" -> output
                  _ -> nil
                end

              is_integer(limit) and price["price_unit"] == "per million tokens" and
                within_price?(price["price"], limit)
            end)
        end)

    unless valid, do: raise("Unrecognized or increased Model Studio prices. Generation blocked.")
  end

  # Compare decimal strings without rounding a higher quote down.
  defp within_price?(value, limit) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{1,6}(?:\.[0-9]{1,12})?\z/, value) do
      parts = String.split(value, ".")
      numerator = String.to_integer(Enum.join(parts))
      decimals = byte_size(Enum.at(parts, 1, ""))
      numerator > 0 and numerator * 1000 <= limit * Integer.pow(10, decimals)
    else
      false
    end
  end

  defp within_price?(_, _), do: false

  def unchanged!(endpoint, key) do
    assert_endpoint!(endpoint)

    unless endpoint == discover(endpoint["model"], key),
      do: raise("Model Studio model, snapshot or context changed. Reconnect before running.")

    :ok
  end

  defp validate_key!(key) do
    unless is_binary(key) and String.starts_with?(key, "sk-") and byte_size(key) > 3 and
             not String.starts_with?(key, "sk-sp-") and not String.match?(key, ~r/\s/),
           do:
             raise(
               "Enter a Singapore Model Studio API key. Token Plan and Coding Plan keys cannot be used."
             )
  end

  defp assert_endpoint!(endpoint) do
    unless endpoint["backend"] == "model_studio" and endpoint["url"] == @url,
      do: raise("Model Studio keys can only be sent to the Singapore endpoint")
  end

  def settings(endpoint, input) do
    assert_endpoint!(endpoint)
    choices = efforts(endpoint["model"])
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
             not cache_control?([messages, tools]),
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
      {"qwen3-coder-flash", "off"} -> payload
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

  defp cache_control?(map) when is_map(map),
    do: Map.has_key?(map, "cache_control") or Enum.any?(map, fn {_, v} -> cache_control?(v) end)

  defp cache_control?(_), do: false

  # The context window includes the entire prompt and the complete reply.
  # Price every position as output for admission, irrespective of Pi's estimates.
  def maximum(endpoint) do
    {_, _, input, output} = spec!(endpoint["model"])
    endpoint["context"] * max(input, output)
  end

  def check!(endpoint, key) do
    assert_endpoint!(endpoint)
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
            url: @url <> "/chat/completions",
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

    {_, _, in_rate, out_rate} = spec!(endpoint["model"])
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
      {:ok, %{status: 200, private: %{eab_chunks: chunks}}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary() |> Store.redact(key)

      {:ok, %{status: 200, body: body}} ->
        Store.scrub(body, key)

      {:ok, %{status: status}} ->
        raise "Model Studio rejected the request (HTTP #{status}). Check key, model permissions and quotas."

      _ ->
        raise "Model Studio connection failed. The request was not replayed."
    end
  end
end
