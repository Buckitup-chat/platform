defmodule Platform.Venue.Acme.Desec do
  @moduledoc """
  The dns-01 record in a deSEC zone, alias mode: the venue domain's
  `_acme-challenge` is a CNAME to `_acme-challenge.<zone>`, and the zone
  (`BUCKITUP_ACME_ALIAS`, e.g. acme.example.org) is delegated to deSEC.
  The same layout acme.sh's dns_desec hook uses with `--challenge-alias`.
  """

  @api "https://desec.io/api/v1"
  @subname "_acme-challenge"
  # deSEC's minimum TTL for a domain.
  @ttl 3600

  def set_txt(token, zone, value, req \\ []), do: patch(token, zone, [~s("#{value}")], req)

  def clear_txt(token, zone, req \\ []), do: patch(token, zone, [], req)

  defp patch(token, zone, records, req) do
    body = [%{subname: @subname, type: "TXT", ttl: @ttl, records: records}]

    case Req.patch(
           "#{@api}/domains/#{zone}/rrsets/",
           [json: body, headers: [{"authorization", "Token " <> token}], retry: :transient] ++ req
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:desec, status, body}}
      {:error, e} -> {:error, e}
    end
  end
end
