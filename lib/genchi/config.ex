defmodule Genchi.Config do
  @moduledoc """
  Settings: config.default.json, overridden by config.json (yours, not in git). See README.md for every key.

    * `GENCHI_CONFIG`: your config file (default: config.json)
    * `GENCHI_HOME`: where data is kept (default: data/)

  Tokens come from the environment, or from a .env file (KEY=value lines).
  """

  # their keys are names you choose, so they are not checked
  @free ["people", "projects"]

  def get(key), do: Map.fetch!(all(), key)

  def all do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> tap(load!(config_path()), &:persistent_term.put(__MODULE__, &1))
      config -> config
    end
  end

  @doc "Forgets the settings, so they are read again."
  def reload do
    :persistent_term.erase(__MODULE__)
    :persistent_term.erase({__MODULE__, :aliases})
  end

  def root, do: File.cwd!()
  def home, do: Path.expand(System.get_env("GENCHI_HOME") || "data", root())
  def path(name), do: Path.join(home(), name)
  def config_path, do: Path.expand(System.get_env("GENCHI_CONFIG") || "config.json", root())

  @doc "A JSON file from the data folder, or an empty map."
  def read_json(name, opts \\ []) do
    case File.read(path(name)) do
      {:ok, text} -> Jason.decode!(text, opts)
      {:error, :enoent} -> %{}
    end
  end

  @doc "Writes JSON through a temporary file, so a reader never sees half of one."
  def write_json!(name, data, opts \\ []) do
    File.mkdir_p!(home())
    tmp = path(name <> ".tmp")
    File.write!(tmp, Jason.encode_to_iodata!(data, opts))
    File.rename!(tmp, path(name))
  end

  def load!(path) do
    base = root() |> Path.join("config.default.json") |> File.read!() |> Jason.decode!()

    case File.read(path) do
      {:ok, text} -> merge(base, Jason.decode!(text), "")
      {:error, :enoent} -> base
    end
    # the first matching project wins, so their order in the file matters
    |> Map.update!("projects", &in_file_order(&1, path))
  rescue
    e in [ArgumentError, Jason.DecodeError] -> reraise "#{path}: #{Exception.message(e)}", __STACKTRACE__
  end

  defp in_file_order(projects, _path) when projects == %{}, do: []

  defp in_file_order(projects, path) do
    ordered = path |> File.read!() |> Jason.decode!(objects: :ordered_objects)
    for {name, _} <- ordered["projects"], do: {name, projects[name]}
  end

  @doc "`base` with `over`'s values on top: objects merge, everything else replaces. A key `base` lacks is a typo."
  def merge(base, over, where \\ "") do
    for {key, value} <- over, not String.starts_with?(key, "_"), reduce: base do
      acc ->
        default =
          case base do
            %{^key => default} ->
              default

            _ ->
              raise ArgumentError,
                    "unknown setting \"#{where}#{key}\" (known: #{Enum.join(Map.keys(base), ", ")})"
          end

        unless same_type?(default, value) do
          raise ArgumentError, "\"#{where}#{key}\" should look like #{Jason.encode!(default)}"
        end

        merged =
          if is_map(value) and key not in @free, do: merge(default, value, "#{where}#{key}."), else: value

        Map.put(acc, key, merged)
    end
  end

  defp same_type?(a, b) when is_number(a), do: is_number(b)
  defp same_type?(a, b) when is_boolean(a), do: is_boolean(b)
  defp same_type?(a, b) when is_binary(a), do: is_binary(b)
  defp same_type?(a, b) when is_list(a), do: is_list(b)
  defp same_type?(a, b) when is_map(a), do: is_map(b)

  @doc "Tokens from .env, unless the environment already has them."
  def load_env(path \\ Path.join(root(), ".env")) do
    with {:ok, text} <- File.read(path) do
      for line <- String.split(text, "\n"),
          [key, value] <- [
            line |> String.trim() |> String.replace_prefix("export ", "") |> String.split("=", parts: 2)
          ],
          key = String.trim(key),
          not String.starts_with?(key, "#"),
          System.get_env(key) in [nil, ""] do
        System.put_env(key, value |> String.trim() |> String.trim("\"") |> String.trim("'"))
      end
    end

    :ok
  end

  @doc "A token from the environment, or nil."
  def token(name), do: with("" <- System.get_env(name), do: nil)

  @doc "The person behind any of their names. Unlisted names are themselves."
  def person(name) do
    Map.get(aliases(), String.downcase(name || ""), name)
  end

  defp aliases do
    case :persistent_term.get({__MODULE__, :aliases}, nil) do
      nil ->
        map =
          for {person, names} <- get("people"),
              name <- [person | names],
              into: %{},
              do: {String.downcase(name), person}

        tap(map, &:persistent_term.put({__MODULE__, :aliases}, &1))

      map ->
        map
    end
  end
end
