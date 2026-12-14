# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Addons.Matrix do
  @moduledoc """
  Matrix, inside sukhi: a small homeserver as an addon, built from Polyjuice's
  parts with the room rules written in sara (docs/MATRIX_TACCHAKA_PLAN.ja.md for
  what and why, docs/MATRIX_POLYJUICE_PLAN.ja.md for how and in which order).

  Stage 0 — nothing is served yet. What exists:

    * the door: every `/_matrix/*` request reaches `SukhiFedi.Matrix.Plug`,
      which answers what the spec says for an endpoint a server does not
      implement (404 `M_UNRECOGNIZED`);
    * the parts: `polyjuice_util` (canonical JSON, ed25519, hashes, redaction,
      the auth rules of room versions 1–12) is a dependency;
    * the rules: sara/matrix, compiled to C (sara/matrix/runtime/gen/serve.c).

  Off unless `/etc/sukhi/instance.json` says `"addons": {"matrix": true}`
  (`SukhiFedi.Addon.Registry`): `ENABLED_ADDONS=all` does not turn it on, because
  the ids it will mint carry a server name that can never change afterwards.
  """

  use SukhiFedi.Addon, id: :matrix
end
