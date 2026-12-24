defmodule Xqlite.NIF.BlobTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  @sql_enders [
    "UPDATE bl_end SET data = data WHERE id = 1",
    "UPDATE bl_end SET other = 1 WHERE id = 1",
    "DELETE FROM bl_end WHERE id = 1",
    "INSERT OR REPLACE INTO bl_end VALUES (1, zeroblob(4), 9)",
    "ROLLBACK"
  ]

  for_each_opener "blob I/O" do
    test "open and close a blob handle", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_oc (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_oc VALUES (1, zeroblob(100));
        """)

      assert {:ok, blob} = NIF.blob_open(conn, "main", "bl_oc", "data", 1, false)
      assert :ok = NIF.blob_close(blob)
    end

    test "blob_close is idempotent", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_idem (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_idem VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_idem", "data", 1, false)
      assert :ok = NIF.blob_close(blob)
      assert :ok = NIF.blob_close(blob)
    end

    test "blob_size returns correct size", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_sz (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_sz VALUES (1, zeroblob(4096));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_sz", "data", 1, true)
      assert {:ok, 4096} = NIF.blob_size(blob)
      NIF.blob_close(blob)
    end

    test "blob_size of zero-length blob", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_sz0 (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_sz0 VALUES (1, zeroblob(0));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_sz0", "data", 1, true)
      assert {:ok, 0} = NIF.blob_size(blob)
      NIF.blob_close(blob)
    end

    test "read entire blob", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rd (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rd VALUES (1, X'DEADBEEF');
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rd", "data", 1, true)
      assert {:ok, <<0xDE, 0xAD, 0xBE, 0xEF>>} = NIF.blob_read(blob, 0, 4)
      NIF.blob_close(blob)
    end

    test "read partial blob from offset", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rdp (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rdp VALUES (1, X'0102030405');
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rdp", "data", 1, true)
      assert {:ok, <<3, 4>>} = NIF.blob_read(blob, 2, 2)
      NIF.blob_close(blob)
    end

    test "read past end clamps to available bytes", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rdc (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rdc VALUES (1, X'AABB');
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rdc", "data", 1, true)
      assert {:ok, <<0xBB>>} = NIF.blob_read(blob, 1, 100)
      NIF.blob_close(blob)
    end

    test "read at offset beyond size returns empty", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rdb (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rdb VALUES (1, X'FF');
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rdb", "data", 1, true)
      assert {:ok, <<>>} = NIF.blob_read(blob, 100, 10)
      NIF.blob_close(blob)
    end

    # A read is a window: it answers the bytes that are there, whatever they
    # are, and an empty binary once the window starts at or past the end. A
    # write is not: it refuses to go past the end instead of writing less.
    test "a read is a window over the bytes that are there", %{conn: conn} do
      value = :binary.copy("z", 30) <> <<0, 255>> <> :binary.copy("q", 35)

      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_window (id INTEGER PRIMARY KEY, data BLOB);
        """)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO bl_window VALUES (1, ?1)", [value])
      {:ok, blob} = NIF.blob_open(conn, "main", "bl_window", "data", 1, false)

      assert {:ok, 67} = NIF.blob_size(blob)
      assert {:ok, ^value} = NIF.blob_read(blob, 0, 67)
      assert {:ok, <<122, 122, 0, 255, 113, 113>>} = NIF.blob_read(blob, 28, 6)
      assert {:ok, "qqqqqqq"} = NIF.blob_read(blob, 60, 100)
      assert {:ok, ""} = NIF.blob_read(blob, 67, 1)
      assert {:ok, ""} = NIF.blob_read(blob, 68, 1)
      assert {:ok, ""} = NIF.blob_read(blob, 0, 0)

      assert {:error, {:blob_write_out_of_bounds, %{offset: 66, byte_size: 2, blob_size: 67}}} =
               NIF.blob_write(blob, 66, <<1, 2>>)

      assert_raise ArgumentError, fn -> NIF.blob_read(blob, 0, -1) end
      assert_raise ArgumentError, fn -> NIF.blob_read(blob, -1, 4) end

      NIF.blob_close(blob)
    end

    test "read zeroblob returns all zeros", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rdz (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rdz VALUES (1, zeroblob(1024));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rdz", "data", 1, true)
      assert {:ok, data} = NIF.blob_read(blob, 0, 1024)
      assert data == :binary.copy(<<0>>, 1024)
      NIF.blob_close(blob)
    end

    test "write and read back", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_wr (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_wr VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_wr", "data", 1, false)
      :ok = NIF.blob_write(blob, 0, <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10>>)
      assert {:ok, <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10>>} = NIF.blob_read(blob, 0, 10)
      NIF.blob_close(blob)
    end

    test "write at offset", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_wro (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_wro VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_wro", "data", 1, false)
      :ok = NIF.blob_write(blob, 5, <<0xFF, 0xFE>>)

      assert {:ok, data} = NIF.blob_read(blob, 0, 10)
      assert binary_part(data, 5, 2) == <<0xFF, 0xFE>>
      assert binary_part(data, 0, 5) == <<0, 0, 0, 0, 0>>
      NIF.blob_close(blob)
    end

    test "write persists after blob close", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_wrp (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_wrp VALUES (1, zeroblob(4));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_wrp", "data", 1, false)
      :ok = NIF.blob_write(blob, 0, <<0xCA, 0xFE, 0xBA, 0xBE>>)
      NIF.blob_close(blob)

      assert {:ok, %{rows: [[<<0xCA, 0xFE, 0xBA, 0xBE>>]]}} =
               NIF.query(conn, "SELECT data FROM bl_wrp WHERE id = 1", [])
    end

    # Each payload leads with a UTF-8 continuation byte, so it binds as a BLOB, not TEXT.
    test "query round-trips BLOB values byte-exact across the heap/resource threshold",
         %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE bl_enc (id INTEGER PRIMARY KEY, data BLOB);")

      for {id, size} <- [{1, 1}, {2, 63}, {3, 64}, {4, 65}, {5, 200}, {6, 4096}] do
        payload =
          :binary.list_to_bin(Enum.map(0..(size - 1)//1, fn i -> 0x80 + rem(i, 0x40) end))

        assert byte_size(payload) == size

        {:ok, 1} =
          NIF.execute(conn, "INSERT INTO bl_enc(id, data) VALUES (?1, ?2)", [id, payload])

        assert {:ok, %{rows: [[^payload]]}} =
                 NIF.query(conn, "SELECT data FROM bl_enc WHERE id = ?1", [id])
      end
    end

    test "write on read-only blob returns error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_wro_ro (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_wro_ro VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_wro_ro", "data", 1, true)
      assert {:error, _} = NIF.blob_write(blob, 0, <<1, 2, 3>>)
      NIF.blob_close(blob)
    end

    test "write exceeding blob size returns error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_overflow (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_overflow VALUES (1, zeroblob(5));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_overflow", "data", 1, false)
      assert {:error, _} = NIF.blob_write(blob, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>)
      NIF.blob_close(blob)
    end

    test "write at offset that would exceed blob size returns error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_off_overflow (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_off_overflow VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_off_overflow", "data", 1, false)
      assert {:error, _} = NIF.blob_write(blob, 8, <<1, 2, 3, 4, 5>>)
      NIF.blob_close(blob)
    end

    test "reopen moves to different row", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_ro (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_ro VALUES (1, X'AAAA');
        INSERT INTO bl_ro VALUES (2, X'BBBB');
        INSERT INTO bl_ro VALUES (3, X'CCCC');
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_ro", "data", 1, true)
      assert {:ok, <<0xAA, 0xAA>>} = NIF.blob_read(blob, 0, 2)

      :ok = NIF.blob_reopen(blob, 2)
      assert {:ok, <<0xBB, 0xBB>>} = NIF.blob_read(blob, 0, 2)

      :ok = NIF.blob_reopen(blob, 3)
      assert {:ok, <<0xCC, 0xCC>>} = NIF.blob_read(blob, 0, 2)

      NIF.blob_close(blob)
    end

    test "reopen updates blob_size", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_ros (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_ros VALUES (1, zeroblob(100));
        INSERT INTO bl_ros VALUES (2, zeroblob(200));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_ros", "data", 1, true)
      assert {:ok, 100} = NIF.blob_size(blob)

      :ok = NIF.blob_reopen(blob, 2)
      assert {:ok, 200} = NIF.blob_size(blob)

      NIF.blob_close(blob)
    end

    test "reopen to nonexistent row returns error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_rone (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_rone VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_rone", "data", 1, true)
      assert {:error, _} = NIF.blob_reopen(blob, 999)
      NIF.blob_close(blob)
    end

    test "write and read 100KB blob in chunks", %{conn: conn} do
      blob_size = 100 * 1024

      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE bl_100k (id INTEGER PRIMARY KEY, data BLOB);"
        )

      {:ok, 1} =
        NIF.execute(
          conn,
          "INSERT INTO bl_100k VALUES (1, zeroblob(?1))",
          [blob_size]
        )

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_100k", "data", 1, false)
      assert {:ok, ^blob_size} = NIF.blob_size(blob)

      chunk_size = 10 * 1024

      for i <- 0..9 do
        offset = i * chunk_size
        pattern_byte = rem(i + 1, 256)
        chunk = :binary.copy(<<pattern_byte>>, chunk_size)
        :ok = NIF.blob_write(blob, offset, chunk)
      end

      for i <- 0..9 do
        offset = i * chunk_size
        pattern_byte = rem(i + 1, 256)
        expected = :binary.copy(<<pattern_byte>>, chunk_size)
        assert {:ok, ^expected} = NIF.blob_read(blob, offset, chunk_size)
      end

      NIF.blob_close(blob)
    end

    test "read entire 100KB blob at once", %{conn: conn} do
      blob_size = 100 * 1024

      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE bl_100k_r (id INTEGER PRIMARY KEY, data BLOB);"
        )

      {:ok, 1} =
        NIF.execute(
          conn,
          "INSERT INTO bl_100k_r VALUES (1, zeroblob(?1))",
          [blob_size]
        )

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_100k_r", "data", 1, false)

      pattern = :binary.copy(<<0xAB>>, blob_size)
      :ok = NIF.blob_write(blob, 0, pattern)

      assert {:ok, data} = NIF.blob_read(blob, 0, blob_size)
      assert byte_size(data) == blob_size
      assert data == pattern

      NIF.blob_close(blob)
    end

    test "multiple blob handles on different rows", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_multi (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_multi VALUES (1, X'1111');
        INSERT INTO bl_multi VALUES (2, X'2222');
        """)

      {:ok, b1} = NIF.blob_open(conn, "main", "bl_multi", "data", 1, true)
      {:ok, b2} = NIF.blob_open(conn, "main", "bl_multi", "data", 2, true)

      assert {:ok, <<0x11, 0x11>>} = NIF.blob_read(b1, 0, 2)
      assert {:ok, <<0x22, 0x22>>} = NIF.blob_read(b2, 0, 2)

      NIF.blob_close(b1)
      NIF.blob_close(b2)
    end

    test "open blob on nonexistent table returns error", %{conn: conn} do
      assert {:error, _} =
               NIF.blob_open(conn, "main", "nonexistent", "data", 1, true)
    end

    test "open blob on nonexistent column returns error", %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE bl_nocol (id INTEGER PRIMARY KEY);")

      assert {:error, _} =
               NIF.blob_open(conn, "main", "bl_nocol", "nonexistent", 1, true)
    end

    test "open blob on nonexistent row returns error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_norow (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_norow VALUES (1, zeroblob(10));
        """)

      assert {:error, _} =
               NIF.blob_open(conn, "main", "bl_norow", "data", 999, true)
    end

    test "blob operations after close return error", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_closed (id INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO bl_closed VALUES (1, zeroblob(10));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_closed", "data", 1, false)
      assert :ok = NIF.blob_close(blob)

      assert {:error, :blob_closed} = NIF.blob_read(blob, 0, 10)
      assert {:error, :blob_closed} = NIF.blob_write(blob, 0, <<1>>)
      assert {:error, :blob_closed} = NIF.blob_size(blob)
      assert {:error, :blob_closed} = NIF.blob_reopen(blob, 1)
      assert {:ok, %{rows: [[1]]}} = NIF.query(conn, "SELECT id FROM bl_closed", [])
      assert :ok = NIF.blob_close(blob)
    end

    test "blob_close answers the commit of every write it ends", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE bl_p (id INTEGER PRIMARY KEY);
        CREATE TABLE bl_c (id INTEGER PRIMARY KEY,
          pid INTEGER REFERENCES bl_p (id) DEFERRABLE INITIALLY DEFERRED, data BLOB);
        INSERT INTO bl_p VALUES (1);
        INSERT INTO bl_c VALUES (1, 1, zeroblob(4));
        """)

      {:ok, blob} = NIF.blob_open(conn, "main", "bl_c", "data", 1, false)
      assert {:ok, 1} = NIF.execute(conn, "INSERT INTO bl_c (pid) VALUES (99)", [])
      assert :ok = NIF.blob_write(blob, 0, <<1>>)

      assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
               NIF.blob_close(blob)

      assert {:ok, %{rows: [["00000000"]]}} = NIF.query(conn, "SELECT hex(data) FROM bl_c", [])
    end

    property "an ended blob handle answers the abort from every later call", %{conn: conn} do
      assert {:ok, _} = NIF.set_pragma(conn, "journal_mode", "MEMORY")
      assert {:ok, _} = NIF.set_pragma(conn, "synchronous", "OFF")

      check all(
              length <- integer(0..48),
              ender <- member_of(@sql_enders ++ [{:reopen, 3}, {:reopen, 4}, {:reopen, 99}]),
              calls <- list_of(blob_call(), min_length: 1, max_length: 8),
              max_runs: 2_000
            ) do
        blob = ended_blob(conn, length, ender)
        calls = calls ++ [{:blob_reopen, [2]}]
        answers = for {fun, args} <- calls, do: apply(NIF, fun, [blob | args])
        assert :ok = NIF.blob_close(blob)
        assert Enum.reject(answers, &match?({:error, {:sqlite_failure, %{code: 4}}}, &1)) == []
      end
    end

    test "a changed row ends the handle for each later call, reopen included", %{conn: conn} do
      blob = ended_blob(conn, 4, "UPDATE bl_end SET other = 1 WHERE id = 1")

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
               NIF.blob_write(blob, 0, "ab")

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
               NIF.blob_write(blob, 0, "ab")

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} = NIF.blob_size(blob)

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
               NIF.blob_read(blob, 0, 2)

      assert {:error, {:no_such_table, "nosuch"}} = NIF.query(conn, "SELECT * FROM nosuch", [])
      assert {:error, {:sqlite_failure, %{code: 4}}} = NIF.blob_reopen(blob, 2)
      assert :ok = NIF.blob_close(blob)
    end

    test "a reopen as the first call still moves a handle whose row changed", %{conn: conn} do
      blob = ended_blob(conn, 4, "DELETE FROM bl_end WHERE id = 1")
      assert :ok = NIF.blob_reopen(blob, 2)
      assert {:ok, 6} = NIF.blob_size(blob)
      assert :ok = NIF.blob_close(blob)
    end
  end

  defp blob_call do
    one_of([
      constant({:blob_size, []}),
      tuple({constant(:blob_read), fixed_list([integer(0..56), integer(0..8)])}),
      tuple({constant(:blob_write), fixed_list([integer(0..56), binary(max_length: 8)])})
    ])
  end

  defp ended_blob(conn, length, ender) do
    NIF.execute_batch(conn, """
    CREATE TABLE IF NOT EXISTS bl_end (id INTEGER PRIMARY KEY, data BLOB, other INTEGER);
    DELETE FROM bl_end;
    INSERT INTO bl_end VALUES (1, zeroblob(#{length}), 0), (2, zeroblob(6), 0), (3, NULL, 0), (4, 42, 0);
    #{if ender == "ROLLBACK", do: "BEGIN;"}
    """)

    {:ok, blob} = NIF.blob_open(conn, "main", "bl_end", "data", 1, false)

    case ender do
      {:reopen, row} ->
        {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} = NIF.blob_reopen(blob, row)

      sql ->
        {:ok, _} = NIF.execute(conn, sql, [])
    end

    blob
  end

  test "blob_open on closed connection returns error" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    NIF.close(conn)

    assert {:error, _} = NIF.blob_open(conn, "main", "t", "c", 1, true)
  end

  # Regression: a blob handle whose *connection* is closed while the blob is
  # still live. Every op must hold the connection Mutex, see it closed, and
  # fail cleanly rather than touch the torn-down connection; explicit close
  # after the fact must not crash the VM (that close already closed the blob,
  # so this one finds a null pointer). Guards the A2 locking-law fix for blob
  # I/O.
  test "blob ops on a connection closed after open fail cleanly and teardown is safe" do
    {:ok, conn} = NIF.open_in_memory(":memory:")

    :ok =
      NIF.execute_batch(conn, """
      CREATE TABLE bl_cc (id INTEGER PRIMARY KEY, data BLOB);
      INSERT INTO bl_cc VALUES (1, zeroblob(16));
      """)

    {:ok, blob} = NIF.blob_open(conn, "main", "bl_cc", "data", 1, false)
    :ok = NIF.close(conn)

    assert {:error, :connection_closed} = NIF.blob_read(blob, 0, 16)
    assert {:error, :connection_closed} = NIF.blob_write(blob, 0, <<1>>)
    assert {:error, :connection_closed} = NIF.blob_size(blob)
    assert {:error, :connection_closed} = NIF.blob_reopen(blob, 1)

    assert :ok = NIF.blob_close(blob)
  end

  # Regression: the destructor path. A blob is opened, its *connection* is then
  # closed, and the blob is abandoned by a dying process so its Rust `Drop`
  # (`blob::close`) runs while the connection slot is already `None`. Pre-fix
  # this dereferenced a moved-from `&Connection` inside the rusqlite `Blob`
  # wrapper (a use-after-move; see the `XqliteBlob` doc comment in
  # native/xqlitenif/src/blob.rs). Post-fix the blob owns only a raw
  # `sqlite3_blob*`, the connection's close already closed it, and the `Drop`
  # finds a null pointer. The assertion is survival: the VM must still be
  # running afterward.
  test "a blob abandoned after its connection is closed is torn down crash-free" do
    {:ok, conn} = NIF.open_in_memory(":memory:")

    :ok =
      NIF.execute_batch(conn, """
      CREATE TABLE bl_gc (id INTEGER PRIMARY KEY, data BLOB);
      INSERT INTO bl_gc VALUES (1, zeroblob(16));
      """)

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, _blob} = NIF.blob_open(conn, "main", "bl_gc", "data", 1, false)
        :ok = NIF.close(conn)
        :ok
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000

    :erlang.garbage_collect()
    Process.sleep(50)

    {:ok, conn2} = NIF.open_in_memory(":memory:")
    assert {:ok, %{rows: [[1]]}} = NIF.query(conn2, "SELECT 1", [])
  end
end
