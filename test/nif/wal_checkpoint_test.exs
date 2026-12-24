defmodule Xqlite.NIF.WalCheckpointTest do
  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1, tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  # SQLite keeps an in-memory and an anonymous temporary database out of WAL mode.
  for {type_tag, prefix, _opener_mfa_ignored_here} <- connection_openers() do
    describe "using #{prefix}" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)
        on_exit(fn -> NIF.close(conn) end)
        {:ok, conn: conn}
      end

      test "a named database outside WAL mode answers the error", %{conn: conn} do
        assert {:error, :not_in_wal_mode} = NIF.wal_checkpoint(conn, :passive, "main")
        assert {:error, :not_in_wal_mode} = Xqlite.wal_checkpoint(conn)
      end

      test "an empty name is rejected and leaves an attached WAL file alone", %{conn: conn} do
        aux = tmp_db_path("checkpoint_aux")
        :ok = NIF.execute_batch(conn, "ATTACH '#{aux}' AS aux; PRAGMA aux.journal_mode = WAL")
        :ok = NIF.execute_batch(conn, "CREATE TABLE aux.t(x); INSERT INTO aux.t VALUES (1)")
        assert File.stat!(aux <> "-wal").size > 0

        assert {:error, {:invalid_db_name, ""}} = NIF.wal_checkpoint(conn, :truncate, "")
        assert File.stat!(aux <> "-wal").size > 0
        {:ok, _} = NIF.query(conn, "PRAGMA wal_checkpoint(TRUNCATE)", [])
        assert File.stat!(aux <> "-wal").size == 0
      end

      test "rejects an unknown mode atom with a structured error", %{conn: conn} do
        assert {:error, {:invalid_checkpoint_mode, :bogus}} =
                 NIF.wal_checkpoint(conn, :bogus, "main")
      end

      test "unknown db_name surfaces as an error", %{conn: conn} do
        assert {:error, {:no_such_database, "nope"}} =
                 NIF.wal_checkpoint(conn, :passive, "nope")
      end
    end
  end

  describe "on a WAL file" do
    setup do
      path = tmp_db_path("checkpoint")
      {:ok, conn} = Xqlite.open(path)
      on_exit(fn -> NIF.close(conn) end)
      :ok = Xqlite.execute_batch(conn, "CREATE TABLE t(x); INSERT INTO t VALUES (1)")
      {:ok, conn: conn, path: path}
    end

    test "every mode answers the page counts from both modules", %{conn: conn} do
      for mode <- [:passive, :full, :restart, :truncate] do
        assert {:ok, %{wal_pages: wal_pages, busy: false}} =
                 NIF.wal_checkpoint(conn, mode, "main")

        assert {:ok, %{checkpointed_pages: done}} = Xqlite.wal_checkpoint(conn, mode)
        assert wal_pages >= 0 and done >= 0
      end
    end
  end
end
