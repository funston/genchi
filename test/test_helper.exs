# no tokens, no network: the tests use a demo in a temporary folder, never touching your data
for token <- ~w(GITHUB_TOKEN LINEAR_API_KEY SLACK_BOT_TOKEN), do: System.delete_env(token)
dir = Path.join(System.tmp_dir!(), "genchi-test-#{System.pid()}")
Logger.configure(level: :warning)
Genchi.Demo.build(dir, 1)
ExUnit.after_suite(fn _ -> File.rm_rf!(dir) end)
ExUnit.start()
