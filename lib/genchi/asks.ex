defmodule Genchi.Asks do
  @moduledoc """
  Everything currently waiting on a person. The board ranks them and matches them to milestones.
  One row per (person, item): [src, person, verb, ref, title, url, since, weight, flags, repo, linear project, sha].
  """
  alias Genchi.{Actor, Config, Export}

  def build(events, prs, issues, commit_list, active) do
    cutoff =
      DateTime.utc_now()
      |> DateTime.add(-Config.get("ask_days"), :day)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    recent = Enum.filter(events, &(&1.ts >= cutoff))
    w = Config.get("attention")

    (prs(prs, commit_list, active, w) ++
       issues(issues, w) ++ commits(recent, active, w) ++ mentions(recent, w))
    |> Enum.filter(fn [_, person | _] -> Actor.person?(person) end)
  end

  defp prs(prs, commit_list, active, w) do
    # repo -> people who committed to it in the window
    peers =
      commit_list
      |> Enum.group_by(&Enum.at(&1, 1), &Enum.at(&1, 2))
      |> Map.new(fn {r, who} -> {r, who |> Enum.uniq() |> Enum.sort()} end)

    for pr <- prs,
        !pr.merged and !pr.closed and pr.repo in active,
        row <- pr_rows(pr, peers[pr.repo] || [], w),
        do: row
  end

  defp pr_rows(pr, peers, w) do
    agent? = pr.author_type == "agent"

    flags =
      if(pr.checks == "FAILURE", do: ["checks failing"], else: []) ++
        if(agent?, do: ["agent wrote it"], else: [])

    ask = fn person, verb, weight ->
      ["pr", person, verb, pr.ref, pr.title, pr.url, pr.opened, weight, flags, pr.repo, nil, pr[:sha]]
    end

    own = ask.(pr.author_person, if(agent?, do: "verify", else: "land"), w["own_pr"])
    reviewers = if pr.first_review, do: [], else: List.delete(peers, pr.author_person)
    [own | Enum.map(reviewers, &ask.(&1, "review", w["peer_pr"]))]
  end

  defp issues(issues, w) do
    for %{type: type, assignee: who} = i <- issues, who && type in ["started", "unstarted"] do
      {verb, weight} =
        if type == "started",
          do: {"move or close", w["issue_started"]},
          else: {"start or drop", w["issue_unstarted"]}

      [
        "linear",
        who,
        verb,
        i.ref,
        i.title,
        i.url,
        i[:updated] || i.created,
        weight,
        [],
        i.project,
        i.linear_project,
        nil
      ]
    end
  end

  # Agent commits pushed straight to the default branch: nothing ever asked anyone to check them, so the person whose
  # agent pushed them gets one ask per repo.
  defp commits(recent, active, w) do
    # the last verdict on each item wins
    verdicts = Map.new(Config.read_json("verdicts.json")["verdicts"] || [], &{&1["key"], &1})
    pushed = for %{kind: "direct_commit", type: "agent"} = e <- recent, Export.repo(e.ref) in active, do: e

    for {{person, ref}, commits} <- Enum.group_by(pushed, &{Config.person(&1.actor), &1.ref}),
        [first | _] = left <- [unverified(commits, verdicts["#{ref}:#{person}"])] do
      [repo, branch] = String.split(ref, "@", parts: 2)
      n = length(left)
      commits = "commit" <> if(n > 1, do: "s", else: "")
      url = "#{Export.web()}/#{Config.get("github")["org"]}/#{repo}/commits/#{branch}"
      title = "#{n} agent #{commits} pushed to #{branch} with no PR"
      flags = ["agent wrote it", "no PR", "#{n} #{commits}"]

      [
        "commit",
        person,
        "verify",
        ref,
        title,
        url,
        first.ts,
        w["agent_commits"],
        flags,
        repo,
        nil,
        List.last(left).id
      ]
    end
  end

  # verified up to some commit: only newer ones still ask
  defp unverified(commits, %{"verdict" => "verified", "sha" => sha}) do
    case Enum.find_index(commits, &(&1.id == sha)) do
      nil -> commits
      i -> Enum.drop(commits, i + 1)
    end
  end

  defp unverified(commits, _verdict), do: commits

  # ponytail: "answered" = posted in that channel since; per-thread replies would be exact
  defp mentions(recent, w) do
    meta = Config.read_json("slack_meta.json")
    users = meta["users"] || %{}
    messages = Enum.filter(recent, &(&1.kind == "message"))
    last_post = Map.new(messages, &{{Config.person(&1.actor), &1.ref}, &1.ts})

    for %{type: "human"} = m <- messages,
        text = m.payload["text"] || "",
        [_, id] <- Enum.uniq(Regex.scan(~r/<@(U[A-Z0-9]+)>/, text)),
        person = Config.person(users[id] || ""),
        author = Config.person(m.actor),
        person != author and Map.get(last_post, {person, m.ref}, "") <= m.ts do
      body = Regex.replace(~r/<@(U[A-Z0-9]+)>/, text, fn _, id -> "@" <> Map.get(users, id, id) end)
      title = "#{author}: #{String.slice(body, 0, 160)}"

      [
        "slack",
        person,
        "answer",
        m.ref,
        title,
        permalink(meta["url"], m.id),
        m.ts,
        w["slack_mention"],
        [],
        nil,
        nil,
        nil
      ]
    end
  end

  defp permalink(url, _id) when url in [nil, ""], do: ""

  defp permalink(url, id) do
    [channel, ts] = String.split(id, ":")
    "#{url}archives/#{channel}/p#{String.replace(ts, ".", "")}"
  end
end
