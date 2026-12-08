defmodule Mix.Tasks.Genchi.Demo do
  @shortdoc "Serves a made-up team, to try the board without any accounts"
  @moduledoc """
  #{@shortdoc}.

      mix genchi.demo [--seed N] [--host 127.0.0.1] [--port 8766] [--no-serve]
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _} =
      OptionParser.parse!(args, strict: [seed: :integer, host: :string, port: :integer, serve: :boolean])

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:exqlite)
    seed = opts[:seed] || Enum.random(0..999_999)
    Mix.shell().info("seed #{seed}")
    Genchi.Demo.build(Path.join(Genchi.Config.root(), "demo"), seed)

    if Keyword.get(opts, :serve, true) do
      host = opts[:host] || Genchi.Config.get("server")["host"]
      Mix.Tasks.Genchi.Server.serve(%{"host" => host, "port" => opts[:port] || 8766})
    end
  end
end
