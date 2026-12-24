defmodule Xqlite.HeapLimitsTest do
  @moduledoc """
  What `soft_heap_limit` and `hard_heap_limit` do to page caches that hold more
  than the limit. Both belong to the whole OS process, and the hard one only
  goes down, so this file sets them for itself alone.
  """

  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias Xqlite.Pragma

  @table_bytes 10_000_000
  @seed "CREATE TABLE t (v); WITH RECURSIVE n(i) AS " <>
          "(SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10000) " <>
          "INSERT INTO t SELECT zeroblob(1000) FROM n;"

  test "neither limit frees a cached page: the soft one stops a cache's growth, the hard one fails the read" do
    path = tmp_db_path("heap_limits")
    assert {:ok, full} = Xqlite.open(path)
    assert {:ok, other} = Xqlite.open(path)
    assert :ok = Xqlite.execute_batch(full, @seed)
    cached = cached_bytes(full)
    assert cached > @table_bytes

    assert :ok = Pragma.put(full, :soft_heap_limit, 4_000_000)
    assert {:ok, 4_000_000} = Pragma.get(other, :soft_heap_limit)
    assert {:ok, %{rows: [[@table_bytes]]}} = read_all(other)
    assert cached_bytes(full) == cached
    assert cached_bytes(other) < 1_000_000

    assert :ok = Pragma.put(full, :soft_heap_limit, :unlimited)
    assert :ok = Pragma.put(full, :hard_heap_limit, 14_000_000)
    assert {:error, {:sqlite_failure, %{code: 7, extended_code: 7}}} = read_all(other)
    assert cached_bytes(full) == cached

    assert :ok = Pragma.put(full, :soft_heap_limit, 12_000_000)
    assert {:ok, %{rows: [[@table_bytes]]}} = read_all(other)
    assert :ok = Xqlite.shrink_memory(full)
    assert cached_bytes(full) < 1_000_000

    for conn <- [full, other], do: assert(:ok = Xqlite.close(conn))
  end

  defp read_all(conn), do: Xqlite.query(conn, "SELECT sum(length(v)) FROM t", [])

  defp cached_bytes(conn) do
    assert {:ok, %{cache_used: bytes}} = Xqlite.connection_stats(conn)
    bytes
  end
end
