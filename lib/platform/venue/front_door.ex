defmodule Platform.Venue.FrontDoor do
  @moduledoc """
  HTTPS on 443 for the venue's guests. Calls the chat endpoint in-process for
  the paths the web app and the old LiveView interface use, and answers 404 to
  the rest of the endpoint (device logs, data reset, storage API and the like).
  The /electric table views show every table, so they need the owner's
  password (`Platform.Venue.AdminAuth`). The chat endpoint itself listens on
  loopback only.

  Routing is on decoded `path_info` segments, the same ones the chat router
  matches, so an encoded or doubled slash cannot reach a closed route.
  """

  @behaviour Plug

  import Plug.Conn

  @statics ~w(walc-external-bundle.js favicon.ico robots.txt file_sandbox.html video-sw.js)
  @open_roots ~w(app trusted live assets fonts images webrtc-socket upload_chunk)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    case route(conn.path_info) do
      :root ->
        conn |> put_resp_header("location", "/app/") |> send_resp(302, "") |> halt()

      :pass ->
        pass(conn, opts)

      :owner ->
        if Platform.Venue.AdminAuth.allowed?(conn, opts),
          do: pass(conn, opts),
          else: conn |> Plug.BasicAuth.request_basic_auth(realm: "BuckitUp owner") |> halt()

      :closed ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "not found") |> halt()
    end
  end

  @doc "Where a request goes: `:root`, `:pass`, `:owner` or `:closed`."
  def route(path_info) do
    case Enum.map(path_info, &URI.decode/1) do
      [] -> :root
      [file] when file in @statics -> :pass
      [root | _] when root in @open_roots -> :pass
      ["electric", "v1" | _] -> :pass
      ["electric" | _] -> :owner
      ["get", kind, _ | _] when kind in ~w(file image zip) -> :pass
      _ -> :closed
    end
  end

  defp pass(conn, opts) do
    endpoint = Keyword.get(opts, :endpoint, ChatWeb.Endpoint)
    endpoint.call(conn, endpoint.init([]))
  end
end
