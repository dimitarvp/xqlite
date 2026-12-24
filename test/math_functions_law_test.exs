defmodule Xqlite.MathFunctionsLawTest do
  @moduledoc """
  The bundled SQLite has its math functions: SQL can call every one of them,
  and the ones with an exact answer agree with Erlang's own.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  @moduletag timeout: 300_000

  @one_argument ~w(acos acosh asin asinh atan atanh ceil ceiling cos cosh degrees exp floor ln
                   log log10 log2 radians sin sinh sqrt tan tanh trunc)
  @two_arguments ~w(atan2 log mod pow power)

  for_each_opener "the math functions" do
    test "the anchor: sqrt, floor, ceil, power and pi answer", %{conn: conn} do
      sql = "SELECT sqrt(4.0), floor(2.5), ceil(2.5), power(2, 10), pi()"

      assert {:ok, %{rows: [[2.0, 2.0, 3.0, 1024.0, 3.141592653589793]]}} =
               Xqlite.query(conn, sql)
    end

    test "every function of SQLite's math list is compiled in", %{conn: conn} do
      for name <- @one_argument do
        assert {:ok, %{rows: [[_answer]]}} = Xqlite.query(conn, "SELECT #{name}(1.0)")
      end

      for name <- @two_arguments do
        assert {:ok, %{rows: [[_answer]]}} = Xqlite.query(conn, "SELECT #{name}(2.0, 3.0)")
      end
    end

    property "floor, ceil and sqrt agree with Erlang's on every float", %{conn: conn} do
      check all(x <- scale(float(min: -1.0e15, max: 1.0e15), &min(&1, 20)), max_runs: 2000) do
        assert {:ok, %{rows: [[floor, ceil, root]]}} =
                 Xqlite.query(conn, "SELECT floor(?1), ceil(?1), sqrt(abs(?1))", [x])

        assert floor == Float.floor(x)
        assert ceil == Float.ceil(x)
        assert root == :math.sqrt(abs(x))
      end
    end
  end
end
