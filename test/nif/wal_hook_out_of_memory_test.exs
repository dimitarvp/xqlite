defmodule Xqlite.NIF.WalHookOutOfMemoryTest do
  @moduledoc """
  SQLite takes xqlite's WAL callback off while it compiles
  `PRAGMA wal_autocheckpoint = N`, so a compile that runs out of memory after
  that point has already silenced the connection's WAL subscribers. A PRAGMA
  value with many trailing spaces fills SQLite's heap, and the shortest one that
  no longer fits fails at the compile's last allocations. `PRAGMA hard_heap_limit`
  holds for the whole OS process and only goes down, so this file sets it for
  itself alone.
  """

  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  @heap_limit 16_000_000

  test "a wal_autocheckpoint write keeps the subscribers wherever it runs out of memory" do
    assert {:ok, conn} = Xqlite.open(tmp_db_path("walhook_out_of_memory"))
    assert :ok = Xqlite.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY)")
    assert {:ok, hook} = XqliteNIF.register_wal_hook(conn, self())
    assert :ok = Xqlite.Pragma.put(conn, :hard_heap_limit, @heap_limit)
    statements = use_up_small_allocations(conn)

    assert :fits = write_padded(conn, 0)
    assert :out_of_memory = write_padded(conn, @heap_limit)
    narrow(conn, 0, @heap_limit)

    Enum.each(statements, &Xqlite.finalize/1)
    assert :ok = XqliteNIF.unregister_wal_hook(conn, hook)
    assert :ok = Xqlite.close(conn)
  end

  # SQLite serves small allocations from a pool each connection gets at its open,
  # which the heap limit does not count; statements left open fill the pool.
  defp use_up_small_allocations(conn) do
    for _ <- 1..200 do
      assert {:ok, statement} = Xqlite.prepare(conn, "SELECT 1")
      statement
    end
  end

  defp narrow(_conn, fits, too_long) when too_long - fits == 1, do: :ok

  defp narrow(conn, fits, too_long) do
    middle = div(fits + too_long, 2)

    case write_padded(conn, middle) do
      :fits -> narrow(conn, middle, too_long)
      :out_of_memory -> narrow(conn, fits, middle)
    end
  end

  defp write_padded(conn, spaces) do
    value = "5" <> String.duplicate(" ", spaces)
    answer = XqliteNIF.set_pragma(conn, "wal_autocheckpoint", value)
    assert {:ok, 1} = XqliteNIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    assert_receive {:xqlite_wal, "main", _pages}, 5_000

    case answer do
      {:ok, 5} -> :fits
      {:error, {:cannot_execute_pragma, _sql, _reason}} -> :out_of_memory
    end
  end
end
