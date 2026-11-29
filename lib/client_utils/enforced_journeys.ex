defmodule ClientUtils.EnforcedJourneys do
  @moduledoc """
  Which journeys are enforced: those with a line in
  `.code_my_spec/journeys/ENFORCED`, each `<slug> <signature>`. The CodeMySpec
  server signs a journey's line when the journey is handed in. Anyone can read
  and check a line here, with no call to the server; only the server holds the
  private key, so no commit can make one. A journey not on the list is planned:
  its file may sit on main, with no walk, while it is written.

  Each line is signed by itself, so a merge keeps both sides' lines. A line no
  trusted key signed is an error, never skipped.
  """

  # The servers whose lists count, by public key.
  @servers Enum.map(
             [
               # codemyspec.com
               "bu4Ejgcx9ETfrk7TgAIJO5lIV6nIwsETB6k2SLdavk0="
             ],
             &Base.decode64!/1
           )

  # shortcut: a fixed seed stands in for a server, trusted only when client_utils
  # itself is built for its own tests (a dependency is always built in :prod).
  @trusted if Mix.env() == :test,
             do: [
               elem(:crypto.generate_key(:eddsa, :ed25519, :binary.copy(<<7>>, 32)), 0) | @servers
             ],
             else: @servers

  @doc "The slugs the signed list in `journeys` (the journeys' folder) names; none when it has no list."
  @spec slugs(String.t()) :: MapSet.t(String.t())
  def slugs(journeys \\ ".code_my_spec/journeys") do
    case File.read(Path.join(journeys, "ENFORCED")) do
      {:ok, file} -> MapSet.new(verified!(file))
      {:error, :enoent} -> MapSet.new()
    end
  end

  defp verified!(file) do
    for line <- String.split(file, "\n", trim: true) do
      with [slug, signature] <- String.split(line),
           {:ok, signature} <- Base.decode64(signature),
           true <-
             Enum.any?(
               @trusted,
               &:crypto.verify(:eddsa, :none, message(slug), signature, [&1, :ed25519])
             ) do
        slug
      else
        _not_signed ->
          raise "ENFORCED, the list of enforced journeys, has a line no CodeMySpec server signed: " <>
                  inspect(line) <>
                  ". Only the server writes its lines. In a merge keep every line " <>
                  "of both sides; otherwise restore the file from main."
      end
    end
  end

  @doc false
  def message(slug), do: "journey enforced\n" <> slug
end
