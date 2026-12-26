defmodule GsmlgAppWeb.AppsSupportHTML do
  use GsmlgAppWeb, :html
  use Gettext, backend: GsmlgAppWeb.Gettext

  @labels Path.wildcard(Path.join(__DIR__, "apps_support_html/*.html.heex"))
          |> Enum.map(&Path.basename(&1, ".html.heex"))

  @doc "Whether the app has a dedicated support page."
  @spec available?(String.t()) :: boolean()
  def available?(label), do: label in @labels

  embed_templates("apps_support_html/*")
end
