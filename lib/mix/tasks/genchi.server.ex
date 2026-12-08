defmodule Mix.Tasks.Genchi.Server do
  @shortdoc "Serves the board, collecting on a schedule"
  @moduledoc "#{@shortdoc}.\n\n    mix genchi.server"
  use Mix.Task

  @impl true
  def run(_args) do
    Genchi.Config.load_env()
    serve(Genchi.Config.get("server"))
  end

  def serve(%{"host" => host, "port" => port} = server) do
    Application.put_env(:genchi, :serve, server)
    Mix.Task.run("app.start")

    Mix.shell().info(
      "http://#{if host in ["::", "0.0.0.0", "127.0.0.1"], do: "localhost", else: host}:#{port}/"
    )

    unless Code.ensure_loaded?(IEx) and IEx.started?(), do: Process.sleep(:infinity)
  end
end
