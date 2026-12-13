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

defmodule IriWeb.BridgePlaytimeController do
  @moduledoc """
  Token-authenticated ingest endpoint for the playtime bridge.

  `PUT /api/v1/bridge/playtime` restates absolute per-game playtime (in
  minutes) imported from external trackers, keyed by IRI game slug:

      {"games": [{"slug": "some-game", "external_minutes": 1234}]}

  Every request restates the total for the games it lists (set, never add),
  so replays are idempotent and corrections self-heal. Games missing from a
  request keep their stored value — the endpoint never guesses an intent to
  zero. Writes go through Ecto in-process, respecting IRI's single-writer
  rule; the manual `playtime_offset_minutes` column is never touched.

  Authentication is a `Bearer` token compared in constant time against
  `BRIDGE_INGEST_TOKEN`. The endpoint fails closed: without a configured
  token every request is rejected with 401. The target user is configured
  with `BRIDGE_INGEST_USER_ID` — the bridge body carries no user, while
  `user_game_states` is per user and game; an unset, non-integer, or unknown
  id is a server-side misconfiguration, answered with 503.

  The status codes are the signals the bridge distinguishes: 401 is a token
  problem, 422 a body-contract (or schema-drift) problem.
  """

  require Logger

  use IriWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Iri.Accounts.User
  alias Iri.Library.{Game, UserGameState}
  alias Iri.Repo

  # The bridge sends a handful of games per write; a megabyte is already
  # generous and keeps a misbehaving client from streaming unbounded bodies.
  @max_body_bytes 1_000_000
  # Mirrors the user_game_states.external_minutes column bound.
  @max_external_minutes 6_000_000

  def update(conn, _params) do
    case ingest(conn) do
      {:ok, games} ->
        render_json(conn, 200, %{ok: true, games: games})

      {:error, status, reason} ->
        render_json(conn, status, %{ok: false, error: reason})
    end
  end

  defp ingest(conn) do
    with :ok <- authenticate(conn),
         {:ok, user_id} <- target_user_id(),
         {:ok, entries} <- parse_entries(conn) do
      write_entries(user_id, entries)
    end
  end

  # Fail closed: an unconfigured token rejects every request, and the
  # presented token is compared in constant time. The caller sees one signal
  # (401); the log distinguishes the causes and never sees the token itself.
  defp authenticate(conn) do
    case bridge_token() do
      nil ->
        log_reject("BRIDGE_INGEST_TOKEN is not configured")
        {:error, :unauthorized, "unauthorized"}

      expected ->
        case bearer_token(conn) do
          nil ->
            log_reject("missing or malformed Authorization header")
            {:error, :unauthorized, "unauthorized"}

          presented ->
            if Plug.Crypto.secure_compare(presented, expected) do
              :ok
            else
              log_reject("bearer token does not match BRIDGE_INGEST_TOKEN")
              {:error, :unauthorized, "unauthorized"}
            end
        end
    end
  end

  defp bridge_token do
    case Application.get_env(:iri, :bridge_ingest_token) do
      token when is_binary(token) and token != "" -> token
      _other -> nil
    end
  end

  # The Authorization scheme is matched case-insensitively, per RFC 7235.
  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      [header] ->
        case String.split(header, " ", parts: 2) do
          [scheme, token] ->
            token = String.trim_leading(token)

            if String.downcase(scheme) == "bearer" and token != "", do: token

          _other ->
            nil
        end

      _other ->
        nil
    end
  end

  # The bridge body carries no user; the target is configured with
  # BRIDGE_INGEST_USER_ID. A missing, non-integer, or unknown id is a
  # server-side misconfiguration (503), not an auth or body problem.
  defp target_user_id do
    case Application.get_env(:iri, :bridge_ingest_user_id) do
      value when is_binary(value) ->
        case Integer.parse(String.trim(value)) do
          {id, ""} when id > 0 ->
            case Repo.get(User, id) do
              %User{} ->
                {:ok, id}

              nil ->
                log_unavailable("BRIDGE_INGEST_USER_ID #{id} does not match a user")
                {:error, :service_unavailable, "bridge ingest is not configured"}
            end

          _other ->
            log_unavailable("BRIDGE_INGEST_USER_ID is not a positive integer: #{inspect(value)}")
            {:error, :service_unavailable, "bridge ingest is not configured"}
        end

      _other ->
        log_unavailable("BRIDGE_INGEST_USER_ID is not configured")
        {:error, :service_unavailable, "bridge ingest is not configured"}
    end
  end

  defp parse_entries(conn) do
    case Plug.Conn.read_body(conn, length: @max_body_bytes) do
      {:ok, body, _conn} ->
        decode_entries(body)

      {:more, _partial, _conn} ->
        log_reject("request body exceeds #{@max_body_bytes} bytes")
        {:error, :payload_too_large, "request body is too large"}

      {:error, _reason} ->
        log_reject("request body could not be read")
        {:error, :bad_request, "request body could not be read"}
    end
  end

  defp decode_entries(body) do
    case Jason.decode(body) do
      {:ok, %{"games" => games}} when is_list(games) ->
        validate_entries(games)

      {:ok, _other} ->
        reject_body("expected a JSON object with a games list")

      {:error, _reason} ->
        reject_body("body is not valid JSON")
    end
  end

  # Validate everything before writing anything: a rejected body leaves no
  # partial write behind, so the bridge's retry always sees one consistent
  # restatement.
  defp validate_entries(games) do
    with {:ok, entries} <- shape_entries(games),
         {:ok, entries} <- unique_slugs(entries),
         {:ok, entries} <- resolve_slugs(entries) do
      {:ok, entries}
    end
  end

  defp shape_entries(games) do
    games
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case shape_entry(entry) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> reject_body(reason)
    end
  end

  defp shape_entry(%{"slug" => slug, "external_minutes" => minutes}) do
    cond do
      not (is_binary(slug) and slug != "") ->
        {:error, "slug must be a non-empty string"}

      not valid_minutes?(minutes) ->
        {:error, "external_minutes must be an integer between 0 and #{@max_external_minutes}"}

      true ->
        {:ok, {slug, minutes}}
    end
  end

  defp shape_entry(%{"slug" => _slug}),
    do: {:error, "each entry needs a slug and external_minutes"}

  defp shape_entry(%{"external_minutes" => _minutes}),
    do: {:error, "each entry needs a slug and external_minutes"}

  defp shape_entry(_entry),
    do: {:error, "each entry needs a slug and external_minutes"}

  defp valid_minutes?(minutes),
    do: is_integer(minutes) and minutes in 0..@max_external_minutes

  # One absolute value per game per request: two entries for the same slug
  # restate two different totals at once, which the body contract cannot
  # mean. The bridge keys its writes by slug, so it never produces this.
  defp unique_slugs(entries) do
    slugs = Enum.map(entries, &elem(&1, 0))

    case slugs -- Enum.uniq(slugs) do
      [] -> {:ok, entries}
      [slug | _rest] -> reject_body("duplicate slug: #{inspect(slug)}")
    end
  end

  # Slug is how the rest of the app identifies games (the unique games.slug
  # column); an unknown slug is a body-contract or schema-drift problem.
  defp resolve_slugs(entries) do
    slugs = Enum.map(entries, &elem(&1, 0))

    ids =
      Repo.all(from game in Game, where: game.slug in ^slugs, select: {game.slug, game.id})
      |> Map.new()

    case Enum.find(slugs, &(not Map.has_key?(ids, &1))) do
      nil ->
        {:ok, Enum.map(entries, fn {slug, minutes} -> {Map.fetch!(ids, slug), minutes} end)}

      slug ->
        reject_body("unknown game slug: #{inspect(slug)}")
    end
  end

  # Absolute writes in one transaction: each listed game's row is set to the
  # restated total, never added to.
  defp write_entries(user_id, entries) do
    result =
      Repo.transaction(fn ->
        Enum.reduce(entries, 0, fn {game_id, minutes}, count ->
          case store_external_minutes(user_id, game_id, minutes) do
            {:ok, _state} -> count + 1
            {:error, changeset} -> Repo.rollback({:changeset, changeset})
          end
        end)
      end)

    case result do
      {:ok, count} ->
        Logger.info(
          "Bridge playtime ingest: stored external minutes for #{count} game(s), user #{user_id}"
        )

        {:ok, count}

      {:error, {:changeset, changeset}} ->
        # Unreachable for validated entries; a constraint here would mean
        # schema drift between the changeset and the database.
        Logger.error("Bridge playtime ingest write failed: #{inspect(changeset)}")
        {:error, :internal_server_error, "write failed"}
    end
  end

  defp store_external_minutes(user_id, game_id, minutes) do
    state =
      Repo.get_by(UserGameState, user_id: user_id, game_id: game_id) ||
        %UserGameState{user_id: user_id, game_id: game_id}

    state
    |> UserGameState.changeset(%{external_minutes: minutes})
    |> Repo.insert_or_update()
  end

  defp reject_body(reason) do
    log_reject(reason)
    {:error, :unprocessable_entity, reason}
  end

  defp log_reject(reason), do: Logger.warning("Bridge playtime ingest rejected: #{reason}")

  defp log_unavailable(reason),
    do: Logger.error("Bridge playtime ingest unavailable: #{reason}")

  defp render_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end
end
