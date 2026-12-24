defmodule Xqlite.NIF.StreamTest do
  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1]

  alias XqliteNIF, as: NIF

  @fk_tables """
  CREATE TABLE p (id INTEGER PRIMARY KEY);
  CREATE TABLE c (id INTEGER PRIMARY KEY,
    pid INTEGER REFERENCES p (id) DEFERRABLE INITIALLY DEFERRED, v);
  """

  for {type_tag, prefix, _opener_mfa_ignored_here} <- connection_openers() do
    describe "#{prefix} streaming" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)

        assert {:ok, 0} =
                 NIF.execute(
                   conn,
                   "CREATE TABLE stream_items (id INTEGER PRIMARY KEY, name TEXT, price REAL);",
                   []
                 )

        for i <- 1..12 do
          assert {:ok, 1} =
                   NIF.execute(
                     conn,
                     "INSERT INTO stream_items (id, name, price) VALUES (?1, ?2, ?3);",
                     [i, "Item #{i}", i + 0.50]
                   )
        end

        on_exit(fn ->
          NIF.close(conn)
        end)

        {:ok, conn: conn}
      end

      test "stream_open/3 with valid SQL returns a handle and correct columns", %{conn: conn} do
        sql = "SELECT id, name, price FROM stream_items;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])
        assert is_reference(stream_handle)
        assert {:ok, ["id", "name", "price"]} == NIF.stream_get_columns(stream_handle)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_open/3 with positional parameters returns a handle and correct columns", %{
        conn: conn
      } do
        sql = "SELECT name, price FROM stream_items WHERE id = ?1;"
        params = [1]
        {:ok, stream_handle} = NIF.stream_open(conn, sql, params)
        assert is_reference(stream_handle)
        assert {:ok, ["name", "price"]} == NIF.stream_get_columns(stream_handle)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_open/3 with nil params works (no parameters)", %{conn: conn} do
        {:ok, stream_handle} = NIF.stream_open(conn, "SELECT 1 AS val;", nil)
        assert {:ok, ["val"]} == NIF.stream_get_columns(stream_handle)

        assert {:ok, %{rows: [[1]]}} = NIF.stream_fetch(stream_handle, 10)
        assert :done == NIF.stream_fetch(stream_handle, 10)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_open/3 with named parameters returns a handle and correct columns", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items WHERE name = :item_name;"
        params = [item_name: "Item 2"]
        {:ok, stream_handle} = NIF.stream_open(conn, sql, params)
        assert is_reference(stream_handle)
        assert {:ok, ["id"]} == NIF.stream_get_columns(stream_handle)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_open/3 with invalid SQL (syntax error) returns an error", %{conn: conn} do
        sql = "SELEKT id FROM stream_items;"

        assert {:error, {:sql_input_error, %{code: 1, sql: ^sql, offset: 0}}} =
                 NIF.stream_open(conn, sql, [])
      end

      test "Xqlite.stream/4 reports a syntax error at open, with the byte offset", %{
        conn: conn
      } do
        assert {:error, {:sql_input_error, %{code: 1, sql: "SELCT 1", offset: 0}}} =
                 Xqlite.stream(conn, "SELCT 1")
      end

      test "stream_open/3 and query/3 classify rejected SQL identically", %{conn: conn} do
        for sql <- [
              "SELCT 1",
              "SELECT * FROM no_such_table_xyz",
              "SELECT nope FROM sqlite_master"
            ] do
          assert {:error, query_reason} = NIF.query(conn, sql, [])
          assert {:error, ^query_reason} = NIF.stream_open(conn, sql, [])
        end
      end

      test "stream_open/3 with SQL for non-existent table returns an error", %{conn: conn} do
        sql = "SELECT id FROM non_existent_table_for_stream;"
        assert {:error, error_details} = NIF.stream_open(conn, sql, [])

        assert {:no_such_table, "non_existent_table_for_stream"} = error_details
      end

      test "stream_open/3 with empty SQL string reports that there is no statement", %{
        conn: conn
      } do
        assert {:error, :no_statement} = NIF.stream_open(conn, "", [])
      end

      test "stream_open/3 with comments-only SQL reports that there is no statement",
           %{conn: conn} do
        sql = "-- This is just a comment;"

        assert {:error, :no_statement} = NIF.stream_open(conn, sql, [])
      end

      test "stream_open/3 refuses a second statement instead of streaming the first",
           %{conn: conn} do
        assert {:error, :multiple_statements} =
                 NIF.stream_open(conn, "SELECT 1; DROP TABLE stream_items", [])

        assert {:ok, %{rows: [[12]]}} =
                 NIF.query(conn, "SELECT count(*) FROM stream_items", [])
      end

      test "stream_open/3 with invalid parameter name (named params) returns an error", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items WHERE name = :name;"
        params = [name: "Item 1", unexpected_param_name: "foo"]

        assert {:error, {:invalid_parameter_name, ":unexpected_param_name"}} ==
                 NIF.stream_open(conn, sql, params)
      end

      test "stream_open/3 with too few positional params is refused", %{conn: conn} do
        sql = "SELECT id, name FROM stream_items WHERE id = ?1 AND name = ?2;"

        assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 1}}} =
                 NIF.stream_open(conn, sql, [1])

        assert :ok = NIF.close(conn)
      end

      test "stream_open/3 with too many positional params returns an error", %{conn: conn} do
        sql = "SELECT id FROM stream_items WHERE id = ?1;"
        params = [1, "extra_param"]

        assert {:error, {:invalid_parameter_count, %{expected: 1, provided: 2}}} =
                 NIF.stream_open(conn, sql, params)

        # The parameters were refused after the statement was prepared; SQLite
        # refuses the close of a connection that still owns one.
        assert :ok = NIF.close(conn)
      end

      test "an empty or nil parameter list is refused by a statement that takes one",
           %{conn: conn} do
        sql = "UPDATE stream_items SET name = ?1;"

        for params <- [[], nil] do
          assert {:error, {:invalid_parameter_count, %{expected: 1, provided: 0}}} =
                   NIF.stream_open(conn, sql, params)

          assert {:error, {:invalid_parameter_count, %{expected: 1, provided: 0}}} =
                   Xqlite.stream(conn, sql, params)
        end

        assert {:ok, %{rows: [["Item 1"]]}} =
                 NIF.query(conn, "SELECT name FROM stream_items WHERE id = 1", [])
      end

      test "stream_open/3 refuses a params term that is no list, and nothing is prepared", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items WHERE id = ?1;"

        for term <- [{:a, 1}, 7, %{a: 1}] do
          assert {:error, {:expected_list, _payload}} = NIF.stream_open(conn, sql, term)
        end

        assert :ok = NIF.close(conn)
      end

      test "stream_fetch/2 retrieves all rows in a single large batch", %{conn: conn} do
        sql = "SELECT id, name, price FROM stream_items ORDER BY id;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        expected_rows = for i <- 1..12, do: [i, "Item #{i}", i + 0.50]
        assert {:ok, %{rows: actual_rows}} = NIF.stream_fetch(stream_handle, 20)
        assert actual_rows == expected_rows

        assert :done == NIF.stream_fetch(stream_handle, 1)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 retrieves all rows in multiple smaller batches", %{conn: conn} do
        sql = "SELECT id FROM stream_items ORDER BY id;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:ok, %{rows: [[1], [2], [3], [4], [5]]}} == NIF.stream_fetch(stream_handle, 5)
        assert {:ok, %{rows: [[6], [7], [8], [9], [10]]}} == NIF.stream_fetch(stream_handle, 5)
        assert {:ok, %{rows: [[11], [12]]}} == NIF.stream_fetch(stream_handle, 5)
        assert :done == NIF.stream_fetch(stream_handle, 1)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 with invalid batch_size (0) returns an error", %{conn: conn} do
        sql = "SELECT id FROM stream_items LIMIT 2;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:error, {:invalid_batch_size, %{provided: 0, minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, 0)

        assert {:ok, %{rows: [[1], [2]]}} == NIF.stream_fetch(stream_handle, 2)
        assert :done == NIF.stream_fetch(stream_handle, 1)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 with invalid batch_size (negative integer) returns an error", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items LIMIT 1;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:error, {:invalid_batch_size, %{provided: -5, minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, -5)

        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 with invalid batch_size (non-integer atom) returns an error", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items LIMIT 1;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:error, {:invalid_batch_size, %{provided: :not_an_integer, minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, :not_an_integer)

        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 with invalid batch_size (non-integer string) returns an error", %{
        conn: conn
      } do
        sql = "SELECT id FROM stream_items LIMIT 1;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:error, {:invalid_batch_size, %{provided: "invalid", minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, "invalid")

        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 reports a float batch size as the caller wrote it", %{conn: conn} do
        sql = "SELECT id FROM stream_items LIMIT 1;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        assert {:error, {:invalid_batch_size, %{provided: 1.0, minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, 1.0)

        assert {:error, {:invalid_batch_size, %{provided: :ten, minimum: 1}}} ==
                 NIF.stream_fetch(stream_handle, :ten)

        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 with a huge batch_size does not crash the VM", %{conn: conn} do
        # A validly-typed but pathological pos_integer batch_size must not abort
        # the BEAM via an eager pre-allocation — it fetches the actual rows and
        # stops. Pre-fix this aborted the OS process (handle_alloc_error).
        sql = "SELECT id FROM stream_items ORDER BY id;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

        huge = 10_000_000_000_000
        assert {:ok, %{rows: rows}} = NIF.stream_fetch(stream_handle, huge)
        assert rows == for(i <- 1..12, do: [i])
        assert :done == NIF.stream_fetch(stream_handle, huge)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 on an empty result set immediately returns :done", %{conn: conn} do
        sql = "SELECT id FROM stream_items WHERE id = 999;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])
        assert :done == NIF.stream_fetch(stream_handle, 5)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 after :done signal consistently returns :done", %{conn: conn} do
        sql = "SELECT id FROM stream_items LIMIT 1;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])
        assert {:ok, %{rows: [[1]]}} == NIF.stream_fetch(stream_handle, 1)
        assert :done == NIF.stream_fetch(stream_handle, 1)
        assert :done == NIF.stream_fetch(stream_handle, 1)
        assert :ok == NIF.stream_close(stream_handle)
      end

      test "stream_fetch/2 after stream_close returns :done", %{conn: conn} do
        sql = "SELECT id FROM stream_items;"
        {:ok, stream_handle} = NIF.stream_open(conn, sql, [])
        assert :ok == NIF.stream_close(stream_handle)
        assert :done == NIF.stream_fetch(stream_handle, 1)
      end

      # A short list used to bind NULL into the parameters nothing reached, so
      # an UPDATE ran with NULLs and reported success. The stored row is the
      # oracle: it is untouched, because the stream never opened.
      test "an UPDATE whose parameter list is short is refused before any fetch",
           %{conn: conn} do
        sql = "UPDATE stream_items SET name = ?2 WHERE id = ?1;"

        assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 1}}} =
                 NIF.stream_open(conn, sql, [1])

        assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 1}}} =
                 Xqlite.stream(conn, sql, [1])

        assert {:ok, %{rows: [["Item 1"]]}} =
                 NIF.query(conn, "SELECT name FROM stream_items WHERE id = 1", [])
      end

      test "stream_fetch/2 reads non-finite floats as sentinel atoms", %{conn: conn} do
        {:ok, handle} = NIF.stream_open(conn, "SELECT 1e308 * 10.0, -1e308 * 10.0;", [])

        assert {:ok, %{rows: [[:positive_infinity, :negative_infinity]]}} =
                 NIF.stream_fetch(handle, 10)

        assert :ok == NIF.stream_close(handle)
      end

      test "stream_close answers the failed commit of the write it ends", %{conn: conn} do
        :ok = NIF.execute_batch(conn, @fk_tables)

        {:ok, stream} =
          NIF.stream_open(conn, "INSERT INTO c (pid) VALUES (99), (98) RETURNING id", [])

        assert {:ok, %{rows: [[_]]}} = NIF.stream_fetch(stream, 1)

        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
                 NIF.stream_close(stream)

        assert :done = NIF.stream_fetch(stream, 1)
      end

      test "a read stopped by an unreadable row answers the failed commit instead", %{
        conn: conn
      } do
        :ok = NIF.execute_batch(conn, @fk_tables)
        bad = "INSERT INTO c (pid, v) VALUES (99, CAST(X'FF' AS TEXT)) RETURNING v"

        later =
          "INSERT INTO c (pid, v) VALUES (99, 'ok'), (99, CAST(X'FF' AS TEXT)) RETURNING v"

        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
                 NIF.query(conn, bad, [])

        {:ok, first} = NIF.stream_open(conn, bad, [])

        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
                 NIF.stream_fetch(first, 1)

        {:ok, second} = NIF.stream_open(conn, later, [])
        assert {:ok, %{rows: [["ok"]]}} = NIF.stream_fetch(second, 2)

        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
                 NIF.stream_fetch(second, 2)

        assert {:ok, %{rows: [[0]]}} = NIF.query(conn, "SELECT count(*) FROM c", [])
      end
    end
  end

  test "isolated: query completes while stream is open, then stream continues" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE cs_t (id INTEGER, val TEXT)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO cs_t VALUES (1, 'a')", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO cs_t VALUES (2, 'b')", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO cs_t VALUES (3, 'c')", [])

    {:ok, stream} = NIF.stream_open(conn, "SELECT id, val FROM cs_t ORDER BY id", [])
    assert {:ok, %{rows: [[1, "a"]]}} = NIF.stream_fetch(stream, 1)

    assert {:ok, %{rows: [[3]], num_rows: 1}} =
             NIF.query(conn, "SELECT count(*) FROM cs_t", [])

    assert {:ok, %{rows: remaining}} = NIF.stream_fetch(stream, 10)
    assert remaining == [[2, "b"], [3, "c"]]

    assert :done = NIF.stream_fetch(stream, 1)
    assert :ok = NIF.stream_close(stream)
    assert :ok = NIF.close(conn)
  end

  test "isolated: stream_fetch behavior with exhaustion and invalid batch_size" do
    assert {:ok, conn} = NIF.open_in_memory(":memory:")
    assert {:ok, 0} = NIF.execute(conn, "CREATE TABLE iso_items (id INTEGER PRIMARY KEY);", [])
    assert {:ok, 1} = NIF.execute(conn, "INSERT INTO iso_items (id) VALUES (1);", [])
    assert {:ok, 1} = NIF.execute(conn, "INSERT INTO iso_items (id) VALUES (2);", [])

    sql = "SELECT id FROM iso_items ORDER BY id LIMIT 2;"
    {:ok, stream_handle} = NIF.stream_open(conn, sql, [])

    assert {:error, {:invalid_batch_size, %{provided: 0, minimum: 1}}} ==
             NIF.stream_fetch(stream_handle, 0),
           "Fetch (batch 0 should error)"

    assert {:error, {:invalid_batch_size, %{provided: -1, minimum: 1}}} ==
             NIF.stream_fetch(stream_handle, -1),
           "Fetch (batch -1 should error)"

    assert {:ok, %{rows: [[1], [2]]}} == NIF.stream_fetch(stream_handle, 2),
           "Fetch (batch 2 - consume all)"

    assert :done == NIF.stream_fetch(stream_handle, 1), "Fetch (batch 1 - after done)"

    assert :ok == NIF.stream_close(stream_handle)
    assert :ok == NIF.close(conn)
  end

  test "isolated: a fetch after the connection closed is :connection_closed" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE sc_t (id INTEGER)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO sc_t VALUES (1)", [])

    {:ok, stream} = NIF.stream_open(conn, "SELECT id FROM sc_t", [])
    :ok = NIF.close(conn)

    assert {:error, :connection_closed} = NIF.stream_fetch(stream, 10)
  end

  test "isolated: multiple streams from the same connection both work" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE ms_t (id INTEGER, val TEXT)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO ms_t VALUES (1, 'a')", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO ms_t VALUES (2, 'b')", [])

    {:ok, stream1} = NIF.stream_open(conn, "SELECT id FROM ms_t ORDER BY id", [])
    {:ok, stream2} = NIF.stream_open(conn, "SELECT val FROM ms_t ORDER BY id", [])

    assert {:ok, %{rows: [[1], [2]]}} = NIF.stream_fetch(stream1, 10)
    assert {:ok, %{rows: [["a"], ["b"]]}} = NIF.stream_fetch(stream2, 10)

    assert :done = NIF.stream_fetch(stream1, 1)
    assert :done = NIF.stream_fetch(stream2, 1)

    :ok = NIF.stream_close(stream1)
    :ok = NIF.stream_close(stream2)
    :ok = NIF.close(conn)
  end

  # A step error ends the batch early: the rows already read are delivered and
  # the error waits for the next fetch.

  defp open_partial_stream(good_rows, batch_size) do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE pb_t (id INTEGER PRIMARY KEY, v)", [])

    for id <- 1..good_rows//1 do
      {:ok, 1} = NIF.execute(conn, "INSERT INTO pb_t VALUES (?1, 'g')", [id])
    end

    {:ok, 1} =
      NIF.execute(conn, "INSERT INTO pb_t VALUES (?1, CAST(X'FF41' AS TEXT))", [good_rows + 1])

    {:ok, stream} = NIF.stream_open(conn, "SELECT id, v FROM pb_t ORDER BY id", [])
    {conn, stream, batch_size}
  end

  test "isolated: a batch that fails mid-way delivers the rows it already read" do
    {conn, stream, batch_size} = open_partial_stream(14, 500)

    assert {:ok, %{rows: rows}} = NIF.stream_fetch(stream, batch_size)
    assert length(rows) == 14
    assert {:error, {:utf8_error, %{}}} = NIF.stream_fetch(stream, batch_size)
    assert :done = NIF.stream_fetch(stream, batch_size)

    NIF.stream_close(stream)
    NIF.close(conn)
  end

  # A stream ends at its first error: the rows before the bad one come back,
  # the error follows, and the rows after it are never read. An Elixir stream
  # that has yielded an error is finished, so carrying on past a bad row
  # silently would be the surprise.
  test "isolated: a stream that errored delivers no row after the bad one" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE after_bad (id INTEGER PRIMARY KEY, v)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO after_bad VALUES (1, 'first')", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO after_bad VALUES (2, CAST(X'FF41' AS TEXT))", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO after_bad VALUES (3, 'third')", [])

    {:ok, stream} = NIF.stream_open(conn, "SELECT v FROM after_bad ORDER BY id", [])

    assert {:ok, %{rows: [["first"]]}} = NIF.stream_fetch(stream, 10)
    assert {:error, {:utf8_error, %{}}} = NIF.stream_fetch(stream, 10)
    assert :done = NIF.stream_fetch(stream, 10)
    assert :done = NIF.stream_fetch(stream, 10)

    NIF.stream_close(stream)
    NIF.close(conn)
  end

  for bs <- [1, 3, 500] do
    test "isolated: a bad value opening its batch answers at once (batch size #{bs})" do
      {conn, stream, batch_size} = open_partial_stream(0, unquote(bs))

      assert {:error, {:utf8_error, %{}}} = NIF.stream_fetch(stream, batch_size)
      assert :done = NIF.stream_fetch(stream, batch_size)

      NIF.stream_close(stream)
      NIF.close(conn)
    end
  end

  test "isolated: a fetch after closing a stream that errored is :done" do
    {conn, stream, batch_size} = open_partial_stream(3, 2)

    assert {:ok, %{rows: [_, _]}} = NIF.stream_fetch(stream, batch_size)
    assert {:ok, %{rows: [_]}} = NIF.stream_fetch(stream, batch_size)
    assert {:error, {:utf8_error, %{}}} = NIF.stream_fetch(stream, batch_size)

    assert :ok = NIF.stream_close(stream)
    assert :done = NIF.stream_fetch(stream, batch_size)

    NIF.close(conn)
  end

  test "isolated: a fetch after the connection closed under an errored stream is closed" do
    {conn, stream, batch_size} = open_partial_stream(4, 500)

    assert {:ok, %{rows: rows}} = NIF.stream_fetch(stream, batch_size)
    assert length(rows) == 4

    assert :ok = NIF.close(conn)
    assert {:error, :connection_closed} = NIF.stream_fetch(stream, batch_size)

    NIF.stream_close(stream)
  end

  test "isolated: returns utf8_error for invalid UTF-8 in TEXT column via stream" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE utf8_t (val TEXT)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO utf8_t VALUES (CAST(X'FFFE8041' AS TEXT))", [])

    {:ok, stream} = NIF.stream_open(conn, "SELECT val FROM utf8_t", [])

    assert {:error, {:utf8_error, %{column: column, message: reason}}} =
             NIF.stream_fetch(stream, 10)

    assert column == 0
    assert is_binary(reason)
    assert String.contains?(reason, "utf-8")
    NIF.stream_close(stream)
    NIF.close(conn)
  end

  test "isolated: zero-length blob returns empty binary via stream" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE blob_s (data BLOB)", [])
    {:ok, 1} = NIF.execute(conn, "INSERT INTO blob_s VALUES (x'')", [])

    {:ok, stream} = NIF.stream_open(conn, "SELECT data FROM blob_s", [])
    assert {:ok, %{rows: [[val]]}} = NIF.stream_fetch(stream, 10)
    assert val == <<>>
    NIF.stream_close(stream)
    NIF.close(conn)
  end
end
