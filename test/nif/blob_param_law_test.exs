defmodule Xqlite.NIF.BlobParamLawTest do
  @moduledoc """
  The whole rule for binding a binary parameter, over a generated domain.

  For any binary `b`:

    * bound plain, SQLite stores `TEXT` exactly when `String.valid?(b)` and
      `BLOB` otherwise;
    * bound as `%Xqlite.Blob{bytes: b}`, SQLite stores `BLOB` always;
    * either way the value read back is byte-identical to `b`.

  SQLite itself is the oracle: `typeof(?1)` reports the storage class of the
  bound value, so the law compares the library against the engine rather than
  against a table written by hand.

  The expected class comes from `String.valid?/1` on the generated value, never
  from which generator produced it — `StreamData.binary/0` is valid UTF-8 a few
  per cent of the time, so a law that assumed "bytes generator means blob" would
  be asserting the wrong thing on those runs. The two counters make sure both
  classes really occur; a domain that drifted to one class would otherwise pass
  while testing half the rule.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias Xqlite.Blob
  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @sql "SELECT typeof(?1), ?1"

  for_each_opener "parameter storage class" do
    test "the anchor: the same sixteen bytes, plain and wrapped", %{conn: conn} do
      bytes = "0123456789abcdef"

      assert {:ok, %{rows: [["text", ^bytes]]}} = NIF.query(conn, @sql, [bytes])
      assert {:ok, %{rows: [["blob", ^bytes]]}} = NIF.query(conn, @sql, [%Blob{bytes: bytes}])
    end

    test "a text and a blob of exactly 64 and of 65 bytes come back whole", %{conn: conn} do
      for size <- [64, 65] do
        bytes = "a\0" |> String.duplicate(33) |> binary_part(0, size)

        assert {:ok, %{rows: [["text", ^bytes]]}} = NIF.query(conn, @sql, [bytes])

        assert {:ok, %{rows: [["blob", ^bytes]]}} =
                 NIF.query(conn, @sql, [%Blob{bytes: bytes}])
      end
    end

    test "a text and a blob of up to 64 bytes leave nothing outside the caller's heap",
         %{conn: conn} do
      sql = "SELECT substr(hex(zeroblob(32)), 1, ?1), zeroblob(?1)"

      for size <- 0..64 do
        :erlang.garbage_collect()

        assert {:ok, %{rows: [[text, blob]]}} = NIF.query(conn, sql, [size])
        assert {byte_size(text), byte_size(blob)} == {size, size}

        assert {:binary, held_outside} = Process.info(self(), :binary)
        assert Enum.all?(held_outside, fn {_address, bytes, _count} -> bytes > 64 end)
      end
    end

    property "plain follows UTF-8 validity, wrapped is always blob, bytes survive both",
             %{conn: conn} do
      seen = :counters.new(2, [])

      check all(value <- parameter_value(), max_runs: 2000) do
        expected = expected_class(value)

        assert {:ok, %{rows: [[^expected, plain_back]]}} = NIF.query(conn, @sql, [value])
        assert plain_back == value

        assert {:ok, %{rows: [["blob", wrapped_back]]}} =
                 NIF.query(conn, @sql, [%Blob{bytes: value}])

        assert wrapped_back == value

        :counters.add(seen, class_index(expected), 1)
      end

      assert :counters.get(seen, 1) > 0
      assert :counters.get(seen, 2) > 0
    end
  end

  # Printable strings are always valid UTF-8; random bytes almost never are.
  # Interleaving them puts both classes in the domain in useful numbers.
  defp parameter_value do
    StreamData.one_of([
      StreamData.string(:printable, max_length: 64),
      StreamData.binary(max_length: 64),
      value_of_boundary_size()
    ])
  end

  # The VM keeps a binary of up to 64 bytes on the process heap and a longer one off it.
  # A piece cut inside its two-byte character leaves invalid UTF-8.
  defp value_of_boundary_size do
    gen all(
          size <- StreamData.member_of([0, 1, 63, 64, 65, 3000]),
          piece <-
            StreamData.one_of([
              StreamData.string([0, ?a, ?ж], min_length: 1, max_length: 8),
              StreamData.binary(min_length: 1, max_length: 8)
            ])
        ) do
      piece |> :binary.copy(size) |> binary_part(0, size)
    end
  end

  defp expected_class(value) do
    case String.valid?(value) do
      true -> "text"
      false -> "blob"
    end
  end

  defp class_index("text"), do: 1
  defp class_index("blob"), do: 2
end
