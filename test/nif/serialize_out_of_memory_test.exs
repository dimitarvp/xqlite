defmodule Xqlite.NIF.SerializeOutOfMemoryTest do
  @moduledoc """
  `serialize/2` copies the database into a buffer SQLite allocates, and gives
  the buffer back. `PRAGMA hard_heap_limit` holds for the whole OS process and
  only goes down, so this file sets it for itself alone. SQLite frees no cached
  page for the buffer, so the page cache is kept small beside it.
  """

  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  @heap_limit 16_000_000
  @insert "INSERT INTO t VALUES (zeroblob(10000000))"

  test "serialize/2 gives its buffer back, and an image over the heap limit answers out of memory" do
    path = tmp_db_path("serialize_out_of_memory")
    assert {:ok, conn} = Xqlite.open(path, cache_size: {:kib, 2_000})
    assert :ok = Xqlite.execute_batch(conn, "CREATE TABLE t (v); #{@insert};")
    assert :ok = Xqlite.Pragma.put(conn, :hard_heap_limit, @heap_limit)

    for _ <- 1..3, do: assert({:ok, _image} = Xqlite.serialize(conn))

    assert {:ok, 1} = XqliteNIF.execute(conn, @insert, [])
    assert {:error, {:sqlite_failure, %{code: 7, extended_code: 7}}} = Xqlite.serialize(conn)
    assert :ok = Xqlite.close(conn)
  end
end
