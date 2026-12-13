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

defmodule Iri.Repo.Migrations.AddExternalMinutesToUserGameStates do
  @moduledoc """
  Adds the per-user minutes of playtime imported from external trackers
  (the playtime bridge) to `user_game_states`.

  The column is purely additive and deliberately separate from
  `playtime_offset_minutes`: manual and legacy hours stay untouched, the
  bridge never writes the offset column, and user edits in the IRI UI can
  never clobber imported minutes. Like the offset, it is scoped by
  `(user_id, game_id)`, is never written by a provider sync, and joins the
  store hours and the offset in the one clamped total
  (`Iri.Library.Playtime.total_minutes/3`).
  """
  use Ecto.Migration

  def up do
    # Mirrors the playtime_offset_minutes column: signed-wide storage was an
    # open decision there; imported minutes have no negative case, so the
    # bound is 0...6 000 000 (0...100 000 hours) at both the app and the DB
    # layer.
    alter table(:user_game_states) do
      add :external_minutes, :integer,
        null: false,
        default: 0,
        check: %{
          name: "user_game_states_external_minutes_check",
          expr: "external_minutes BETWEEN 0 AND 6000000"
        }
    end
  end

  # Reversible, unlike the offset migration: no data steps moved user hours
  # into this column, and the bridge restates absolute totals on every write,
  # so dropping it loses nothing that cannot be re-imported.
  def down do
    alter table(:user_game_states) do
      remove :external_minutes
    end
  end
end
