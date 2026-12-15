import Config

# Logger with correlation_id support
config :logger,
  level: :info,
  backends: [:console]

config :logger, :console,
  format: "[$time] [$level] $message\n",
  metadata: [:correlation_id]

config :bot_army_chore, :deployment_status, "experimental"
# Load .env for local development — never under :test. `.env` is gitignored and carries
# `NATS_PORT=4222`; `System.put_env/2` writes the VM's own env table, which is exactly
# what `Connection.pick_servers/2` reads (opts -> app config -> env -> default), so a
# shell-exported `NATS_PORT=42991` is overwritten *inside the VM* and cannot save a run.
# On 2026-10-13 a `mix test` in `bot_army_fitness` published a real
# `gossip.social.invite` into gtd's production log that way.
# docs/runbooks/KNOWN_ISSUE_DOTENV_IN_VM_OVERRIDES_THE_TEST_BROKER.md
if config_env() != :test and File.exists?(".env") do
  File.stream!(".env")
  |> Stream.map(&String.trim_trailing/1)
  |> Stream.reject(&String.starts_with?(&1, "#"))
  |> Stream.reject(&(&1 == ""))
  |> Enum.each(fn line ->
    case String.split(line, "=", parts: 2) do
      [key, value] -> System.put_env(key, value)
      _ -> nil
    end
  end)
end

# Where this bot's test suite is allowed to publish.
#
# `Connection.pick_servers/2` resolves opts -> app config -> `NATS_PORT`/`NATS_HOST` in
# the environment -> 4223. App config is checked *before* the environment, which is the
# only reason this line can be trusted: an exported `NATS_PORT=4222` is overridden here
# instead of being obeyed.
#
# On 2026-12-15 a `make test-all` ran from a shell that exported `NATS_PORT=4222`. Every
# bot suite connected to the *production* broker, and the handler tests published real
# `outcomes.*` events — 22 `workout_log_invalid`, 6 `chore_create_invalid`, 4+4 terrain
# session failures — which the fleet's new activity axis recorded as a day of work. A
# test that publishes a fabricated outcome is worse than a test that fails: it writes a
# false memory, and nothing downstream can tell it from the truth.
#
# So a test run cannot choose production, whatever the shell says.
if config_env() == :test do
  config :bot_army_library_runtime, :nats, servers: [{"localhost", 4223}]
end

# Chore bot configuration
config :bot_army_chore, :household_members, ["Alice", "Bob", "Charlie"]

# Ecto repositories for migrations
config :bot_army_chore, ecto_repos: [BotArmyChore.Repo]

# Intent thresholds for chore heartbeat decisions
config :bot_army_chore, :intent_thresholds, %{
  overdue_count: %{min: 1, weight: 0.8},
  random_threshold: 0.3
}

# Database configuration
# Priority: BOT_ARMY_CHORE_DB_* (set by Salt/Jenkins) > DATABASE_* (from .env for local dev) > defaults
db_config = [
  database:
    System.get_env("BOT_ARMY_CHORE_DB_NAME") || System.get_env("DATABASE_NAME", "ergon_chore_dev"),
  hostname:
    System.get_env("BOT_ARMY_CHORE_DB_HOST") || System.get_env("DATABASE_HOST", "localhost"),
  port:
    String.to_integer(
      System.get_env("BOT_ARMY_CHORE_DB_PORT") || System.get_env("DATABASE_PORT", "30003")
    ),
  username:
    System.get_env("BOT_ARMY_CHORE_DB_USER") || System.get_env("DATABASE_USER", "postgres"),
  password:
    System.get_env("BOT_ARMY_CHORE_DB_PASSWORD") ||
      System.get_env("DATABASE_PASSWORD", "postgres"),
  pool_size: 10
]

config :bot_army_chore, BotArmyChore.Repo, db_config

# Import environment-specific config
if File.exists?("config/#{Mix.env()}.exs") do
  import_config "#{Mix.env()}.exs"
end

