defmodule Platform.Venue.Acme.Client do
  @moduledoc """
  A minimal ACME (RFC 8555) client for one DNS name and the dns-01 challenge.

  `issue/2` registers (or finds) the account, orders a certificate, publishes
  the challenge through the caller's `:dns_set`, waits `:dns_wait_ms` for the
  record to reach every DNS server Let's Encrypt asks, then finalizes with a
  fresh P-384 key. The account key is ES256 (P-256). The TXT record is removed
  through `:dns_clear` whatever the outcome.
  """

  @letsencrypt "https://acme-v02.api.letsencrypt.org/directory"
  @poll_ms 5_000
  @poll_tries 60

  def letsencrypt, do: @letsencrypt

  @type opts :: [
          domain: String.t(),
          account_key: term(),
          directory: String.t(),
          dns_set: (String.t() -> :ok | {:error, term()}),
          dns_clear: (-> any()),
          dns_wait_ms: non_neg_integer(),
          req: keyword()
        ]

  @doc """
  Returns `{:ok, %{fullchain: pem, key: pem}}` or `{:error, reason}`; a
  rate-limit or other ACME problem is `{:error, {:acme, type, detail, retry_after_s}}`.
  """
  def issue(opts) do
    domain = Keyword.fetch!(opts, :domain)
    s = %{key: Keyword.fetch!(opts, :account_key), kid: nil, nonce: nil, req: Keyword.get(opts, :req, [])}

    try do
      with {:ok, dir} <- get_json(s, Keyword.get(opts, :directory, @letsencrypt)),
           s = Map.put(s, :dir, dir),
           {:ok, s} <- new_nonce(s),
           {:ok, s} <- account(s),
           {:ok, s, order_url, order} <- post(s, dir["newOrder"], %{identifiers: [%{type: "dns", value: domain}]}),
           {:ok, s} <- authorize(s, order["authorizations"], opts),
           {:ok, s, key_pem, order} <- finalize(s, order_url, domain),
           {:ok, _s, _, pem} <- post(s, order["certificate"], :get, accept: "application/pem-certificate-chain") do
        {:ok, %{fullchain: pem, key: key_pem}}
      end
    after
      if clear = opts[:dns_clear], do: clear.()
    end
  end

  # -- account and authorization ---------------------------------------------

  defp account(s) do
    case post(s, s.dir["newAccount"], %{termsOfServiceAgreed: true}, jwk: true) do
      {:ok, s, kid, _} when is_binary(kid) -> {:ok, %{s | kid: kid}}
      {:ok, _, _, body} -> {:error, {:no_account_url, body}}
      error -> error
    end
  end

  defp authorize(s, urls, opts) do
    Enum.reduce_while(urls, {:ok, s}, fn url, {:ok, s} ->
      case authorize_one(s, url, opts) do
        {:ok, s} -> {:cont, {:ok, s}}
        error -> {:halt, error}
      end
    end)
  end

  defp authorize_one(s, url, opts) do
    with {:ok, s, _, authz} <- post(s, url, :get) do
      if authz["status"] == "valid" do
        {:ok, s}
      else
        challenge = Enum.find(authz["challenges"] || [], &(&1["type"] == "dns-01"))

        with %{"token" => token, "url" => challenge_url} <- challenge || {:error, {:no_dns_challenge, authz}},
             :ok <- Keyword.fetch!(opts, :dns_set).(txt_value(token, s.key)),
             :ok <- Process.sleep(Keyword.get(opts, :dns_wait_ms, 120_000)),
             {:ok, s, _, _} <- post(s, challenge_url, %{}) do
          poll(s, url, &(&1["status"] in ["valid", "invalid"]))
          |> case do
            {:ok, s, %{"status" => "valid"}} -> {:ok, s}
            {:ok, _, authz} -> {:error, {:challenge_failed, problem(authz)}}
            error -> error
          end
        end
      end
    end
  end

  defp problem(authz) do
    authz["challenges"] |> List.wrap() |> Enum.find_value(authz, & &1["error"])
  end

  @doc "The TXT value for a dns-01 token: base64url(SHA-256(token.thumbprint))."
  def txt_value(token, account_key) do
    :crypto.hash(:sha256, token <> "." <> thumbprint(account_key)) |> b64()
  end

  # -- finalize ----------------------------------------------------------------

  # Once every authorization is valid the order turns "ready"; finalize it with
  # a fresh key and wait until the certificate is issued.
  defp finalize(s, order_url, domain) do
    key = X509.PrivateKey.new_ec(:secp384r1)

    csr =
      X509.CSR.new(key, "/CN=#{domain}",
        extension_request: [X509.Certificate.Extension.subject_alt_name([domain])]
      )

    with {:ok, s, %{"status" => "ready"} = order} <- poll(s, order_url, &(&1["status"] != "pending")),
         {:ok, s, _, order} <- post(s, order["finalize"], %{csr: csr |> X509.CSR.to_der() |> b64()}),
         {:ok, s, order} <- wait_order(s, order_url, order) do
      {:ok, s, X509.PrivateKey.to_pem(key), order}
    else
      {:ok, _s, order} -> {:error, {:order_not_ready, order["error"] || order["status"]}}
      error -> error
    end
  end

  defp wait_order(s, _url, %{"status" => "valid"} = order), do: {:ok, s, order}

  defp wait_order(s, url, _order) do
    case poll(s, url, &(&1["status"] in ["valid", "invalid"])) do
      {:ok, s, %{"status" => "valid"} = order} -> {:ok, s, order}
      {:ok, _, order} -> {:error, {:order_invalid, order["error"] || order}}
      error -> error
    end
  end

  defp poll(s, url, done?, tries \\ @poll_tries)
  defp poll(_s, url, _done?, 0), do: {:error, {:timeout, url}}

  defp poll(s, url, done?, tries) do
    with {:ok, s, _, body} <- post(s, url, :get) do
      if done?.(body) do
        {:ok, s, body}
      else
        Process.sleep(@poll_ms)
        poll(s, url, done?, tries - 1)
      end
    end
  end

  # -- JWS transport -------------------------------------------------------------

  defp get_json(s, url) do
    case Req.get(url, [retry: false] ++ s.req) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, resp} -> {:error, {:http, resp.status, resp.body}}
      {:error, e} -> {:error, e}
    end
  end

  defp new_nonce(s) do
    case Req.head(s.dir["newNonce"], [retry: false] ++ s.req) do
      {:ok, resp} -> {:ok, %{s | nonce: header(resp, "replay-nonce")}}
      {:error, e} -> {:error, e}
    end
  end

  # payload :get is POST-as-GET. Returns {:ok, s, location, body}.
  defp post(s, url, payload, opts \\ [], retried? \\ false) do
    original = payload

    protected =
      %{"alg" => "ES256", "nonce" => s.nonce, "url" => url}
      |> then(&if(opts[:jwk], do: Map.put(&1, "jwk", jwk(s.key)), else: Map.put(&1, "kid", s.kid)))
      |> Jason.encode!()
      |> b64()

    payload = if payload == :get, do: "", else: payload |> Jason.encode!() |> b64()
    signature = sign(protected <> "." <> payload, s.key)
    body = Jason.encode!(%{protected: protected, payload: payload, signature: signature})

    headers = [{"content-type", "application/jose+json"}] ++ if(a = opts[:accept], do: [{"accept", a}], else: [])

    case Req.post(url, [body: body, headers: headers, retry: false] ++ s.req) do
      {:ok, resp} ->
        s = %{s | nonce: header(resp, "replay-nonce") || s.nonce}
        resp = decode_json(resp)

        cond do
          resp.status in 200..299 ->
            {:ok, s, header(resp, "location"), resp.body}

          problem_type(resp) == "urn:ietf:params:acme:error:badNonce" and not retried? ->
            post(s, url, original, opts, true)

          true ->
            {:error, {:acme, problem_type(resp), problem_detail(resp), retry_after(resp)}}
        end

      {:error, e} ->
        {:error, e}
    end
  end

  # Problem documents are application/problem+json, which Req may leave undecoded.
  defp decode_json(%{body: body} = resp) when is_binary(body) do
    if resp |> header("content-type") |> to_string() |> String.contains?("json"),
      do: %{resp | body: Jason.decode!(body)},
      else: resp
  end

  defp decode_json(resp), do: resp

  defp problem_type(%{body: %{"type" => t}}), do: t
  defp problem_type(_), do: nil
  defp problem_detail(%{body: %{"detail" => d}}), do: d
  defp problem_detail(%{status: status, body: body}), do: "HTTP #{status}: #{inspect(body)}"

  defp retry_after(resp) do
    case Integer.parse(header(resp, "retry-after") || "") do
      {seconds, ""} -> seconds
      _ -> nil
    end
  end

  defp header(resp, name), do: resp |> Req.Response.get_header(name) |> List.first()

  # -- keys ------------------------------------------------------------------------

  @doc "A new ES256 account key."
  def new_account_key, do: X509.PrivateKey.new_ec(:secp256r1)

  defp jwk(key) do
    {x, y} = point(key)
    %{"crv" => "P-256", "kty" => "EC", "x" => b64(x), "y" => b64(y)}
  end

  @doc "RFC 7638 thumbprint of the account key."
  def thumbprint(key) do
    {x, y} = point(key)
    ~s({"crv":"P-256","kty":"EC","x":"#{b64(x)}","y":"#{b64(y)}"}) |> then(&:crypto.hash(:sha256, &1)) |> b64()
  end

  # ECPrivateKey record: {:ECPrivateKey, version, private, params, public, attrs}
  defp point(key) do
    <<4, x::binary-size(32), y::binary-size(32)>> = elem(key, 4)
    {x, y}
  end

  defp sign(input, key) do
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", :public_key.sign(input, :sha256, key))
    b64(<<r::unsigned-big-integer-size(256), s::unsigned-big-integer-size(256)>>)
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
end
