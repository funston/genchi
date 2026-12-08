defmodule Genchi.Collector do
  @moduledoc """
  Reads GitHub, Linear and Slack into the event log, then exports data.json for the board.
  Under the server it does so every `collect_minutes`; a run that crashes is logged and the next one still happens.
  """
  use GenServer
  require Logger
  alias Genchi.{Config, DB, Export, GitHub, Linear, Slack}

  @sources %{"github" => "GITHUB_TOKEN", "linear" => "LINEAR_API_KEY", "slack" => "SLACK_BOT_TOKEN"}

  def sources, do: Map.keys(@sources)

  @doc "Collects from `only` those sources that have a token, then exports."
  def run(only \\ sources(), window \\ Config.get("window_days")) do
    now = DateTime.utc_now()
    days = fn n -> now |> DateTime.add(-n, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M:%SZ") end
    fetch_since = days.(max(window, Config.get("active_days")))

    DB.with_db(fn db ->
      issue_re = Linear.issue_re(DB.events(db))

      for source <- ["github", "linear", "slack"],
          source in only,
          do: collect(source, db, fetch_since, issue_re)

      Export.run(DB.events(db), days.(window), days.(Config.get("active_days")), issue_re)
    end)
  end

  # one source being down must not cost us the others
  defp collect(source, db, since, issue_re) do
    if Config.token(@sources[source]) do
      case source do
        "github" -> GitHub.collect(db, since, issue_re)
        "linear" -> Linear.collect(db, since)
        "slack" -> Slack.collect(db, since, issue_re)
      end
    else
      Logger.info("#{source}: skipped (no #{@sources[source]})")
    end
  rescue
    e -> Logger.error("#{source}: FAILED (#{Exception.message(e)})")
  end

  # ---- the schedule

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    minutes = Config.get("collect_minutes")

    if minutes > 0 and not Config.get("demo") do
      every = round(minutes * 60_000)
      Process.send_after(self(), :collect, max(0, every - age()))
      {:ok, every}
    else
      :ignore
    end
  end

  # a restart shouldn't collect again if the data is still fresh
  defp age do
    mtime =
      case File.stat(Config.path("data.json"), time: :posix) do
        {:ok, stat} -> stat.mtime
        {:error, _} -> 0
      end

    (System.os_time(:second) - mtime) * 1000
  end

  @impl true
  def handle_info(:collect, every) do
    Task.Supervisor.async_nolink(Genchi.Tasks, fn -> run() end)
    {:noreply, every}
  end

  def handle_info({ref, _result}, every) do
    Process.demonitor(ref, [:flush])
    again(every)
  end

  def handle_info({:DOWN, _ref, :process, _pid, reason}, every) do
    Logger.error("collector crashed: #{Exception.format_exit(reason)}")
    again(every)
  end

  defp again(every) do
    Process.send_after(self(), :collect, every)
    {:noreply, every}
  end
end
