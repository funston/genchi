defmodule Genchi.Actor do
  @moduledoc "Who did something: `{name, type}`, where type is human, agent, bot or unknown."
  alias Genchi.Config

  def github(user, text \\ "")
  def github(nil, _text), do: {"ghost", "unknown"}

  def github(%{"login" => login} = user, text) do
    if user["__typename"] == "Bot" or String.ends_with?(login, "[bot]") do
      {login, bot_type(login)}
    else
      {login, human_type(text)}
    end
  end

  def linear(user, bot, text \\ "")
  def linear(_user, %{"name" => name}, _text), do: {name, bot_type(name)}
  def linear(nil, nil, _text), do: {"unknown", "unknown"}
  def linear(%{"name" => name}, nil, text), do: {name, human_type(text)}

  @doc "An automated account: one of the coding agents, or any other bot."
  def bot_type(name) do
    name = String.downcase(name || "")

    if Enum.any?(Config.get("agents")["names"], &String.contains?(name, String.downcase(&1))),
      do: "agent",
      else: "bot"
  end

  # a person's account, unless the text carries an agent's signature
  defp human_type(text) do
    if Enum.any?(patterns(), &Regex.match?(&1, text || "")), do: "agent", else: "human"
  end

  defp patterns, do: Enum.map(Config.get("agents")["text"], &Regex.compile!(&1, "iu"))

  @doc "Bots are not people."
  def person?(name), do: name not in [nil, "", "ghost"] and not (name =~ ~r/bot\b|\[bot\]/iu)
end
