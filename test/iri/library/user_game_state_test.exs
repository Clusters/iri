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

defmodule Iri.Library.UserGameStateTest do
  @moduledoc """
  The `external_minutes` changeset contract: minutes of playtime imported
  from external trackers (the playtime bridge), cast and bounded exactly like
  the manual `playtime_offset_minutes`, but with no negative case.
  """

  use Iri.DataCase

  import Iri.AccountsFixtures

  alias Iri.Library.{Game, UserGameState}

  test "external minutes default to zero" do
    user = user_fixture()
    game = game_fixture()

    changeset = UserGameState.changeset(%UserGameState{user_id: user.id, game_id: game.id}, %{})

    assert changeset.valid?
    assert changeset.changes == %{}
    assert Ecto.Changeset.get_field(changeset, :external_minutes) == 0
  end

  test "external minutes cast alongside the other personal fields" do
    user = user_fixture()
    game = game_fixture()

    changeset =
      UserGameState.changeset(%UserGameState{user_id: user.id, game_id: game.id}, %{
        external_minutes: 720,
        playtime_offset_minutes: 60,
        state: "playing"
      })

    assert changeset.valid?
    assert Ecto.Changeset.get_change(changeset, :external_minutes) == 720
    assert Ecto.Changeset.get_change(changeset, :playtime_offset_minutes) == 60
    assert Ecto.Changeset.get_change(changeset, :state) == "playing"
  end

  test "external minutes are bounded in the app layer" do
    user = user_fixture()
    game = game_fixture()

    for {minutes, message} <- [
          {-1, "must be greater than or equal to 0"},
          {6_000_001, "must be less than or equal to 6000000"}
        ] do
      changeset =
        UserGameState.changeset(%UserGameState{user_id: user.id, game_id: game.id}, %{
          external_minutes: minutes
        })

      refute changeset.valid?
      assert message in errors_on(changeset).external_minutes
    end

    for minutes <- [0, 6_000_000] do
      changeset =
        UserGameState.changeset(%UserGameState{user_id: user.id, game_id: game.id}, %{
          external_minutes: minutes
        })

      assert changeset.valid?
    end
  end

  defp game_fixture do
    %Game{}
    |> Game.changeset(%{
      title: "Changeset Game",
      normalized_title: "changeset game",
      slug: "changeset-game-#{System.unique_integer([:positive])}"
    })
    |> Repo.insert!()
  end
end
