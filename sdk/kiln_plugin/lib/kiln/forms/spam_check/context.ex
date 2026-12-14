defmodule Kiln.Forms.SpamCheck.Context do
  @moduledoc """
  The snapshot every spam check is judged against — the `Kiln.Advisory.Context`
  analogue for #477.

  `data` is the coerced, JSON-native field-value map `KilnCMS.Forms.submit/3`
  already produces (only defined field keys). `keywords` is the caller's
  per-org disallowed-keyword list (`KilnCMS.CMS.FormSpamSettings`), resolved
  once by the caller rather than queried per check.

  ## `facts`, for what a pure function cannot compute

  Checks are pure; `submission-fill-time` needs a wall-clock delta the caller
  computed from a signed render-time token, which is exactly what `facts` is
  for in `Kiln.Advisory.Context` too — a caller-computed answer, paid for once,
  by the caller that knows when it's affordable.

  Read a fact with `fact/3`. KilnCMS sets these on every form submission it
  scores: `:fill_time_ms` since KilnCMS 0.5, `:challenge` since 1.9 (an
  older server leaves it out, which `fact/3` reads as `nil`). `nil` means
  there was nothing to report:

    * `:fill_time_ms` — how long the visitor took between the form page
      rendering and the submission arriving, as a non-negative integer of
      milliseconds. `nil` when it cannot be told: the submission carried no
      render-time token (a headless or JSON caller with no rendered page),
      the token was forged or older than 24 hours, or the node that checked
      it is behind the node that rendered the page. Treat `nil` as no signal,
      never as fast or slow.
    * `:challenge` — what human verification decided for the submission:
      * `:passed` — the visitor passed the check;
      * `:missing` — the form asked for a check and the submission carried
        no token;
      * `:wrong_host` — the check was solved on a host the deployment does
        not serve;
      * `:unavailable` — the provider could not answer, or the server could
        not run the check;
      * `nil` — the form asked for no check.

      Every value but `:passed` is already held as spam by the core itself,
      whatever the checks score, so a check need not add weight for it. A
      check may read it to weigh other signals differently, for example to
      trust a submission that passed.

  A caller other than the core (a test, say) may pass any facts it likes,
  or none: a check must read a missing fact as no signal.
  """

  @type t :: %__MODULE__{
          data: %{String.t() => term()},
          locale: String.t() | nil,
          keywords: [String.t()],
          facts: %{atom() => term()}
        }

  defstruct data: %{}, locale: nil, keywords: [], facts: %{}

  @spec new(map(), keyword()) :: t()
  def new(data, opts \\ []) do
    %__MODULE__{
      data: data || %{},
      locale: Keyword.get(opts, :locale),
      keywords: Keyword.get(opts, :keywords) || [],
      # `|| %{}` rather than only a default: an explicit `facts: nil` from a
      # caller must not reach `fact/3` and `BadMapError` there instead.
      facts: Keyword.get(opts, :facts) || %{}
    }
  end

  @doc """
  A caller-computed fact, or `default` when this caller did not compute it.

      fact(context, :fill_time_ms)
  """
  @spec fact(t(), atom(), term()) :: term()
  def fact(%__MODULE__{facts: facts}, key, default \\ nil), do: Map.get(facts, key, default)

  @doc """
  Every string field value, concatenated — the text surface a check that
  scans free text (link density, keywords, script) reads.
  """
  @spec text(t()) :: String.t()
  def text(%__MODULE__{data: data}) do
    data |> Map.values() |> Enum.filter(&is_binary/1) |> Enum.join(" ")
  end
end
