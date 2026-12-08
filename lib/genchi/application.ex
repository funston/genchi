defmodule Genchi.Application do
  @moduledoc "Starts the board and its collector, but only under `mix genchi.server` or `mix genchi.demo`."
  use Application

  @impl true
  def start(_type, _args) do
    children = children(Application.get_env(:genchi, :serve))
    Supervisor.start_link(children, strategy: :one_for_one, name: Genchi.Supervisor)
  end

  defp children(nil), do: []

  defp children(%{"host" => host, "port" => port}) do
    [Genchi.Store, {Task.Supervisor, name: Genchi.Tasks}, Genchi.Collector, Genchi.Web.child(host, port)]
  end
end
