defmodule Genchi.Trace do
  @moduledoc """
  The life of each PR and Linear issue someone is being asked about, across all sources, oldest first:
  `%{ref => [[ts, source, actor, actor type, text, url]]}`.
  """
  alias Genchi.{Config, Export}

  def build(events, prs, asks) do
    feeds = feeds(prs, for([src, _, _, ref | _] <- asks, src in ["pr", "linear"], uniq: true, do: ref))
    links = Export.link_re()

    for(
      e <- events,
      {text, url} <- [describe(e)],
      trace <- traces(e, feeds, links),
      do: {trace, row(e, text, url)}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    # ponytail: newest 60 events; page it if traces get longer
    |> Map.new(fn {ref, rows} -> {ref, Enum.take(rows, -60)} end)
  end

  defp row(e, text, url), do: [e.ts, e.source, Config.person(e.actor), e.type, text, url]

  # an event's ref -> the traces it belongs to
  defp feeds(prs, wanted) do
    wanted = MapSet.new(wanted)
    itself = for ref <- wanted, do: {ref, ref}
    # a PR's trace includes the issues its title names, else the first it mentions: a body can name a dozen
    of_prs = for pr <- prs, pr.ref in wanted, id <- named(pr, Enum.take(pr.linear, 1)), do: {id, pr.ref}
    # an issue's trace includes the PRs whose titles name it
    of_issues = for pr <- prs, id <- named(pr, []), id in wanted, do: {pr.ref, id}
    (itself ++ of_prs ++ of_issues) |> Enum.uniq() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp named(pr, default) do
    title = String.upcase(pr.title)
    with [] <- Enum.filter(pr.linear, &String.contains?(title, &1)), do: default
  end

  defp traces(%{kind: "message", type: "bot"}, _feeds, _links), do: []

  defp traces(%{kind: "message", payload: p}, feeds, links) do
    prs = for [_, repo, n] <- Regex.scan(links, p["text"]), do: "#{repo}##{n}"
    ((p["linear"] || []) ++ prs) |> Enum.flat_map(&Map.get(feeds, &1, [])) |> Enum.uniq()
  end

  defp traces(%{ref: ref}, feeds, _links), do: Map.get(feeds, ref, [])

  # {text, url}, or nil for an event not worth showing
  defp describe(%{kind: kind, ref: ref, payload: p} = e) do
    case kind do
      "message" -> {"in #{ref}: #{String.slice(p["text"], 0, 200)}", ""}
      "commit" -> {"commit #{short(e.id)}: #{p["message"]}", commit_url(e)}
      "checks" -> checks(p["state"], p["sha"])
      "review" -> {"review on #{ref}: #{review(p)}", ""}
      k when k in ["pr_comment", "issue_comment"] -> {"commented on #{ref}", ""}
      "pr_opened" -> {"#{ref} opened: #{p["title"]}", p["url"]}
      "issue_created" -> {"#{ref} created: #{p["title"]}", p["url"]}
      "issue_state" -> {"#{ref}: #{p["frm"] || "—"} → #{p["to"]}", ""}
      "pr_merged" -> {"#{ref} merged", ""}
      "pr_closed" -> {"#{ref} closed", ""}
      _ -> nil
    end
  end

  defp checks(state, _sha) when state in ["NONE", "PENDING", "EXPECTED"], do: nil

  defp checks(state, sha),
    do: {"CI #{if state == "SUCCESS", do: "passed", else: "failed"} on #{short(sha)}", ""}

  defp review(p) do
    state = p["state"] |> String.downcase() |> String.replace("_", " ")
    if (p["body_len"] || 0) > 0, do: state, else: state <> ", no text"
  end

  defp commit_url(e),
    do: "#{Export.web()}/#{Config.get("github")["org"]}/#{Export.repo(e.ref)}/commit/#{e.id}"

  defp short(sha), do: String.slice(sha, 0, 7)
end
