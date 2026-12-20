defmodule KilnCMS.Readback.Throttle do
  @moduledoc """
  Per-host pacing for read-back checks (#3951), in the shape of
  `KilnCMS.Links.Throttle` and for its reasons: the host is somebody else's
  server, and a release of a few hundred pages must not arrive there as one
  burst.

  Its own buckets rather than the link checker's: a nightly link sweep of the
  same host would otherwise hold up the answer to "is the withdrawn page
  gone?". `check/1` only answers; `KilnCMS.Readback.CheckWorker` snoozes.
  """
  use Hammer, backend: :ets

  # One request per host every two seconds, per node.
  @default_limit {1, 2_000}

  @doc "Whether a request to `host` may go out now, or how long to wait."
  @spec check(String.t()) :: :ok | {:error, {:rate_limited, non_neg_integer()}}
  def check(host) when is_binary(host) do
    {count, window_ms} = limit()

    case hit("readback:#{String.downcase(host)}", window_ms, count) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:error, {:rate_limited, retry_after_ms}}
    end
  end

  @doc "The configured `{count, window_ms}` per host."
  @spec limit() :: {pos_integer(), pos_integer()}
  def limit do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:per_host, @default_limit)
  end
end
