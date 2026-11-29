defmodule ClientUtils.EnforcedJourneys do
  @moduledoc """
  Which journeys are enforced: those listed in `.code_my_spec/journeys/ENFORCED`,
  one slug a line, then `signed <public key> <signature>`. The CodeMySpec
  server writes it when a journey is handed in. Anyone can read it and check it
  here, with no call to the server; only the server holds the private key, so
  no commit can take a journey off the list. A journey not on it is planned:
  its file may sit on main, with no walk, while it is written.

  A list that is there but not signed by a trusted key is an error, never an
  empty list.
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
    {slugs, last} = file |> String.split("\n", trim: true) |> Enum.split(-1)

    with ["signed " <> signed] <- last,
         [key, signature] <- String.split(signed),
         {:ok, key} <- Base.decode64(key),
         true <- key in @trusted,
         {:ok, signature} <- Base.decode64(signature),
         true <- :crypto.verify(:eddsa, :none, message(slugs), signature, [key, :ed25519]) do
      slugs
    else
      _not_signed ->
        raise "ENFORCED, the list of enforced journeys, is not signed by a CodeMySpec server: " <>
                "only the server writes it, restore it from main"
    end
  end

  @doc false
  def message(slugs), do: Enum.join(["journeys enforced" | Enum.sort(slugs)], "\n")
end
