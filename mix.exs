defmodule Genchi.MixProject do
  use Mix.Project

  def project do
    [app: :genchi, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [mod: {Genchi.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:bandit, "~> 1.5"},
      {:exqlite, "~> 0.27"},
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"}
    ]
  end
end
