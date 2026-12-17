# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.NoteRefill do
  @moduledoc """
  Fill a shell again: fetch a hollowed remote note from its origin and write the body back into
  the same row, so the id that bookmarks, notifications, reactions and replies point at stays.
  `SukhiFedi.RemoteRetention` says what a shell is; this is the read side's half.

  Only what the origin serves under the note's own `ap_id`, attributed to the same author and
  still public or unlisted, comes back in. Anything else leaves the shell as it is, and readers
  see a link to the origin (the Mastodon view renders a shell that way).

  A filled note counts its age again from now (`refilled_at`): one that someone opened is likely
  to be read again, so the nightly care leaves it for another `after_days`.

  One try per shell in `@retry_seconds`, whatever came of it: a reader cannot make this server
  fetch the same post over and over, and two readers at once fetch it once.

  Attached media come back as new media records. The ones the shell was unlinked from stay until
  the clean-up after carry-forward erases them.
  """

  require Logger

  import Ecto.Query

  alias SukhiFedi.{Accounts, Repo, RemoteRetention, Visibility}
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.AP.{Emojis, MediaIngest}
  alias SukhiFedi.AP.Instructions.Extract
  alias SukhiFedi.Federation.FedifyClient
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Note

  @table :note_refill
  @retry_seconds 600
  @supervisor SukhiFedi.Federation.RefillSup
  # shells filled in the background for one page (a thread, a page of notifications)
  @later_cap 20

  # What `Instructions.Mirror` takes in as a note. Anything else (a Tombstone, an activity) leaves
  # the shell as it is.
  @note_types ~w(Note Article Question)

  @doc """
  The note filled from its origin, or the shell as it was (`{:error, reason}`). A note that is
  not a shell comes back untouched.
  """
  @spec refill(Note.t()) :: {:ok, Note.t()} | {:error, term()}
  def refill(%Note{} = note) do
    cond do
      not RemoteRetention.hollow?(note) -> {:ok, note}
      not claim(note.id) -> {:error, :tried_recently}
      true -> do_refill(note)
    end
  end

  @doc """
  `refill/1`, waited for at most `ms`. A fetch that takes longer goes on by itself, and the
  shell is handed back now; the next read finds the body.
  """
  @spec refill_within(Note.t(), non_neg_integer()) :: Note.t()
  def refill_within(%Note{} = note, ms) do
    if RemoteRetention.hollow?(note) do
      task = Task.Supervisor.async_nolink(@supervisor, fn -> refill(note) end)

      # Past the wait the task goes on alone; `Task.ignore/1` keeps its answer out of our mailbox.
      case Task.yield(task, ms) || Task.ignore(task) do
        {:ok, {:ok, %Note{} = filled}} -> filled
        _ -> note
      end
    else
      note
    end
  end

  @doc """
  Start filling the shells among `notes` in the background; returns at once. Shells tried in
  the last ten minutes are passed over before the cap is counted, so a page whose first shells
  keep failing still gets to the later ones.
  """
  @spec refill_later([Note.t()]) :: :ok
  def refill_later(notes) when is_list(notes) do
    notes
    |> Enum.filter(&match?(%Note{}, &1))
    |> Enum.filter(&RemoteRetention.hollow?/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.reduce_while(0, fn note, started ->
      cond do
        started >= @later_cap ->
          {:halt, started}

        claim(note.id) ->
          Task.Supervisor.start_child(@supervisor, fn -> do_refill(note) end)
          {:cont, started + 1}

        true ->
          {:cont, started}
      end
    end)

    :ok
  end

  # One try per shell in `@retry_seconds`. The claim is made before the fetch, in one step, so of
  # two readers at once only one fetches: `insert_new/2` for a shell not tried yet, and
  # `select_replace/2` (atomic per row) for one whose last try has run out.
  defp claim(id) do
    now = System.system_time(:second)
    until = now + @retry_seconds

    :ets.insert_new(@table, {id, true, until}) or
      :ets.select_replace(@table, [
        {{id, :"$1", :"$2"}, [{:"=<", :"$2", now}], [{{{:const, id}, :"$1", until}}]}
      ]) == 1
  end

  defp do_refill(%Note{ap_id: uri, domain: domain} = note) when is_binary(uri) do
    with :ok <- origin_open(domain),
         {:ok, doc} <- fetch(uri),
         :ok <- same_note(doc, note),
         :ok <- still_public(doc) do
      write(note, doc)
    end
  rescue
    e ->
      Logger.warning("note refill #{note.id}: #{Exception.message(e)}")
      {:error, :refill_failed}
  catch
    kind, reason ->
      Logger.warning("note refill #{note.id}: #{inspect({kind, reason})}")
      {:error, :refill_failed}
  end

  defp do_refill(_note), do: {:error, :no_ap_id}

  # An instance this server suspended is not asked for anything.
  defp origin_open(domain) do
    if Moderation.instance_policy(domain) == :reject, do: {:error, :origin_suspended}, else: :ok
  end

  defp fetch(uri) do
    case FedifyClient.fetch(uri, Accounts.signing_identity()) do
      {:ok, %{"document" => %{"type" => type} = doc}} when type in @note_types ->
        {:ok, doc}

      {:ok, %{"document" => %{"type" => type}}} ->
        {:error, {:not_a_note, type}}

      {:ok, other} ->
        {:error, {:unexpected_fetch_result, other}}

      {:error, _} = err ->
        err
    end
  end

  # The document is the note we hold: the same id, and the same author.
  defp same_note(doc, %Note{ap_id: uri, account_id: account_id}) do
    with ^uri <- Extract.extract_object_id(doc["id"]),
         author when is_binary(author) <- attributed_uri(doc),
         %Account{id: ^account_id} <- Accounts.by_actor_uri(author) do
      :ok
    else
      _ -> {:error, :not_the_same_note}
    end
  end

  defp still_public(doc) do
    if Extract.visibility_from(doc) in Visibility.public_only(),
      do: :ok,
      else: {:error, :not_visible}
  end

  # Media first, the body after: a failure in between leaves a shell (with its media) that the
  # next read tries again, never a note marked filled with its media missing. `attach/3` does
  # nothing when the note names media already.
  #
  # The body goes in only while the row is still a shell. An `Update` from the origin that came in
  # during the fetch fills the shell itself (`Instructions.Mirror`), and a late refill must not
  # put the older body back over it.
  defp write(%Note{} = note, doc) do
    MediaIngest.attach(note.id, note.account_id, doc["attachment"])

    attrs = %{
      "content" => Extract.content_with_title(doc),
      "title" => Extract.article_title(doc),
      "cw" => Extract.content_warning(doc),
      "sensitive" => doc["sensitive"] == true,
      "emojis" => Emojis.from_tag(doc["tag"]),
      "mfm" => Extract.extract_mfm(doc),
      # what the origin says now: a post that went from public to unlisted stays off public lists
      "visibility" => Extract.visibility_from(doc)
    }

    case Note.changeset(note, attrs, allow_blank_content: true) do
      %Ecto.Changeset{valid?: true, changes: changes} ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)
        set = changes |> Map.merge(%{hollowed_at: nil, refilled_at: now}) |> Map.to_list()

        {filled, _} =
          Repo.update_all(
            from(n in Note, where: n.id == ^note.id and not is_nil(n.hollowed_at)),
            set: set
          )

        current = Repo.get(Note, note.id)

        cond do
          filled == 1 -> {:ok, current}
          RemoteRetention.hollow?(current) -> {:error, :refill_failed}
          true -> {:ok, current}
        end

      %Ecto.Changeset{} = invalid ->
        {:error, invalid}
    end
  end

  defp attributed_uri(%{"attributedTo" => v}), do: one_uri(v)
  defp attributed_uri(%{"actor" => v}), do: one_uri(v)
  defp attributed_uri(_), do: nil

  defp one_uri(v) when is_binary(v), do: v
  defp one_uri(%{"id" => id}) when is_binary(id), do: id
  defp one_uri([first | _]), do: one_uri(first)
  defp one_uri(_), do: nil
end
