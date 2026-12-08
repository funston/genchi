defmodule Genchi.GitHub do
  @moduledoc "Pull requests, reviews, checks and commits from every recently pushed repo."
  require Logger
  alias Genchi.{Actor, Claim, Config, DB, Event, HTTP}

  @repos """
  query($org:String!,$after:String){owner:repositoryOwner(login:$org){repositories(first:100,after:$after,
   ownerAffiliations:OWNER,orderBy:{field:PUSHED_AT,direction:DESC}){pageInfo{hasNextPage endCursor}
   nodes{name pushedAt isArchived}}}}
  """

  @prs """
  query($owner:String!,$name:String!,$after:String){repository(owner:$owner,name:$name){
   pullRequests(first:25,after:$after,orderBy:{field:UPDATED_AT,direction:DESC}){pageInfo{hasNextPage endCursor}
   nodes{number title url body createdAt updatedAt mergedAt closedAt state additions deletions changedFiles headRefName
    author{login __typename} mergedBy{login __typename}
    reviews(first:50){nodes{id author{login __typename} state submittedAt body}}
    comments(first:50){nodes{id author{login __typename} createdAt body}}
    commits(last:50){nodes{commit{oid message committedDate author{user{login __typename}} statusCheckRollup{state}}}}}}}}
  """

  @history """
  query($owner:String!,$name:String!,$since:GitTimestamp!,$after:String){repository(owner:$owner,name:$name){
   defaultBranchRef{name target{... on Commit{history(first:100,since:$since,after:$after){pageInfo{hasNextPage endCursor}
   nodes{oid message committedDate author{user{login __typename}} associatedPullRequests(first:1){totalCount}}}}}}}}
  """

  @branches """
  query($owner:String!,$name:String!,$after:String){repository(owner:$owner,name:$name){
   defaultBranchRef{name}
   refs(refPrefix:"refs/heads/",first:50,after:$after,orderBy:{field:TAG_COMMIT_DATE,direction:DESC}){pageInfo{hasNextPage endCursor}
   nodes{name target{... on Commit{committedDate}}}}}}
  """

  def collect(db, since, issue_re) do
    repos = repos(since)
    Logger.info("github: #{length(repos)} repos pushed since #{String.slice(since, 0, 10)}")

    # fetch in parallel, write from here: SQLite has one writer
    repos
    |> Task.async_stream(&{&1, repo_events(&1, since, issue_re)},
      max_concurrency: 4,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.each(fn
      {:ok, {repo, {:ok, events}}} ->
        DB.insert(db, events)
        Logger.info("  #{repo}: #{length(events)} events")

      {:ok, {repo, {:error, message}}} ->
        Logger.warning("  #{repo}: SKIPPED (#{message})")
    end)
  end

  defp repos(since) do
    if org() == "", do: raise("set github.org in config.json: the GitHub organization (or user) to watch")

    HTTP.pages(fn cursor ->
      case graphql(@repos, %{org: org(), after: cursor}) do
        %{"owner" => nil} -> raise "GitHub has no organization or user called #{inspect(org())}"
        %{"owner" => owner} -> HTTP.connection(owner["repositories"])
      end
    end)
    |> Enum.take_while(&(&1["pushedAt"] >= since))
    |> Enum.reject(& &1["isArchived"])
    |> Enum.map(& &1["name"])
  end

  # one broken repo must not stop the rest
  defp repo_events(repo, since, issue_re) do
    {:ok, prs(repo, since, issue_re) ++ history(repo, since) ++ branches(repo, since)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  # ---- pull requests

  defp prs(repo, since, issue_re) do
    HTTP.pages(&HTTP.connection(repository(@prs, repo, &1)["pullRequests"]))
    |> Stream.take_while(&(&1["updatedAt"] >= since))
    |> Enum.flat_map(&pr_events(&1, "#{repo}##{&1["number"]}", issue_re))
  end

  def pr_events(pr, ref, issue_re) do
    commits = Enum.map(pr["commits"]["nodes"], & &1["commit"])
    author = Actor.github(pr["author"], Enum.join([pr["body"] | Enum.map(commits, & &1["message"])], "\n"))

    opened =
      event(ref <> ":opened", pr["createdAt"], "pr_opened", author, ref, %{
        title: pr["title"],
        url: pr["url"],
        additions: pr["additions"],
        deletions: pr["deletions"],
        files: pr["changedFiles"],
        branch: pr["headRefName"],
        linear: issue_ids("#{pr["title"]} #{pr["headRefName"]} #{pr["body"]}", issue_re)
      })

    # a snapshot: an edited body is a new row
    {claim, proof} = Claim.parse(pr["body"])
    hash = :crypto.hash(:sha, claim <> proof) |> Base.encode16(case: :lower) |> binary_part(0, 12)

    body =
      event("#{ref}:body:#{hash}", pr["updatedAt"], "pr_body", author, ref, %{claim: claim, proof: proof})

    [opened, body] ++
      ending(pr, author, ref) ++
      reviews(pr, ref) ++ comments(pr, ref) ++ commits(commits, ref) ++ checks(commits, ref)
  end

  defp ending(%{"mergedAt" => ts} = pr, _author, ref) when is_binary(ts) do
    [event(ref <> ":merged", ts, "pr_merged", Actor.github(pr["mergedBy"]), ref)]
  end

  defp ending(%{"closedAt" => ts}, author, ref) when is_binary(ts) do
    [event(ref <> ":closed", ts, "pr_closed", author, ref)]
  end

  defp ending(_pr, _author, _ref), do: []

  defp reviews(pr, ref) do
    # a pending review is a draft only its author can see: it has no date yet
    for r <- pr["reviews"]["nodes"], r["submittedAt"] do
      payload = %{state: r["state"], body_len: String.length(r["body"] || "")}
      event(r["id"], r["submittedAt"], "review", Actor.github(r["author"], r["body"]), ref, payload)
    end
  end

  defp comments(pr, ref) do
    for c <- pr["comments"]["nodes"] do
      event(c["id"], c["createdAt"], "pr_comment", Actor.github(c["author"], c["body"]), ref, %{
        body_len: String.length(c["body"] || "")
      })
    end
  end

  defp commits(commits, ref) do
    for c <- commits,
        do: commit(c["oid"], c["committedDate"], "commit", c["author"]["user"], c["message"], ref)
  end

  defp checks([], _ref), do: []

  defp checks(commits, ref) do
    head = List.last(commits)
    state = get_in(head, ["statusCheckRollup", "state"]) || "NONE"
    id = "#{ref}:check:#{head["oid"]}:#{state}"
    [event(id, head["committedDate"], "checks", {"ci", "system"}, ref, %{state: state, sha: head["oid"]})]
  end

  # ---- commits outside pull requests

  defp history(repo, since) do
    HTTP.pages(fn cursor ->
      case repository(@history, repo, cursor, %{since: since})["defaultBranchRef"] do
        nil ->
          {[], nil}

        %{"name" => branch, "target" => %{"history" => history}} ->
          {commits, next} = HTTP.connection(history)
          {Enum.map(commits, &{branch, &1}), next}
      end
    end)
    # one that came in through a PR was collected there
    |> Stream.filter(fn {_, c} -> c["associatedPullRequests"]["totalCount"] == 0 end)
    |> Enum.map(fn {branch, c} ->
      commit(
        c["oid"],
        c["committedDate"],
        "direct_commit",
        c["author"]["user"],
        c["message"],
        "#{repo}@#{branch}"
      )
    end)
  end

  # commits on active branches that are not on the default branch: work not yet in a PR or merged
  defp branches(repo, since) do
    HTTP.pages(fn cursor ->
      %{"defaultBranchRef" => default, "refs" => refs} = repository(@branches, repo, cursor)
      {branches, next} = HTTP.connection(refs)
      {Enum.map(branches, &{default["name"], &1}), next}
    end)
    |> Stream.take_while(fn {_, b} -> b["target"]["committedDate"] >= since end)
    |> Stream.reject(fn {default, b} -> default in [nil, b["name"]] end)
    |> Enum.flat_map(fn {default, b} -> branch_commits(repo, default, b["name"], since) end)
  end

  defp branch_commits(repo, default, branch, since) do
    range = "#{URI.encode(default, &URI.char_unreserved?/1)}...#{URI.encode(branch, &URI.char_unreserved?/1)}"

    for %{"sha" => sha, "commit" => c} = row <-
          rest("repos/#{org()}/#{repo}/compare/#{range}")["commits"] || [],
        c["committer"]["date"] >= since do
      user = %{
        "login" => row["author"]["login"] || c["author"]["name"],
        "__typename" => row["author"]["type"]
      }

      commit(sha, c["committer"]["date"], "branch_commit", user, c["message"], "#{repo}@#{branch}")
    end
  rescue
    # e.g. a branch with unrelated history
    e in HTTP.Error ->
      Logger.info("    #{repo}@#{branch}: compare failed (#{e.message}), skipped")
      []
  end

  # ---- helpers

  defp commit(sha, ts, kind, user, message, ref) do
    subject = message |> String.split("\n") |> hd() |> String.slice(0, 200)
    event(sha, ts, kind, Actor.github(user, message), ref, %{message: subject})
  end

  defp event(id, ts, kind, {actor, type}, ref, payload \\ %{}) do
    %Event{source: "github", id: id, ts: ts, kind: kind, actor: actor, type: type, ref: ref, payload: payload}
  end

  defp issue_ids(text, issue_re), do: Genchi.Linear.issue_ids(text, issue_re) |> Enum.uniq() |> Enum.sort()

  defp repository(query, repo, cursor, extra \\ %{}) do
    graphql(query, Map.merge(%{owner: org(), name: repo, after: cursor}, extra))["repository"]
  end

  defp graphql(query, variables) do
    # GitHub Enterprise: REST is <host>/api/v3, GraphQL is <host>/api/graphql
    HTTP.graphql!(String.replace_suffix(api(), "/v3", "") <> "/graphql", auth(), query, variables)
  end

  defp rest(path),
    do: HTTP.get!("#{api()}/#{path}", headers: [authorization: auth(), accept: "application/vnd.github+json"])

  defp auth, do: "bearer " <> Config.token("GITHUB_TOKEN")
  defp org, do: Config.get("github")["org"]
  defp api, do: String.trim_trailing(Config.get("github")["api"], "/")
end
