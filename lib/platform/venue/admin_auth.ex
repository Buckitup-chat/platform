defmodule Platform.Venue.AdminAuth do
  @moduledoc """
  The owner's password for the /electric table views (login `owner`).

  The firmware carries only a PBKDF2-SHA256 hash of it, one line:
  `pbkdf2_sha256$<iterations>$<salt base64>$<hash base64>`, written by
  venue/prepare-secrets.sh. Without the file the views stay closed.
  """

  @user "owner"

  def allowed?(conn, opts \\ []) do
    file = Keyword.get_lazy(opts, :password_file, fn -> Platform.Venue.get(:password_file) end)

    with {@user, password} <- Plug.BasicAuth.parse_basic_auth(conn),
         {:ok, line} <- File.read(file) do
      verify(password, String.trim(line))
    else
      _ -> false
    end
  end

  @doc "True when `password` matches a `pbkdf2_sha256$…` line."
  def verify(password, line) do
    with ["pbkdf2_sha256", iterations, salt64, hash64] <- String.split(line, "$"),
         {iterations, ""} when iterations >= 10_000 <- Integer.parse(iterations),
         {:ok, salt} <- Base.decode64(salt64),
         {:ok, hash} <- Base.decode64(hash64) do
      :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, byte_size(hash))
      |> Plug.Crypto.secure_compare(hash)
    else
      _ -> false
    end
  end
end
