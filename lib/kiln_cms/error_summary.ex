defmodule KilnCMS.ErrorSummary do
  @moduledoc """
  Says what kind of error something was, without quoting any value.

  For a log line or a page about a write to personal data. An exception's own
  message is not safe there: Postgres quotes the failing row in it, and Ash
  copies that text into `Ash.Error.Unknown.UnknownError`. This names the
  error's module and, for a `Postgrex.Error`, its code, constraint and table,
  which come from the schema and never from a row.

  What it cannot name it calls "an unnamed error", rather than printing it.
  """

  alias KilnCMS.Accounts.Errors.ErasureFailed

  @unnamed "an unnamed error"

  @doc """
  What kind of error a `catch kind, reason` caught.

  A throw from `c:Ecto.Repo.rollback/1`, which is how Ash reports a failed bulk
  write inside a transaction, reads "rolled back (…)". An exit's reason is
  left out, since it can carry a call's arguments.
  """
  @spec describe(:error | :exit | :throw, term()) :: String.t()
  # `catch :error, reason` holds the VM's own term (`{:badmatch, value}`), not
  # the exception a `rescue` would make of it.
  def describe(:error, reason), do: :error |> Exception.normalize(reason, []) |> describe()
  def describe(:exit, _reason), do: "exit"

  def describe(:throw, {DBConnection, _ref, reason}),
    do: "rolled back (#{describe(reason)})"

  def describe(:throw, _value), do: "throw"

  @doc """
  What kind of error `error` is. An Ash error class, a changeset or a list is
  described by the errors inside it, each kind once.
  """
  @spec describe(term()) :: String.t()
  def describe(%ErasureFailed{step: step, error: error}), do: "step #{step}: #{error}"

  def describe(%Postgrex.Error{postgres: %{} = postgres}) do
    details =
      Enum.reject(
        [
          code(postgres[:code]),
          named("constraint", postgres[:constraint]),
          named("table", postgres[:table])
        ],
        &is_nil/1
      )

    if details == [],
      do: "Postgrex.Error",
      else: "Postgrex.Error: #{Enum.join(details, ", ")}"
  end

  def describe(%{__struct__: _module, errors: [_ | _] = errors}), do: describe(errors)
  def describe(%{__struct__: module}), do: inspect(module)

  def describe([_ | _] = errors) do
    if List.improper?(errors),
      do: @unnamed,
      else: errors |> Enum.map(&describe/1) |> Enum.uniq() |> Enum.join(", ")
  end

  def describe(reason) when is_atom(reason) and not is_nil(reason), do: inspect(reason)
  def describe(_reason), do: @unnamed

  @doc """
  `stacktrace` as text, with every call's arguments reduced to its arity: a
  frame can hold the values a function was called with.
  """
  @spec stacktrace(Exception.stacktrace()) :: String.t()
  def stacktrace(stacktrace) do
    stacktrace |> Enum.map(&without_values/1) |> Exception.format_stacktrace()
  end

  defp without_values({module, fun, args, location}),
    do: {module, fun, arity(args), Keyword.take(location, [:file, :line])}

  defp without_values({fun, args, location}),
    do: {fun, arity(args), Keyword.take(location, [:file, :line])}

  defp arity(args) when is_list(args), do: length(args)
  defp arity(arity), do: arity

  @doc """
  Whether `error` is, or holds anywhere inside it, something other than Ash's
  own `:invalid` or `:forbidden` errors: a foreign exception, or an `:unknown`
  or `:framework` one. The message of such an error can quote a row, so show
  `describe/1` instead of it.
  """
  @spec foreign?(term()) :: boolean()
  def foreign?(%{errors: [_ | _] = errors}), do: foreign?(errors)
  def foreign?([_ | _] = errors), do: List.improper?(errors) or Enum.any?(errors, &foreign?/1)
  def foreign?(%{class: class}) when class in [:invalid, :forbidden], do: false
  def foreign?(_error), do: true

  defp code(code) when is_atom(code) and not is_nil(code), do: Atom.to_string(code)
  defp code(_code), do: nil

  defp named(kind, name) when is_binary(name), do: "#{kind} #{name}"
  defp named(_kind, _name), do: nil
end
