defmodule Genchi.Demo do
  @moduledoc """
  A made-up engineering team of rock musicians. Albums are repos, tracks are pull requests and tickets.

  Everything is random and lives in demo/, apart from your data. It writes the same events the collector would, then
  runs the real export, so the demo shows exactly what the board does.
  """
  alias Genchi.{Collector, Config, DB, Event}

  @day 86_400

  @doc "Makes the demo from scratch in `dir`, and points Genchi at it."
  def build(dir, seed) do
    :rand.seed(:exsss, seed)
    File.mkdir_p!(dir)

    for f <- ~w(genchi.db data.json milestones.json milestones.history.jsonl verdicts.json),
        do: File.rm(Path.join(dir, f))

    script = Path.join(Config.root(), "priv/demo.json") |> File.read!() |> Jason.decode!()
    System.put_env("GENCHI_HOME", dir)
    System.put_env("GENCHI_CONFIG", Path.join(dir, "config.json"))
    Config.write_json!("config.json", settings(script), pretty: true)
    Config.reload()

    {events, files} = generate(script, DateTime.utc_now() |> DateTime.truncate(:second))
    DB.with_db(&DB.insert(&1, events))
    for {name, data} <- files, do: Config.write_json!(name, data, pretty: true)
    Collector.run([])
  end

  def people(script), do: Enum.flat_map(script["bands"], & &1["members"])

  defp settings(script) do
    albums = Enum.flat_map(script["bands"], & &1["albums"])

    %{
      github: %{org: "studio-two", web: "https://github.example"},
      linear: %{team_keys: ["TRK"]},
      demo: true,
      people: Map.new(people(script), &{&1, [login(&1)]}),
      projects: Map.new(albums, &{&1["title"], %{repos: [&1["repo"]], channels: [&1["repo"]]}})
    }
  end

  defp generate(script, now) do
    people = people(script)

    # temperament: what makes the charts worth looking at
    ctx = %{
      script: script,
      now: now,
      people: people,
      uid: people |> Enum.with_index() |> Map.new(fn {p, i} -> {p, "U" <> pad(i)} end),
      agent_share: Map.new(people, &{&1, Enum.random([0.3, 0.6, 0.9, 0.97])}),
      # push straight to main
      cowboys: Enum.take_random(people, 4),
      # don't use tickets
      off_linear: Enum.take_random(people, 7),
      # don't talk in Slack
      quiet: Enum.take_random(people, 6)
    }

    albums =
      for band <- script["bands"], album <- band["albums"] do
        crew = band["members"] ++ Enum.take_random(people -- band["members"], 3)

        %{
          repo: album["repo"],
          title: album["title"],
          tracks: album["tracks"],
          crew: crew,
          busy: Enum.random([0.5, 1, 1.6, 2.5])
        }
      end

    {albums, _} = Enum.map_reduce(albums, 101, &tickets(&1, &2, ctx))
    albums = Enum.map(albums, &Map.put(&1, :prs, prs(&1, ctx)))

    work =
      Enum.flat_map(albums, fn a -> Enum.flat_map(a.issues ++ a.prs, & &1.events) ++ loose_commits(a, ctx) end)

    {work ++ chat(albums, ctx), files(albums, ctx)}
  end

  # ---- Linear

  defp tickets(album, first, ctx) do
    n = if chance(0.8), do: trunc(18 * album.busy), else: 0
    numbers = Enum.take(first..(first + n)//1, n)
    {Map.put(album, :issues, Enum.map(numbers, &ticket(&1, album, ctx))), first + n}
  end

  defp ticket(n, album, ctx) do
    ref = "TRK-#{n}"
    who = Enum.random(non_empty(album.crew -- ctx.off_linear, album.crew))
    track = Enum.random(album.tracks)
    name = "#{track}: #{chore(ctx)}"
    t = moment(44, ctx)

    created =
      event("linear", "#{ref}:created", t, "issue_created", {who, "human"}, ref, %{
        title: name,
        url: "https://linear.example/studio-two/issue/#{ref}",
        project: album.title,
        assignee: who
      })

    steps = [{"Todo", "unstarted", 0.85}, {"In Progress", "started", 0.85}, {"Done", "completed", 0.72}]

    {moves, {state, type, t}} =
      Enum.reduce_while(steps, {[], {"Backlog", "backlog", t}}, fn {to, type, p},
                                                                   {moves, {from, _, t}} = acc ->
        t2 = later(t, 40)

        if chance(p) and before?(t2, ctx.now) do
          actor = if chance(0.4), do: {"GitHub", "bot"}, else: {who, "human"}

          move =
            event("linear", "#{ref}:#{to}", t2, "issue_state", actor, ref, %{frm: from, to: to, type: type})

          {:cont, {moves ++ [move], {to, type, t2}}}
        else
          {:halt, acc}
        end
      end)

    seen =
      event("linear", "#{ref}:seen", t, "issue_state_seen", {"linear", "system"}, ref, %{
        state: state,
        type: type
      })

    comment =
      if chance(0.5) do
        at = earliest(later(t, 10), ctx.now)

        [
          event("linear", "#{ref}:c", at, "issue_comment", {Enum.random(album.crew), "human"}, ref, %{
            body_len: 80
          })
        ]
      else
        []
      end

    %{ref: ref, name: name, track: track, type: type, events: [created | moves] ++ [seen | comment]}
  end

  # ---- GitHub

  defp prs(album, ctx) do
    album =
      Map.merge(album, %{ci: Enum.random([0, 0.5, 0.9, 0.98]), reviewed: Enum.random([0.2, 0.5, 0.8, 0.95])})

    for n <- 1..trunc(22 * album.busy), do: pr(n, album, ctx)
  end

  defp pr(n, album, ctx) do
    ref = "#{album.repo}##{n}"
    author = Enum.random(album.crew)
    type = author_type(author, ctx)
    me = {login(author), type}
    opened = moment(40, ctx, type == "agent")

    issue =
      if album.issues != [] and author not in ctx.off_linear and chance(0.75), do: Enum.random(album.issues)

    track = if issue, do: issue.track, else: Enum.random(album.tracks)
    name = if issue, do: issue.name, else: "#{track}: #{chore(ctx)}"
    [_, what] = String.split(name, ": ", parts: 2)

    start = [
      event("github", "#{ref}:opened", opened, "pr_opened", me, ref, %{
        title: if(issue, do: "#{name} (#{issue.ref})", else: name),
        url: "https://github.example/studio-two/#{album.repo}/pull/#{n}",
        additions: lognormal(4.5, 1.3),
        deletions: lognormal(3, 1.4),
        files: Enum.random(1..19),
        branch: "#{login(author)}/take-#{n}",
        linear: if(issue, do: [issue.ref], else: [])
      }),
      event("github", "#{ref}:body", opened, "pr_body", me, ref, %{
        claim: "#{pick(ctx, "why")} This change is to #{what} on \"#{track}\".",
        proof: if(chance(0.7), do: pick(ctx, "proof"), else: "")
      })
    ]

    {commits, pushed} =
      Enum.map_reduce(1..Enum.random([1, 1, 2, 3, 5]), opened, fn _, t ->
        t = earliest(DateTime.add(t, Enum.random(5..89), :minute), ctx.now)
        {event("github", sha(), t, "commit", me, ref, %{message: "#{track}: #{pick(ctx, "commit")}"}), t}
      end)

    state = if chance(album.ci), do: if(chance(0.88), do: "SUCCESS", else: "FAILURE"), else: "NONE"

    checks =
      event("github", "#{ref}:check", pushed, "checks", {"ci", "system"}, ref, %{
        state: state,
        sha: List.last(commits).id
      })

    fate = :rand.uniform()
    reviewed = later(pushed, 8)

    {review, ended} =
      if chance(if(fate < 0.82, do: album.reviewed, else: 0.3)) and before?(reviewed, ctx.now) do
        reviewer = login(Enum.random(album.crew -- [author]))
        state = Enum.random(["APPROVED", "APPROVED", "COMMENTED", "CHANGES_REQUESTED"])
        payload = %{state: state, body_len: Enum.random([0, 40, 300])}

        {[event("github", "#{ref}:rev", reviewed, "review", {reviewer, "human"}, ref, payload)],
         later(reviewed, 3)}
      else
        {[], later(pushed, 14)}
      end

    ending =
      cond do
        not before?(ended, ctx.now) -> []
        fate < 0.82 -> [event("github", "#{ref}:merged", ended, "pr_merged", {login(author), "human"}, ref)]
        fate > 0.95 -> [event("github", "#{ref}:closed", ended, "pr_closed", me, ref)]
        true -> []
      end

    %{ref: ref, n: n, track: track, events: start ++ commits ++ [checks] ++ review ++ ending}
  end

  defp loose_commits(album, ctx) do
    message = fn -> %{message: "#{Enum.random(album.tracks)}: #{pick(ctx, "commit")}"} end

    direct =
      for who <- album.crew,
          n =
            if(who in ctx.cowboys and chance(0.6),
              do: Enum.random(10..44),
              else: Enum.random([0, 0, 0, 1, 3])
            ),
          _ <- 1..n//1 do
        actor = {login(who), author_type(who, ctx)}

        event(
          "github",
          sha(),
          moment(40, ctx, true),
          "direct_commit",
          actor,
          "#{album.repo}@main",
          message.()
        )
      end

    branch =
      for _ <- 1..Enum.random([0, 0, 2, 6])//1 do
        who = login(Enum.random(album.crew))

        event(
          "github",
          sha(),
          moment(25, ctx),
          "branch_commit",
          {who, "human"},
          "#{album.repo}@#{who}/outtakes",
          message.()
        )
      end

    direct ++ branch
  end

  # ---- Slack

  defp chat(albums, %{script: script} = ctx) do
    channels = script["channels"] ++ Enum.map(albums, & &1.repo) ++ ["alerts"]
    ids = channels |> Enum.with_index() |> Map.new(fn {c, i} -> {c, "C" <> pad(i)} end)

    say = fn channel, t, actor, text ->
      message(ids[channel], channel, t, actor, fill(text, channel, albums, ctx))
    end

    talk =
      for p <- ctx.people,
          homes = Enum.take_random(script["channels"], 2) ++ for(a <- albums, p in a.crew, do: a.repo),
          _ <- 1..Enum.random(if(p in ctx.quiet, do: 2..11, else: 30..129)) do
        text = pick(ctx, if(chance(0.08), do: "asking", else: "chat"))
        say.(Enum.random(homes), moment(30, ctx), {p, "human"}, text)
      end

    alerts =
      for _ <- 1..160,
          do: say.("alerts", moment(30, ctx, true), {"studio-monitor", "bot"}, pick(ctx, "alerts"))

    agents =
      for _ <- 1..60 do
        say.(
          Enum.random(script["channels"]),
          moment(30, ctx, true),
          {"Claude", "agent"},
          "Finished {track}: opened {pr}"
        )
      end

    talk ++ alerts ++ agents
  end

  defp message(id, channel, t, actor, text) do
    micros = Enum.random(0..999_999)
    ts = "#{DateTime.to_unix(t)}.#{micros |> Integer.to_string() |> String.pad_leading(6, "0")}"
    ids = for [ref] <- Regex.scan(~r/TRK-\d+/, text), uniq: true, do: ref

    event("slack", "#{id}:#{ts}", t, "message", actor, "#" <> channel, %{text: text, thread: nil, linear: ids})
  end

  defp fill(text, channel, albums, ctx) do
    album = Enum.find(albums, &(&1.repo == channel)) || Enum.random(albums)
    pr = Enum.random(album.prs)
    issue = Enum.random(non_empty(album.issues, Enum.flat_map(albums, & &1.issues)))

    words = %{
      "pr" => "https://github.example/studio-two/#{album.repo}/pull/#{pr.n}",
      "track" => pr.track,
      "album" => album.title,
      "issue" => issue.ref,
      "u" => ctx.uid[Enum.random(ctx.people)]
    }

    Regex.replace(~r/\{(\w+)\}/, text, fn _, key -> Map.fetch!(words, key) end)
  end

  # ---- milestones and the rest

  defp files(albums, ctx) do
    ticketed = Enum.reject(albums, &(&1.issues == []))
    [a, b] = Enum.take_random(ticketed, 2)
    day = &(ctx.now |> DateTime.to_date() |> Date.add(&1))

    progress =
      for album <- ticketed,
          {name, pct} <- [
            {album.title, done(album)},
            {"#{album.title} / Side A", pct()},
            {"#{album.title} / Side B", pct()}
          ] do
        {name, %{pct: pct, due: nil, url: "https://linear.example"}}
      end

    milestones = [
      %{
        id: "m1",
        goal: "Master \"#{a.title}\" and send it to the pressing plant",
        owner: Enum.random(a.crew),
        due: day.(Enum.random(8..24)),
        repos: [a.repo],
        linear: [a.title],
        keywords: [],
        measure: %{type: "linear", source: a.title},
        created: day.(-30),
        edited_by: hd(a.crew),
        edited_at: ctx.now
      },
      %{
        id: "m2",
        goal: "Sell a million copies",
        owner: Enum.random(b.crew),
        due: day.(60),
        repos: [b.repo],
        linear: [],
        keywords: ["mix", "mono"],
        measure: %{
          type: "number",
          current: Enum.random(200..699),
          target: 1000,
          unit: "thousand sold",
          by: hd(b.crew),
          at: DateTime.add(ctx.now, -2, :day)
        },
        created: day.(-45),
        edited_by: hd(b.crew),
        edited_at: ctx.now
      }
    ]

    %{
      "slack_meta.json" => %{
        url: "https://slack.example/",
        users: Map.new(ctx.uid, fn {p, id} -> {id, p} end)
      },
      "linear_progress.json" => Map.new(progress),
      "milestones.json" => %{rev: 1, milestones: milestones},
      "verdicts.json" => %{verdicts: []}
    }
  end

  defp done(album),
    do: Float.round(100 * Enum.count(album.issues, &(&1.type == "completed")) / length(album.issues), 1)

  defp pct, do: Float.round(10 + 85 * :rand.uniform(), 1)

  # ---- dice

  defp event(source, id, t, kind, {actor, type}, ref, payload \\ %{}) do
    %Event{
      source: source,
      id: id,
      ts: DateTime.to_iso8601(t),
      kind: kind,
      actor: actor,
      type: type,
      ref: ref,
      payload: payload
    }
  end

  # A moment in the last `days`: people mostly keep studio hours, agents don't.
  defp moment(days, ctx, agent? \\ false) do
    t = DateTime.add(ctx.now, -round(:rand.uniform() * days * @day))
    t = if agent? and chance(0.5), do: t, else: studio_hours(t)
    earliest(t, DateTime.add(ctx.now, -Enum.random(5..299), :minute))
  end

  defp studio_hours(t) do
    t = %{t | hour: Enum.random([10, 11, 12, 14, 15, 16, 17, 18, 20]), minute: Enum.random(0..59)}
    weekend = Date.day_of_week(t) - 5
    if weekend > 0 and chance(0.8), do: DateTime.add(t, -weekend, :day), else: t
  end

  defp later(t, hours), do: DateTime.add(t, round(-:math.log(:rand.uniform_real()) * hours * 3600))
  defp lognormal(mu, sigma), do: trunc(:math.exp(mu + sigma * :rand.normal()))
  defp chance(p), do: :rand.uniform() < p
  defp sha, do: :rand.bytes(20) |> Base.encode16(case: :lower)
  defp pick(ctx, list), do: Enum.random(ctx.script[list])
  defp chore(ctx), do: if(chance(0.5), do: "fix " <> pick(ctx, "fix"), else: pick(ctx, "do"))
  defp author_type(who, ctx), do: if(chance(ctx.agent_share[who]), do: "agent", else: "human")

  defp earliest(a, b), do: Enum.min([a, b], DateTime)
  defp before?(a, b), do: DateTime.before?(a, b)
  defp non_empty([], default), do: default
  defp non_empty(list, _default), do: list
  defp login(person), do: person |> String.downcase() |> String.replace(" ", "-")
  defp pad(i), do: i |> Integer.to_string() |> String.pad_leading(8, "0")
end
