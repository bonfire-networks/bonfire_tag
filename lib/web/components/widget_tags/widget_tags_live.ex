defmodule Bonfire.Tag.Web.WidgetTagsLive do
  use Bonfire.UI.Common.Web, :stateless_component

  declare_widget(l("Popular topics"),
    id: :popular_topics,
    width: :narrow,
    skeleton: :chips,
    description: l("Hashtags in use"),
    empty_note: l("Shows once people use hashtags")
  )

  Settings.declare_settings_category(:trending,
    name: l("Trending topics"),
    description: l("Whether the trending topics widget shows, and how it picks them"),
    parent: :content,
    order: 4
  )

  # read in this component's template, so declared here; defaults in `config/bonfire_ui_common.exs` (`show_trending_tags`)
  Settings.declare_key([:ui, :show_trending_tags, :disabled],
    category: :trending,
    name: l("Hide trending topics"),
    description: l("Do not show a list of trending tags or groups"),
    scopes: [:user, :instance],
    type: :boolean
  )

  Settings.declare_key([:ui, :show_trending_tags, :for_last_x_days],
    category: :trending,
    name: l("How many days of activity to include when calculating trending topics"),
    scopes: [:user, :instance],
    type: :integer,
    # 0 or less leaves the query nothing to count
    min: 1
  )

  Settings.declare_key([:ui, :show_trending_tags, :limit],
    category: :trending,
    name: l("How many trending topics to show"),
    scopes: [:user, :instance],
    type: :integer,
    min: 1
  )

  alias Bonfire.Tag
  alias Bonfire.Common.Vocabulary
  prop widget_title, :string, default: nil
  prop always_show_reset_btn, :boolean, default: false

  def handle_event(
        "reset_trending",
        %{"for_last_x_days" => for_last_x_days, "limit" => limit},
        socket
      ) do
    # the values come from the browser, so anything but a positive whole number is ignored
    with days when is_integer(days) <- Types.maybe_to_pos_integer(for_last_x_days),
         limit when is_integer(limit) <- Types.maybe_to_pos_integer(limit) do
      Tag.list_trending(days, limit, cache: :reset)
    end

    {:noreply,
     socket
     #  TODO: how to update them without reloading or making this a stateful component
     |> assign_flash(
       :info,
       l("Trending tags have been reset.") <>
         " " <> l("You need to reload to see updates, if any.")
     )}
  end
end
