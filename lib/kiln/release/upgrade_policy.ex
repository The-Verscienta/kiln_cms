defmodule Kiln.Release.UpgradePolicy do
  @moduledoc """
  Decides whether an updater may move a site from the release it runs to
  another one (ADR 0121, step 4 of the updater: "Decide").

  **Internal.** The contract is the JSON that `bin/upgrade-policy` reads and
  writes (`Kiln.Release.UpgradePolicy.CLI`), documented in
  `docs/releasing.md` ("The policy command"), and that contract is
  Experimental until an updater ships. Call these functions from Kiln only.

  The updater's shell verifies signatures and copies what it verified into
  the input. Every comparison and every rule is here: the shell never reads a
  manifest. The command runs from the image the site already runs, with no
  network, no environment and no secrets, so this module uses no Repo, no
  application config and nothing under `KilnCMS`.

  ## What it trusts

  The shell has run `cosign` on each attestation: the signature, the chain to
  Sigstore's root and the transparency log. **This module verifies none of
  that.** It reads the signing certificate's claims
  (`Kiln.Release.UpgradePolicy.Certificate`) and counts a statement only when
  they name GitHub Actions as the issuer, a GitHub-hosted runner, the trusted
  repository's workflow, a version tag and the `release` environment. Handed a certificate nobody verified, it believes
  it.

  ## What is frozen

  The first release that ships this command is the oldest one an updater can
  upgrade from, and that release's copy decides. So these cannot change
  later, only be added to:

    * the input and output shapes, and the exit codes (the CLI);
    * `requires.policy`: a manifest that asks for a policy level above
      `policy_level/0` is refused (`policy_too_old`). It is the one way a
      later release can restrict this reader. Every other manifest field
      this release does not know is ignored, and `schema` stays `1`;
    * a signed withdrawal with a scope this release does not know, or with
      a `version` that is not its certificate's tag, refuses both triggers;
    * a version requirement that does not parse is read as absent: no
      rollback, no unattended application, and a warning.

  ## The rules

  `decide/1` documents them in order. Each is checked on its own, and none
  relies on an earlier one having passed.
  """

  alias Kiln.Release.UpgradePolicy.Certificate

  @policy_level 1
  @version 1

  @reasons [
    # No manifest for the image is signed by the trusted repository's
    # release workflow: the running image's, or the candidate's.
    :running_not_signed,
    :not_signed,
    # The digest carries more than one such manifest.
    :multiple_manifests,
    # A manifest is not the shape this policy reads.
    :invalid_manifest,
    # The manifest, its certificate's tag and the version asked for differ.
    :manifest_mismatch,
    # The release needs a newer policy than this image carries.
    :policy_too_old,
    :already_running,
    :downgrade,
    :prerelease,
    :major_upgrade,
    :skipped_minor,
    # The button asked for another version than the one resolved.
    :target_mismatch,
    :withdrawn,
    # Automatic application only.
    :auto_patches_off,
    :not_a_patch,
    :not_auto_applicable,
    :operator_action_required,
    :clock_before_release,
    # A `wait`: the delay and the site's spread, or the maintenance window.
    :delay_not_elapsed,
    :outside_maintenance_window,
    # An internal check before `apply` did not hold.
    :other
  ]

  @withdrawal_scopes ["auto_apply"]

  # The updater picks the offset (up to six hours). Thirty days is far past
  # any spread and keeps every date sum inside what DateTime can hold.
  @max_spread_seconds 30 * 86_400
  @years 2000..9000//1
  @max_requirement_bytes 256
  @max_text 300

  # One digest carries one manifest and a release a handful of withdrawals,
  # and a registry lists a few hundred tags. Past these the input is not
  # one an updater built, and it is not walked.
  @max_attestations 1000
  @max_candidates 10_000

  @typedoc "Why the input could not be used at all (exit 2)."
  @type input_error :: {:unsupported_version | :invalid_input, String.t()}

  @typedoc "What `reach/2` answers: version strings, or nil."
  @type reach :: %{
          patch: String.t() | nil,
          minor: String.t() | nil,
          beyond: String.t() | nil,
          rc_final: String.t() | nil
        }

  @doc "The policy level this release carries, compared with `requires.policy`."
  @spec policy_level() :: pos_integer()
  def policy_level, do: @policy_level

  @doc """
  The most entries the input's lists may hold: `:attestations` for each of
  `running.attestations`, `candidate.attestations` and
  `candidate.withdrawals`, `:candidates` for `reach`'s `candidates`. A longer
  list is input that cannot be used.
  """
  @spec limits() :: %{attestations: pos_integer(), candidates: pos_integer()}
  def limits, do: %{attestations: @max_attestations, candidates: @max_candidates}

  @doc "The version of the input and of the output."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc """
  Every reason `decide/1` and `reach/1` can give. Each is also a reason a
  `KilnCMS.Security.UpgradeReport` stores.
  """
  @spec reasons() :: [atom()]
  def reasons, do: @reasons

  @doc """
  Judges one upgrade. `input` is the decoded JSON object, with string keys.

  `{:ok, output}` is a decision: `"apply"`, `"refuse"` or `"wait"`.
  `{:error, input_error}` means the input itself could not be used.

  The rules, each asserted on its own:

    1. **The running image** carries exactly one manifest whose certificate
       passes (final tag or release candidate), with `schema` 1 and the
       version of its certificate's tag. None: `running_not_signed`. Two or
       more, identical or not: `multiple_manifests`.
    2. **The candidate** is a final version (`prerelease`), and carries
       exactly one manifest whose certificate passes on a final tag
       (`not_signed`, `multiple_manifests`), with `schema` 1 and one version
       shared by the manifest, the certificate's tag and `candidate.version`
       (`manifest_mismatch`).
    3. **`requires.policy`** above `policy_level/0`: `policy_too_old`.
    4. **Order.** The same version: `already_running`. Lower: `downgrade`.
       Another major: `major_upgrade`. More than one minor ahead:
       `skipped_minor`. What is left is a later patch of the running minor
       or a release of the next minor. The running version is also not
       below the first release of the candidate's previous minor, where the
       manifest's `operator_action` list starts.
    5. **A running release candidate** goes to the final release of its own
       version, by the button, and nowhere else (`prerelease`).
    6. **The button** names the candidate (`target_mismatch`). Pending
       operator actions never refuse it: they are returned, and the System
       page asks for the ticks.
    7. **A withdrawal** counts when its certificate passes for the
       withdrawal workflow and the certificate's tag is the candidate's
       version, whatever the statement says. Scope `auto_apply` with a
       `version` that is exactly that version refuses the automatic trigger
       and warns on the button. Any other scope, and a `version` that is
       missing or different, refuses both (`withdrawn`). A withdrawal whose
       certificate fails or is tagged for another version is listed under
       `ignored`.
    8. **Automatic.** Automatic patches are on (`auto_patches_off`); the
       candidate is a later patch of the running minor (`not_a_patch`); the
       manifest is a security fix with an `auto_apply` whose `from` holds
       the running version (`not_auto_applicable`); no operator action is
       pending (`operator_action_required`); `now` is not before
       `released_at` (`clock_before_release`). Then the timing: before
       `not_before` plus the site's spread offset, or outside the
       maintenance window, the decision is `wait` with `retry_at`: a whole
       second, rounded up, at which the same input is not told to wait
       again.
  """
  @spec decide(term()) :: {:ok, map()} | {:error, input_error()}
  def decide(input) do
    with {:ok, request} <- decide_request(input) do
      {:ok, request |> start() |> run(decide_steps()) |> decision()}
    end
  end

  @doc """
  What is in reach of the running image, from a list of version strings.

  `{:ok, output}` with `"running_version"`, `"patch"`, `"minor"`, `"beyond"`
  and `"rc_final"` (see `reach/2`). When the running image is not a signed
  release the same keys are null and `"reason"` says why.
  """
  @spec reach(term()) :: {:ok, map()} | {:error, input_error()}
  def reach(input) do
    with {:ok, request} <- reach_request(input) do
      state = request |> start() |> run([&read_running/1, &running_manifest/1])

      found =
        case state.verdict do
          :apply -> reach_of(state.running, request.candidates)
          _refused -> %{patch: nil, minor: nil, beyond: nil, rc_final: nil}
        end

      {reason, detail} =
        case state.verdict do
          :apply -> {nil, "What is in reach of #{state.running}."}
          {:refuse, reason, detail} -> {Atom.to_string(reason), detail}
        end

      {:ok,
       %{
         "version" => @version,
         "policy_level" => @policy_level,
         "reason" => reason,
         "detail" => detail,
         "running_version" => text(state.running),
         "patch" => found.patch,
         "minor" => found.minor,
         "beyond" => found.beyond,
         "rc_final" => found.rc_final,
         "ignored" => state.ignored
       }}
    end
  end

  @doc """
  What is in reach of `running` among `candidates`, a list of version
  strings from anywhere (a feed, a registry's tags). Nothing here is
  verified: it says what to offer, and `decide/1` judges the one chosen.

    * `:patch` is the newest later patch of the running minor;
    * `:minor` is the newest release of the next minor;
    * `:beyond` is the newest release out of reach in one step: two or more
      minors ahead, or another major;
    * `:rc_final` is the final release of a running release candidate. A
      candidate has no `:patch` or `:minor`, and every other newer release
      is `:beyond` for it.

  Pre-releases, lower versions and entries that are not versions are
  skipped; one leading `v` is allowed. `:error` when `running` is not a
  version.
  """
  @spec reach(Version.t() | String.t(), [term()]) :: {:ok, reach()} | :error
  def reach(%Version{} = running, candidates) when is_list(candidates),
    do: {:ok, reach_of(running, candidates)}

  def reach(running, candidates) when is_binary(running) and is_list(candidates) do
    with {:ok, version} <- parse_version(running), do: reach(version, candidates)
  end

  def reach(_running, _candidates), do: :error

  defp reach_of(%Version{} = running, candidates) do
    finals =
      candidates
      |> Enum.flat_map(fn
        entry when is_binary(entry) ->
          case parse_version(without_v(entry)) do
            {:ok, %Version{pre: []} = version} -> [version]
            _ -> []
          end

        _other ->
          []
      end)
      |> Enum.filter(&(Version.compare(&1, running) == :gt))

    newest = fn kind ->
      finals
      |> Enum.filter(&(reach_kind(running, &1) == kind))
      |> Enum.max(Version, fn -> nil end)
      |> text()
    end

    %{
      patch: newest.(:patch),
      minor: newest.(:next_minor),
      beyond: newest.(:beyond),
      rc_final: newest.(:rc_final)
    }
  end

  # One leading `v`, as a tag has. `vv1.2.3` is not a version.
  defp without_v("v" <> rest), do: rest
  defp without_v(entry), do: entry

  defp reach_kind(running, target) do
    case step(running, target) do
      {:ok, kind} -> kind
      {:refuse, _reason} -> :beyond
    end
  end

  ## The steps of a decision

  defp decide_steps do
    [
      &read_running/1,
      &read_candidate/1,
      &read_withdrawals/1,
      &running_manifest/1,
      &candidate_is_final/1,
      &candidate_manifest/1,
      &version_order/1,
      &action_floor/1,
      &running_candidate_rule/1,
      &button_target/1,
      &withdrawn/1,
      &automatic_rules/1,
      &automatic_timing/1,
      &before_apply/1
    ]
  end

  defp start(request) do
    %{
      request: request,
      verdict: :apply,
      running: nil,
      running_manifests: [],
      candidate_manifests: [],
      withdrawals: [],
      manifest: nil,
      step: nil,
      pending: [],
      rollback: false,
      warnings: [],
      ignored: []
    }
  end

  defp run(state, steps) do
    Enum.reduce_while(steps, state, fn step, state ->
      case step.(state) do
        %{verdict: :apply} = state -> {:cont, state}
        state -> {:halt, state}
      end
    end)
  end

  defp refuse(state, reason, detail) when reason in @reasons,
    do: %{state | verdict: {:refuse, reason, detail}}

  defp wait(state, reason, detail, %DateTime{} = retry_at) when reason in @reasons,
    do: %{state | verdict: {:wait, reason, detail, retry_at}}

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}

  # Which statements count. Nothing is refused here: the steps below judge
  # the counts.
  defp read_running(state) do
    %{request: %{settings: settings, running: attestations}} = state

    {passing, ignored} =
      passing(attestations, :manifest, settings, "running", [:final, :candidate])

    %{state | running_manifests: passing, ignored: state.ignored ++ ignored}
  end

  defp read_candidate(state) do
    %{request: %{settings: settings, candidate: candidate}} = state

    {passing, ignored} =
      passing(candidate.attestations, :manifest, settings, "candidate", [:final])

    %{state | candidate_manifests: passing, ignored: state.ignored ++ ignored}
  end

  defp read_withdrawals(state) do
    %{request: %{settings: settings, candidate: candidate}} = state

    {passing, ignored} =
      passing(candidate.withdrawals, :withdrawal, settings, "candidate", [:final])

    # The certificate says which release was withdrawn. The statement's own
    # `version` is not what decides that: see `known_withdrawal?/1`.
    {counted, others} =
      Enum.split_with(passing, &(Version.compare(&1.tag, candidate.version) == :eq))

    others =
      Enum.map(others, fn %{index: index} ->
        ignored(
          "withdrawal",
          "candidate",
          index,
          "its certificate's tag names another version than the candidate"
        )
      end)

    %{state | withdrawals: counted, ignored: state.ignored ++ ignored ++ others}
  end

  # A counted withdrawal this release understands: a scope it knows, in a
  # statement that names the version its certificate was tagged for. Any
  # other counted withdrawal refuses both triggers.
  defp known_withdrawal?(%{predicate: predicate, tag: tag}),
    do: predicate["scope"] in @withdrawal_scopes and predicate["version"] == to_string(tag)

  defp passing(attestations, kind, settings, of, allow) do
    attestations
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {entry, index}, {passing, ignored} ->
      case attestation(entry, kind, settings.repository, allow) do
        {:ok, predicate, tag} ->
          {[%{predicate: predicate, tag: tag, index: index} | passing], ignored}

        {:error, why} ->
          {passing, [ignored(Atom.to_string(kind), of, index, why) | ignored]}
      end
    end)
    |> then(fn {passing, ignored} -> {Enum.reverse(passing), Enum.reverse(ignored)} end)
  end

  defp attestation(
         %{"predicate" => %{} = predicate, "certificate" => certificate},
         kind,
         repo,
         allow
       ) do
    with {:ok, tag} <- Certificate.verify(certificate, kind, repo, allow),
         do: {:ok, predicate, tag}
  end

  defp attestation(_entry, _kind, _repo, _allow),
    do: {:error, "it is not a predicate object with a certificate"}

  defp ignored(kind, of, index, why),
    do: %{"kind" => kind, "of" => of, "index" => index, "why" => why}

  # Rule 1.
  defp running_manifest(%{running_manifests: []} = state) do
    refuse(
      state,
      :running_not_signed,
      "The running image carries no release manifest signed by the trusted repository's release workflow."
    )
  end

  defp running_manifest(%{running_manifests: [%{predicate: predicate, tag: tag}]} = state) do
    cond do
      predicate["schema"] != 1 ->
        refuse(state, :invalid_manifest, "The running image's manifest is not schema 1.")

      predicate["version"] != to_string(tag) ->
        refuse(
          state,
          :manifest_mismatch,
          "The running image's manifest and the tag of its certificate name different versions."
        )

      true ->
        %{state | running: tag}
    end
  end

  defp running_manifest(state) do
    refuse(
      state,
      :multiple_manifests,
      "The running image carries more than one signed release manifest."
    )
  end

  # Rule 2, first half: asked of the version before any manifest is read.
  defp candidate_is_final(%{request: %{candidate: %{version: %Version{pre: []}}}} = state),
    do: state

  defp candidate_is_final(state) do
    refuse(state, :prerelease, "#{target(state)} is a pre-release, which is never applied.")
  end

  # Rule 2, second half, and rule 3.
  defp candidate_manifest(%{candidate_manifests: []} = state) do
    refuse(
      state,
      :not_signed,
      "#{target(state)} carries no release manifest signed by the trusted repository's release workflow."
    )
  end

  defp candidate_manifest(%{candidate_manifests: [%{predicate: predicate, tag: tag}]} = state) do
    target = target(state)

    cond do
      predicate["schema"] != 1 ->
        refuse(state, :invalid_manifest, "The manifest of #{target} is not schema 1.")

      predicate["version"] != to_string(tag) or Version.compare(tag, target) != :eq or
          tag.pre != [] ->
        refuse(
          state,
          :manifest_mismatch,
          "The manifest, the tag of its certificate and the version asked for (#{target}) do not all name one final version."
        )

      true ->
        required_policy(state, predicate)
    end
  end

  defp candidate_manifest(state) do
    refuse(
      state,
      :multiple_manifests,
      "#{target(state)} carries more than one signed release manifest."
    )
  end

  defp required_policy(state, predicate) do
    case predicate do
      %{"requires" => %{"policy" => level}} when is_integer(level) and level > @policy_level ->
        refuse(
          state,
          :policy_too_old,
          "#{target(state)} needs upgrade policy #{level} and this release carries #{@policy_level}. Upgrade to the newest patch of the running minor first."
        )

      _ ->
        read_manifest(state, predicate)
    end
  end

  defp read_manifest(state, predicate) do
    case manifest(predicate) do
      {:ok, manifest} ->
        state = Enum.reduce(manifest.warnings, state, &warn(&2, &1))
        %{state | manifest: manifest} |> pending() |> rollback()

      {:error, what} ->
        refuse(
          state,
          :invalid_manifest,
          "The manifest of #{target(state)} is malformed: #{what}."
        )
    end
  end

  # Entries newer than the running version, up to the candidate.
  defp pending(%{manifest: manifest, running: running} = state) do
    target = target(state)

    pending =
      Enum.filter(manifest.actions, fn {since, _summary} ->
        Version.compare(since, running) == :gt and Version.compare(since, target) != :gt
      end)

    %{state | pending: pending}
  end

  defp rollback(%{manifest: %{rollback_to: nil}} = state), do: state

  defp rollback(%{manifest: %{rollback_to: requirement}, running: running} = state),
    do: %{state | rollback: Version.match?(running, requirement, allow_pre: false)}

  # Rule 4.
  defp version_order(%{running: running} = state) do
    target = target(state)

    case step(running, target) do
      {:ok, kind} -> %{state | step: kind}
      {:refuse, reason} -> refuse(state, reason, order_detail(reason, running, target))
    end
  end

  # What moving from `running` to `target` is. Total: every pair of versions
  # gets one answer, and only the three `:ok` ones may be applied.
  defp step(%Version{} = running, %Version{} = target) do
    case {Version.compare(target, running), target.pre, running.pre} do
      {:eq, _pre, _running_pre} -> {:refuse, :already_running}
      {_order, [_ | _], _running_pre} -> {:refuse, :prerelease}
      {order, [], [_ | _]} -> candidate_step(order, running, target)
      {:lt, [], []} -> {:refuse, :downgrade}
      {:gt, [], []} -> final_step(running, target)
    end
  end

  # From a release candidate: its own final release, and nothing else.
  defp candidate_step(:gt, running, target) do
    if same_release?(running, target), do: {:ok, :rc_final}, else: {:refuse, :prerelease}
  end

  defp candidate_step(_order, _running, _target), do: {:refuse, :prerelease}

  # From a final release to a newer final release.
  defp final_step(running, target) do
    cond do
      target.major != running.major ->
        {:refuse, :major_upgrade}

      target.minor == running.minor and target.patch > running.patch ->
        {:ok, :patch}

      target.minor == running.minor + 1 ->
        {:ok, :next_minor}

      true ->
        {:refuse, :skipped_minor}
    end
  end

  defp same_release?(a, b),
    do: a.major == b.major and a.minor == b.minor and a.patch == b.patch

  defp order_detail(:already_running, running, _target),
    do: "The site already runs #{running}."

  defp order_detail(:downgrade, running, target),
    do: "#{target} is older than the running #{running}."

  defp order_detail(:major_upgrade, running, target),
    do:
      "#{target} is another major version than the running #{running}; a major upgrade needs a person."

  defp order_detail(:skipped_minor, running, target),
    do:
      "#{target} is more than one minor ahead of the running #{running}; upgrade one minor at a time."

  defp order_detail(:prerelease, running, target),
    do:
      "A release candidate (#{running}) goes only to the final release of its own version, and #{target} is not it."

  # Rule 4, the manifest's side: `operator_action` lists entries from the
  # first release of the candidate's previous minor on. Below that floor the
  # list is incomplete and nothing may be concluded from it.
  defp action_floor(%{running: %Version{} = running} = state) do
    target = target(state)
    floor = %Version{major: target.major, minor: max(target.minor - 1, 0), patch: 0}

    if Version.compare(%Version{running | pre: []}, floor) == :lt,
      do: refuse(state, :skipped_minor, order_detail(:skipped_minor, running, target)),
      else: state
  end

  # Rule 5.
  defp running_candidate_rule(%{running: %Version{pre: []}} = state), do: state

  defp running_candidate_rule(%{running: running, request: %{trigger: trigger}} = state) do
    target = target(state)

    cond do
      state.step != :rc_final or not same_release?(running, target) or target.pre != [] ->
        refuse(state, :prerelease, order_detail(:prerelease, running, target))

      trigger != :button ->
        refuse(
          state,
          :prerelease,
          "A release candidate (#{running}) moves to its final release by the button only, never automatically."
        )

      true ->
        state
    end
  end

  # Rule 6.
  defp button_target(%{request: %{trigger: :button, target_version: wish}} = state) do
    if wish == to_string(target(state)),
      do: state,
      else:
        refuse(
          state,
          :target_mismatch,
          "The request asks for another version than the one resolved (#{target(state)})."
        )
  end

  defp button_target(state), do: state

  # Rule 7.
  defp withdrawn(%{withdrawals: []} = state), do: state

  defp withdrawn(%{withdrawals: withdrawals, request: %{trigger: trigger}} = state) do
    target = target(state)
    unknown? = not Enum.all?(withdrawals, &known_withdrawal?/1)
    because = Enum.map_join(withdrawals, " / ", &withdrawal_reason/1)

    cond do
      unknown? ->
        refuse(
          state,
          :withdrawn,
          "#{target} was withdrawn in a way this release does not know, so it is not applied: #{because}"
        )

      trigger != :button ->
        refuse(
          state,
          :withdrawn,
          "#{target} was withdrawn from automatic application: #{because}"
        )

      true ->
        warn(state, "#{target} was withdrawn from automatic application: #{because}")
    end
  end

  defp withdrawal_reason(%{predicate: %{"reason" => reason}}) when is_binary(reason),
    do: clean(reason)

  defp withdrawal_reason(_withdrawal), do: "no reason given"

  # Rule 8, all but the timing.
  defp automatic_rules(%{request: %{trigger: :automatic}} = state) do
    %{request: %{settings: settings, now: now}, running: running, manifest: manifest} = state
    target = target(state)

    cond do
      settings.auto_patches != true ->
        refuse(state, :auto_patches_off, "Automatic patches are off for this site.")

      not later_patch?(running, target) ->
        refuse(
          state,
          :not_a_patch,
          "#{target} is not a later patch of the running minor (#{running}); only a patch is applied automatically."
        )

      not auto_applicable?(manifest, running) ->
        refuse(
          state,
          :not_auto_applicable,
          "#{target} does not declare itself a security fix that may be applied automatically over #{running}."
        )

      state.pending != [] ->
        refuse(
          state,
          :operator_action_required,
          "#{target} needs something of the operator, so it is not applied automatically."
        )

      DateTime.compare(now, manifest.released_at) == :lt ->
        refuse(
          state,
          :clock_before_release,
          "This host's clock is before the release time of #{target}."
        )

      true ->
        state
    end
  end

  defp automatic_rules(state), do: state

  defp later_patch?(%Version{pre: []} = running, %Version{pre: []} = target) do
    target.major == running.major and target.minor == running.minor and
      target.patch > running.patch
  end

  defp later_patch?(_running, _target), do: false

  # `from` is a parsed requirement, which is opaque: it is passed on and
  # never matched on.
  defp auto_applicable?(%{security_fix: true, auto_apply: %{from: from}}, %Version{} = running),
    do: Version.match?(running, from, allow_pre: false)

  defp auto_applicable?(_manifest, _running), do: false

  # Rule 8, the timing.
  defp automatic_timing(
         %{
           request: %{trigger: :automatic, settings: settings, now: now},
           manifest: %{auto_apply: %{not_before: %DateTime{} = not_before}}
         } = state
       ) do
    target = target(state)
    earliest = earliest(not_before, settings)

    # Asked of the next whole second, so that `retry_at` is one: deciding
    # again at `retry_at` finds the delay over and the window open.
    at =
      [now, earliest] |> Enum.max(DateTime) |> whole_second() |> next_in_window(settings.window)

    cond do
      DateTime.compare(now, earliest) == :lt ->
        wait(
          state,
          :delay_not_elapsed,
          "#{target} is not applied automatically before its delay and this site's place in the spread have passed.",
          at
        )

      not in_window?(now, settings.window) ->
        wait(state, :outside_maintenance_window, "It is outside the maintenance window.", at)

      true ->
        state
    end
  end

  defp automatic_timing(%{request: %{trigger: :automatic}} = state) do
    refuse(
      state,
      :not_auto_applicable,
      "#{target(state)} declares no time from which it may be applied automatically."
    )
  end

  defp automatic_timing(state), do: state

  defp earliest(%DateTime{} = not_before, settings),
    do: DateTime.add(not_before, settings.spread, :second)

  # `time` when it is a whole second, else the next one.
  defp whole_second(%DateTime{microsecond: {0, _precision}} = time),
    do: DateTime.truncate(time, :second)

  defp whole_second(%DateTime{} = time),
    do: time |> DateTime.truncate(:second) |> DateTime.add(1, :second)

  # The window is UTC, start inclusive, end exclusive, and may wrap midnight.
  defp in_window?(_time, nil), do: true

  defp in_window?(%DateTime{} = time, {opens, closes}) do
    second = second_of_day(time)

    if opens < closes,
      do: second >= opens and second < closes,
      else: second >= opens or second < closes
  end

  defp second_of_day(%DateTime{} = time), do: time.hour * 3600 + time.minute * 60 + time.second

  # The first moment at or after `time` inside the window.
  defp next_in_window(time, nil), do: time

  defp next_in_window(%DateTime{} = time, {opens, _closes} = window) do
    midnight = %DateTime{time | hour: 0, minute: 0, second: 0, microsecond: {0, 0}}

    cond do
      in_window?(time, window) -> time
      second_of_day(time) < opens -> DateTime.add(midnight, opens, :second)
      true -> DateTime.add(midnight, 86_400 + opens, :second)
    end
  end

  # Nothing above relies on its order, and this does not rely on anything
  # above: what must hold for `apply`, asked once more of the facts alone.
  # For the button: a forward step this policy allows, and no withdrawal it
  # does not understand. For the automatic trigger: every condition of rule
  # 8, the timing included.
  defp before_apply(state) do
    if forward?(state) and trigger_allows?(state),
      do: state,
      else: refuse(state, :other, "An internal check failed, so nothing is applied.")
  end

  defp forward?(%{running: %Version{} = running, manifest: %{}} = state) do
    target = target(state)

    target.pre == [] and Version.compare(target, running) == :gt and
      match?({:ok, _kind}, step(running, target))
  end

  defp forward?(_state), do: false

  defp trigger_allows?(%{request: %{trigger: :button}, withdrawals: withdrawals}),
    do: Enum.all?(withdrawals, &known_withdrawal?/1)

  # Automatic: every condition of rule 8 once more, timing included.
  defp trigger_allows?(
         %{
           request: %{trigger: :automatic, settings: %{auto_patches: true}},
           running: running,
           manifest: manifest,
           pending: [],
           withdrawals: []
         } = state
       ) do
    later_patch?(running, target(state)) and auto_applicable?(manifest, running) and
      due?(state)
  end

  defp trigger_allows?(_state), do: false

  defp due?(%{
         request: %{settings: settings, now: now},
         manifest: %{
           released_at: %DateTime{} = released_at,
           auto_apply: %{not_before: %DateTime{} = not_before}
         }
       }) do
    DateTime.compare(now, released_at) != :lt and
      DateTime.compare(now, earliest(not_before, settings)) != :lt and
      in_window?(now, settings.window)
  end

  defp due?(_state), do: false

  defp target(%{request: %{candidate: %{version: version}}}), do: version

  ## The output

  defp decision(state) do
    {decision, reason, detail, retry_at} =
      case state.verdict do
        :apply ->
          {"apply", nil, "#{target(state)} may be applied over #{state.running}.", nil}

        {:refuse, reason, detail} ->
          {"refuse", Atom.to_string(reason), detail, nil}

        {:wait, reason, detail, retry_at} ->
          {"wait", Atom.to_string(reason), detail, timestamp(retry_at)}
      end

    manifest = state.manifest || %{security_fix: nil, notes_url: nil}

    %{
      "version" => @version,
      "policy_level" => @policy_level,
      "decision" => decision,
      "reason" => reason,
      "detail" => detail,
      "from_version" => text(state.running),
      "to_version" => text(target(state)),
      "operator_actions" =>
        Enum.map(state.pending, fn {since, summary} ->
          %{"since" => to_string(since), "summary" => summary}
        end),
      "rollback_to_covers_running" => state.rollback,
      "security_fix" => manifest.security_fix,
      "notes_url" => manifest.notes_url,
      "warnings" => Enum.reverse(state.warnings),
      "ignored" => state.ignored,
      "retry_at" => retry_at
    }
  end

  # `retry_at` is a whole second already (`whole_second/1`).
  defp timestamp(%DateTime{} = time),
    do: time |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp text(nil), do: nil
  defp text(%Version{} = version), do: to_string(version)

  ## Reading a candidate's manifest

  # `{:ok, manifest}` or `{:error, what is wrong}`. Fields this release does
  # not know are ignored.
  defp manifest(predicate) do
    with {:ok, released_at} <- manifest_time(predicate, "released_at"),
         {:ok, security_fix} <- security_fix(predicate),
         {:ok, actions} <- actions(predicate),
         {:ok, notes_url, notes_warnings} <- notes_url(predicate),
         {:ok, auto_apply, auto_warnings} <- auto_apply(predicate),
         {:ok, rollback_to, rollback_warnings} <- rollback_to(predicate),
         :ok <- requires(predicate) do
      {:ok,
       %{
         released_at: released_at,
         security_fix: security_fix,
         actions: actions,
         notes_url: notes_url,
         auto_apply: auto_apply,
         rollback_to: rollback_to,
         warnings: notes_warnings ++ auto_warnings ++ rollback_warnings
       }}
    end
  end

  defp manifest_time(map, key) do
    with %{^key => text} when is_binary(text) <- map,
         {:ok, time} <- utc(text) do
      {:ok, time}
    else
      _ -> {:error, "#{key} is not a UTC time"}
    end
  end

  defp security_fix(%{"security" => %{"fix" => fix}}) when is_boolean(fix), do: {:ok, fix}
  defp security_fix(_predicate), do: {:error, "security.fix is not true or false"}

  defp actions(%{"operator_action" => entries}) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn
      %{"since" => since, "summary" => summary}, {:ok, acc}
      when is_binary(since) and is_binary(summary) ->
        case parse_version(since) do
          {:ok, %Version{pre: []} = version} -> {:cont, {:ok, [{version, clean(summary)} | acc]}}
          _ -> {:halt, :error}
        end

      _entry, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, actions} -> {:ok, Enum.reverse(actions)}
      :error -> {:error, "an operator_action entry has no final `since` version and `summary`"}
    end
  end

  defp actions(_predicate), do: {:error, "operator_action is not a list"}

  defp notes_url(predicate) do
    case Map.get(predicate, "notes_url") do
      nil ->
        {:ok, nil, []}

      "https://" <> _rest = url when byte_size(url) <= 2048 ->
        if clean(url) == url,
          do: {:ok, url, []},
          else:
            {:ok, nil,
             ["The release's notes address is not a plain https address and is left out."]}

      url when is_binary(url) ->
        {:ok, nil, ["The release's notes address is not a plain https address and is left out."]}

      _other ->
        {:error, "notes_url is not text"}
    end
  end

  defp auto_apply(predicate) do
    case Map.get(predicate, "auto_apply") do
      nil ->
        {:ok, nil, []}

      %{"from" => from} = declared when is_binary(from) ->
        declared_auto_apply(requirement(from), manifest_time(declared, "not_before"))

      _other ->
        {:error, "auto_apply is not an object with `from` and `not_before`"}
    end
  end

  defp declared_auto_apply(_from, {:error, _what}),
    do: {:error, "auto_apply.not_before is not a UTC time"}

  defp declared_auto_apply({:ok, from}, {:ok, not_before}),
    do: {:ok, %{from: from, not_before: not_before}, []}

  defp declared_auto_apply(:error, {:ok, _not_before}) do
    {:ok, nil,
     ["The release's auto_apply range does not parse, so it is never applied automatically."]}
  end

  defp rollback_to(predicate) do
    case Map.get(predicate, "rollback_to") do
      nil ->
        {:ok, nil, []}

      text when is_binary(text) ->
        case requirement(text) do
          {:ok, requirement} ->
            {:ok, requirement, []}

          :error ->
            {:ok, nil,
             [
               "The release's rollback_to range does not parse, so there is no automatic way back."
             ]}
        end

      _other ->
        {:error, "rollback_to is not text"}
    end
  end

  # `requires.policy` above this level was refused before this is reached.
  defp requires(predicate) do
    case Map.get(predicate, "requires") do
      nil -> :ok
      %{"policy" => level} when is_integer(level) and level >= 0 -> :ok
      %{} = map when not is_map_key(map, "policy") -> :ok
      _other -> {:error, "requires.policy is not a whole number"}
    end
  end

  defp requirement(text) when byte_size(text) <= @max_requirement_bytes do
    case Version.parse_requirement(text) do
      {:ok, requirement} -> {:ok, requirement}
      :error -> :error
    end
  end

  defp requirement(_text), do: :error

  ## Reading the input

  defp decide_request(input) do
    with :ok <- envelope(input),
         {:ok, settings} <- settings(input, :decide),
         {:ok, now} <- now(input),
         {:ok, trigger} <- trigger(input),
         {:ok, target_version} <- target_version(input, trigger),
         {:ok, running} <- running(input),
         {:ok, candidate} <- candidate(input) do
      {:ok,
       %{
         settings: settings,
         now: now,
         trigger: trigger,
         target_version: target_version,
         running: running,
         candidate: candidate
       }}
    end
  end

  defp reach_request(input) do
    with :ok <- envelope(input),
         {:ok, settings} <- settings(input, :reach),
         {:ok, running} <- running(input),
         {:ok, candidates} <- candidates(input) do
      {:ok,
       %{
         settings: settings,
         running: running,
         candidates: candidates
       }}
    end
  end

  defp envelope(%{"version" => @version}), do: :ok

  defp envelope(%{"version" => other}),
    do:
      {:error,
       {:unsupported_version, "input version #{clean(inspect(other))} is not #{@version}"}}

  defp envelope(%{}), do: invalid("version is missing")
  defp envelope(_other), do: invalid("the input is not a JSON object")

  defp settings(%{"settings" => %{"repository" => repository} = settings}, command)
       when is_binary(repository) do
    with :ok <- repository(repository),
         {:ok, auto_patches} <- auto_patches(settings, command),
         {:ok, window} <- window(Map.get(settings, "maintenance_window")),
         {:ok, spread} <- spread(Map.get(settings, "spread_offset_seconds")) do
      {:ok, %{repository: repository, auto_patches: auto_patches, window: window, spread: spread}}
    end
  end

  defp settings(_input, _command), do: invalid("settings.repository is missing")

  defp repository(repository) do
    if Regex.match?(~r/\A[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}\z/, repository),
      do: :ok,
      else: invalid("settings.repository is not owner/name")
  end

  defp auto_patches(%{"auto_patches" => value}, _command) when is_boolean(value), do: {:ok, value}

  defp auto_patches(settings, :reach) when not is_map_key(settings, "auto_patches"),
    do: {:ok, false}

  defp auto_patches(_settings, _command),
    do: invalid("settings.auto_patches is not true or false")

  defp window(nil), do: {:ok, nil}

  defp window(%{"start" => opens, "end" => closes}) when is_binary(opens) and is_binary(closes) do
    with {:ok, opens} <- time_of_day(opens),
         {:ok, closes} <- time_of_day(closes),
         true <- opens != closes do
      {:ok, {opens, closes}}
    else
      _ -> window(:invalid)
    end
  end

  defp window(_other),
    do:
      invalid(
        "settings.maintenance_window is not two different UTC times, start and end, as HH:MM"
      )

  defp time_of_day(text) do
    case Regex.run(~r/\A([01][0-9]|2[0-3]):([0-5][0-9])\z/, text) do
      [_whole, hour, minute] ->
        {:ok, String.to_integer(hour) * 3600 + String.to_integer(minute) * 60}

      _ ->
        :error
    end
  end

  defp spread(nil), do: {:ok, 0}

  defp spread(seconds)
       when is_integer(seconds) and seconds >= 0 and seconds <= @max_spread_seconds,
       do: {:ok, seconds}

  defp spread(_other),
    do:
      invalid(
        "settings.spread_offset_seconds is not a whole number from 0 to #{@max_spread_seconds}"
      )

  defp now(%{"now" => text}) when is_binary(text) do
    case utc(text) do
      {:ok, time} -> {:ok, time}
      :error -> invalid("now is not a UTC time written as YYYY-MM-DDTHH:MM:SSZ")
    end
  end

  defp now(_input), do: invalid("now is missing")

  defp trigger(%{"trigger" => "button"}), do: {:ok, :button}
  defp trigger(%{"trigger" => "automatic"}), do: {:ok, :automatic}
  defp trigger(_input), do: invalid("trigger is not button or automatic")

  defp target_version(%{"target_version" => wish}, :button) when is_binary(wish), do: {:ok, wish}
  defp target_version(_input, :button), do: invalid("target_version is missing for a button")
  defp target_version(_input, :automatic), do: {:ok, nil}

  defp running(%{"running" => %{"attestations" => attestations}}) when is_list(attestations) do
    with :ok <- bounded(attestations, @max_attestations, "running.attestations"),
         do: {:ok, attestations}
  end

  defp running(_input), do: invalid("running.attestations is not a list")

  defp candidate(%{
         "candidate" => %{
           "version" => text,
           "attestations" => attestations,
           "withdrawals" => withdrawals
         }
       })
       when is_binary(text) and is_list(attestations) and is_list(withdrawals) do
    with :ok <- bounded(attestations, @max_attestations, "candidate.attestations"),
         :ok <- bounded(withdrawals, @max_attestations, "candidate.withdrawals") do
      case parse_version(text) do
        {:ok, version} ->
          {:ok, %{version: version, attestations: attestations, withdrawals: withdrawals}}

        :error ->
          invalid("candidate.version is not a version")
      end
    end
  end

  defp candidate(_input),
    do: invalid("candidate needs a version, a list of attestations and a list of withdrawals")

  defp candidates(%{"candidates" => candidates}) when is_list(candidates) do
    with :ok <- bounded(candidates, @max_candidates, "candidates"), do: {:ok, candidates}
  end

  defp candidates(_input), do: invalid("candidates is not a list")

  # Counts no further than it has to.
  defp bounded(list, most, name) do
    if Enum.count_until(list, most + 1) > most,
      do: invalid("#{name} holds more than #{most} entries"),
      else: :ok
  end

  defp invalid(detail), do: {:error, {:invalid_input, detail}}

  ## Small readers

  # A version with no build metadata, from text of a sane length.
  defp parse_version(text) when is_binary(text) and byte_size(text) <= 64 do
    case Version.parse(text) do
      {:ok, %Version{build: nil} = version} -> {:ok, version}
      _ -> :error
    end
  end

  defp parse_version(_text), do: :error

  # A UTC time as the release workflow writes one: `T` between the date and
  # the time, `Z` at the end, an optional fraction of a second, and a year
  # DateTime can add to. A space, a lower-case letter and a numeric offset
  # are other spellings of the same time, and none is accepted.
  @utc ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z\z/

  defp utc(text) when byte_size(text) <= 64 do
    with true <- Regex.match?(@utc, text),
         {:ok, %DateTime{year: year} = time, 0} when year in @years <-
           DateTime.from_iso8601(text) do
      {:ok, time}
    else
      _ -> :error
    end
  end

  defp utc(_text), do: :error

  # One line a person reads, and that a page or a log can show as it is: no
  # control characters (C0, DEL, C1), no line or paragraph separators, none
  # of the characters that reorder the text around them, and not long.
  @unsafe ~r/[\x{00}-\x{1f}\x{7f}-\x{9f}\x{061c}\x{200e}\x{200f}\x{2028}-\x{202e}\x{2066}-\x{2069}]+/u

  defp clean(text) do
    text
    |> String.replace_invalid(" ")
    |> String.replace(@unsafe, " ")
    |> String.trim()
    |> String.slice(0, @max_text)
  end
end
