defmodule KilnCMS.CMS.FieldKind do
  @moduledoc """
  The **GraphQL kind** of a custom field (#2290): which typed accessor serves
  it and which `CustomFieldValue` member wraps it.

  The GraphQL schema is compiled and org-independent, while
  `KilnCMS.CMS.FieldDefinition` rows change at runtime. This module is the
  bridge: given a definition it says how the value is typed, so the schema never
  has to know a field's name.

  | kind         | field types                                                  |
  | ------------ | ------------------------------------------------------------ |
  | `:string`    | `:string`, `:text`, `:url`, `:select`, `:user`, `:email`,    |
  |              | `:telephone`, `:color`, `:slug`, `:time`                     |
  | `:int`       | `:integer`                                                   |
  | `:float`     | `:float`                                                     |
  | `:boolean`   | `:boolean`                                                   |
  | `:date`      | `:date`                                                      |
  | `:datetime`  | `:datetime`                                                  |
  | `:group`     | `:group` (sub-fields come from `group_of_id` definitions)    |
  | `:reference` | `:reference`                                                 |
  | `:media`     | `:media`                                                     |
  | `:geolocation` | `:geolocation` (`lat`, `lng`, `label`, `zoom`)             |
  | `:list`      | any definition with `multiple: true`                         |
  | `:flexible_item` | `:flexible` (each item; the field is `multiple`, so it is served as a `:list` of them) |
  | `:json`      | anything else: `:json`, `:range`, `:key_value`, `:link`, `:address`, `:business_hours`, `:computed`, `:datetime_range`, `:recurrence`, |
  |              | and a plugin type that does not implement `c:Kiln.FieldType.graphql_kind/1` |

  Core types are mapped here directly. A `Kiln.FieldType` module (built-in or
  plugin) answers through the optional `c:Kiln.FieldType.graphql_kind/1`,
  probed with `function_exported?/3`; no answer, or an answer outside
  `t:scalar_kind/0`, is `:json` (a plugin cannot name a composite kind). A type that does not fit one scalar therefore
  needs no code to be served safely.

  A callback that raises, throws or exits is a plugin fault, not a kind: the
  field is `:json` too, and the fault is logged once per module, by the module
  and the exception's name alone. `item_kind/1` tells it apart from a type
  that answered, for a caller that must not guess (a filter operand).

  `names/0` of `KilnCMS.CMS.FieldTypes` is covered exhaustively by this
  module's test, so registering a type that `kind_for/1` cannot place fails CI.
  """

  require Logger

  alias KilnCMS.CMS.FieldTypes

  @typedoc "Kinds a single (non-`multiple`) value can have."
  @type item_kind ::
          :string
          | :int
          | :float
          | :boolean
          | :date
          | :datetime
          | :group
          | :reference
          | :media
          | :geolocation
          | :flexible_item
          | :json

  @typedoc "A kind as served: an `t:item_kind/0`, or `:list` for a `multiple` field."
  @type t :: item_kind() | :list

  @typedoc "What a `Kiln.FieldType` may answer from `graphql_kind/1`."
  @type scalar_kind :: :string | :int | :float | :boolean | :date | :datetime | :json

  @scalar_kinds [:string, :int, :float, :boolean, :date, :datetime, :json]

  @core %{
    string: :string,
    text: :string,
    url: :string,
    select: :string,
    # Stored as the user's id (always private, `KilnCMS.CMS.PrivateFields`).
    user: :string,
    integer: :int,
    float: :float,
    boolean: :boolean,
    date: :date,
    datetime: :datetime,
    media: :media,
    # A fixed shape (`lat`/`lng` and optional `label`/`zoom`), so it is typed
    # here rather than through the plugin callback, which names scalars only.
    geolocation: :geolocation,
    reference: :reference,
    group: :group,
    # A list of typed items (`multiple` is forced on, so it is served as a
    # `:list`): each item is one `FlexibleItemValue` (#2282).
    flexible: :flexible_item
  }

  @doc """
  The kind a definition's value is served as.

  `definition` is a `KilnCMS.CMS.FieldDefinition` or any map with a
  `:field_type` atom and, optionally, `:multiple`. A `multiple` definition is
  `:list` whatever its item type; use `item_kind_for/1` for what the items are.
  """
  @spec kind_for(%{required(:field_type) => atom(), optional(any()) => any()}) :: t()
  def kind_for(%{multiple: true}), do: :list
  def kind_for(definition), do: item_kind_for(definition)

  @doc """
  The kind of one value of the field, ignoring `multiple`: the element kind of
  a `:list`, and the same as `kind_for/1` otherwise.
  """
  @spec item_kind_for(%{required(:field_type) => atom(), optional(any()) => any()}) ::
          item_kind()
  def item_kind_for(definition), do: definition |> item_kind() |> or_json()

  @doc """
  `item_kind_for/1`, except that a type whose `graphql_kind/1` raised, threw or
  exited is `{:error, :raised}` rather than `:json`.
  """
  @spec item_kind(%{required(:field_type) => atom(), optional(any()) => any()}) ::
          {:ok, item_kind()} | {:error, :raised}
  def item_kind(%{field_type: type} = definition) when is_atom(type) do
    case @core do
      %{^type => kind} -> {:ok, kind}
      _ -> ask_module(FieldTypes.get(type), definition)
    end
  end

  # Public for the test: the registry only resolves registered modules, and
  # the callback probe must be provable for ones that are not.
  @doc false
  @spec kind_from_module(module() | nil, map()) :: item_kind()
  def kind_from_module(module, definition), do: module |> ask_module(definition) |> or_json()

  defp or_json({:ok, kind}), do: kind
  defp or_json({:error, :raised}), do: :json

  defp ask_module(nil, _definition), do: {:ok, :json}

  # `graphql_kind/1` is third-party code run on every list render, API filter,
  # typed read and schema export, so no way it can fail may reach them.
  defp ask_module(module, definition) do
    if Code.ensure_loaded?(module) and function_exported?(module, :graphql_kind, 1) do
      case module.graphql_kind(definition) do
        kind when kind in @scalar_kinds -> {:ok, kind}
        _ -> {:ok, :json}
      end
    else
      {:ok, :json}
    end
  rescue
    exception -> failed(module, "raised #{inspect(exception.__struct__)}")
  catch
    :throw, _value -> failed(module, "threw")
    :exit, _reason -> failed(module, "exited")
  end

  # `what` never holds the exception's message or a thrown value: a plugin may
  # build either from the definition.
  defp failed(module, what) do
    key = {__MODULE__, :raising_graphql_kind, module}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{inspect(module)}.graphql_kind/1 #{what}; its fields have no kind: the content " <>
          "list does not offer them as filters, sorts or columns, the APIs refuse to compare " <>
          "their values in a filter and serve them as JSON, and schema exports type them as JSON"
      )
    end

    {:error, :raised}
  end
end
