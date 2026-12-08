defmodule Genchi.DB do
  @moduledoc "The event log, in SQLite. Append-only: an event already stored is ignored."
  alias Exqlite.Sqlite3
  alias Genchi.{Config, Event}

  @schema """
  create table if not exists events(
    id integer primary key, source text, source_id text, ts text, kind text,
    actor text, actor_type text, ref text, payload text, unique(source, source_id))
  """

  @insert "insert or ignore into events(source,source_id,ts,kind,actor,actor_type,ref,payload) values(?,?,?,?,?,?,?,?)"

  @doc "Opens the database for the length of `fun`."
  def with_db(fun) do
    File.mkdir_p!(Config.home())
    {:ok, db} = Sqlite3.open(Config.path("genchi.db"))

    try do
      :ok = Sqlite3.execute(db, "pragma busy_timeout = 30000")
      :ok = Sqlite3.execute(db, @schema)
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  def insert(_db, []), do: :ok

  def insert(db, events) do
    :ok = Sqlite3.execute(db, "begin immediate")
    {:ok, stmt} = Sqlite3.prepare(db, @insert)

    for %Event{} = e <- events do
      :ok =
        Sqlite3.bind(stmt, [e.source, e.id, e.ts, e.kind, e.actor, e.type, e.ref, Jason.encode!(e.payload)])

      :done = Sqlite3.step(db, stmt)
      :ok = Sqlite3.reset(stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.execute(db, "commit")
  rescue
    e ->
      Sqlite3.execute(db, "rollback")
      reraise e, __STACKTRACE__
  end

  @doc "Every event, oldest first."
  def events(db) do
    {:ok, stmt} =
      Sqlite3.prepare(
        db,
        "select source, source_id, ts, kind, actor, actor_type, ref, payload from events order by ts, id"
      )

    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)

    for [source, id, ts, kind, actor, type, ref, payload] <- rows do
      %Event{
        source: source,
        id: id,
        ts: ts,
        kind: kind,
        actor: actor,
        type: type,
        ref: ref,
        payload: Jason.decode!(payload)
      }
    end
  end
end
