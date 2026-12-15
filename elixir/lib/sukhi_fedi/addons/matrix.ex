# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.Matrix do
  @moduledoc """
  Matrix, inside sukhi: a small homeserver as an addon, built from Polyjuice's
  parts with the room rules written in sara (docs/MATRIX_TACCHAKA_PLAN.ja.md for
  what and why, docs/MATRIX_POLYJUICE_PLAN.ja.md for how and in which order).

  What is served, stage by stage (`SukhiFedi.Matrix.Plug` lists the paths):

    * stage 1 — being known to other servers: the server's signing keys
      (`SukhiFedi.Matrix.ServerKeys`), the federation version, and the
      well-known files. The server name is `DOMAIN` (`SukhiFedi.Matrix`).
    * stage 2 (under way) — rooms among this server's own users. "May this
      event enter?" is answered in one place, `SukhiFedi.Matrix.Rules`. Users
      come in through the Client-Server API (`SukhiFedi.Matrix.Client`),
      signed in by sukhi's own OAuth as Matrix 1.15 describes it: a client
      registers itself (`SukhiFedi.Matrix.ClientRegistration`) and asks for
      the Matrix scopes; who is calling is settled once, in
      `SukhiFedi.Matrix.Client.Auth`. What a user's clients keep for
      themselves, account data and push rules, is kept here too
      (`SukhiFedi.Matrix.Client.AccountData`, `SukhiFedi.Matrix.PushRules`).
      A user's profile is their sukhi account's (`SukhiFedi.Matrix.Client.Profile`),
      and their files are sukhi uploads (`SukhiFedi.Matrix.Client.Media`).
      Encryption keys and to-device messages are kept and handed out by
      `SukhiFedi.Matrix.Client.Keys`; the server never reads a message.
      Who is typing and how far each member has read are passed on by
      `SukhiFedi.Matrix.Client.Ephemeral`; who is typing is kept in memory only.
      A user's devices are their sign-ins (`SukhiFedi.Matrix.Client.Devices`).
      Room aliases and the room directory are `SukhiFedi.Matrix.Client.Directory`.

  Every other `/_matrix/*` path gets what the spec says for an endpoint a
  server does not implement (404 `M_UNRECOGNIZED`).

  Runs the sara rules as a shadow (`SukhiFedi.Matrix.Rules.Sara`) when
  `MATRIX_SARA_BIN` names the binary.

  Off unless `/etc/sukhi/instance.json` says `"addons": {"matrix": true}`
  (`SukhiFedi.Addon.Registry`): `ENABLED_ADDONS=all` does not turn it on, because
  the ids it will mint carry a server name that can never change afterwards.
  """

  use SukhiFedi.Addon, id: :matrix

  @impl true
  def supervision_children do
    sara = if SukhiFedi.Matrix.Rules.Sara.bin(), do: [SukhiFedi.Matrix.Rules.Sara], else: []
    sara ++ SukhiFedi.Matrix.Room.children()
  end
end
