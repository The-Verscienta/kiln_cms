defmodule KilnCMS.Readback.Judge do
  @moduledoc """
  What one look at a consumer's page says about a read-back check (#3951).

  Pure: the worker does the fetching and the reading of rows, and hands the
  facts in. Every rule errs the same way. A wrong `verified` tells an editor a
  correction or a retraction landed when it did not, so anything short of proof
  is `stale`, `unreachable` or `unsupported`.

  | Answer | Publish or edit | Withdrawal |
  |---|---|---|
  | 200, this document, revision at least the expected one | `verified` | `stale` |
  | 200, this document, an older revision | `stale` | `stale` |
  | 200, this document, `withdrawn` | `stale` | `verified` when that is the agreed condition, else `unsupported` |
  | 200, no marker, an unreadable one, or only other documents' | `unsupported` | `unsupported` |
  | 404 or 410 | `stale` | `verified` under `:gone`, at a proven address, seen twice; else `unsupported` |
  | a redirect | `unsupported` | `unsupported` |
  | 401, 403, 429, any other 4xx, a 5xx, no answer | `unreachable` | `unreachable` |

  Three rules sit on top of the table:

    * **A missing marker is never proof**, for a withdrawal least of all: a site
      that never carried one would pass.
    * **A 404 counts only at a proven address** (`proven?`): one that, when it
      last said anything (`evidence/3`), showed this document. A mistyped
      address answers 404 too, and so does a page that was lost long before
      its document was withdrawn.
    * **A revision that is not strictly newer than every one recorded for the
      document** (`comparable?` false) cannot be told from the page that was
      there before, so its best result is `unsupported`.

  Revisions are compared at millisecond precision, since a JavaScript `Date`
  drops the microseconds, and with "at least as new", never equality: an
  artifact can be later than the webhook that announced it. But a revision
  newer than the document's own (`current_revision`) is not one Kiln issued,
  and is refused rather than read as "newer, so fine".
  """

  alias KilnCMS.Readback.Marker

  # Two looks, so one bad answer from a deploying host is not a withdrawal.
  @confirm_after_seconds 30

  @typedoc "The check and what Kiln knows about its document now."
  @type facts :: %{
          kind: :publish | :update | :withdraw,
          document_id: Ecto.UUID.t(),
          expected_revision: DateTime.t(),
          withdrawal_condition: :gone | :marker | nil,
          comparable?: boolean(),
          current_revision: DateTime.t() | nil,
          proven?: boolean(),
          gone_since: DateTime.t() | nil,
          started_at: DateTime.t()
        }

  @type answer :: {:page, integer(), [Marker.t()]} | {:error, atom()}

  @type verdict :: %{
          state: :verified | :stale | :unreachable | :unsupported,
          reason: atom() | nil,
          seen_revision: DateTime.t() | nil
        }

  @doc """
  The least time, in seconds, between the two looks that make a 404 or 410 a
  withdrawal.
  """
  @spec confirm_after_seconds() :: pos_integer()
  def confirm_after_seconds, do: @confirm_after_seconds

  @doc "Judge one `answer` against `facts`."
  @spec judge(facts(), answer()) :: verdict()
  def judge(_facts, {:error, reason}), do: verdict(:unreachable, reason)
  def judge(facts, {:page, 200, markers}), do: page(facts, ours(markers, facts), markers)
  def judge(facts, {:page, status, _markers}) when status in [404, 410], do: gone(facts)

  def judge(_facts, {:page, status, _markers}) when status in 300..399,
    do: verdict(:unsupported, :redirect)

  # Another 2xx answered, but not with the page.
  def judge(_facts, {:page, status, _markers}) when status in 200..299,
    do: verdict(:unsupported, :http_status)

  def judge(_facts, {:page, _status, _markers}), do: verdict(:unreachable, :http_status)

  defp ours(markers, %{document_id: id}), do: for({^id, claim} <- markers, do: claim)

  defp page(_facts, [], []), do: verdict(:unsupported, :no_marker)

  defp page(_facts, [], markers) do
    if Enum.any?(markers, &match?({nil, :malformed}, &1)),
      do: verdict(:unsupported, :bad_marker),
      else: verdict(:unsupported, :other_document)
  end

  defp page(facts, claims, _markers) do
    # Several markers naming the document: the one that says least decides. A
    # revision outweighs `withdrawn` on a withdrawal, and the reverse on a
    # publish; among revisions, the oldest.
    revisions = for %DateTime{} = at <- claims, do: at
    oldest = Enum.min(revisions, DateTime, fn -> nil end)

    if facts.kind == :withdraw,
      do: withdrawn_page(facts, claims, oldest),
      else: live_page(facts, claims, oldest)
  end

  # Any revision of it is the document still being served.
  defp withdrawn_page(facts, _claims, %DateTime{} = oldest),
    do: verdict(:stale, :still_shown, known(oldest, facts))

  defp withdrawn_page(facts, claims, nil) do
    cond do
      :malformed in claims -> verdict(:unsupported, :bad_marker)
      facts.withdrawal_condition == :marker -> verdict(:verified, nil)
      true -> verdict(:unsupported, :condition_not_agreed)
    end
  end

  defp live_page(facts, claims, oldest) do
    cond do
      :malformed in claims ->
        verdict(:unsupported, :bad_marker)

      :withdrawn in claims ->
        verdict(:stale, :shows_withdrawn)

      newer?(oldest, facts.current_revision) ->
        verdict(:unsupported, :bad_marker)

      newer?(facts.expected_revision, oldest) ->
        verdict(:stale, :older_revision, oldest)

      not facts.comparable? ->
        verdict(:unsupported, :ambiguous_revision, oldest)

      true ->
        verdict(:verified, nil, oldest)
    end
  end

  # Not there yet.
  defp gone(%{kind: kind}) when kind != :withdraw, do: verdict(:stale, :not_found)

  defp gone(%{withdrawal_condition: condition}) when condition != :gone,
    do: verdict(:unsupported, :condition_not_agreed)

  defp gone(%{proven?: false}), do: verdict(:unsupported, :address_never_seen)
  defp gone(%{gone_since: nil}), do: verdict(:unsupported, :gone_once)

  # From the end of the first look to the start of this one, so a slow answer
  # does not shorten the gap.
  defp gone(%{gone_since: since, started_at: started_at}) do
    if DateTime.diff(started_at, since, :millisecond) >= @confirm_after_seconds * 1_000,
      do: verdict(:verified, nil),
      else: verdict(:unsupported, :gone_once)
  end

  @doc """
  What a look says about the address itself, for a later withdrawal's 404 to be
  measured against: `:shown`, this document was there, at whatever revision;
  `:not_shown`, something else or nothing was; nil, the page was not heard from
  and what was known before still stands.

  Nil is a closed list. A reason nobody thought of is `:not_shown`, which can
  only cost a `verified`.
  """
  @spec evidence(atom(), map(), integer() | nil) :: :shown | :not_shown | nil
  def evidence(kind, verdict, http_status)

  # On a withdrawal, verified means gone.
  def evidence(:withdraw, %{state: :verified}, _status), do: :not_shown
  def evidence(_kind, %{state: :verified}, _status), do: :shown

  def evidence(_kind, %{reason: reason}, _status)
      when reason in [:older_revision, :ambiguous_revision, :still_shown],
      do: :shown

  def evidence(_kind, %{reason: reason}, _status)
      when reason in [:busy, :dns, :connection, :timeout],
      do: nil

  def evidence(_kind, %{reason: :http_status}, status)
      when status in [401, 403, 429] or status in 500..599,
      do: nil

  def evidence(_kind, _verdict, _status), do: :not_shown

  @doc "Whether `a` is newer than `b`, at the precision a page can carry."
  @spec newer?(DateTime.t(), DateTime.t() | nil) :: boolean()
  # Nothing to be newer than: not a claim Kiln can stand behind.
  def newer?(%DateTime{}, nil), do: true
  def newer?(%DateTime{} = a, %DateTime{} = b), do: ms(a) > ms(b)

  defp ms(at), do: DateTime.to_unix(at, :millisecond)

  # Only a revision Kiln could have issued is kept on the record. On a
  # withdrawal the document may have no current revision to compare with (it is
  # unpublished), so the one the withdrawal itself wrote stands in.
  defp known(seen, facts) do
    if newer?(seen, facts.current_revision || facts.expected_revision), do: nil, else: seen
  end

  defp verdict(state, reason, seen \\ nil),
    do: %{state: state, reason: reason, seen_revision: seen}
end
