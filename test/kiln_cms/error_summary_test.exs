defmodule KilnCMS.ErrorSummaryTest do
  @moduledoc """
  `KilnCMS.ErrorSummary` (#4018): it names the kind of an error, and never
  prints a value the error carries.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Accounts.Errors.ErasureFailed
  alias KilnCMS.ErrorSummary

  @marker "ada@private.example"

  defp postgres_error(fields \\ %{}) do
    %Postgrex.Error{
      message: @marker,
      postgres:
        Map.merge(
          %{
            code: :check_violation,
            constraint: "people_check",
            table: "people",
            message: "refused #{@marker}",
            detail: "Failing row contains (#{@marker})."
          },
          fields
        )
    }
  end

  # What Ash makes of a foreign exception: its text, which quotes the row.
  defp wrapped, do: Ash.Error.to_error_class(postgres_error())

  test "a Postgres error is its code, constraint and table" do
    assert ErrorSummary.describe(postgres_error()) ==
             "Postgrex.Error: check_violation, constraint people_check, table people"

    assert ErrorSummary.describe(postgres_error(%{constraint: nil, table: nil})) ==
             "Postgrex.Error: check_violation"

    assert ErrorSummary.describe(postgres_error(%{code: "KL001", constraint: nil, table: nil})) ==
             "Postgrex.Error"

    assert ErrorSummary.describe(%Postgrex.Error{message: @marker}) == "Postgrex.Error"
  end

  test "an Ash error class, a changeset and a list are the errors inside, each kind once" do
    assert Exception.message(wrapped()) =~ @marker
    assert ErrorSummary.describe(wrapped()) == "Ash.Error.Unknown.UnknownError"

    errors = [wrapped(), wrapped(), Ash.Error.Forbidden.Policy.exception([])]
    kinds = "Ash.Error.Unknown.UnknownError, Ash.Error.Forbidden.Policy"

    assert ErrorSummary.describe(errors) == kinds
    assert ErrorSummary.describe(%Ash.Changeset{errors: errors}) == kinds
    assert ErrorSummary.describe([@marker | @marker]) == "an unnamed error"
  end

  test "any other struct is its module, and an atom itself" do
    assert ErrorSummary.describe(%RuntimeError{message: @marker}) == "RuntimeError"
    assert ErrorSummary.describe(%Ash.Error.Forbidden{errors: []}) == "Ash.Error.Forbidden"
    assert ErrorSummary.describe(:timeout) == ":timeout"
  end

  test "a failed erasure is its step and the kind it recorded" do
    failed = ErasureFailed.exception(step: :mail, error: "RuntimeError")
    assert ErrorSummary.describe(Ash.Error.to_error_class(failed)) == "step mail: RuntimeError"
  end

  test "anything else is not printed" do
    for value <- [@marker, {:error, @marker}, %{email: @marker}, [], nil, 7] do
      assert ErrorSummary.describe(value) == "an unnamed error"
    end
  end

  test "what a catch caught" do
    assert ErrorSummary.describe(:error, %RuntimeError{message: @marker}) == "RuntimeError"
    # What the VM raises reaches a `catch` as a bare term, value included.
    assert ErrorSummary.describe(:error, {:badmatch, @marker}) == "MatchError"
    assert ErrorSummary.describe(:error, {:badkey, @marker}) == "KeyError"
    assert ErrorSummary.describe(:error, :function_clause) == "FunctionClauseError"
    assert ErrorSummary.describe(:exit, {:timeout, {GenServer, :call, [@marker]}}) == "exit"
    assert ErrorSummary.describe(:throw, @marker) == "throw"

    assert ErrorSummary.describe(:throw, {DBConnection, make_ref(), wrapped()}) ==
             "rolled back (Ash.Error.Unknown.UnknownError)"
  end

  test "stacktrace/1 keeps the calls and drops their arguments" do
    text =
      ErrorSummary.stacktrace([
        {String, :trim, [@marker], [file: ~c"lib/string.ex", line: 1, error_info: %{a: @marker}]},
        {fn _value -> :ok end, [@marker], []},
        {Enum, :map, 2, []}
      ])

    refute text =~ @marker
    assert text =~ "lib/string.ex:1: String.trim/1"
    assert text =~ "Enum.map/2"
  end

  test "foreign?/1: anything but Ash's own invalid and forbidden errors, at any depth" do
    invalid = Ash.Error.Changes.InvalidAttribute.exception(field: :email)
    forbidden = Ash.Error.Forbidden.Policy.exception([])

    refute ErrorSummary.foreign?(Ash.Error.to_error_class([invalid, forbidden]))
    refute ErrorSummary.foreign?(%Ash.Changeset{errors: [invalid]})
    refute ErrorSummary.foreign?(%Ash.Error.Forbidden{errors: []})

    assert ErrorSummary.foreign?(wrapped())
    assert ErrorSummary.foreign?([invalid, wrapped()])
    assert ErrorSummary.foreign?(%Ash.Changeset{errors: [invalid, %RuntimeError{}]})
    assert ErrorSummary.foreign?(postgres_error())
    assert ErrorSummary.foreign?([invalid | :improper])
    assert ErrorSummary.foreign?(:rollback)
  end
end
