defmodule GenchiTest do
  use ExUnit.Case
  import Plug.Test, only: [conn: 2, conn: 3]
  import Plug.Conn, only: [put_req_header: 3]
  alias Genchi.{Actor, Claim, Config, GitHub, HTTP, Linear, Slack, Web}

  describe "config" do
    test "objects merge and lists replace" do
      assert Config.merge(%{"a" => %{"x" => 1, "y" => 2}, "l" => [1]}, %{"a" => %{"y" => 3}, "l" => [2]}) ==
               %{"a" => %{"x" => 1, "y" => 3}, "l" => [2]}
    end

    test "typos and wrong types are errors" do
      base = %{"window_days" => 30, "github" => %{"org" => ""}, "people" => %{}}

      for bad <- [
            %{"windw_days" => 3},
            %{"window_days" => "3"},
            %{"window_days" => true},
            %{"github" => %{"orgg" => "x"}},
            %{"people" => []}
          ] do
        assert_raise ArgumentError, fn -> Config.merge(base, bad) end
      end
    end

    test "people are free-form and notes are ignored" do
      assert Config.merge(%{"people" => %{}}, %{"people" => %{"Ann" => ["ann1"]}, "_note" => "hi"}) ==
               %{"people" => %{"Ann" => ["ann1"]}}
    end

    test "aliases" do
      assert Config.person("Keith-Moon") == "Keith Moon"
      assert Config.person("stranger") == "stranger"
    end
  end

  describe "collecting" do
    test "a PR's claim and proof" do
      assert Claim.parse("> caveat\n\n## Summary\nDoes **X**.\n\nMore.\n\n## Test plan\nran it") ==
               {"Does X.", "ran it"}

      assert Claim.parse("```\n# not a heading\n```") == {"```\n# not a heading\n```", ""}
      assert Claim.parse("") == {"", ""}
      assert Claim.parse(nil) == {"", ""}
    end

    test "issue ids are only this workspace's" do
      assert Linear.issue_ids("TRK-12 UTF-8 SHA-256 trk-3", Linear.issue_re()) == ["TRK-12", "TRK-3"]
    end

    test "agents are told from people" do
      assert Actor.github(%{"login" => "kate"}, "fix\n\nCo-Authored-By: Claude <x>") == {"kate", "agent"}
      assert Actor.github(%{"login" => "kate"}, "fix") == {"kate", "human"}
      assert Actor.github(%{"login" => "dependabot[bot]"}) == {"dependabot[bot]", "bot"}
      assert Actor.github(nil) == {"ghost", "unknown"}
    end

    test "a PR becomes events" do
      user = %{"login" => "kate", "__typename" => "User"}

      commit = %{
        "oid" => "abc",
        "message" => "one\ntwo",
        "committedDate" => "2026-01-01T00:00:00Z",
        "author" => %{"user" => user}
      }

      pr = %{
        "title" => "TRK-1: x",
        "body" => "Does x.",
        "headRefName" => "trk-2",
        "author" => user,
        "mergedBy" => nil,
        "createdAt" => "a",
        "updatedAt" => "b",
        "mergedAt" => nil,
        "closedAt" => "c",
        "reviews" => %{
          "nodes" => [
            %{"id" => "r", "author" => user, "state" => "PENDING", "submittedAt" => nil, "body" => ""}
          ]
        },
        "comments" => %{"nodes" => []},
        "commits" => %{"nodes" => [%{"commit" => commit}]}
      }

      events = GitHub.pr_events(pr, "r#1", Linear.issue_re())
      assert Enum.map(events, & &1.kind) == ["pr_opened", "pr_body", "pr_closed", "commit", "checks"]
      assert hd(events).payload.linear == ["TRK-1", "TRK-2"]
    end

    test "pages are fetched only as needed" do
      fetch = fn
        nil -> {[3, 2], :next}
        :next -> flunk("fetched a page nobody asked for")
      end

      assert fetch |> HTTP.pages() |> Enum.take_while(&(&1 > 2)) == [3]
    end

    test "Slack times sort with the others" do
      assert Slack.timestamp("1796067275.356000") == "2026-11-30T19:34:35.356000Z"
    end
  end

  test "the demo has every kind of ask and every source" do
    d = Config.read_json("data.json")
    assert d["asks"] |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.sort() == ~w(commit linear pr slack)
    assert d["sources"] == ~w(github linear slack)
    for key <- ~w(prs issues msgs traces), do: assert(Enum.any?(d[key]))
    people = Map.keys(Config.get("people"))
    for [_, person | _] <- d["asks"], do: assert(person in people)
  end

  describe "the server" do
    setup do
      start_supervised!(Genchi.Store)
      :ok
    end

    defp call(method, path, body \\ nil, type \\ "application/json") do
      conn =
        if body,
          do: conn(method, path, body) |> put_req_header("content-type", type),
          else: conn(method, path)

      Web.call(conn, Web.init([]))
    end

    test "serves the board and nothing else" do
      for p <- ~w(/ /data.json /milestones.json /verdicts.json), do: assert(call(:get, p).status == 200, p)

      for p <- ~w(/config.json /.env /genchi.db /demo/genchi.db /../mix.exs /%2e%2e/mix.exs //etc/passwd) do
        assert call(:get, p).status == 404, p
      end
    end

    test "milestones are saved once per rev, and only in the right shape" do
      put = &call(:put, "/milestones.json", Jason.encode!(&1)).status
      m = %{goal: "Go on tour"}
      rev = Config.read_json("milestones.json")["rev"]
      assert put.(%{rev: rev, milestones: [m]}) == 200
      assert put.(%{rev: rev, milestones: []}) == 409
      assert put.(%{rev: rev + 1, milestones: [%{goal: " "}]}) == 400
      assert put.(%{rev: rev + 1, milestones: [Map.put(m, :script, "x")]}) == 400
      assert put.([]) == 400
      assert call(:put, "/milestones.json", "{").status == 400
      assert call(:put, "/milestones.json", String.duplicate("x", 600_000)).status == 413
      assert [%{"goal" => "Go on tour"}] = Config.read_json("milestones.json")["milestones"]
    end

    test "a verdict needs evidence and JSON" do
      v = %{key: "a#1", ref: "a#1", sha: "", verdict: "verified", by: "Kate Bush", evidence: "played it back"}
      post = fn v, type -> call(:post, "/verdicts.json", Jason.encode!(v), type).status end
      assert post.(%{v | evidence: " "}, "application/json") == 400
      assert post.(%{v | verdict: "fine"}, "application/json") == 400
      assert post.(v, "text/plain") == 404
      assert post.(v, "application/json") == 200
    end
  end
end
