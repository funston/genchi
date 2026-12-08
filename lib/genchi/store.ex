defmodule Genchi.Store do
  @moduledoc """
  Milestones and verdicts: what people save from the board. One process does all the writing, so saves can't interleave.
  """
  use GenServer
  alias Genchi.Config

  @fields ~w(id goal owner due repos linear keywords measure edited_by edited_at created)
  @verdict ~w(key ref sha verdict evidence by)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Saves only if `rev` is the current one, so two editors can't silently overwrite each other.
  The old version is kept in milestones.history.jsonl.
  """
  def save_milestones(body) do
    with :ok <- check_milestones(body),
         do: GenServer.call(__MODULE__, {:milestones, body["rev"], body["milestones"]})
  end

  @doc "Adds a verdict. Verdicts are never edited: the last one on a key wins."
  def add_verdict(body) do
    with {:ok, verdict} <- check_verdict(body), do: GenServer.call(__MODULE__, {:verdict, verdict})
  end

  # every board reads the saved file: only accept the shape the board writes

  defp check_milestones(%{"rev" => rev, "milestones" => ms})
       when is_integer(rev) and is_list(ms) and length(ms) <= 200 do
    if Enum.all?(ms, &milestone?/1),
      do: :ok,
      else: {:error, "each milestone needs a goal and only known fields"}
  end

  defp check_milestones(_body), do: {:error, ~s(need {"rev": int, "milestones": [...]})}

  defp milestone?(%{"goal" => goal} = m),
    do: is_binary(goal) and String.trim(goal) != "" and Map.keys(m) -- @fields == []

  defp milestone?(_), do: false

  defp check_verdict(body) when is_map(body) do
    values = Map.new(@verdict, &{&1, body[&1] || ""})

    cond do
      Map.keys(body) -- @verdict != [] ->
        {:error, "unknown fields"}

      Enum.any?(values, fn {_, v} -> not is_binary(v) or String.length(v) > 2000 end) ->
        {:error, "fields must be text, at most 2000 characters"}

      true ->
        values |> Map.new(fn {k, v} -> {k, String.trim(v)} end) |> complete_verdict()
    end
  end

  defp check_verdict(_body), do: {:error, "unknown fields"}

  defp complete_verdict(%{"verdict" => verdict}) when verdict not in ["verified", "broken", "unknown"] do
    {:error, "verdict must be verified, broken or unknown"}
  end

  defp complete_verdict(v) do
    if Enum.any?(~w(key ref by evidence), &(v[&1] == "")) do
      {:error, "a verdict needs a name and the evidence for it"}
    else
      {:ok, Map.put(v, "at", DateTime.utc_now() |> DateTime.truncate(:second))}
    end
  end

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:milestones, rev, milestones}, _from, state) do
    current = Map.merge(%{"rev" => 0, "milestones" => []}, Config.read_json("milestones.json"))

    if rev == current["rev"] do
      File.write!(Config.path("milestones.history.jsonl"), [Jason.encode!(current), "\n"], [:append])
      new = %{"rev" => rev + 1, "milestones" => milestones}
      Config.write_json!("milestones.json", new, pretty: true)
      {:reply, {:ok, new}, state}
    else
      {:reply, {:conflict, current}, state}
    end
  end

  def handle_call({:verdict, verdict}, _from, state) do
    current = Config.read_json("verdicts.json")
    new = Map.put(current, "verdicts", (current["verdicts"] || []) ++ [verdict])
    Config.write_json!("verdicts.json", new, pretty: true)
    {:reply, {:ok, new}, state}
  end
end
