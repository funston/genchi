defmodule Genchi.Web do
  @moduledoc """
  Serves the board and lets it save milestones and verdicts.

  There is no login: anyone who can reach the port can read the board and save to it, so keep it on a private network.

    * GET  / (the board), /data.json, /milestones.json, /verdicts.json. Nothing else is served.
    * PUT  /milestones.json  {"rev": n, "milestones": [...]}; 409 if n is not the current rev
    * POST /verdicts.json    one verdict {key, ref, sha, verdict, evidence, by}
  """
  use Plug.Router
  alias Genchi.{Config, Store}

  plug(:no_store)
  plug(Plug.Head)
  plug(:match)
  plug(:dispatch)

  def child(host, port) do
    {:ok, ip} = host |> String.to_charlist() |> :inet.parse_address()
    # "::" answers IPv4 too, whatever the system default
    dual = if tuple_size(ip) == 8, do: [ipv6_v6only: false], else: []
    {Bandit, plug: __MODULE__, ip: ip, port: port, thousand_island_options: [transport_options: dual]}
  end

  # an allow-list: the database, config and tokens can never be fetched
  get("/", do: board(conn))
  get("/index.html", do: board(conn))
  get("/board.html", do: board(conn))
  get("/data.json", do: data(conn, "data.json"))
  get("/milestones.json", do: data(conn, "milestones.json"))
  get("/verdicts.json", do: data(conn, "verdicts.json"))

  put "/milestones.json" do
    save(conn, 512 * 1024, &Store.save_milestones/1)
  end

  post "/verdicts.json" do
    # requiring JSON makes a browser preflight cross-site posts, which this server never allows
    if json?(conn),
      do: save(conn, 64 * 1024, &Store.add_verdict/1),
      else: json(conn, 404, %{error: "only JSON to /verdicts.json"})
  end

  match _ do
    json(conn, 404, %{error: "not found"})
  end

  defp save(conn, limit, fun) do
    with {:ok, text, conn} <- read_body(conn, length: limit),
         {:json, {:ok, body}} <- {:json, Jason.decode(text)} do
      case fun.(body) do
        {:ok, saved} -> json(conn, 200, saved)
        {:conflict, current} -> json(conn, 409, %{error: "someone else saved first", current: current})
        {:error, message} -> json(conn, 400, %{error: message})
      end
    else
      {:more, _, conn} -> json(conn, 413, %{error: "too large"})
      {:json, {:error, _}} -> json(conn, 400, %{error: "not JSON"})
      {:error, _} -> json(conn, 400, %{error: "could not read the request"})
    end
  end

  defp json?(conn) do
    case get_req_header(conn, "content-type") do
      [type | _] ->
        type |> String.split(";") |> hd() |> String.trim() |> String.downcase() == "application/json"

      [] ->
        false
    end
  end

  defp board(conn), do: file(conn, "text/html", Path.join(Config.root(), "board.html"))
  defp data(conn, name), do: file(conn, "application/json", Config.path(name))

  defp file(conn, type, path) do
    if File.regular?(path),
      do: conn |> put_resp_content_type(type) |> send_file(200, path),
      else: json(conn, 404, %{error: "not found"})
  end

  defp json(conn, status, data),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(data))

  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")
end
