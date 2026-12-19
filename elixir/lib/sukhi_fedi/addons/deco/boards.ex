# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.Deco.Boards do
  @moduledoc """
  板そのもの ── 立てる、消す、話題を置く、知らせを受けるか決める、
  見たことにする。中に何が書かれたかは `Deco.Posts` の担当で、
  ここが持つのは器のほう。

  「読むのは、いつでも誰でも」の約束は `SukhiFedi.Addons.Deco` に
  一枚だけ置いてある。`list_decos/1` が `viewer_id` を受けるのは
  「気にかけているか」を立てるためだけで、**見える板の数は viewer で
  変わらない** ── ここに絞りを足すと、あの約束が落ちる。

  板が表札(`has_actor`)を出すと Group actor(`{slug}-deco@domain`)を
  持つ。人と同じ形で持つ ── PostgreSQL の `accounts` に Group の行
  (鍵はそこ)と、名前の記録。板の記録の `actor_id` がそれを指す。
  個人アカウントの username はハイフンを使えないので、この形は
  名前空間が構造的にぶつからない。表札を出さない板は actor も鍵も持たず、
  `get_actor_record/1` が `:not_found` を返す。
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.{AccountRepo, Names, Repo}
  alias SukhiFedi.Addons.Deco.View
  alias SukhiFedi.Notes.Create, as: NotesCreate
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.{Deco, DecoNote, DecoPref, Note}

  @notify_kinds ["participating", "all", "quiet"]

  @doc """
  板の一覧。新しい順ではなく、名前順 ── 数で競わせないため。

  読む人が居れば、一枚ごとに「気にかけているか(`minding`)」「最後に
  見たあとに動きがあったか(`unread`)」「知らせかた(`notify`)」が付く。
  気にかけているかは**書いたことがあるか**から出る ── 押して宣言する
  ものではない。

  **並びは変えない** ── 気にかけているぶんを上へ寄せるのは読む側の
  仕事で、その中も外も名前順のまま。活動量で並べ替えないのは、板一覧を
  作ったときの決めごとで、ここに未読を足しても変わらない。
  """
  @spec list_decos(Ecto.UUID.t() | nil) :: [map()]
  def list_decos(viewer_id \\ nil) do
    counts =
      from(dn in DecoNote, group_by: dn.deco_id, select: {dn.deco_id, count(dn.id)})
      |> Repo.all()
      |> Map.new()

    decos = from(d in Deco, order_by: [asc: d.name]) |> Repo.all()
    marks = viewer_marks(viewer_id, Enum.map(decos, & &1.id))

    Enum.map(decos, fn d ->
      d
      |> View.deco(Map.get(counts, d.id, 0))
      |> Map.merge(
        Map.get(marks, d.id, %{minding: false, unread: false, notify: "participating"})
      )
    end)
  end

  # 読む人ごとの印。
  #
  # 「入る」ボタンは無い ── 自分が書いた板は、書いた時点で自分の場所に
  # なっている（宣言ではなく事実）。押させる代わりに、もうやったことを
  # 見ている。読んでいるだけの板をどう扱うかは、その板を開いたときの
  # 詳細設定で決める。
  #
  #   participating — 既定。自分が書いた板だけ気にかける
  #   all           — 読んでいるだけでも気にかける
  #   quiet         — 光らない
  defp viewer_marks(nil, _deco_ids), do: %{}
  defp viewer_marks(_viewer_id, []), do: %{}

  defp viewer_marks(viewer_id, deco_ids) do
    prefs =
      from(p in DecoPref,
        where: p.account_id == ^viewer_id and p.deco_id in ^deco_ids,
        select: {p.deco_id, {p.seen_at, p.notify}}
      )
      |> Repo.all()
      |> Map.new()

    wrote = wrote_in(viewer_id, deco_ids)
    minding = Enum.filter(deco_ids, &minding?(&1, wrote, prefs))
    last = last_activity(minding)

    Map.new(deco_ids, fn id ->
      seen_at = prefs |> Map.get(id, {nil, nil}) |> elem(0)
      mind? = id in minding

      unread? =
        mind? and
          case {Map.get(last, id), seen_at} do
            {nil, _} -> false
            {_at, nil} -> true
            {at, seen} -> DateTime.compare(at, seen) == :gt
          end

      {id, %{minding: mind?, unread: unread?, notify: notify_of(id, prefs)}}
    end)
  end

  defp notify_of(id, prefs) do
    case Map.get(prefs, id) do
      {_seen, n} when is_binary(n) -> n
      _ -> "participating"
    end
  end

  defp minding?(id, wrote, prefs) do
    case notify_of(id, prefs) do
      "quiet" -> false
      "all" -> true
      _ -> MapSet.member?(wrote, id)
    end
  end

  # 書いたことがある板。参加が、そのまま「自分の場所」になる。板の一件は
  # 書いた人のもの(`account_id`)なので、note を引かずに分かる。
  defp wrote_in(viewer_id, deco_ids) do
    from(dn in DecoNote,
      where: dn.deco_id in ^deco_ids and dn.account_id == ^viewer_id,
      select: dn.deco_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # 板の最後の動き。返信も数える ── 誰かが答えたのも「動いた」なので。
  defp last_activity([]), do: %{}

  defp last_activity(deco_ids) do
    from(dn in DecoNote,
      join: n in Note,
      on: n.id == dn.note_id,
      where: dn.deco_id in ^deco_ids and n.visibility == "public",
      group_by: dn.deco_id,
      select: {dn.deco_id, max(n.registered_at)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  いま話していること（IRC の /topic）。

  **画面はまだ無い。** 作ったときの理由が違っていた ── 「話す板は題を
  持たないので、一覧で見分ける手がかりが要る」と書いたが、一覧が出して
  いるのは板の名前と説明で、投稿の題ではない。埋める穴が最初から無かった。

  IRC で `/topic` が効くのは、チャンネルに名前しか無いから。natadeco には
  `description` が既にあって「どんな板か」を持っている。ここが足せるのは
  「**いま**何の話か」で、それが要るのは板が忙しくて説明と離れてくるとき。
  まだその状況が来ていないので、口と列は置いたまま、画面だけ引っ込めた。
  要るようになったら、画面を出すだけでいい。

  変えられるのは **その板に書いたことがある人と、立てた人**。通りすがり
  は変えられないが、立てた人だけにもしない ── 立てた人だけの持ちものに
  すると、三年前のまま誰も直せない一行になる。IRC でいう「居る人」に
  あたるのが、natadeco では「書いたことがある人」。

  誰が・いつ を一緒に残す。板の顔になる一行を黙って書き換えられる形に
  はしない ──「書いた人は隠さない」と同じ理由で、それ自体が抑止になる。
  """
  @spec set_topic(Account.t() | Ecto.UUID.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :forbidden | {:validation, map()}}
  def set_topic(account, slug, topic) do
    aid = id_of(account)

    with {:ok, %Deco{} = d} <- get_deco_record(slug),
         :ok <- may_set_topic?(aid, d) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      trimmed = topic && String.trim(topic)
      cleared? = trimmed in [nil, ""]

      d
      |> Deco.changeset(%{
        "topic" => if(cleared?, do: nil, else: trimmed),
        "topic_by_id" => if(cleared?, do: nil, else: aid),
        "topic_at" => if(cleared?, do: nil, else: now)
      })
      |> Repo.update()
      |> case do
        {:ok, updated} -> {:ok, View.deco(updated, count_posts(updated.id))}
        {:error, cs} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      end
    end
  end

  defp may_set_topic?(account_id, %Deco{id: deco_id, created_by_id: owner}) do
    cond do
      account_id == owner -> :ok
      MapSet.member?(wrote_in(account_id, [deco_id]), deco_id) -> :ok
      true -> {:error, :forbidden}
    end
  end

  @doc """
  この板の知らせかたを決める。板の中の詳細設定から来る。

  一覧にボタンを置かないのは、押させる動作にするほどのものではない
  から ── 既定のままで困らない人がほとんどで、ずらしたい人はその板を
  開いたときに決めればいい。
  """
  @spec set_notify(Account.t() | Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :bad_notify}
  def set_notify(account, slug, notify) do
    if notify in @notify_kinds do
      with {:ok, %{id: deco_id}} <- get_deco(slug) do
        upsert_pref(id_of(account), deco_id, %{"notify" => notify})
        {:ok, %{notify: notify}}
      end
    else
      {:error, :bad_notify}
    end
  end

  @doc "その板を、いま見た。板を開いたときに呼ぶ ── 光りが消える。"
  @spec seen(Account.t() | Ecto.UUID.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def seen(account, slug) do
    with {:ok, %{id: deco_id}} <- get_deco(slug) do
      upsert_pref(id_of(account), deco_id, %{})
      {:ok, %{seen: true}}
    end
  end

  # 読んだ位置は、触るたび「いま」に進む。知らせかたは渡されたときだけ
  # 変える ── 設定を変えただけで、読んだことにはしない。
  #
  # 記録がまだ無いときも同じ。知らせかただけを変える呼びに `seen_at` を
  # 入れると、その一件目が「いま読んだ」になってしまう（実際に一度そうなった）。
  defp upsert_pref(account_id, deco_id, extra) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    change = if Map.has_key?(extra, "notify"), do: extra, else: %{"seen_at" => now}

    case Repo.get_by(DecoPref, account_id: account_id, deco_id: deco_id) do
      nil ->
        %DecoPref{}
        |> DecoPref.changeset(Map.merge(%{"account_id" => account_id, "deco_id" => deco_id}, change))
        |> Repo.insert()

      %DecoPref{} = pref ->
        pref |> DecoPref.changeset(change) |> Repo.update()
    end
  end

  @spec get_deco(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_deco(slug) when is_binary(slug) do
    case Repo.get_by(Deco, slug: String.downcase(String.trim(slug))) do
      nil -> {:error, :not_found}
      %Deco{} = d -> {:ok, View.deco(d, count_posts(d.id))}
    end
  end

  # 作るときの指定。既定は表札あり ── いままでの板がそうなので。
  defp has_actor?(attrs) do
    case Map.get(attrs, "has_actor") do
      nil -> true
      v -> v not in [false, "false", 0, "0"]
    end
  end

  @doc """
  外から引ける板だけを返す ── 表札を出していない板は、連合の側から
  見れば「そこには何も無い」。存在まで漏らさないよう `:not_found` で
  揃える(`get_deco_record/1` は中の道なので、そちらは素通し)。
  """
  @spec get_actor_record(String.t()) :: {:ok, Deco.t(), Account.t()} | {:error, :not_found}
  def get_actor_record(slug) when is_binary(slug) do
    with {:ok, %Deco{actor_id: actor_id} = d} when is_binary(actor_id) <- get_deco_record(slug),
         %Account{deleted_at: nil} = actor <- SukhiFedi.Accounts.get(actor_id) do
      {:ok, d, actor}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  素の `%Deco{}` を返す ── `get_deco/1` は API 向けの view に削っている。
  actor JSON を組むには `get_actor_record/1`(鍵は actor の行にある)。
  """
  @spec get_deco_record(String.t()) :: {:ok, Deco.t()} | {:error, :not_found}
  def get_deco_record(slug) when is_binary(slug) do
    case Repo.get_by(Deco, slug: String.downcase(String.trim(slug))) do
      nil -> {:error, :not_found}
      %Deco{} = d -> {:ok, d}
    end
  end

  @spec create_deco(Account.t() | Ecto.UUID.t(), map()) ::
          {:ok, map()} | {:error, {:validation, map()}}
  def create_deco(%Account{id: aid}, attrs), do: create_deco(aid, attrs)

  def create_deco(account_id, attrs) when is_uuid(account_id) do
    attrs = attrs |> stringify() |> Map.put("created_by_id", account_id)
    check = Deco.changeset(%Deco{}, attrs)

    # 先に板の形を確かめる ── 表札の actor を立ててから断られると、
    # 使われない名前(`{slug}-deco`)が残ってしまうので。
    cond do
      not check.valid? ->
        {:error, {:validation, SukhiFedi.Changeset.errors(check)}}

      Repo.get_by(Deco, slug: check.changes.slug) ->
        {:error, {:validation, %{slug: ["has already been taken"]}}}

      # A board that was folded keeps its plate's name (`{slug}-deco`), retired: the name is not
      # given again, so the slug is not either (the answer names the slug, not the plate).
      has_actor?(attrs) and plate_name_taken?(check.changes.slug) ->
        {:error, {:validation, %{slug: ["has already been taken"]}}}

      has_actor?(attrs) ->
        with {:ok, actor} <- create_actor(check.changes.slug, attrs) do
          insert_deco(Map.put(attrs, "actor_id", actor.id), actor)
        end

      true ->
        insert_deco(attrs, nil)
    end
  end

  defp plate_name_taken?(slug) do
    username = SukhiFedi.AP.GroupJson.deco_username(slug)
    AccountRepo.exists?(from a in Account, where: a.username == ^username and is_nil(a.domain))
  end

  # 表札のある板の actor: 人と同じ `accounts` の行(Group・鍵つき)と、名前の記録。
  # 鍵は表札のある板だけが持つ ── 表札を出さない板は署名する立場そのものが
  # 無いので、使わない秘密鍵を置いておかない。
  defp create_actor(slug, attrs) do
    %Account{}
    |> Ecto.Changeset.change(
      Map.merge(
        %{
          username: SukhiFedi.AP.GroupJson.deco_username(slug),
          display_name: attrs["name"],
          summary: attrs["description"] || "",
          actor_type: "Group"
        },
        SukhiFedi.Keys.new_attrs()
      )
    )
    |> Ecto.Changeset.unique_constraint(:username, name: :accounts_local_username_index)
    |> AccountRepo.insert()
    |> case do
      {:ok, actor} ->
        {:ok, _} = Names.ensure(actor)
        {:ok, actor}

      {:error, cs} ->
        {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
    end
  end

  defp insert_deco(attrs, actor) do
    %Deco{}
    |> Deco.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, d} ->
        {:ok, View.deco(d, 0)}

      {:error, cs} ->
        # 先に同じ slug で立った板がある。立てた actor は誰の表札にもならない。
        if actor, do: retire_actor(actor.id)
        {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
    end
  end

  # 表札を下ろす。人が閉じたときと同じで、行は残して名前を引退させ、鍵は消す。
  defp retire_actor(nil), do: :ok

  defp retire_actor(actor_id) do
    AccountRepo.update_all(from(a in Account, where: a.id == ^actor_id),
      set: [
        deleted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        private_key_jwk: nil,
        ed25519_private_key_jwk: nil
      ]
    )

    :ok
  end

  @doc """
  板の名前を変える。渡された欄だけ差し替わる(`name` と `name_i18n`)。
  slug は動かさない ── URL と表札(`{slug}-deco@domain`)がそこに
  掛かっているので、名前は変わっても場所は同じ。

  立てる・畳むと同じで admin の口。中の人が変えられる `topic` とは
  役割が違う ── あちらは「いま何の話か」、こちらは板そのものの名前。
  """
  @spec rename_deco(String.t(), map()) ::
          {:ok, map()} | {:error, :not_found | {:validation, map()}}
  def rename_deco(slug, attrs) when is_binary(slug) do
    with {:ok, %Deco{} = d} <- get_deco_record(slug) do
      d
      # 読まれかた(`kind`)も、名前と同じ admin の口で変えられる。題つきの板を
      # 話す板に開くのは板そのものの性格の話なので、立てる・畳むと同じ手に置く。
      |> Deco.changeset(attrs |> stringify() |> Map.take(["name", "name_i18n", "kind"]))
      |> Repo.update()
      |> case do
        {:ok, updated} ->
          rename_actor(updated)
          {:ok, View.deco(updated, count_posts(updated.id))}

        {:error, cs} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      end
    end
  end

  # actor の表示名も板の名前に合わせる(人の検索や一覧に出るのは、こちら)。
  defp rename_actor(%Deco{actor_id: nil}), do: :ok

  defp rename_actor(%Deco{actor_id: id, name: name}) do
    AccountRepo.update_all(from(a in Account, where: a.id == ^id), set: [display_name: name])
    :ok
  end

  @doc """
  この板で使われているハッシュタグと、その数。板の「カテゴリ」は
  誰かが決めて置くものではなく、書かれた `#タグ` から自然に立つ ──
  だからここは数えるだけで、作る口も消す口も無い。

  数えるのは、その板の読み口が返すもの。題つきの板(`thread`)は親だけ、
  話す板(`talk`)は流れに並ぶ全部。多い順、同じなら名前順。
  """
  @spec list_tags(String.t()) :: {:ok, [map()]} | {:error, :not_found}
  def list_tags(slug) when is_binary(slug) do
    with {:ok, %Deco{} = d} <- get_deco_record(slug) do
      q =
        from(dn in DecoNote,
          join: n in Note,
          on: n.id == dn.note_id,
          where: dn.deco_id == ^d.id and n.visibility == "public",
          select: n.tags
        )

      q = if d.kind == "talk", do: q, else: where(q, [dn, n], is_nil(n.in_reply_to_ap_id))

      # タグは note の多値の事実なので、数えるのはここ(一つの note の同じタグは一度)。
      {:ok,
       q
       |> Repo.all()
       |> Enum.flat_map(&Enum.uniq(&1 || []))
       |> Enum.frequencies()
       |> Enum.map(fn {name, count} -> %{name: name, count: count} end)
       |> Enum.sort_by(&{-&1.count, &1.name})}
    end
  end

  @doc """
  板ごと畳む。中の投稿も本当に消す(`deco_notes` は cascade で消えるが、
  中身の `notes` はそれだけでは残ってしまうので、一件ずつ
  `delete_note_for_cleanup/3` で ── 誰が書いたかに関わらず消せる、
  federated Delete も出す片づけ用の道)。取り消せない。
  """
  @spec delete_deco(String.t()) :: :ok | {:error, :not_found}
  def delete_deco(slug) when is_binary(slug) do
    case Repo.get_by(Deco, slug: String.downcase(String.trim(slug))) do
      nil ->
        {:error, :not_found}

      %Deco{} = d ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        from(dn in DecoNote, where: dn.deco_id == ^d.id, select: dn.note_id)
        |> Repo.all()
        |> Enum.each(fn note_id ->
          case Repo.get(Note, note_id) do
            nil -> :ok
            %Note{} = note -> NotesCreate.delete_note_for_cleanup(note, now, "board removed")
          end
        end)

        Repo.delete(d)
        retire_actor(d.actor_id)
        :ok
    end
  end

  defp count_posts(deco_id) do
    Repo.one(from(dn in DecoNote, where: dn.deco_id == ^deco_id, select: count(dn.id))) || 0
  end

  # 呼び出し側は Account を持っていたり、id だけ持っていたりする
  # （`Notes.favourite/2` などの兄弟と同じ受け方に揃えてある）。
  defp id_of(%Account{id: id}), do: id
  defp id_of(id) when is_uuid(id), do: id

  defp stringify(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end
end
