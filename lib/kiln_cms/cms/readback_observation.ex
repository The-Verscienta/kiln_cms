defmodule KilnCMS.CMS.ReadbackObservation do
  @moduledoc """
  One look at a consumer's page, embedded in `KilnCMS.CMS.ReadbackCheck`'s
  `observations` (#3951).

  What it may hold is closed on purpose: a verdict, the HTTP status, one of a
  fixed list of reasons and, when the page named *this* document at a revision
  Kiln could have issued, that revision. Never the body, a header, a redirect's
  target, another document's id or the text of an error, any of which would
  turn the check into a way to read somebody else's page.
  """
  use Ash.Resource, data_layer: :embedded

  @states [:verified, :stale, :unreachable, :unsupported]

  @reasons [
    # Why no usable answer came back.
    :dns,
    :connection,
    :timeout,
    :blocked_address,
    :busy,
    :http_status,
    # Why an answer proves nothing.
    :redirect,
    :no_marker,
    :bad_marker,
    :other_document,
    :ambiguous_revision,
    :condition_not_agreed,
    :no_address,
    :address_never_seen,
    :gone_once,
    # Why the page is not right yet.
    :older_revision,
    :not_found,
    :still_shown,
    :shows_withdrawn
  ]

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:at, :state, :http_status, :reason, :seen_revision, :queue_delay_ms]
    end

    update :update do
      primary? true
      accept [:at, :state, :http_status, :reason, :seen_revision, :queue_delay_ms]
    end
  end

  attributes do
    # When the answer was in.
    attribute :at, :utc_datetime_usec, allow_nil?: false, public?: true

    # `KnownAtom` (docs/releasing.md, "New values in an atom column"), here and
    # below: a value a later release adds must not fail the read of the row.
    attribute :state, KilnCMS.Types.KnownAtom do
      allow_nil? false
      public? true
      constraints one_of: @states
    end

    attribute :http_status, :integer, public?: true

    attribute :reason, KilnCMS.Types.KnownAtom do
      public? true
      constraints one_of: @reasons
    end

    attribute :seen_revision, :utc_datetime_usec, public?: true

    # How much later than planned this look ran, so a busy queue is not read
    # as a slow consumer.
    attribute :queue_delay_ms, :integer, public?: true
  end

  @doc "The verdicts a look can reach."
  @spec states() :: [atom()]
  def states, do: @states

  @doc "Every reason a look can record."
  @spec reasons() :: [atom()]
  def reasons, do: @reasons
end
