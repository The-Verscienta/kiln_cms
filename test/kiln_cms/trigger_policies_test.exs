defmodule KilnCMS.TriggerPoliciesTest do
  @moduledoc """
  Every AshOban trigger is admitted by its own resource's policies (#4057,
  #4058).

  A trigger's scheduler and worker run with no actor. Refused, they fail
  quietly: the scheduler's read is filtered to no rows, or the worker's job is
  discarded overnight. The fediverse delivery log was never pruned because its
  resource had no `AshOban.Checks.AshObanInteraction` bypass, and the app icon
  re-check never ran because its bypass came *after* the policy that refused it.

  This walks every triggered resource of every configured domain, so a new one
  is covered without anyone listing it. Each action AshOban runs (a trigger's
  reads, its action and its `on_error`, and a scheduled action) is judged by
  the resource's policies in order, without running it. The reads are also
  authorized for real, and the fixtures at the end tie the rule to what Ash
  decides.

  Two refusals it can't see: a nested call an action's own changes make to
  another resource, and a `where` on a field a field policy hides. Only a test
  that runs the trigger finds those.
  """
  # Some reads load a type registry as they are built, so this needs the database.
  use KilnCMS.DataCase, async: true

  alias AshOban.Checks.AshObanInteraction

  defp triggered_resources do
    for domain <- Application.fetch_env!(:kiln_cms, :ash_domains),
        resource <- Ash.Domain.Info.resources(domain),
        AshOban in Spark.extensions(resource),
        AshOban.Info.oban_triggers_and_scheduled_actions(resource) != [],
        uniq: true,
        do: {domain, resource}
  end

  # Every action of `resource` that AshOban calls.
  defp oban_actions(resource) do
    resource
    |> AshOban.Info.oban_triggers_and_scheduled_actions()
    |> Enum.flat_map(fn
      %AshOban.Trigger{} = trigger ->
        [trigger.read_action, trigger.worker_read_action, trigger.action, trigger.on_error]

      %AshOban.Schedule{action: action} ->
        [action]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(&Ash.Resource.Info.action(resource, &1))
  end

  # Whether AshOban's own call of `action` passes every policy. In order: a
  # policy that can't match the action, and a bypass that isn't AshOban's,
  # refuse nothing; the AshOban bypass settles it; any other policy has to
  # admit AshOban itself.
  defp admitted?(domain, resource, action) do
    if Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource) do
      domain
      |> Ash.Policy.Info.policies(resource)
      |> Enum.filter(&may_match?(&1, action))
      |> Enum.reduce_while(false, &fold/2)
    else
      true
    end
  end

  defp fold(policy, admitted?) do
    cond do
      policy.bypass? && oban_only?(policy) && always?(policy) -> {:halt, true}
      policy.bypass? -> {:cont, admitted?}
      admits_oban?(policy) -> {:cont, admitted? or must_match?(policy)}
      true -> {:halt, false}
    end
  end

  # Only a condition on the action itself proves a policy out of the way.
  defp may_match?(policy, action) do
    policy.condition
    |> List.wrap()
    |> Enum.all?(fn
      {Ash.Policy.Check.Action, opts} -> action.name in List.wrap(opts[:action])
      {Ash.Policy.Check.ActionType, opts} -> action.type in List.wrap(opts[:type])
      _other -> true
    end)
  end

  # AshOban calls with no actor, so a policy grants only when nothing else is
  # asked of the caller.
  defp must_match?(policy) do
    policy.condition
    |> List.wrap()
    |> Enum.all?(fn
      {check, _opts} when check in [Ash.Policy.Check.Action, Ash.Policy.Check.ActionType] -> true
      {Ash.Policy.Check.Static, opts} -> opts[:result] == true
      {check, _opts} -> check == AshObanInteraction
    end)
  end

  defp oban_only?(policy), do: match?([{AshObanInteraction, _}], List.wrap(policy.condition))

  defp always?(policy) do
    match?(
      [%{type: :authorize_if, check_module: Ash.Policy.Check.Static} | _],
      policy.policies
    ) and hd(policy.policies).check_opts[:result] == true
  end

  # The first check decides, so nothing above it can have refused.
  defp admits_oban?(policy) do
    match?([%{type: :authorize_if, check_module: AshObanInteraction} | _], policy.policies)
  end

  defp refused(domain, resource) do
    for action <- oban_actions(resource), not admitted?(domain, resource, action), do: action.name
  end

  # The read as AshOban's scheduler or worker makes it, and whether the
  # policies let it see every row (a refusal is usually a filter, not an error).
  defp reads_everything?(domain, resource, action) do
    query =
      resource
      |> Ash.Query.new()
      |> Ash.Query.set_context(AshOban.build_query_context(nil))
      |> Ash.Query.set_tenant(Ash.UUID.generate())
      |> Ash.Query.for_read(action, %{}, domain: domain, actor: nil, authorize?: true)

    case Ash.can(query, nil, alter_source?: true, run_queries?: false) do
      {:ok, true, authorized} -> inspect(authorized.filter) == inspect(query.filter)
      {:ok, false, _forbidden} -> false
      {:ok, false} -> false
    end
  end

  test "the walk finds the triggered resources" do
    resources = Enum.map(triggered_resources(), &elem(&1, 1))

    for resource <- [
          KilnCMS.Accounts.User,
          KilnCMS.CMS.Page,
          KilnCMS.CMS.SiteBranding,
          KilnCMS.Federation.Delivery,
          KilnCMS.Security.AlertDispatch
        ] do
      assert resource in resources, "#{inspect(resource)} is not in the walk"
    end
  end

  test "every triggered resource admits the actions AshOban runs on it" do
    refused =
      for {domain, resource} <- triggered_resources(),
          (actions = refused(domain, resource)) != [],
          do: {resource, actions}

    assert refused == [], """
    These resources refuse their own AshOban jobs: #{inspect(refused)}

    Put this above every policy that matches those actions:

        bypass AshOban.Checks.AshObanInteraction do
          authorize_if always()
        end

    A settings resource built on `KilnCMS.CMS.OrgSettings` gets it from the
    macro when `AshOban` is among its `:extensions`.
    """
  end

  test "every trigger's scheduler and worker reads see every row" do
    narrowed =
      for {domain, resource} <- triggered_resources(),
          trigger <- AshOban.Info.oban_triggers(resource),
          action <- Enum.uniq([trigger.read_action, trigger.worker_read_action]),
          action != nil,
          not reads_everything?(domain, resource, action),
          do: {resource, trigger.name, action}

    assert narrowed == []
  end

  # ── the rule itself ────────────────────────────────────────────────────────

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Missing do
    @moduledoc false
    use Ash.Resource, domain: Domain, authorizers: [Ash.Policy.Authorizer]

    actions do
      defaults [:read, :destroy]
    end

    policies do
      policy always() do
        authorize_if actor_present()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defmodule Late do
    @moduledoc false
    use Ash.Resource, domain: Domain, authorizers: [Ash.Policy.Authorizer]

    actions do
      defaults [:read, :destroy]
    end

    policies do
      policy action_type(:destroy) do
        authorize_if actor_present()
      end

      bypass AshOban.Checks.AshObanInteraction do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # A policy above the bypass that is about another action (as on
  # `Accounts.User`), and a bypass that isn't AshOban's.
  defmodule First do
    @moduledoc false
    use Ash.Resource, domain: Domain, authorizers: [Ash.Policy.Authorizer]

    actions do
      defaults [:read, :destroy, create: []]
    end

    policies do
      policy action(:create) do
        forbid_if always()
      end

      bypass actor_attribute_equals(:role, :admin) do
        authorize_if always()
      end

      bypass AshOban.Checks.AshObanInteraction do
        authorize_if always()
      end

      policy always() do
        authorize_if actor_present()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # No bypass: the policy itself admits AshOban (as on `CMS.FieldDefinition`).
  defmodule Inline do
    @moduledoc false
    use Ash.Resource, domain: Domain, authorizers: [Ash.Policy.Authorizer]

    actions do
      defaults [:read, :destroy]
    end

    policies do
      policy action(:destroy) do
        authorize_if AshOban.Checks.AshObanInteraction
      end

      policy action(:read) do
        authorize_if actor_present()
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  # Grants AshOban, but only when there is an actor, and there never is one.
  defmodule Conditional do
    @moduledoc false
    use Ash.Resource, domain: Domain, authorizers: [Ash.Policy.Authorizer]

    actions do
      defaults [:read, :destroy]
    end

    policies do
      policy [action_type([:read, :destroy]), actor_present()] do
        authorize_if AshOban.Checks.AshObanInteraction
      end
    end

    attributes do
      uuid_primary_key :id
    end
  end

  defp destroy_allowed?(resource, context) do
    resource
    |> struct(id: Ash.UUID.generate())
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_context(context)
    |> Ash.Changeset.for_destroy(:destroy, %{}, domain: Domain)
    |> Ash.can?(nil)
  end

  test "the rule agrees with Ash on a missing, late, first, inline and conditional grant" do
    for {resource, read?, destroy?} <- [
          {Missing, false, false},
          {Late, true, false},
          {First, true, true},
          {Inline, false, true},
          {Conditional, false, false}
        ] do
      [read, destroy] =
        for name <- [:read, :destroy], do: Ash.Resource.Info.action(resource, name)

      assert admitted?(Domain, resource, read) == read?, "#{inspect(resource)} read"
      assert reads_everything?(Domain, resource, :read) == read?, "#{inspect(resource)} real read"

      assert admitted?(Domain, resource, destroy) == destroy?, "#{inspect(resource)} destroy"
      assert destroy_allowed?(resource, AshOban.build_context(nil)) == destroy?
      refute destroy_allowed?(resource, %{}), "#{inspect(resource)} admits anybody"
    end
  end
end
