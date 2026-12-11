defmodule KilnCMSWeb.FormRetentionOptions do
  @moduledoc """
  The choices the console offers for how long form entries are kept (#2265):
  the site default on `/editor/forms/settings` and a form's own setting on
  its General tab. See `KilnCMS.Forms.Retention` for what they mean.

  A stored number of days that is not one of the presets (set from the
  console or by an earlier choice list) is offered too, so a select never
  shows a value other than the one stored.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @presets [30, 90, 180, 365, 730]

  @doc "The preset numbers of days, shortest first."
  @spec presets() :: [pos_integer()]
  def presets, do: @presets

  @doc "`days` as the console says it: \"Forever\" for `nil`."
  @spec days_label(pos_integer() | nil) :: String.t()
  def days_label(nil), do: gettext("Forever")
  def days_label(days), do: ngettext("%{count} day", "%{count} days", days)

  @doc """
  `{label, value}` options for the site default: Forever (`"forever"`), then
  the presets, with `stored` among them when it is not one.
  """
  @spec site_options(pos_integer() | nil) :: [{String.t(), String.t()}]
  def site_options(stored) do
    [{days_label(nil), "forever"} | day_options(stored)]
  end

  @doc """
  `{label, value}` options for one form: the site default (`""`, labelled with
  what that is, or without when it could not be read), keep forever (`"0"`),
  then the presets, with `stored` among them when it is not one.
  """
  @spec form_options(pos_integer() | nil, {:ok, pos_integer() | nil} | :error) ::
          [{String.t(), String.t()}]
  def form_options(stored, site_default) do
    site_label =
      case site_default do
        {:ok, days} -> gettext("Site default (%{days})", days: days_label(days))
        :error -> gettext("Site default")
      end

    [{site_label, ""}, {gettext("Keep forever"), "0"} | day_options(stored)]
  end

  defp day_options(stored) do
    days =
      if is_integer(stored) and stored > 0 and stored not in @presets,
        do: Enum.sort([stored | @presets]),
        else: @presets

    Enum.map(days, &{days_label(&1), Integer.to_string(&1)})
  end
end
