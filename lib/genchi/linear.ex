defmodule Genchi.Linear do
  @moduledoc "Linear issues, their state changes and comments, and how far along each project is."
  require Logger
  alias Genchi.{Actor, Config, DB, Event, HTTP}

  @issues """
  query($since:DateTimeOrDuration!,$after:String){issues(first:25,after:$after,
   filter:{updatedAt:{gte:$since}}){pageInfo{hasNextPage endCursor}
   nodes{id identifier title url createdAt updatedAt state{name type} project{name}
    creator{name} assignee{name} botActor{name}
    history(first:40){nodes{id createdAt fromState{name type} toState{name type} actor{name} botActor{name}}}
    comments(first:40){nodes{id createdAt body user{name} botActor{name}}}}}}
  """

  @progress """
  { projects(first:50){nodes{name progress targetDate url
    projectMilestones(first:20){nodes{name progress targetDate}}}} }
  """

  @doc """
  Matches this workspace's issue ids (ENG-123). Keys come from config, else Linear, else the issues already seen.
  Never a bare [A-Z]+-[0-9]+, which would also match UTF-8 and SHA-256.
  """
  def issue_re(events \\ []) do
    keys =
      with [] <- Config.get("linear")["team_keys"],
           [] <- team_keys(Config.token("LINEAR_API_KEY")) do
        for(%{kind: "issue_created", ref: ref} <- events, do: String.replace(ref, ~r/-\d+$/, ""))
        |> Enum.uniq()
      end

    if keys != [], do: Regex.compile!("\\b(?:#{Enum.map_join(keys, "|", &Regex.escape/1)})-\\d+\\b", "iu")
  end

  defp team_keys(nil), do: []

  defp team_keys(_token) do
    for t <- query("{teams(first:250){nodes{key}}}")["teams"]["nodes"], do: t["key"]
  rescue
    # Linear being down must not stop the others
    _ -> []
  end

  def issue_ids(_text, nil), do: []
  def issue_ids(text, issue_re), do: for([id] <- Regex.scan(issue_re, text || ""), do: String.upcase(id))

  def collect(db, since) do
    collect_progress()

    count =
      HTTP.pages(&HTTP.connection(query(@issues, %{since: since, after: &1})["issues"]))
      |> Stream.chunk_every(25)
      |> Enum.reduce(0, fn issues, n ->
        DB.insert(db, Enum.flat_map(issues, &events/1))
        n + length(issues)
      end)

    Logger.info("linear: #{count} issues updated since #{String.slice(since, 0, 10)}")
  end

  def events(%{"id" => id, "identifier" => ref, "state" => state} = i) do
    created =
      event(
        id <> ":created",
        i["createdAt"],
        "issue_created",
        Actor.linear(i["creator"], i["botActor"]),
        ref,
        %{
          title: i["title"],
          url: i["url"],
          project: i["project"]["name"],
          assignee: i["assignee"]["name"]
        }
      )

    # the current state as a snapshot: a new state is a new row, so the log stays append-only
    seen =
      event("#{id}:state:#{state["name"]}", i["updatedAt"], "issue_state_seen", {"linear", "system"}, ref, %{
        state: state["name"],
        type: state["type"]
      })

    moves =
      for %{"toState" => %{} = to} = h <- i["history"]["nodes"] do
        payload = %{frm: h["fromState"]["name"], to: to["name"], type: to["type"]}
        event(h["id"], h["createdAt"], "issue_state", Actor.linear(h["actor"], h["botActor"]), ref, payload)
      end

    comments =
      for c <- i["comments"]["nodes"] do
        actor = Actor.linear(c["user"], c["botActor"], c["body"])

        event(c["id"], c["createdAt"], "issue_comment", actor, ref, %{
          body_len: String.length(c["body"] || "")
        })
      end

    [created, seen] ++ moves ++ comments
  end

  # % done of each Linear project and project milestone: something a Genchi milestone can be measured by
  defp collect_progress do
    rows =
      for p <- query(@progress)["projects"]["nodes"],
          # Linear counts a project's progress from 0 to 1 but a milestone's from 0 to 100
          {name, pct, due} <-
            [{p["name"], 100 * p["progress"], p["targetDate"]}] ++
              for(
                m <- p["projectMilestones"]["nodes"],
                do: {"#{p["name"]} / #{m["name"]}", m["progress"], m["targetDate"]}
              ) do
        {name, %{pct: Float.round(pct / 1, 1), due: due, url: p["url"]}}
      end

    Config.write_json!("linear_progress.json", Jason.OrderedObject.new(rows))
  end

  defp query(query, variables \\ %{}) do
    HTTP.graphql!("https://api.linear.app/graphql", Config.token("LINEAR_API_KEY"), query, variables)
  end

  defp event(id, ts, kind, {actor, type}, ref, payload) do
    %Event{source: "linear", id: id, ts: ts, kind: kind, actor: actor, type: type, ref: ref, payload: payload}
  end
end
