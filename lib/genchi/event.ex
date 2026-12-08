defmodule Genchi.Event do
  @moduledoc "Something that happened in GitHub, Linear or Slack. `id` is unique within its source."
  @enforce_keys [:source, :id, :ts, :kind, :actor, :type, :ref]
  defstruct [:source, :id, :ts, :kind, :actor, :type, :ref, payload: %{}]
end
