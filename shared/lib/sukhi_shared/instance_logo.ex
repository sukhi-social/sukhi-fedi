# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.InstanceLogo do
  @moduledoc """
  インスタンスのロゴ(インスタンス設定の `site_logo`)の読み方を決める一箇所。

  値は `https://…` の絶対 URL か、`/…` のパス。連合先はそのまま開くので、
  どちらも絶対 URL にして返す。ほかの書きかた(空、`//host`、`javascript:` …)は
  無かったことにして、同梱の `/favicon.png`(「好」)に戻す ── 設定の書きまちがいで
  ロゴが消えたり、変な行き先を指したりしないため。
  """

  @default_path "/favicon.png"

  @doc "ロゴを、連合先がそのまま開ける絶対 URL にして返す。"
  @spec url(String.t(), String.t() | nil) :: String.t()
  def url(domain, raw) when is_binary(domain) do
    case normalize(raw) do
      "/" <> _ = path -> "#{scheme(domain)}://#{domain}#{path}"
      "https://" <> _ = abs -> abs
      nil -> "#{scheme(domain)}://#{domain}#{@default_path}"
    end
  end

  @doc "設定値を `/…` か `https://…` に整える。使えないものは nil。"
  @spec normalize(String.t() | nil) :: String.t() | nil
  def normalize(raw) when is_binary(raw) do
    raw = String.trim(raw)

    cond do
      String.starts_with?(raw, "//") -> nil
      String.starts_with?(raw, "/") -> raw
      match?(%URI{scheme: "https", host: h} when is_binary(h) and h != "", URI.parse(raw)) -> raw
      true -> nil
    end
  end

  def normalize(_), do: nil

  defp scheme("localhost" <> _), do: "http"
  defp scheme(_), do: "https"
end
