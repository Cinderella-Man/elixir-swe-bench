defmodule Eab.ModelStudio.Budget do
  @moduledoc """
  One prepaid allowance per controller volume, shared by every run and key.
  Amounts are integer billionths of a US dollar. One dollar per million tokens
  is 1,000 units per token. No part of the balance lives in a run checkpoint.
  """
  alias Eab.{Cache, Store}

  @path "model-studio/budget.json"
  @cent 10_000_000

  # Provision once, separately from boot. Losing a ledger must never reopen spending.
  def initialize!(cents, %DateTime{} = until) when cents in 1..5000 do
    File.mkdir_p!(Path.dirname(Store.path(@path)))

    change(fn ->
      if File.exists?(Store.path(@path)), do: raise("Model Studio budget already exists")
      %{"until" => DateTime.to_unix(until), "limit" => cents * @cent, "spent" => 0, "held" => 0}
    end)
  end

  def status(maximum \\ 1) do
    ledger = read!()

    %{
      remaining: usd(remaining(ledger)),
      held: usd(ledger["held"], :up),
      limit: usd(ledger["limit"]),
      until: DateTime.from_unix!(ledger["until"]) |> Calendar.strftime("%Y-%m-%d %H:%M UTC"),
      error: problem(ledger, maximum)
    }
  rescue
    _ -> %{error: "Missing or invalid Model Studio budget. Generation is disabled."}
  end

  def check!(maximum) when is_integer(maximum) and maximum > 0 do
    if message = problem(read!(), maximum), do: raise(message)
    :ok
  end

  # Write the full upper bound before touching the network. A killed worker,
  # ambiguous failure or incomplete stream leaves its entire reservation in place.
  def charge!(maximum, request) when is_integer(maximum) and maximum > 0 do
    change(fn ->
      ledger = read!()
      if message = problem(ledger, maximum), do: raise(message)
      Map.update!(ledger, "held", &(&1 + maximum))
    end)

    {result, cost} = request.()
    unless is_integer(cost) and cost in 1..maximum, do: raise("Invalid Model Studio cost")

    change(fn ->
      ledger = read!()
      if ledger["held"] < maximum, do: raise("Missing Model Studio reservation")
      %{ledger | "spent" => ledger["spent"] + cost, "held" => ledger["held"] - maximum}
    end)

    result
  end

  defp read! do
    with %{"limit" => cap, "spent" => spent, "held" => held, "until" => expiry} = ledger <-
           Store.read(@path),
         true <- is_integer(cap) and cap in 1..(5000 * @cent),
         true <- is_integer(spent) and spent in 0..cap,
         true <- is_integer(held) and held in 0..(cap - spent),
         {:ok, _} <- DateTime.from_unix(expiry) do
      ledger
    else
      _ -> raise "Missing or invalid Model Studio budget. Generation is disabled."
    end
  end

  defp problem(ledger, maximum) do
    cond do
      System.system_time(:second) >= ledger["until"] ->
        "The Model Studio spending window has closed."

      remaining(ledger) < maximum ->
        "Model Studio budget cannot cover the next call (#{usd(maximum, :up)} required, #{usd(remaining(ledger))} available)."

      true ->
        nil
    end
  end

  defp remaining(ledger), do: ledger["limit"] - ledger["spent"] - ledger["held"]

  def usd(amount, round \\ :down) do
    cents = div(amount + if(round == :up, do: @cent - 1, else: 0), @cent)
    "$#{div(cents, 100)}.#{String.pad_leading(to_string(rem(cents, 100)), 2, "0")}"
  end

  # The controller lock serializes concurrent attempts. The exclusive directory
  # also fails closed if a second controller tries to update the same volume.
  defp change(update) do
    :ok =
      Cache.locked(__MODULE__, fn ->
        path = Store.path(@path)
        lock = path <> ".lock"
        File.mkdir!(lock)

        try do
          ledger = update.()
          temp = Path.join(lock, "next")
          File.write!(temp, Jason.encode!(ledger), [:sync])
          File.chmod!(temp, 0o600)
          File.rename!(temp, path)

          {:ok, dir} =
            :file.open(String.to_charlist(Path.dirname(path)), [:read, :raw, :directory])

          try do
            :ok = :file.sync(dir)
          after
            :file.close(dir)
          end
        after
          File.rmdir!(lock)
        end
      end)
  end
end
