defmodule Genchi.HTTP do
  @moduledoc "JSON over HTTP, waiting out rate limits and brief outages."
  require Logger

  defmodule Error do
    defexception [:status, :message]
  end

  def get!(url, opts), do: request!([method: :get, url: url] ++ opts)

  @doc "A GraphQL call; returns its data or raises."
  def graphql!(url, token, query, variables) do
    body =
      request!(
        method: :post,
        url: url,
        headers: [authorization: token],
        json: %{query: query, variables: variables}
      )

    case body do
      %{"errors" => [%{"message" => message} | _]} -> raise Error, message: message
      %{"data" => data} -> data
    end
  end

  @doc """
  Walks a paged query as one lazy stream: `fetch.(cursor)` returns `{items, next_cursor}`, with nil after the last page.
  Pages are only fetched as they are needed, so `Enum.take_while/2` stops the requests too.
  """
  def pages(fetch) do
    Stream.unfold(:first, fn
      nil -> nil
      :first -> fetch.(nil)
      cursor -> fetch.(cursor)
    end)
    |> Stream.flat_map(& &1)
  end

  @doc "The `{items, next_cursor}` of a GraphQL connection."
  def connection(%{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => more?, "endCursor" => cursor}}) do
    {nodes, if(more?, do: cursor)}
  end

  defp request!(opts) do
    [receive_timeout: 90_000, retry: &retry/2, max_retries: 10, retry_log_level: false]
    |> Keyword.merge(opts)
    |> Req.request!()
    |> case do
      %{status: 200, body: body} -> body
      %{status: status} -> raise Error, status: status, message: "http #{status}"
    end
  end

  defp retry(_req, %Req.Response{status: 403} = resp) do
    # GitHub's rate limits arrive as 403; a plain "forbidden" does too, and waiting won't fix that one
    if Req.Response.get_header(resp, "retry-after") != [] or inspect(resp.body) =~ "rate limit",
      do: wait(resp)
  end

  defp retry(_req, %Req.Response{status: status} = resp) when status in [429, 502, 503, 504], do: wait(resp)
  defp retry(_req, %Req.Response{}), do: false
  defp retry(req, _exception), do: {:delay, backoff(req)}

  defp wait(resp) do
    seconds =
      case Req.Response.get_header(resp, "retry-after") do
        [value | _] -> value |> Integer.parse() |> then(&if(&1 == :error, do: 10, else: elem(&1, 0)))
        [] -> 20
      end

    Logger.info("  http #{resp.status}, retry in #{seconds}s")
    {:delay, seconds * 1000 + :rand.uniform(1000)}
  end

  defp backoff(req), do: 2000 * Integer.pow(2, Req.Request.get_private(req, :req_retry_count, 0))
end
