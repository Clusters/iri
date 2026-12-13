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

defmodule IriWeb.BridgePlaytimeControllerTest do
  @moduledoc """
  The playtime bridge ingest endpoint: bearer-token auth that fails closed,
  the target-user configuration, absolute (set, never add) writes that are
  idempotent under replay, and the 422 body contract the bridge reads as a
  schema-drift signal.
  """

  use IriWeb.ConnCase

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Iri.AccountsFixtures

  alias Iri.Library.{Game, UserGameState}
  alias Iri.Repo

  @token "bridge-ingest-test-token"
  @path "/api/v1/bridge/playtime"
  @unauthorized %{"ok" => false, "error" => "unauthorized"}
  @not_configured %{"ok" => false, "error" => "bridge ingest is not configured"}

  setup :bridge_config

  defp bridge_config(context) do
    original = {
      Application.get_env(:iri, :bridge_ingest_token),
      Application.get_env(:iri, :bridge_ingest_user_id)
    }

    Application.put_env(:iri, :bridge_ingest_token, @token)
    Application.put_env(:iri, :bridge_ingest_user_id, nil)

    on_exit(fn ->
      Application.put_env(:iri, :bridge_ingest_token, elem(original, 0))
      Application.put_env(:iri, :bridge_ingest_user_id, elem(original, 1))
    end)

    context
  end

  test "fails closed when no token is configured, and logs clearly" do
    Application.put_env(:iri, :bridge_ingest_token, nil)

    log =
      capture_log(fn ->
        conn = put_playtime(build_conn(), %{games: []})
        assert json_response(conn, 401) == @unauthorized
      end)

    assert log =~ "BRIDGE_INGEST_TOKEN is not configured"
  end

  test "rejects a missing, wrong, or malformed authorization header" do
    for authorization <- [nil, "wrong-token", "Token #{@token}", "Bearer", "Basic #{@token}"] do
      conn = put_playtime(build_conn(), %{games: []}, authorization: authorization)
      assert json_response(conn, 401) == @unauthorized
    end
  end

  test "authentication is checked before the target user" do
    # The target user is unconfigured here; an unauthenticated request must
    # still get the auth signal, not the configuration one.
    conn = put_playtime(build_conn(), %{games: []}, authorization: nil)
    assert json_response(conn, 401) == @unauthorized
  end

  test "the bearer scheme is matched case-insensitively" do
    _user = configured_target_user()
    game = game_fixture("bridge-case")

    conn =
      put_playtime(
        build_conn(),
        %{games: [%{slug: game.slug, external_minutes: 60}]},
        authorization: "bearer #{@token}"
      )

    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}
  end

  test "fails closed when the target user is not configured", %{conn: conn} do
    game = game_fixture("bridge-target")
    body = %{games: [%{slug: game.slug, external_minutes: 60}]}

    log =
      capture_log(fn ->
        assert json_response(put_playtime(conn, body), 503) == @not_configured
      end)

    assert log =~ "BRIDGE_INGEST_USER_ID is not configured"
  end

  test "an unknown, zero, or non-integer target user fails closed" do
    game = game_fixture("bridge-target-bad")
    body = %{games: [%{slug: game.slug, external_minutes: 60}]}

    for value <- ["abc", "0", "-5", "60.5", "999999"] do
      Application.put_env(:iri, :bridge_ingest_user_id, value)

      assert json_response(put_playtime(build_conn(), body), 503) == @not_configured
    end
  end

  test "rejects malformed bodies with 422 and a reason" do
    _user = configured_target_user()
    game = game_fixture("bridge-reject")

    minutes_error = "external_minutes must be an integer between 0 and 6000000"

    cases = [
      {"{not json", "body is not valid JSON"},
      {%{"foo" => 1}, "expected a JSON object with a games list"},
      {%{"games" => "nope"}, "expected a JSON object with a games list"},
      {%{"games" => [42]}, "each entry needs a slug and external_minutes"},
      {%{"games" => [%{"external_minutes" => 60}]},
       "each entry needs a slug and external_minutes"},
      {%{"games" => [%{"slug" => game.slug}]}, "each entry needs a slug and external_minutes"},
      {%{"games" => [%{"slug" => "", "external_minutes" => 60}]},
       "slug must be a non-empty string"},
      {%{"games" => [%{"slug" => 42, "external_minutes" => 60}]},
       "slug must be a non-empty string"},
      {%{"games" => [%{"slug" => game.slug, "external_minutes" => "60"}]}, minutes_error},
      {%{"games" => [%{"slug" => game.slug, "external_minutes" => 60.5}]}, minutes_error},
      {%{"games" => [%{"slug" => game.slug, "external_minutes" => true}]}, minutes_error},
      {%{"games" => [%{"slug" => game.slug, "external_minutes" => -1}]}, minutes_error},
      {%{"games" => [%{"slug" => game.slug, "external_minutes" => 6_000_001}]}, minutes_error},
      {%{"games" => [%{"slug" => "no-such-game", "external_minutes" => 60}]},
       "unknown game slug: \"no-such-game\""},
      {%{
         "games" => [
           %{"slug" => game.slug, "external_minutes" => 60},
           %{"slug" => game.slug, "external_minutes" => 90}
         ]
       }, "duplicate slug: #{inspect(game.slug)}"}
    ]

    for {body, reason} <- cases do
      conn = put_playtime(build_conn(), body)

      assert json_response(conn, 422) == %{"ok" => false, "error" => reason},
             "expected 422 for body: #{inspect(body)}"
    end
  end

  test "a rejected body writes nothing at all" do
    user = configured_target_user()
    valid = game_fixture("bridge-atomic-valid")
    invalid = game_fixture("bridge-atomic-invalid")

    conn =
      put_playtime(build_conn(), %{
        games: [
          %{slug: valid.slug, external_minutes: 120},
          %{slug: invalid.slug, external_minutes: -1}
        ]
      })

    assert json_response(conn, 422)
    refute Repo.get_by(UserGameState, user_id: user.id, game_id: valid.id)
    refute Repo.get_by(UserGameState, user_id: user.id, game_id: invalid.id)
  end

  test "stores the restated absolute minutes on the target user's row" do
    user = configured_target_user()
    game = game_fixture("bridge-store")

    conn = put_playtime(build_conn(), %{games: [%{slug: game.slug, external_minutes: 720}]})

    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}

    assert %UserGameState{
             external_minutes: 720,
             playtime_offset_minutes: 0,
             state: nil,
             notes: nil,
             rating: nil
           } = Repo.get_by(UserGameState, user_id: user.id, game_id: game.id)
  end

  test "replaying the same total is idempotent and corrections replace, never add" do
    user = configured_target_user()
    game = game_fixture("bridge-idempotent")

    for _ <- 1..2 do
      conn = put_playtime(build_conn(), %{games: [%{slug: game.slug, external_minutes: 300}]})
      assert json_response(conn, 200) == %{"ok" => true, "games" => 1}
    end

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: game.id).external_minutes ==
             300

    conn = put_playtime(build_conn(), %{games: [%{slug: game.slug, external_minutes: 450}]})
    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: game.id).external_minutes ==
             450
  end

  test "writes only the target user's rows and never touches manual offsets" do
    user = configured_target_user()
    other = viewer_user_fixture()
    game = game_fixture("bridge-scoped")

    %UserGameState{user_id: user.id, game_id: game.id, playtime_offset_minutes: 120}
    |> Repo.insert!()

    %UserGameState{user_id: other.id, game_id: game.id, playtime_offset_minutes: 60}
    |> Repo.insert!()

    conn = put_playtime(build_conn(), %{games: [%{slug: game.slug, external_minutes: 300}]})
    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}

    target = Repo.get_by!(UserGameState, user_id: user.id, game_id: game.id)
    assert target.external_minutes == 300
    assert target.playtime_offset_minutes == 120

    untouched = Repo.get_by!(UserGameState, user_id: other.id, game_id: game.id)
    assert untouched.external_minutes == 0
    assert untouched.playtime_offset_minutes == 60
  end

  test "games missing from a request keep their stored value" do
    user = configured_target_user()
    first = game_fixture("bridge-keep-a")
    second = game_fixture("bridge-keep-b")

    conn = put_playtime(build_conn(), %{games: [%{slug: first.slug, external_minutes: 300}]})
    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}

    conn = put_playtime(build_conn(), %{games: [%{slug: second.slug, external_minutes: 400}]})
    assert json_response(conn, 200) == %{"ok" => true, "games" => 1}

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: first.id).external_minutes ==
             300

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: second.id).external_minutes ==
             400
  end

  test "accepts both bounds and an empty games list as a no-op" do
    user = configured_target_user()
    zero = game_fixture("bridge-zero")
    max = game_fixture("bridge-max")

    conn =
      put_playtime(build_conn(), %{
        games: [
          %{slug: zero.slug, external_minutes: 0},
          %{slug: max.slug, external_minutes: 6_000_000}
        ]
      })

    assert json_response(conn, 200) == %{"ok" => true, "games" => 2}

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: zero.id).external_minutes == 0

    assert Repo.get_by!(UserGameState, user_id: user.id, game_id: max.id).external_minutes ==
             6_000_000

    conn = put_playtime(build_conn(), %{games: []})
    assert json_response(conn, 200) == %{"ok" => true, "games" => 0}
  end

  defp configured_target_user do
    user = viewer_user_fixture()
    Application.put_env(:iri, :bridge_ingest_user_id, Integer.to_string(user.id))
    user
  end

  defp game_fixture(base) do
    %Game{}
    |> Game.changeset(%{
      title: "Bridge Game",
      normalized_title: "bridge game",
      slug: "#{base}-#{System.unique_integer([:positive])}"
    })
    |> Repo.insert!()
  end

  defp put_playtime(conn, body, opts \\ []) do
    payload = if is_binary(body), do: body, else: Jason.encode!(body)

    conn = put_req_header(conn, "content-type", "application/json")

    conn =
      case Keyword.get(opts, :authorization, "Bearer #{@token}") do
        nil -> conn
        value -> put_req_header(conn, "authorization", value)
      end

    put(conn, @path, payload)
  end
end
