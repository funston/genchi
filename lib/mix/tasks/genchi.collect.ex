defmodule Mix.Tasks.Genchi.Collect do
  @shortdoc "Collects from GitHub, Linear and Slack once, then exports data.json"
  @moduledoc """
  #{@shortdoc}.

      mix genchi.collect [--days 30] [--only github,linear,slack]

  `--only none` just exports again.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [days: :integer, only: :string])
    Mix.Task.run("app.start")
    Genchi.Config.load_env()

    only =
      case opts[:only] do
        nil -> Genchi.Collector.sources()
        "none" -> []
        list -> String.split(list, ",")
      end

    if only -- Genchi.Collector.sources() != [],
      do: Mix.raise("--only takes none, or any of github,linear,slack")

    Genchi.Collector.run(only, opts[:days] || Genchi.Config.get("window_days"))
  end
end
