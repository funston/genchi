defmodule Genchi.Export do
  @moduledoc """
  Turns the event log into data.json, everything the board draws.

  It reads every event, not just the window: a PR or issue created before `since` but active inside it needs its
  creation event for title and project. The window is applied to what is shown.
  """
  require Logger
  alias Genchi.{Asks, Config, Linear, Trace}

  @commits ["commit", "direct_commit", "branch_commit"]

  def run(events, since, active_since, issue_re) do
    out = build(events, since, active_since, issue_re)
    Config.write_json!("data.json", out)
    linked = Enum.count(out.msgs, & &1.project)

    Logger.info(
      "export: #{length(out.prs)} PRs, #{length(out.issues)} issues, #{length(out.msgs)} slack messages " <>
        "(#{linked} attached to a project) -> data.json"
    )
  end

  def build(events, since, active_since, issue_re) do
    recent = Enum.filter(events, &(&1.ts >= since))
    commits = Enum.filter(events, &(&1.kind in @commits))
    active = MapSet.new(for(c <- commits, c.ts >= active_since, do: repo(c.ref)))
    active = MapSet.difference(active, MapSet.new(Config.get("exclude_repos")))

    last_commit =
      commits |> Enum.group_by(&repo(&1.ref), & &1.ts) |> Map.new(fn {r, ts} -> {r, Enum.max(ts)} end)

    prs = prs(events)
    issues = issues(events)
    by_ref = Map.new(issues, &{&1.ref, &1})

    # A project is a repo. Linear is attached to repos, never the other way: a repo's Linear project comes from
    # config, else from the PRs that name its issues.
    votes = for pr <- prs, id <- pr.linear, project = by_ref[id][:project], do: {pr.repo, project}
    configured = for {project, v} <- Config.get("projects"), repo <- v["repos"] || [], do: {repo, project}
    homes = homes(configured, votes)

    prs_by_ref = Map.new(prs, &{&1.ref, &1})
    issues = issues |> link_prs(prs) |> Enum.map(&place(&1, prs_by_ref, homes))
    by_ref = Map.new(issues, &{&1.ref, &1})

    did = did(recent, prs_by_ref)
    project_of = project_matcher(by_ref, active, homes, first_names(did))
    msgs = for m <- recent, m.kind == "message", do: message(m, project_of)

    said =
      for m <- msgs,
          m.type == "human",
          act <- [{m.actor, :slack, 1}, {m.actor, :slack_linked, count(m.project)}],
          do: act

    assigned = for i <- issues, i.assignee, touched(i) >= since, do: {Config.person(i.assignee), :assigned, 1}
    issues = Enum.map(issues, &%{&1 | assignee: &1.assignee && Config.person(&1.assignee)})

    commit_list =
      for c <- Enum.sort_by(commits, & &1.ts, :desc), c.ts >= since, repo = repo(c.ref), repo in active do
        where = String.replace_prefix(c.ref, repo, "")
        [c.ts, repo, Config.person(c.actor), c.type, c.id, c.payload["message"] || "", where]
      end

    asks = Asks.build(events, prs, issues, commit_list, active)
    asked = MapSet.new(asks, &Enum.at(&1, 3))
    direct = Enum.filter(recent, &(&1.kind == "direct_commit"))
    config = Config.get("github")

    %{
      generated: DateTime.utc_now() |> DateTime.truncate(:second),
      since: since,
      org: config["org"],
      sources: events |> Enum.map(& &1.source) |> Enum.uniq() |> Enum.sort(),
      config:
        Config.all()
        |> Map.take(["title", "tagline", "theme", "demo", "attention", "standards"])
        |> Map.put("web", web()),
      # claims only for PRs someone is asked about, to keep data.json small
      prs:
        for(
          pr <- prs,
          shown?(pr, since),
          do: if(pr.ref in asked, do: pr, else: Map.drop(pr, [:claim, :proof]))
        ),
      issues: Enum.filter(issues, &(touched(&1) >= since)),
      commit_list: commit_list,
      msgs: msgs,
      repo_project: Map.new(active, &{&1, &1}),
      repo_linear: Map.new(active, &{&1, linear_project(&1, configured, votes)}),
      repo_last_commit: Map.take(last_commit, Enum.to_list(active)),
      people: people(did ++ said ++ assigned),
      lin_moves: lin_moves(recent, by_ref),
      branch_list:
        for(
          %{kind: "branch_commit"} = e <- recent,
          do: [e.ts, repo(e.ref), Config.person(e.actor), e.type, branch(e.ref)]
        ),
      linear_projects: for(i <- issues, i.project, uniq: true, do: i.project) |> Enum.sort(),
      active_days: Config.get("active_days"),
      direct:
        direct
        |> Enum.group_by(&repo(&1.ref), & &1.type)
        |> Map.new(fn {r, types} -> {r, Enum.frequencies(types)} end),
      direct_list: for(e <- direct, do: [e.ts, repo(e.ref), Config.person(e.actor), e.type]),
      feed: feed(recent, by_ref, project_of, issue_re),
      asks: asks,
      traces: Trace.build(events, prs, asks),
      linear_progress: Config.read_json("linear_progress.json", objects: :ordered_objects)
    }
  end

  # ---- pull requests

  # in the order they were opened; an event before its PR's opening is ignored
  defp prs(events) do
    {order, prs} =
      Enum.reduce(events, {[], %{}}, fn
        %{kind: "pr_opened"} = e, {order, prs} ->
          {[e.ref | order], Map.put(prs, e.ref, new_pr(e))}

        %{ref: ref} = e, {order, prs} when is_map_key(prs, ref) ->
          {order, Map.update!(prs, ref, &update_pr(&1, e))}

        _, acc ->
          acc
      end)

    for ref <- Enum.reverse(order), do: prs[ref]
  end

  defp new_pr(%{payload: p} = e) do
    %{
      ref: e.ref,
      repo: repo(e.ref),
      project: repo(e.ref),
      author: e.actor,
      author_person: Config.person(e.actor),
      author_type: e.type,
      opened: e.ts,
      updated: e.ts,
      merged: nil,
      closed: nil,
      checks: "NONE",
      human_review: false,
      first_review: nil,
      any_review: false,
      rubber_stamp: false,
      title: p["title"],
      url: p["url"],
      additions: p["additions"],
      deletions: p["deletions"],
      linear: p["linear"]
    }
  end

  defp update_pr(pr, e), do: apply_pr(%{pr | updated: e.ts}, e)

  defp apply_pr(pr, %{kind: "pr_merged", ts: ts}), do: %{pr | merged: ts}
  defp apply_pr(pr, %{kind: "pr_closed", ts: ts}), do: %{pr | closed: ts}
  defp apply_pr(pr, %{kind: "checks", payload: p}), do: Map.merge(pr, %{checks: p["state"], sha: p["sha"]})

  defp apply_pr(pr, %{kind: "pr_body", payload: p}),
    do: Map.merge(pr, %{claim: p["claim"], proof: p["proof"]})

  defp apply_pr(%{author: author} = pr, %{kind: kind, actor: actor} = e)
       when kind in ["review", "pr_comment"] and actor != author do
    if e.type == "human" do
      stamp? = kind == "review" and e.payload["state"] == "APPROVED" and (e.payload["body_len"] || 0) == 0
      first = pr.first_review || e.ts

      %{
        pr
        | any_review: true,
          human_review: true,
          first_review: first,
          rubber_stamp: pr.rubber_stamp or stamp?
      }
    else
      %{pr | any_review: true}
    end
  end

  defp apply_pr(pr, _event), do: pr

  defp shown?(pr, since), do: pr.opened >= since or pr.updated >= since

  # ---- Linear issues

  defp issues(events) do
    linear = Enum.filter(events, &(&1.source == "linear"))
    changes = Enum.group_by(linear, & &1.ref)

    for %{kind: "issue_created", payload: p} = e <- linear do
      issue = %{
        ref: e.ref,
        prs: [],
        agent_events: 0,
        human_events: 0,
        state: "",
        type: "",
        title: p["title"],
        url: p["url"],
        assignee: p["assignee"],
        created: e.ts,
        project: p["project"]
      }

      changes[e.ref] |> Enum.reject(&(&1.kind == "issue_created")) |> Enum.reduce(issue, &update_issue/2)
    end
  end

  defp update_issue(e, issue) do
    issue
    |> count_event(e.type)
    |> move(e)
  end

  defp count_event(issue, type) when type in ["agent", "bot"],
    do: Map.update!(issue, :agent_events, &(&1 + 1))

  defp count_event(issue, "human"), do: Map.update!(issue, :human_events, &(&1 + 1))
  defp count_event(issue, _type), do: issue

  defp move(issue, %{kind: "issue_state_seen", payload: p, ts: ts}) do
    Map.merge(issue, %{state: p["state"], type: p["type"], updated: ts})
  end

  defp move(issue, %{kind: "issue_state", payload: p, ts: ts}) do
    issue = Map.merge(issue, %{state: p["to"], type: p["type"], updated: ts})

    case p["type"] do
      "started" -> Map.put_new(issue, :started_at, ts)
      "completed" -> Map.put(issue, :completed_at, ts)
      _ -> issue
    end
  end

  defp move(issue, _event), do: issue

  defp touched(issue), do: issue[:updated] || issue.created

  defp link_prs(issues, prs) do
    links = for(pr <- prs, id <- pr.linear, do: {id, pr.ref}) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    Enum.map(issues, &%{&1 | prs: links[&1.ref] || []})
  end

  # an issue belongs to the repo of most of its PRs, else to its Linear project's home repo
  defp place(issue, prs, homes) do
    repo = issue.prs |> Enum.map(&prs[&1].repo) |> most_common()
    Map.merge(issue, %{linear_project: issue.project, project: repo || homes[issue.project]})
  end

  # who changes Linear state: people or integrations
  defp lin_moves(recent, issues) do
    for e <- recent, e.kind == "issue_state", is_map_key(issues, e.ref) do
      if e.type == "human", do: "people", else: "integrations"
    end
    |> Enum.frequencies()
  end

  # ---- projects

  # each Linear project's home repo: the first listed in config, else the one with the most PRs
  defp homes(configured, votes) do
    voted =
      votes
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Map.new(fn {project, repos} -> {project, most_common(repos)} end)

    Enum.reduce(Enum.reverse(configured), voted, fn {repo, project}, acc -> Map.put(acc, project, repo) end)
  end

  defp linear_project(repo, configured, votes) do
    case List.keyfind(Enum.reverse(configured), repo, 0) do
      {_, project} -> project
      nil -> most_common(for {^repo, project} <- votes, do: project)
    end
  end

  # a function from (text, Linear ids in it, channel) to a repo, or nil
  defp project_matcher(issues, active, homes, first_names) do
    keywords =
      for {project, v} <- Config.get("projects"),
          w <- v["keywords"] || [],
          home = homes[project],
          do: {word(w), home}

    # a repo named after a person is no keyword
    repos = for r <- Enum.sort(active), String.downcase(r) not in first_names, do: {word(r), r}
    words = keywords ++ repos

    channels =
      for {project, v} <- Config.get("projects"),
          c <- v["channels"] || [],
          into: %{},
          do: {"#" <> String.trim_leading(c, "#"), project}

    links = link_re()

    fn text, ids, channel ->
      low = String.downcase(text)

      Enum.find_value(ids, &issues[&1][:project]) ||
        Enum.find_value(Regex.scan(links, text), fn [_, repo | _] -> if repo in active, do: repo end) ||
        Enum.find_value(words, fn {re, repo} -> if low =~ re, do: repo end) ||
        homes[channels[channel]]
    end
  end

  defp word(w), do: Regex.compile!("(?<![\\w-])" <> Regex.escape(String.downcase(w)) <> "(?![\\w-])", "u")

  @doc "Matches a link to one of our repos, or to a PR in it."
  def link_re do
    base = (web() |> String.split("//") |> List.last()) <> "/" <> Config.get("github")["org"]
    Regex.compile!(Regex.escape(base) <> "/([\\w.-]+)(?:/pull/(\\d+))?", "iu")
  end

  def web, do: String.trim_trailing(Config.get("github")["web"], "/")

  defp message(m, project_of) do
    project = project_of.(m.payload["text"] || "", m.payload["linear"] || [], m.ref)
    %{ts: m.ts, channel: m.ref, actor: Config.person(m.actor), type: m.type, project: project}
  end

  # ---- people: [{person, what, how many}], in the order they happened

  defp did(recent, prs) do
    for e <- recent,
        e.type in ["human", "agent"],
        {what, n} <- acts(e, prs[e.ref]),
        do: {Config.person(e.actor), what, n}
  end

  defp acts(%{kind: "pr_opened"} = e, _pr) do
    [prs: 1, agent_prs: count(e.type == "agent"), prs_linear: count(e.payload["linear"] != [])]
  end

  defp acts(%{kind: kind} = e, pr) when kind in ["review", "pr_comment"] do
    if pr && e.actor != pr.author && e.type == "human", do: [reviews: 1], else: []
  end

  defp acts(%{kind: "direct_commit"}, _pr), do: [direct: 1]
  defp acts(%{kind: "branch_commit"}, _pr), do: [branch: 1]
  defp acts(%{source: "linear", type: "human"}, _pr), do: [linear: 1]
  defp acts(_event, _pr), do: []

  defp first_names(did),
    do: MapSet.new(did, fn {name, _, _} -> name |> String.split() |> List.first("") |> String.downcase() end)

  defp people(acts) do
    by_person = Enum.group_by(acts, &elem(&1, 0))

    for {name, _, _} <- Enum.uniq_by(acts, &elem(&1, 0)), name not in [nil, "", "ghost"] do
      Enum.reduce(by_person[name], %{name: name}, fn {_, what, n}, acc ->
        Map.update(acc, what, n, &(&1 + n))
      end)
    end
  end

  # ---- feed: the newest 500 events, newest first

  defp feed(recent, issues, project_of, issue_re) do
    recent
    |> Enum.reject(&(&1.kind in ["checks", "issue_state_seen", "pr_body"]))
    |> Enum.take(-500)
    |> Enum.reverse()
    |> Enum.map(fn e ->
      label = label(e.payload)

      project =
        case e.source do
          "github" -> repo(e.ref)
          "linear" -> issues[e.ref][:project]
          "slack" -> project_of.(label, Linear.issue_ids(label, issue_re), e.ref)
        end

      [e.ts, e.source, e.kind, Config.person(e.actor), e.type, e.ref, label, project]
    end)
  end

  defp label(p) do
    text = String.slice(p["text"] || "", 0, 140)
    Enum.find([p["title"], p["message"], p["to"], text, p["state"]], "", &(&1 not in [nil, ""]))
  end

  # ---- helpers

  @doc "The repo of `repo#12` or `repo@branch`."
  def repo(ref), do: ref |> String.split(["#", "@"], parts: 2) |> hd()
  defp branch(ref), do: ref |> String.split("@", parts: 2) |> List.last()

  defp count(truthy), do: if(truthy, do: 1, else: 0)

  # the first of the most frequent, or nil
  defp most_common([]), do: nil

  defp most_common(list) do
    counts = Enum.frequencies(list)
    list |> Enum.uniq() |> Enum.max_by(&counts[&1])
  end
end
