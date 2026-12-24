defmodule Xqlite.OpenOptsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  @ranges [
    {:busy_timeout, nil, 0, 0x7FFFFFFF},
    {:cache_size, :pages, 0, 0x7FFFFFFF},
    {:cache_size, :kib, 1, 0x80000000},
    {:wal_autocheckpoint, nil, 1, 0x7FFFFFFF},
    {:mmap_size, nil, 0, 0x1000000000}
  ]

  # ---------------------------------------------------------------------------
  # Option validation
  # ---------------------------------------------------------------------------

  describe "option validation" do
    test "default options work" do
      assert {:ok, conn} = Xqlite.open_in_memory()
      NIF.close(conn)
    end

    test "rejects unknown option" do
      assert {:error, {:invalid_option, details}} =
               Xqlite.open_in_memory(typo_option: true)

      assert details.key == :typo_option
      assert details.reason == :unknown_key
      assert is_list(details.allowed)
      assert :journal_mode in details.allowed
    end

    test "rejects invalid journal_mode" do
      assert {:error,
              {:invalid_option, %{key: :journal_mode, reason: :invalid_value, value: :bogus}}} =
               Xqlite.open_in_memory(journal_mode: :bogus)
    end

    test "rejects invalid busy_timeout type" do
      assert {:error,
              {:invalid_option,
               %{key: :busy_timeout, reason: :invalid_value, value: "five seconds"}}} =
               Xqlite.open_in_memory(busy_timeout: "five seconds")
    end

    test "rejects negative busy_timeout" do
      assert {:error,
              {:invalid_option, %{key: :busy_timeout, reason: :invalid_value, value: -1}}} =
               Xqlite.open_in_memory(busy_timeout: -1)
    end

    test "rejects invalid foreign_keys type" do
      assert {:error,
              {:invalid_option, %{key: :foreign_keys, reason: :invalid_value, value: "yes"}}} =
               Xqlite.open_in_memory(foreign_keys: "yes")
    end

    test "rejects invalid synchronous value" do
      assert {:error,
              {:invalid_option, %{key: :synchronous, reason: :invalid_value, value: :turbo}}} =
               Xqlite.open_in_memory(synchronous: :turbo)
    end

    test "rejects invalid temp_store value" do
      assert {:error,
              {:invalid_option, %{key: :temp_store, reason: :invalid_value, value: :ssd}}} =
               Xqlite.open_in_memory(temp_store: :ssd)
    end

    test "rejects invalid auto_vacuum value" do
      assert {:error,
              {:invalid_option,
               %{key: :auto_vacuum, reason: :invalid_value, value: :aggressive}}} =
               Xqlite.open_in_memory(auto_vacuum: :aggressive)
    end

    test "rejects negative mmap_size" do
      assert {:error, {:invalid_option, %{key: :mmap_size, reason: :invalid_value, value: -1}}} =
               Xqlite.open_in_memory(mmap_size: -1)
    end

    test "rejects a bare number where the typed value belongs" do
      for {key, bare} <- [wal_autocheckpoint: -1, wal_autocheckpoint: 0, cache_size: -2_000] do
        assert {:error, {:invalid_option, %{key: ^key, reason: :invalid_value, value: ^bare}}} =
                 Xqlite.open_in_memory([{key, bare}])
      end
    end

    property "a value outside its range is rejected before the file is opened" do
      check all(
              {key, tag, low, high} <- member_of(@ranges),
              step <- map(integer(0..300), &(2 ** &1)),
              edge <- member_of([low - step, high + step]),
              max_runs: 2000
            ) do
        value = if tag, do: {tag, edge}, else: edge
        path = tmp_db_path("open_law")
        error = {:error, {:invalid_option, %{key: key, value: value, reason: :invalid_value}}}
        assert Xqlite.open(path, [{key, value}]) == error
        refute File.exists?(path)
      end
    end

    test "a rejected value leaves an existing file's journal mode alone" do
      path = tmp_db_path("open_anchor")
      File.write!(path, "")
      answer = Xqlite.open(path, cache_size: {:kib, 0})
      {:ok, reader} = NIF.open(path)
      assert {:ok, "delete"} = NIF.get_pragma(reader, "journal_mode")
      assert {:error, {:invalid_option, %{key: :cache_size, value: {:kib, 0}}}} = answer
      NIF.close(reader)
    end
  end

  # ---------------------------------------------------------------------------
  # PRAGMA application
  # ---------------------------------------------------------------------------

  describe "PRAGMA application" do
    test "journal_mode defaults to WAL" do
      {:ok, conn} = Xqlite.open_in_memory()
      {:ok, mode} = NIF.get_pragma(conn, "journal_mode")
      assert mode == "memory"
      NIF.close(conn)
    end

    test "journal_mode :wal on file DB" do
      path = tmp_db_path("open_opts")
      {:ok, conn} = Xqlite.open(path)
      {:ok, mode} = NIF.get_pragma(conn, "journal_mode")
      assert mode == "wal"
      NIF.close(conn)
    end

    test "journal_mode :delete" do
      path = tmp_db_path("open_opts")
      {:ok, conn} = Xqlite.open(path, journal_mode: :delete)
      {:ok, mode} = NIF.get_pragma(conn, "journal_mode")
      assert mode == "delete"
      NIF.close(conn)
    end

    test "busy_timeout is applied" do
      {:ok, conn} = Xqlite.open_in_memory(busy_timeout: 10_000)
      {:ok, timeout} = NIF.get_pragma(conn, "busy_timeout")
      assert timeout == 10_000
      NIF.close(conn)
    end

    test "busy_timeout :infinity stores max int, through the option and both setters" do
      {:ok, conn} = Xqlite.open_in_memory(busy_timeout: :infinity)
      assert {:ok, 2_147_483_647} = Xqlite.get_busy_timeout(conn)

      for put <- [
            &Xqlite.put_busy_timeout(conn, &1),
            &Xqlite.Pragma.put(conn, :busy_timeout, &1),
            &Xqlite.Pragma.put(conn, "BUSY_TIMEOUT", &1, [])
          ] do
        assert :ok = put.(0)
        assert :ok = put.(:infinity)
        assert {:ok, 2_147_483_647} = Xqlite.get_busy_timeout(conn)
      end

      NIF.close(conn)
    end

    test "foreign_keys defaults to true" do
      {:ok, conn} = Xqlite.open_in_memory()
      {:ok, fk} = NIF.get_pragma(conn, "foreign_keys")
      assert fk == 1
      NIF.close(conn)
    end

    test "foreign_keys: false disables enforcement" do
      {:ok, conn} = Xqlite.open_in_memory(foreign_keys: false)
      {:ok, fk} = NIF.get_pragma(conn, "foreign_keys")
      assert fk == 0
      NIF.close(conn)
    end

    test "synchronous defaults to :normal" do
      {:ok, conn} = Xqlite.open_in_memory()
      {:ok, sync} = NIF.get_pragma(conn, "synchronous")
      # 1 = normal
      assert sync == 1
      NIF.close(conn)
    end

    test "synchronous :full" do
      {:ok, conn} = Xqlite.open_in_memory(synchronous: :full)
      {:ok, sync} = NIF.get_pragma(conn, "synchronous")
      # 2 = full
      assert sync == 2
      NIF.close(conn)
    end

    test "cache_size defaults to -64000 (64MB)" do
      {:ok, conn} = Xqlite.open_in_memory()
      {:ok, cache} = NIF.get_pragma(conn, "cache_size")
      assert cache == -64_000
      NIF.close(conn)
    end

    test "cache_size custom value" do
      {:ok, conn} = Xqlite.open_in_memory(cache_size: {:kib, 32_000})
      {:ok, cache} = NIF.get_pragma(conn, "cache_size")
      assert cache == -32_000
      NIF.close(conn)
    end

    test "temp_store defaults to :memory" do
      {:ok, conn} = Xqlite.open_in_memory()
      {:ok, store} = NIF.get_pragma(conn, "temp_store")
      # 2 = memory
      assert store == 2
      NIF.close(conn)
    end

    test "wal_autocheckpoint custom value" do
      {:ok, conn} = Xqlite.open_in_memory(wal_autocheckpoint: 500)
      {:ok, val} = NIF.get_pragma(conn, "wal_autocheckpoint")
      assert val == 500
      NIF.close(conn)
    end

    test "wal_autocheckpoint :off disables" do
      {:ok, conn} = Xqlite.open_in_memory(wal_autocheckpoint: :off)
      {:ok, val} = NIF.get_pragma(conn, "wal_autocheckpoint")
      assert val == 0
      NIF.close(conn)
    end

    test "mmap_size custom value on file DB" do
      path = tmp_db_path("open_opts")
      {:ok, conn} = Xqlite.open(path, mmap_size: 268_435_456)
      {:ok, val} = NIF.get_pragma(conn, "mmap_size")
      assert val == 268_435_456
      NIF.close(conn)
    end

    test "auto_vacuum :full" do
      {:ok, conn} = Xqlite.open_in_memory(auto_vacuum: :full)
      {:ok, val} = NIF.get_pragma(conn, "auto_vacuum")
      # 1 = full
      assert val == 1
      NIF.close(conn)
    end

    test "auto_vacuum :incremental" do
      {:ok, conn} = Xqlite.open_in_memory(auto_vacuum: :incremental)
      {:ok, val} = NIF.get_pragma(conn, "auto_vacuum")
      # 2 = incremental
      assert val == 2
      NIF.close(conn)
    end

    test "a new file keeps the auto_vacuum asked under the default journal mode" do
      for mode <- [:full, :incremental] do
        {:ok, conn} = Xqlite.open(tmp_db_path("open_auto_vacuum"), auto_vacuum: mode)
        assert {:ok, ^mode} = Xqlite.Pragma.get(conn, :auto_vacuum)
        assert {:ok, :wal} = Xqlite.Pragma.get(conn, :journal_mode)
        NIF.close(conn)
      end
    end

    test "multiple options combined" do
      {:ok, conn} =
        Xqlite.open_in_memory(
          busy_timeout: 15_000,
          foreign_keys: false,
          synchronous: :off,
          cache_size: {:kib, 128_000}
        )

      {:ok, timeout} = NIF.get_pragma(conn, "busy_timeout")
      assert timeout == 15_000

      {:ok, fk} = NIF.get_pragma(conn, "foreign_keys")
      assert fk == 0

      {:ok, sync} = NIF.get_pragma(conn, "synchronous")
      assert sync == 0

      {:ok, cache} = NIF.get_pragma(conn, "cache_size")
      assert cache == -128_000

      NIF.close(conn)
    end
  end

  # ---------------------------------------------------------------------------
  # File-backed open
  # ---------------------------------------------------------------------------

  describe "Xqlite.open/2 with file path" do
    test "creates database file" do
      path = tmp_db_path("open_opts")
      {:ok, conn} = Xqlite.open(path)
      assert File.exists?(path)
      NIF.close(conn)
    end

    test "the two bare sentinel strings are rejected and a file URI opens as written" do
      for path <- ["", ":memory:"] do
        assert {:error, {:invalid_path, %{path: ^path}}} = Xqlite.open(path)
        assert {:error, {:invalid_path, %{path: ^path}}} = Xqlite.open_readonly(path)
      end

      assert {:ok, conn} = Xqlite.open("file::memory:")
      assert {:ok, nil} = Xqlite.db_path(conn)
      NIF.close(conn)
    end

    test "applies PRAGMAs on file-backed DB" do
      path = tmp_db_path("open_opts")
      {:ok, conn} = Xqlite.open(path, busy_timeout: 8_000)
      {:ok, timeout} = NIF.get_pragma(conn, "busy_timeout")
      assert timeout == 8_000
      NIF.close(conn)
    end

    test "a PRAGMA that fails at open ends the open with its error" do
      path = tmp_db_path("open_opts")
      :ok = File.write(path, String.duplicate("not a database ", 300))
      assert {:error, {:cannot_execute_pragma, %{pragma: "auto_vacuum"}}} = Xqlite.open(path)
    end
  end
end
