defmodule KilnCMS.CMS.Validations.RobotsTxt do
  @moduledoc """
  Validates a `KilnCMS.CMS.SiteRobots` row (#2469): every group names a
  robots.txt product token or `*`, every path starts with `/`, each value is a
  single line of printable ASCII, each group has at least one path, and no two
  groups name the same token.

  The single-line rule is the security-relevant one: the served file is
  `Field: value` lines, so a value carrying a CR, LF or any other line break
  would add a directive the admin never wrote. The predicates live in
  `KilnCMS.RobotsTxt`, which applies them again when it renders.

  The counts are capped by the attributes' own constraints
  (`KilnCMS.RobotsTxt.max_rules/0`, `max_paths/0`, `max_path_bytes/0`).
  """
  use Ash.Resource.Validation

  alias KilnCMS.RobotsTxt

  @impl true
  def validate(changeset, _opts, _context) do
    rules = Ash.Changeset.get_attribute(changeset, :rules) || []

    with :ok <- each_rule(rules) do
      duplicates(rules)
    end
  end

  @impl true
  def describe(_opts), do: [message: "must be valid robots.txt rules", vars: []]

  defp each_rule(rules) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case rule(rule) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp rule(rule) do
    paths = List.wrap(rule.allow) ++ List.wrap(rule.disallow)

    cond do
      not RobotsTxt.user_agent?(rule.user_agent) ->
        error(
          "#{inspect(rule.user_agent)} must be one robots.txt user-agent token " <>
            "(letters, digits, . _ -) or *"
        )

      bad = Enum.find(paths, &(not RobotsTxt.path?(&1))) ->
        error(
          "#{inspect(bad)} must be one line starting with /, in plain ASCII " <>
            "(percent-encode anything else), with no space or #"
        )

      paths == [] ->
        error("the rule for #{rule.user_agent} needs at least one Allow or Disallow path")

      true ->
        :ok
    end
  end

  # RFC 9309 §2.2.1 tells a crawler to combine every group naming it, but
  # older parsers take the first one only; one group per token reads the same
  # to both.
  defp duplicates(rules) do
    rules
    |> Enum.map(&String.downcase(&1.user_agent))
    |> Enum.frequencies()
    |> Enum.find(fn {_agent, count} -> count > 1 end)
    |> case do
      nil -> :ok
      {agent, _count} -> error("#{agent} has more than one rule; put its paths in one")
    end
  end

  defp error(message),
    do: {:error, Ash.Error.Changes.InvalidAttribute.exception(field: :rules, message: message)}
end
