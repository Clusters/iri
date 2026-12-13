# This file is part of IRI.
#
# Copyright (C) 2026 Nikita Karpukhin
#
# IRI is free software: you can redistribute it and/or modify it under the
# terms of the GNU Affero General Public License as published by the Free
# Software Foundation, either version 3 of the License, or (at your option)
# any later version.
#
# IRI is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
# FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License for
# more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with IRI. If not, see <https://www.gnu.org/licenses/>.

defmodule Iri.Repo.Migrations.AddExternalMinutesToUserGameStatesTest do
  @moduledoc """
  Pins the DB-level bound the `external_minutes` migration creates. There are
  no data steps to run (unlike the offset migration), and the column DDL
  itself is covered by the fact that the whole suite runs on the migrated
  test database. Raw inserts bypass the app-layer validators: the DB check
  constraint itself must reject the value.
  """

  use Iri.DataCase

  import Iri.AccountsFixtures

  alias Iri.Library.{Game, UserGameState}

  test "the external minutes column rejects values outside 0...6 000 000" do
    user = user_fixture()

    game =
      %Game{}
      |> Game.changeset(%{
        title: "External Game",
        normalized_title: "external game",
        slug: "external-game-#{System.unique_integer([:positive])}"
      })
      |> Repo.insert!()

    assert_raise Ecto.ConstraintError, fn ->
      Repo.insert!(%UserGameState{
        user_id: user.id,
        game_id: game.id,
        external_minutes: -1
      })
    end

    assert_raise Ecto.ConstraintError, fn ->
      Repo.insert!(%UserGameState{
        user_id: user.id,
        game_id: game.id,
        external_minutes: 6_000_001
      })
    end

    # The bounds themselves are storable, and a fresh row defaults to zero.
    assert %UserGameState{external_minutes: 6_000_000} =
             Repo.insert!(%UserGameState{
               user_id: user.id,
               game_id: game.id,
               external_minutes: 6_000_000
             })

    other_game =
      %Game{}
      |> Game.changeset(%{
        title: "External Game Two",
        normalized_title: "external game two",
        slug: "external-game-two-#{System.unique_integer([:positive])}"
      })
      |> Repo.insert!()

    assert %UserGameState{external_minutes: 0} =
             Repo.insert!(%UserGameState{user_id: user.id, game_id: other_game.id})
  end
end
