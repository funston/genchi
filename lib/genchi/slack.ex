defmodule Genchi.Slack do
  @moduledoc "Messages and replies in public channels. A user token reads them all, a bot token only those it was invited to."
  require Logger
  alias Genchi.{Actor, Config, DB, Event, HTTP}

  def collect(db, since, issue_re) do
    members = Map.new(pages("users.list", "members"), &{&1["id"], &1})
    names = Map.new(members, fn {id, u} -> {id, name(u)} end)
    # resolves <@U..> mentions and permalinks at export
    Config.write_json!("slack_meta.json", %{url: call("auth.test")["url"] || "", users: names})

    {:ok, at, _} = DateTime.from_iso8601(since)
    oldest = DateTime.to_unix(at)

    skipped =
      pages("conversations.list", "channels", types: "public_channel", exclude_archived: "true")
      |> Task.async_stream(&{&1, messages(&1, oldest)},
        max_concurrency: 3,
        timeout: :infinity,
        ordered: false
      )
      |> Enum.flat_map(fn
        {:ok, {ch, :not_in_channel}} ->
          [ch["name"]]

        {:ok, {ch, {:error, message}}} ->
          Logger.warning("  ##{ch["name"]}: SKIPPED (#{message})")
          []

        {:ok, {ch, messages}} ->
          DB.insert(db, Enum.map(messages, &event(&1, ch, members, issue_re)))
          Logger.info("  ##{ch["name"]}: #{length(messages)} messages")
          []
      end)

    if skipped != [] do
      Logger.info(
        "slack: #{length(skipped)} public channels not readable with this token " <>
          "(a bot token needs an invite; a user token reads all): #{skipped |> Enum.take(20) |> Enum.join(", ")}"
      )
    end
  end

  defp messages(%{"id" => id}, oldest) do
    for m <- pages("conversations.history", "messages", channel: id, oldest: oldest),
        x <- [m | replies(m, id)],
        do: x
  rescue
    e ->
      if Exception.message(e) =~ "not_in_channel", do: :not_in_channel, else: {:error, Exception.message(e)}
  end

  defp replies(%{"reply_count" => n, "ts" => ts}, channel) when n > 0 do
    pages("conversations.replies", "messages", channel: channel, ts: ts) |> Enum.reject(&(&1["ts"] == ts))
  end

  defp replies(_message, _channel), do: []

  def event(m, channel, members, issue_re) do
    {actor, type} = actor(m, members)

    %Event{
      source: "slack",
      id: "#{channel["id"]}:#{m["ts"]}",
      ts: timestamp(m["ts"]),
      kind: "message",
      actor: actor,
      type: type,
      ref: "#" <> channel["name"],
      payload: %{
        text: m["text"] || "",
        thread: m["thread_ts"],
        linear: Genchi.Linear.issue_ids(m["text"], issue_re) |> Enum.uniq() |> Enum.sort()
      }
    }
  end

  defp actor(m, members) do
    if m["bot_id"] || m["subtype"] == "bot_message" do
      name = m["username"] || m["bot_profile"]["name"] || m["bot_id"]
      {name, Actor.bot_type(name)}
    else
      case members[m["user"]] do
        nil -> {m["user"], "human"}
        user -> {name(user), if(user["is_bot"], do: "bot", else: "human")}
      end
    end
  end

  defp name(%{"real_name" => name}) when name not in [nil, ""], do: name
  defp name(%{"name" => name}), do: name

  @doc "Slack's \"1796067275.356000\" as an ISO time."
  def timestamp(ts) do
    [seconds, micros] = String.split(ts, ".")

    (seconds <> String.pad_trailing(micros, 6, "0"))
    |> String.to_integer()
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  end

  defp pages(method, key, params \\ []) do
    HTTP.pages(fn cursor ->
      body = call(method, [limit: 200] ++ params ++ if(cursor, do: [cursor: cursor], else: []))
      next = body["response_metadata"]["next_cursor"]
      {body[key], if(next != "", do: next)}
    end)
  end

  defp call(method, params \\ []) do
    auth = [authorization: "Bearer " <> Config.token("SLACK_BOT_TOKEN")]

    case HTTP.get!("https://slack.com/api/" <> method, params: params, headers: auth) do
      %{"ok" => true} = body -> body
      %{"error" => error} -> raise HTTP.Error, message: "#{method}: #{error}"
    end
  end
end
