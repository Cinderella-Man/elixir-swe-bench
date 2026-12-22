defmodule Eab.ModelStudio.Catalog do
  @moduledoc """
  Reviewed text and function-calling candidates by deployment scope.
  Rates are nano-USD per token at the highest non-promotional price tier.
  Source: https://www.alibabacloud.com/help/en/model-studio/model-pricing (2026-12-22).
  Live model metadata must still confirm availability, capabilities and pricing.
  """

  @qwen4 ~w(high low xhigh off)
  @qwen38 ~w(xhigh medium low off)
  @switch ~w(on off)
  @deepseek ~w(high low max off)
  @singapore [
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

  @global [
    {"qwen4-max", @qwen4, 1413, 4240},
    {"qwen4-35b-a3b", @qwen4, 57, 339},
    {"qwen3.8-max", @qwen38, 1650, 4951},
    {"qwen3.8-max-0902", @qwen38, 1650, 4951},
    {"qwen3.8-flash", @qwen38, 113, 382},
    {"qwen3.8-omni-flash", @qwen38, 113, 382},
    {"qwen3.7-max", @switch, 1650, 4951},
    {"qwen3.7-max-2026-06-08", @switch, 1650, 4951},
    {"qwen3.7-max-2026-05-20", @switch, 1650, 4951},
    {"qwen3.7-plus", @switch, 826, 3301},
    {"qwen3.7-plus-2026-05-26", @switch, 826, 3301},
    {"qwen3.7-flash", @switch, 165, 660},
    {"qwen3.7-flash-2026-07-15", @switch, 165, 660},
    {"qwen3.6-plus", @switch, 1101, 6602},
    {"qwen3.6-plus-2026-04-02", @switch, 1101, 6602},
    {"qwen3.6-flash", @qwen38, 660, 3961},
    {"qwen3.6-flash-2026-04-16", @switch, 660, 3961},
    {"qwen3.6-35b-a3b", @switch, 248, 1485},
    {"qwen3.5-plus", @switch, 573, 3440},
    {"qwen3.5-plus-2026-02-15", @switch, 573, 3440},
    {"qwen3.5-flash", @switch, 172, 1720},
    {"qwen3.5-flash-2026-02-23", @switch, 172, 1720},
    {"qwen3.5-397b-a17b", @switch, 430, 2580},
    {"qwen3.5-122b-a10b", @switch, 287, 2294},
    {"qwen3.5-27b", @switch, 258, 2064},
    {"qwen3.5-35b-a3b", @switch, 229, 1835},
    {"qwen-plus", @switch, 689, 9175},
    {"qwen-plus-2025-12-01", @switch, 689, 9175},
    {"qwen-flash", @switch, 173, 1721},
    {"qwen-flash-2025-07-28", @switch, 173, 1721},
    {"qwen3-vl-plus", @switch, 430, 4301},
    {"qwen3-coder-flash", ["off"], 717, 3584},
    {"qwen3-coder-flash-2025-07-28", ["off"], 717, 3584},
    {"deepseek-v4.1-flash", @deepseek, 283, 1131},
    {"deepseek-v4.1-flash-1017", @deepseek, 283, 1131},
    {"deepseek-v4.1-flash-1214", @deepseek, 283, 1131},
    {"deepseek-v4-pro", ~w(high max off), 1650, 3301},
    {"deepseek-v4-pro-0813", @deepseek, 1272, 3816},
    {"deepseek-v4-flash-0731", @deepseek, 424, 1272},
    {"kimi-k3.1-pro", ~w(max high medium low off), 1837, 9611},
    {"kimi-k3", ~w(max high low off), 2827, 14133},
    {"kimi-k2.7-code", ["on"], 894, 3713},
    {"kimi-k2.5", @switch, 574, 3011},
    {"glm-5.4", ~w(max high low), 1131, 3957},
    {"glm-5.3", ~w(max high low), 1131, 3957},
    {"glm-5.2", ~w(high max off), 1100, 3851},
    {"glm-5.1", ~w(high max off), 1100, 3851}
  ]

  @eu [
    {"qwen3.8-flash", @qwen38, 150, 470},
    {"qwen3.5-flash", @switch, 100, 400},
    {"qwen3.5-flash-2026-02-23", @switch, 100, 400},
    {"qwen-plus", @switch, 1200, 12000},
    {"qwen-plus-2025-12-01", @switch, 1200, 12000},
    {"qwen3-vl-plus", @switch, 600, 4800}
  ]

  defp entries("international"), do: @singapore
  defp entries("global"), do: @global
  defp entries("european-union"), do: @eu
  defp entries(_), do: raise(ArgumentError, "Choose a supported Model Studio deployment")

  def models(site), do: Enum.map(entries(site), &elem(&1, 0))

  def spec!(site, id) do
    List.keyfind(entries(site), id, 0) ||
      raise ArgumentError, "Choose a model offered in this Model Studio deployment"
  end

  # service_site filters catalog results. The actual deployment is fixed by
  # the workspace, so a wrong selector must never lower a Frankfurt reservation.
  def ceilings(site, id) do
    {_, _, input, output} = spec!(site, id)

    other =
      case site do
        "global" -> @eu
        "european-union" -> @global
        "international" -> []
      end

    case List.keyfind(other, id, 0) do
      nil -> {input, output}
      {_, _, i, o} -> {max(input, i), max(output, o)}
    end
  end
end
