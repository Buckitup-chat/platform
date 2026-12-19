defmodule Platform.Venue.Portal do
  @moduledoc """
  The captive portal on port 80: one page with a "Connect" button that opens
  the phone's internet, then the link to BuckitUp. A port of captive-mvp's
  portal.py; texts come from `Platform.Venue.Settings`. Requests that reach
  the device on another address than the access point's get 404.
  """

  @behaviour Plug

  import Plug.Conn

  alias Platform.Venue.Gate
  alias Platform.Venue.Settings
  alias Platform.Venue.Tls

  @paths ~w(/ /connect /online /favicon.ico)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    env = env(opts)
    host = conn.host |> String.downcase()
    local = env.local.(conn)

    cond do
      local != nil and local != env.ap -> send_text(conn, 404, "not found")
      env.domain != "" and host == env.domain -> redirect(conn, app_url(env))
      host not in [env.ap, ""] or conn.request_path not in @paths -> redirect(conn, "http://#{env.ap}/")
      conn.request_path == "/favicon.ico" -> send_resp(conn, 204, "")
      true -> page_route(conn, env)
    end
  end

  defp page_route(conn, env) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()
    mac = env.mac_of.(ip)
    open? = mac != nil and env.open?.(ip, mac)

    case conn.request_path do
      "/" ->
        if open?,
          do: redirect(conn, "/online"),
          else: page(conn, env, 200, p(env.text.("TEXT_WELCOME")) <> button("/connect", env.text.("TEXT_CONNECT")))

      "/connect" ->
        if mac != nil and (open? or env.open.(ip, mac)) do
          redirect(conn, "/online")
        else
          page(conn, env, 503, p(env.text.("TEXT_RETRY")) <> button("/connect", env.text.("TEXT_CONNECT")))
        end

      "/online" ->
        if open?,
          do: page(conn, env, 200, p(env.text.("TEXT_ONLINE")) <> buckitup_link(env)),
          else: redirect(conn, "/")
    end
  end

  # Shown only once the phone is open and there is a certificate: until then
  # a phone with mobile data sends the browser's traffic there, not here.
  defp buckitup_link(%{domain: ""}), do: ""

  defp buckitup_link(env) do
    if env.tls_ready?.() do
      button(app_url(env), env.text.("TEXT_BUCKITUP")) <>
        ~s(<p class="note">#{esc(env.text.("TEXT_BUCKITUP_VPN"))}</p>)
    else
      ""
    end
  end

  defp env(opts) do
    %{
      ap: Keyword.get_lazy(opts, :ap, &Platform.Venue.ap_address/0),
      domain: Keyword.get_lazy(opts, :domain, fn -> Platform.Venue.get(:domain) end) |> String.downcase(),
      text: opts[:text] || (&Settings.get/1),
      mac_of: opts[:mac_of] || (&Gate.mac_of/1),
      open?: opts[:open?] || (&Gate.open?/2),
      open: opts[:open] || (&Gate.open/2),
      tls_ready?: opts[:tls_ready?] || (&Tls.ready?/0),
      local: opts[:local] || (&local_address/1)
    }
  end

  defp local_address(conn) do
    case get_sock_data(conn) do
      %{address: address} -> address |> :inet.ntoa() |> to_string()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp app_url(env), do: "https://#{env.domain}/app/"

  defp page(conn, env, status, body) do
    send_html(conn, status, """
    <!doctype html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>#{esc(env.text.("TEXT_WELCOME"))}</title>
    <style>
    body{font-family:-apple-system,system-ui,sans-serif;max-width:28rem;margin:2rem auto;padding:0 1rem;text-align:center;color:#222}
    .btn{display:block;padding:1rem;margin:1rem 0;border-radius:.6rem;background:#1a73e8;color:#fff;text-decoration:none;font-size:1.1rem}
    .alt{background:#fff;color:#1a73e8;border:1px solid #1a73e8}
    .note{color:#666;font-size:.85rem}
    </style></head><body>
    <h1>#{esc(env.text.("VENUE_NAME"))}</h1>
    #{body}
    </body></html>
    """)
  end

  defp p(text), do: "<p>#{esc(text)}</p>"
  defp button(href, text), do: ~s(<a class="btn" href="#{esc(href)}">#{esc(text)}</a>)
  defp esc(text), do: Plug.HTML.html_escape(text)

  defp redirect(conn, location) do
    conn |> put_resp_header("location", location) |> no_store() |> send_resp(302, "")
  end

  defp send_html(conn, status, body) do
    conn |> put_resp_content_type("text/html") |> no_store() |> send_resp(status, body)
  end

  defp send_text(conn, status, body) do
    conn |> put_resp_content_type("text/plain") |> no_store() |> send_resp(status, body)
  end

  defp no_store(conn), do: put_resp_header(conn, "cache-control", "no-store")
end
