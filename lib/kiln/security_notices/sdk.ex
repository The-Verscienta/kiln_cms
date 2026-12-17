defmodule Kiln.SecurityNotices.Sdk do
  @moduledoc """
  Whether a published security notice covers the plugin SDK this Kiln bundles
  (#2626). Pure, like `Kiln.SecurityNotices.Core`: the notices and the version
  are arguments. `KilnCMS.Security.Posture.Checks.CoreSecurityNotices` and
  System's Updates card read it, with the version from
  `Kiln.Plugins.Health.sdk_version/0` (the `kiln_plugin` application this
  build loaded, which is the one it compiled against).

  A notice concerns the SDK when one of its packages is `kiln_plugin`. Each
  such notice is placed against the version (`classify/2`), with the same rule
  as the core's (ADR 0117):
  the affected range alone decides, and `patched_versions` is never consulted.

    * `affected_ranges` present (#2566): the SDK's own ranges decide, the way
      `Kiln.Plugins.Health.Evaluate` reads a plugin's. Covered by one that
      parses is `:affected`; every one of them parsed and none covers it is
      `:outside`; anything less certain (no range of its own, or one that
      can't be read) is `:unplaceable`.
    * `affected_ranges` absent (an older feed entry): the joined
      `affected_versions` as `Kiln.SecurityNotices.Core.classify/2` reads it.
      Unreadable is `:unplaceable`; outside is `:outside`; inside, on a
      notice naming several packages, is `:unplaceable` (the range that
      matched may be another package's); otherwise `:affected`.

  `:unplaceable` is shown, never a match and never a pass.
  """

  alias Kiln.Plugins.Health.Evaluate
  alias Kiln.Plugins.Health.Notice

  @sdk_package "kiln_plugin"

  @typedoc "As `t:Kiln.SecurityNotices.Core.status/0`, for the SDK's version."
  @type status :: %{
          version: String.t() | nil,
          affected: [Notice.t()],
          unplaceable: [Notice.t()],
          considered: [Notice.t()]
        }

  @doc "The package name that means the plugin SDK in a notice."
  @spec package() :: String.t()
  def package, do: @sdk_package

  @doc """
  Places every notice that names the SDK against `version`.

  No notice naming the SDK is `{:ok, _}` with nothing affected, whatever the
  version. With one, a version that can't be read (`nil`, unparseable or
  `"0.0.0"`) is `{:error, :unknown_version}`: never matched, never a pass.
  """
  @spec status([Notice.t()], String.t() | nil) :: {:ok, status()} | {:error, :unknown_version}
  def status(notices, version) when is_list(notices) do
    case Enum.filter(notices, &sdk?/1) do
      [] ->
        {:ok, %{version: version, affected: [], unplaceable: [], considered: []}}

      sdk ->
        with {:ok, parsed} <- parse_version(version) do
          placed = Enum.group_by(sdk, &classify(&1, parsed))

          {:ok,
           %{
             version: version,
             affected: Map.get(placed, :affected, []),
             unplaceable: Map.get(placed, :unplaceable, []),
             considered: sdk
           }}
        end
    end
  end

  @doc "Whether `notice` names the plugin SDK."
  @spec sdk?(Notice.t()) :: boolean()
  def sdk?(%Notice{packages: packages}), do: Enum.any?(packages, &sdk_package?/1)

  @doc """
  Where `version` places against one notice: `:affected`, `:outside` or
  `:unplaceable`, as listed in the moduledoc.
  """
  @spec classify(Notice.t(), Version.t()) :: :affected | :outside | :unplaceable
  def classify(%Notice{affected_ranges: ranges}, %Version{} = version) when is_list(ranges) do
    parses =
      for %{package: package, range: range} <- ranges,
          is_binary(package) and sdk_package?(package),
          do: Evaluate.parse_affected(range)

    requirements = Enum.flat_map(parses, &requirements/1)

    cond do
      Evaluate.affected?(version, requirements) -> :affected
      parses != [] and Enum.all?(parses, &match?({:ok, _}, &1)) -> :outside
      true -> :unplaceable
    end
  end

  def classify(%Notice{} = notice, %Version{} = version) do
    case Evaluate.parse_affected(notice.affected) do
      :error ->
        :unplaceable

      {:ok, requirements} ->
        cond do
          not Evaluate.affected?(version, requirements) -> :outside
          length(notice.packages) > 1 -> :unplaceable
          true -> :affected
        end
    end
  end

  @doc """
  Why a notice the SDK's version can't be placed against is unplaceable:
  `:unreadable` (no readable range for the SDK) or `:shared` (a notice of the
  older shape, naming several packages, whose joined range covers the
  version).
  """
  @spec unplaceable_reason(Notice.t()) :: :unreadable | :shared
  def unplaceable_reason(%Notice{affected_ranges: ranges}) when is_list(ranges), do: :unreadable

  def unplaceable_reason(%Notice{} = notice) do
    case Evaluate.parse_affected(notice.affected) do
      :error -> :unreadable
      {:ok, _requirements} -> :shared
    end
  end

  defp requirements({:ok, requirements}), do: requirements
  defp requirements(:error), do: []

  defp sdk_package?(package),
    do: package |> String.trim() |> String.downcase() == @sdk_package

  defp parse_version(version) when is_binary(version) do
    case version |> String.trim() |> String.trim_leading("v") |> Version.parse() do
      {:ok, %Version{major: 0, minor: 0, patch: 0, pre: []}} -> {:error, :unknown_version}
      {:ok, parsed} -> {:ok, parsed}
      :error -> {:error, :unknown_version}
    end
  end

  defp parse_version(_version), do: {:error, :unknown_version}
end
