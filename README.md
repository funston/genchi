# Genchi

A board that shows what your team's coding agents are doing and what needs a person's attention.

Agents write code faster than people can check it. Genchi reads GitHub, Linear and Slack and shows three views:

- **Observe**: what got merged, and whether a person or CI checked it.
- **Attention**: every decision waiting on each person, ranked, with milestones pulling related work up.
- **Alerts**: where the team has broken its own standards.

*Genchi genbutsu* (現地現物) is Toyota's "go and see for yourself".

![The Observe view, with demo data](docs/observe.png)
![The Attention view in the neon theme, with demo data](docs/attention.png)

## Try the demo

**[Open the live demo](https://funston.github.io/genchi/)**, or run it yourself. It needs Elixir 1.18 or later, and no accounts.

    mix deps.get
    mix genchi.demo

Open http://localhost:8766/. The team is made of rock musicians, the repos are albums and the pull requests are tracks.
Each run is random; `--seed 6` gives nearly the same one each time. Demo data stays in `demo/`.

## Use it with your team

1. Create `config.json` with your GitHub organization (or user):

       {"github": {"org": "your-org"}}

2. Copy `.env.example` to `.env` and add the tokens you have. A source with no token is skipped.

   | Token | Needs |
   |---|---|
   | `GITHUB_TOKEN` | read access to the repos: contents, pull requests, checks and commit statuses |
   | `LINEAR_API_KEY` | a personal API key with read access |
   | `SLACK_BOT_TOKEN` | a bot with `channels:read`, `channels:history` and `users:read` (public channels only; add the bot to the ones you want read) |

3. Start it:

       mix deps.get
       mix genchi.server

   Open http://localhost:8765/. It collects at once, then every hour. To collect just once, without serving, run
   `mix genchi.collect`.

**There is no login.** Anyone who can reach the port can read the board, including Slack excerpts, and save milestones.
By default only your own machine can. To share it on a private network, set `"server": {"host": "::"}`.

## Settings

`config.default.json` holds the defaults. Put only what you want to change in `config.json`; objects merge, everything
else replaces. A misspelled setting is an error. `config.json`, `.env` and `data/` are not in git.

| Setting | What it does |
|---|---|
| `title`, `tagline`, `theme` | the page's name and starting theme (`mint`, `console` or `neon`) |
| `demo` | marks the board as a demo and disables its outside links |
| `github.org` | the organization or user to watch |
| `github.web`, `github.api` | for GitHub Enterprise: `https://host` and `https://host/api/v3` |
| `linear.team_keys` | issue prefixes, such as `["ENG"]`; found automatically if empty |
| `collect_minutes` | how often the server collects; 0 for never |
| `window_days` | how far back the board looks |
| `active_days` | hide repos with no commit in this many days |
| `ask_days` | drop Slack mentions and unchecked agent commits older than this from Attention |
| `exclude_repos` | repos to hide |
| `people` | one person's names across tools: `{"Kate Bush": ["kbush", "kate"]}` |
| `projects` | ties a Linear project to repos, Slack channels and keywords: `{"Hounds of Love": {"repos": ["hounds"], "channels": ["hounds-dev"], "keywords": ["fairlight"]}}` |
| `agents` | how to recognize an agent: `names` of accounts, and `text` patterns (regular expressions) in commits and PRs |
| `attention` | the ranking weights |
| `standards` | the thresholds behind Alerts |
| `server.host`, `server.port` | where the board listens |

`GENCHI_CONFIG` and `GENCHI_HOME` point to a different config file or data folder.

## How it works

One supervised Elixir app. `Genchi.Collector` reads GitHub, Linear and Slack in parallel into a SQLite file of events,
and `Genchi.Export` turns that into `data.json`. `Genchi.Web` serves `board.html`, a single page that draws everything
from that file and loads D3 and fonts from public CDNs.

## Tests

    mix test

## License

[MIT](LICENSE)
