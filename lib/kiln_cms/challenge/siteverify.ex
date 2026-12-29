defmodule KilnCMS.Challenge.Siteverify do
  @moduledoc """
  The `siteverify` exchange Turnstile and reCAPTCHA share (#2249): one
  form-encoded `POST` of the secret and the token, and a JSON answer of
  `success`, `error-codes`, `hostname` and (Turnstile) `action`.

  Answers in the provider contract (`Kiln.Challenge.Provider`): a pass is
  `{:ok, claims}` carrying the reported `hostname` and `action`, which the
  core then checks (`KilnCMS.Challenge.verify/4`). Two rules differ between
  the providers and are options here:

    * `require_action: true` — an answer that names no action is refused as
      `:action_mismatch`. Turnstile always reports the action the widget was
      drawn with, so one without it was not drawn by Kiln's widget.
    * `reject_score: true` — an answer carrying a `score` is refused as
      `:invalid`. That is reCAPTCHA v3 (or Enterprise), whose tokens pass on a
      threshold Kiln does not guess; a v2 key never reports one.

  The error codes both providers use map like this:

    * `timeout-or-duplicate` → `:expired`;
    * `missing-input-secret`, `invalid-input-secret` →
      `{:unavailable, :not_configured}` — the operator's key is wrong, which
      says nothing about the visitor;
    * `internal-error` → `{:unavailable, :http_status}`;
    * anything else (`invalid-input-response`, `bad-request`, a code not
      listed here) → `:invalid`, a refusal.

  A `5xx` or `429` is unavailable; any other non-`200` status is a refusal. A
  body that is not the expected JSON is unavailable.

  The codes are read only in a `200`. Turnstile sends `invalid-input-secret`
  with a `400`, so a wrong operator's secret refuses every token;
  `noticing_secret_refusal/2` is how that gets logged, and `secret_refusals/1`
  how a site's own keys get the other reading.
  """

  @doc """
  Verifies `token` at `url` with the provider options the core passed
  (`:secret`, `:remote_ip`, `:post`) under `rules` (see the moduledoc).
  """
  @spec verify(String.t(), String.t(), keyword(), keyword()) :: Kiln.Challenge.Provider.result()
  def verify(url, token, opts, rules \\ []) do
    fields =
      [{"secret", Keyword.fetch!(opts, :secret)}, {"response", token}] ++
        case Keyword.get(opts, :remote_ip) do
          ip when is_binary(ip) -> [{"remoteip", ip}]
          _not_sent -> []
        end

    post = Keyword.fetch!(opts, :post)

    answered(post.(url, fields), rules)
  end

  @probe_token "kiln-outage-probe"

  @doc """
  The outage probe (`KilnCMS.Challenge.probe_outage/1`): `url` asked about a
  token that cannot be genuine, with `secret` and nothing else — no client
  address, no action. The answer is read as any other's, so a healthy
  provider refuses it (`:invalid`) and a down one is unavailable.
  """
  @spec probe(String.t(), String.t(), (String.t(), list() -> term())) ::
          Kiln.Challenge.Provider.result()
  def probe(url, secret, post) do
    answered(post.(url, [{"secret", secret}, {"response", @probe_token}]), [])
  end

  @token_codes ["invalid-input-response", "missing-input-response", "timeout-or-duplicate"]
  @secret_codes ["missing-input-secret", "invalid-input-secret"]

  @type post :: (String.t(), list() -> term())

  @doc """
  `post`, with a client-error answer that names the secret as the problem read
  as the JSON answer it is. Turnstile sends `invalid-input-secret` with a `400`,
  which `verify/4` otherwise reads as a refused token like any other `4xx`.
  Used with a site's own keys (`KilnCMS.Challenge`), where a wrong secret is
  held rather than turned into a refusal.
  """
  @spec secret_refusals(post()) :: post()
  def secret_refusals(post), do: fn url, fields -> read_secret_refusal(post.(url, fields)) end

  defp read_secret_refusal({:ok, %{status: status, body: body}} = answer)
       when status in 400..499 do
    if Enum.any?(error_codes(body), &(&1 in @secret_codes)),
      do: {:ok, %{status: 200, body: body}},
      else: answer
  end

  defp read_secret_refusal(answer), do: answer

  @doc """
  `post`, with `notify` called when a client-error answer names the secret as
  the problem. The answer goes through unchanged, so `verify/4` still refuses.
  Used with the operator's keys (`KilnCMS.Challenge`), where reading a wrong
  secret as an outage would let sign-ins through. `notify` runs inside the
  check and must not raise: a check that crashes counts as an outage.
  """
  @spec noticing_secret_refusal(post(), (-> term())) :: post()
  def noticing_secret_refusal(post, notify) do
    fn url, fields ->
      answer = post.(url, fields)
      if read_secret_refusal(answer) != answer, do: notify.()
      answer
    end
  end

  @doc """
  `secret_refusals/1`, and anything that judged neither the secret nor the
  token read as no answer at all. A `403` from something in between, or an
  error code Kiln does not know, is a refusal to `verify/4`, the safe reading
  there; to someone testing a key it would wrongly say the provider took it.
  """
  @spec conclusive(post()) :: post()
  def conclusive(post) do
    post = secret_refusals(post)
    fn url, fields -> only_conclusive(post.(url, fields)) end
  end

  defp only_conclusive({:ok, %{status: 200, body: body}} = answer),
    do: if(conclusive?(body), do: answer, else: {:error, :malformed_response})

  defp only_conclusive({:ok, %{status: status}}) when status != 429 and status < 500,
    do: {:error, :malformed_response}

  defp only_conclusive(answer), do: answer

  defp conclusive?(body) do
    match?({:ok, %{"success" => true}}, Jason.decode(body)) or
      Enum.any?(error_codes(body), &(&1 in (@token_codes ++ @secret_codes)))
  end

  defp error_codes(body) do
    case Jason.decode(body) do
      {:ok, %{"error-codes" => codes}} when is_list(codes) -> codes
      _none -> []
    end
  end

  @doc false
  @spec probe_token() :: String.t()
  def probe_token, do: @probe_token

  defp answered({:ok, %{status: 200, body: body}}, rules), do: judge(body, rules)

  defp answered({:ok, %{status: status}}, _rules) when status == 429 or status >= 500,
    do: {:error, {:unavailable, :http_status}}

  # Any other status is the provider refusing the request itself: a refusal,
  # never a reason to admit.
  defp answered({:ok, %{status: _client_error}}, _rules), do: {:error, :invalid}
  defp answered({:error, :timeout}, _rules), do: {:error, {:unavailable, :timeout}}

  defp answered({:error, :malformed_response}, _rules),
    do: {:error, {:unavailable, :malformed_response}}

  defp answered({:error, _transport}, _rules), do: {:error, {:unavailable, :transport}}

  defp judge(body, rules) do
    case Jason.decode(body) do
      {:ok, %{"success" => true} = answer} -> accept(answer, rules)
      {:ok, %{"success" => false} = answer} -> refusal(Map.get(answer, "error-codes"))
      _not_an_answer -> {:error, {:unavailable, :malformed_response}}
    end
  end

  defp accept(answer, rules) do
    cond do
      Keyword.get(rules, :reject_score, false) and Map.has_key?(answer, "score") ->
        {:error, :invalid}

      Keyword.get(rules, :require_action, false) and not is_binary(answer["action"]) ->
        {:error, :action_mismatch}

      true ->
        {:ok, %{hostname: string(answer["hostname"]), action: string(answer["action"])}}
    end
  end

  defp string(value) when is_binary(value), do: value
  defp string(_other), do: nil

  defp refusal(codes) when is_list(codes) do
    cond do
      Enum.any?(codes, &(&1 in @secret_codes)) ->
        {:error, {:unavailable, :not_configured}}

      "internal-error" in codes ->
        {:error, {:unavailable, :http_status}}

      "timeout-or-duplicate" in codes ->
        {:error, :expired}

      true ->
        {:error, :invalid}
    end
  end

  defp refusal(_codes), do: {:error, :invalid}
end
