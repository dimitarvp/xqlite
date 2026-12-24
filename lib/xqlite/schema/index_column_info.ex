defmodule Xqlite.Schema.IndexColumnInfo do
  @moduledoc """
  Information about a specific column within an index, corresponding to `PRAGMA index_xinfo`.
  """

  alias Xqlite.Schema.Types

  @typedoc """
  Struct definition.

  * `:index_column_sequence` - 0-based position of this column within the index key/definition.
  * `:table_column_id` - The ID (0-based index) of the column in the base table definition, corresponding to the `cid` from `PRAGMA table_info`. `-1` is the rowid, and `-2` an expression.
  * `:name` - Name of the table column, or `nil` for an expression and for the rowid. SQLite ends every index of a table that has a rowid with an entry for it, so the last `:name` is `nil` there.
  * `:sort_order` - Sort order for this column (`:asc` or `:desc`).
  * `:collation` - Name of the collation sequence used for this column (e.g., "BINARY", "NOCASE", "RTRIM").
  * `:is_key_column` - `true` if this column is part of the index key. `false` for what SQLite stores behind the key: the rowid, or in a `WITHOUT ROWID` table the primary key columns the index lacks (the table's other columns when the name given is the table's own).
  """
  @type t :: %__MODULE__{
          index_column_sequence: integer(),
          table_column_id: integer(),
          name: String.t() | nil,
          sort_order: Types.sort_order(),
          collation: String.t(),
          is_key_column: boolean()
        }

  @enforce_keys [
    :index_column_sequence,
    :table_column_id,
    :sort_order,
    :collation,
    :is_key_column
  ]
  defstruct [
    :index_column_sequence,
    :table_column_id,
    :name,
    :sort_order,
    :collation,
    :is_key_column
  ]
end
