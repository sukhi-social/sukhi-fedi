# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Hosi.TransactionTest do
  use SukhiFedi.HosiCase
  import Ecto.Query

  alias Ecto.Multi
  alias SukhiFedi.Views.Server

  test "Repo.transaction commits, and rolls back what it wrote" do
    assert {:ok, %Server{}} = Repo.transaction(fn -> block!("kept") end)
    assert {:error, :nope} = Repo.transaction(fn -> block!("undone") && Repo.rollback(:nope) end)
    assert Repo.all(from(a in Server, select: a.domain)) == ["kept"]
  end

  test "Multi aborts and undoes on a failing step" do
    multi =
      Multi.new()
      |> Multi.insert(:a, %Server{domain: "m1"})
      |> Multi.run(:fail, fn _, _ -> {:error, :bad} end)

    assert {:error, :fail, :bad, _} = Repo.transaction(multi)
    assert Repo.aggregate(Server, :count) == 0
  end

  test "update_all and delete_all, and an upsert" do
    block!("a")
    block!("b")
    assert {2, nil} = Repo.update_all(Server, set: [block_reason: "x"])
    assert {1, nil} = Repo.delete_all(from(a in Server, where: a.domain == "a"))

    assert {:ok, _} =
             Repo.insert(%Server{domain: "b", block_reason: "y"},
               on_conflict: {:replace, [:block_reason]},
               conflict_target: [:domain]
             )

    assert [%{domain: "b", block_reason: "y"}] = Repo.all(Server)
  end

  test "a Multi of known changesets is one atomic write" do
    a = block!("a")

    multi =
      Multi.new()
      |> Multi.insert(:b, Ecto.Changeset.change(%Server{}, domain: "b"))
      |> Multi.update(:a, Ecto.Changeset.change(a, block_reason: "A"))

    assert {:ok, %{b: %Server{}, a: %Server{block_reason: "A"}}} = Repo.transaction(multi)
    refute Repo.in_transaction?()
    assert Repo.aggregate(Server, :count) == 2
  end

  defp block!(domain), do: Repo.insert!(%Server{domain: domain})
end
