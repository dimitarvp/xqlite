defmodule Xqlite.NIF.LargeStackEveryCallTest do
  @moduledoc """
  SQL as deep as the limits accept, through the calls that compile or run it outside a query.
  A call that runs SQLite on its thread's own stack ends the VM here.
  """
  use ExUnit.Case, async: true

  import Xqlite.ConnCase
  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  @one "CREATE TABLE one (x INTEGER); INSERT INTO one VALUES (1);"
  @sum "x" <> String.duplicate(" + 1", 189)
  @deep "SELECT x FROM " <>
          Enum.reduce(1..3, "one", fn _, from -> "(SELECT #{@sum} AS x FROM #{from})" end)

  for_each_opener "deep SQL" do
    setup %{conn: conn} do
      assert :ok = NIF.execute_batch(conn, @one)
    end

    test "a statement compiled again inside its step answers its row", %{conn: conn} do
      assert {:ok, stmt} = NIF.stmt_prepare(conn, @deep)
      assert :ok = NIF.execute_batch(conn, "CREATE TABLE later (x)")
      assert {:row, [568]} = NIF.stmt_step(stmt)
      assert {:ok, %{rows: [[1]]}} = NIF.query(conn, "SELECT x FROM one", [])
      assert :ok = NIF.stmt_finalize(stmt)
    end

    test "a stream compiled again inside its first fetch answers its row", %{conn: conn} do
      assert {:ok, stream} = NIF.stream_open(conn, @deep, [])
      assert :ok = NIF.execute_batch(conn, "CREATE TABLE later (x)")
      assert {:ok, %{rows: [[568]]}} = NIF.stream_fetch(stream, 1)
      assert {:ok, %{rows: [[1]]}} = NIF.query(conn, "SELECT x FROM one", [])
      assert :ok = NIF.stream_close(stream)
    end

    test "a batch stores its row", %{conn: conn} do
      batch = "CREATE TABLE later (x); INSERT INTO later " <> @deep
      assert :ok = NIF.execute_batch(conn, batch)
      assert {:ok, %{rows: [[568]]}} = NIF.query(conn, "SELECT x FROM later", [])
    end
  end

  test "a file that stores a deep view opens, and the view answers its row" do
    path = tmp_db_path("deep_view")
    assert {:ok, conn} = NIF.open(path)
    assert :ok = NIF.execute_batch(conn, @one <> "CREATE VIEW deep AS " <> @deep)
    assert :ok = NIF.close(conn)

    for opener <- [:open, :open_readonly] do
      assert {:ok, conn} = apply(NIF, opener, [path])
      assert {:ok, %{rows: [[568]]}} = NIF.query(conn, "SELECT x FROM deep", [])
      assert :ok = NIF.close(conn)
    end
  end
end
