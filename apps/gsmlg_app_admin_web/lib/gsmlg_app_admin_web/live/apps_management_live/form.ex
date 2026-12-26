defmodule GsmlgAppAdminWeb.AppsManagementLive.Form do
  @moduledoc """
  LiveView for creating and editing apps.

  Provides a form with:
  - Basic app details (name, label, descriptions)
  - Platform selection (multi-select)
  - Category selection
  - Store links management (add/remove)
  """

  use GsmlgAppAdminWeb, :live_view

  alias GsmlgAppAdmin.Apps
  alias GsmlgAppAdmin.Apps.App

  @platforms [
    {"iOS", :ios},
    {"Android", :android},
    {"macOS", :macos},
    {"Windows", :windows},
    {"Linux", :linux}
  ]

  @categories [
    {"Network", :network},
    {"Utility", :utility},
    {"Development", :development}
  ]

  @store_types [
    {"App Store", :appstore},
    {"Play Store", :playstore},
    {"F-Droid", :fdroid},
    {"Other", :other}
  ]

  @impl true
  def mount(params, _session, socket) do
    socket = assign(socket, :store_link_error, nil)
    {:ok, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :new, _params) do
    app = %App{}
    form = AshPhoenix.Form.for_create(App, :create, as: "app")

    socket
    |> assign(:page_title, "New App")
    |> assign(:app, app)
    |> assign(:form, to_form(form))
    |> assign(:platforms, @platforms)
    |> assign(:categories, @categories)
    |> assign(:store_types, @store_types)
    |> assign(:selected_platforms, [])
    |> assign(:store_links, [])
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    app = Apps.get_app_with_store_links!(id)
    form = AshPhoenix.Form.for_update(app, :update, as: "app")

    selected_platforms =
      if app.platforms, do: app.platforms, else: []

    store_links = Enum.map(app.store_links, &Map.take(&1, [:store_type, :url]))

    socket
    |> assign(:page_title, "Edit App")
    |> assign(:app, app)
    |> assign(:form, to_form(form))
    |> assign(:platforms, @platforms)
    |> assign(:categories, @categories)
    |> assign(:store_types, @store_types)
    |> assign(:selected_platforms, selected_platforms)
    |> assign(:store_links, store_links)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full bg-surface px-4 py-6 text-on-surface sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl">
        <div class="mb-6 flex items-center gap-4">
          <.link
            navigate={~p"/apps"}
            class="btn btn-ghost btn-sm text-on-surface-variant hover:text-primary"
            aria-label="Back to apps"
          >
            <.dm_mdi name="arrow-left" class="w-4 h-4" />
          </.link>
          <h1 class="text-3xl font-semibold leading-8 text-on-surface">{@page_title}</h1>
        </div>

        <div class="rounded-lg border border-outline-variant bg-surface-container shadow-sm">
          <div class="p-4 sm:p-6">
            <.form for={@form} id="app-form" phx-change="validate" phx-submit="save">
              <div class="space-y-4">
                <div class="form-control">
                  <label class="label" for="app-name">
                    <span class="label-text font-semibold text-on-surface">Name *</span>
                  </label>
                  <input
                    id="app-name"
                    type="text"
                    name={@form[:name].name}
                    value={@form[:name].value}
                    placeholder="My App"
                    class={"input input-bordered w-full #{if @form[:name].errors != [], do: "input-error"}"}
                    required
                    maxlength="100"
                  />
                  <%= if @form[:name].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:name].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <label class="label" for="app-label">
                    <span class="label-text font-semibold text-on-surface">Label *</span>
                  </label>
                  <input
                    id="app-label"
                    type="text"
                    name={@form[:label].name}
                    value={@form[:label].value}
                    placeholder="my_app"
                    class={"input input-bordered w-full #{if @form[:label].errors != [], do: "input-error"}"}
                    required
                    maxlength="50"
                    pattern="[a-z0-9_]+"
                    aria-describedby="app-label-helper"
                  />
                  <p id="app-label-helper" class="mt-1 text-xs text-on-surface-variant">
                    URL-friendly identifier (lowercase letters, numbers, underscores only)
                  </p>
                  <%= if @form[:label].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:label].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <label class="label" for="app-short-description">
                    <span class="label-text font-semibold text-on-surface">Short Description *</span>
                  </label>
                  <input
                    id="app-short-description"
                    type="text"
                    name={@form[:short_description].name}
                    value={@form[:short_description].value}
                    placeholder="Brief tagline for the app"
                    class={"input input-bordered w-full #{if @form[:short_description].errors != [], do: "input-error"}"}
                    required
                    maxlength="200"
                  />
                  <%= if @form[:short_description].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:short_description].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <label class="label" for="app-long-description">
                    <span class="label-text font-semibold text-on-surface">Long Description</span>
                  </label>
                  <textarea
                    id="app-long-description"
                    name={@form[:long_description].name}
                    placeholder="Detailed description of the app"
                    class="textarea textarea-bordered w-full"
                    rows="3"
                  >{@form[:long_description].value}</textarea>
                </div>

                <div class="form-control">
                  <label class="label" for="app-icon-path">
                    <span class="label-text font-semibold text-on-surface">Icon Path *</span>
                  </label>
                  <input
                    id="app-icon-path"
                    type="text"
                    name={@form[:icon_path].name}
                    value={@form[:icon_path].value}
                    placeholder="/images/icons/app.png"
                    class={"input input-bordered w-full #{if @form[:icon_path].errors != [], do: "input-error"}"}
                    required
                    aria-describedby="app-icon-path-helper"
                  />
                  <p id="app-icon-path-helper" class="mt-1 text-xs text-on-surface-variant">
                    Path to the icon image file
                  </p>
                  <%= if @form[:icon_path].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:icon_path].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <span class="label">
                    <span class="label-text font-semibold text-on-surface">Platforms *</span>
                  </span>
                  <div class="flex flex-wrap gap-3" role="group" aria-label="Platforms">
                    <%= for {label, value} <- @platforms do %>
                      <label class="label cursor-pointer gap-2">
                        <input
                          type="checkbox"
                          name="app[platforms][]"
                          value={value}
                          checked={value in @selected_platforms}
                          class="checkbox checkbox-sm checkbox-primary"
                        />
                        <span class="label-text text-on-surface">{label}</span>
                      </label>
                    <% end %>
                  </div>
                  <%= if @form[:platforms].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:platforms].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <label class="label" for="app-category">
                    <span class="label-text font-semibold text-on-surface">Category *</span>
                  </label>
                  <select
                    id="app-category"
                    name={@form[:category].name}
                    class={"select select-bordered w-full #{if @form[:category].errors != [], do: "select-error"}"}
                    required
                  >
                    <option value="" disabled selected={is_nil(@form[:category].value)}>
                      Select a category
                    </option>
                    <%= for {label, value} <- @categories do %>
                      <option value={value} selected={@form[:category].value == value}>
                        {label}
                      </option>
                    <% end %>
                  </select>
                  <%= if @form[:category].errors != [] do %>
                    <label class="label">
                      <span class="label-text-alt text-error">
                        {format_errors(@form[:category].errors)}
                      </span>
                    </label>
                  <% end %>
                </div>

                <div class="form-control">
                  <label class="label" for="app-display-order">
                    <span class="label-text font-semibold text-on-surface">Display Order</span>
                  </label>
                  <input
                    id="app-display-order"
                    type="number"
                    name={@form[:display_order].name}
                    value={@form[:display_order].value || 0}
                    class="input input-bordered w-full"
                    min="0"
                    aria-describedby="app-display-order-helper"
                  />
                  <p id="app-display-order-helper" class="mt-1 text-xs text-on-surface-variant">
                    Lower numbers appear first
                  </p>
                </div>

                <div class="divider">Store Links</div>

                <p :if={@store_link_error} id="store-link-error" role="alert" class="text-error">
                  {@store_link_error}
                </p>

                <div class="space-y-3">
                  <%= for {link, index} <- Enum.with_index(@store_links) do %>
                    <div class="flex flex-col gap-2 sm:flex-row sm:items-start">
                      <label for={"store-link-type-#{index}"} class="sr-only">Store type</label>
                      <select
                        id={"store-link-type-#{index}"}
                        name={"store_links[#{index}][store_type]"}
                        class="select select-bordered select-sm flex-shrink-0 w-32"
                      >
                        <%= for {label, value} <- @store_types do %>
                          <option value={value} selected={link.store_type == value}>
                            {label}
                          </option>
                        <% end %>
                      </select>
                      <label for={"store-link-url-#{index}"} class="sr-only">Store link URL</label>
                      <input
                        id={"store-link-url-#{index}"}
                        type="url"
                        name={"store_links[#{index}][url]"}
                        value={link.url}
                        placeholder="https://..."
                        class="input input-bordered input-sm flex-1"
                        required
                      />
                      <button
                        type="button"
                        phx-click="remove_store_link"
                        phx-value-index={index}
                        class="btn btn-ghost btn-sm text-error"
                        aria-label={"Remove store link #{index + 1}"}
                      >
                        <.dm_mdi name="close" class="w-4 h-4" />
                      </button>
                    </div>
                  <% end %>
                  <button
                    type="button"
                    phx-click="add_store_link"
                    class="btn btn-outline btn-sm"
                  >
                    <.dm_mdi name="plus" class="w-4 h-4 mr-1" /> Add Store Link
                  </button>
                </div>
              </div>

              <div class="mt-6 flex justify-end gap-3 border-t border-outline-variant pt-4">
                <.link navigate={~p"/apps"} class="btn btn-ghost">Cancel</.link>
                <button type="submit" class="btn btn-primary" phx-disable-with="Saving...">
                  {if @live_action == :new, do: "Create App", else: "Update App"}
                </button>
              </div>
            </.form>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("validate", %{"app" => app_params} = params, socket) do
    platforms = get_platforms_from_params(params)

    form =
      socket.assigns.form.source
      |> AshPhoenix.Form.validate(Map.put(app_params, "platforms", platforms))
      |> to_form()

    {:noreply,
     socket
     |> assign(:form, form)
     |> assign(:selected_platforms, platforms)
     |> assign_store_links(params)}
  end

  @impl true
  def handle_event("add_store_link", _params, socket) do
    new_link = %{store_type: :appstore, url: ""}

    {:noreply, assign(socket, :store_links, socket.assigns.store_links ++ [new_link])}
  end

  @impl true
  def handle_event("remove_store_link", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    store_links = List.delete_at(socket.assigns.store_links, index)
    {:noreply, assign(socket, store_links: store_links, store_link_error: nil)}
  end

  @impl true
  def handle_event("save", %{"app" => app_params} = params, socket) do
    platforms = get_platforms_from_params(params)

    app_params =
      app_params
      |> Map.put("platforms", platforms)
      |> maybe_set_display_order(socket)

    socket =
      socket
      |> assign(:selected_platforms, platforms)
      |> assign_store_links(params)

    if socket.assigns.store_link_error do
      {:noreply, socket}
    else
      save_app(socket, app_params)
    end
  end

  defp save_app(socket, app_params) do
    form = socket.assigns.form.source

    save_app = fn ->
      AshPhoenix.Form.submit(form, params: app_params, action_opts: [return_notifications?: true])
    end

    case Apps.save_with_store_links(save_app, socket.assigns.store_links) do
      {:ok, _app} ->
        message =
          if socket.assigns.live_action == :new,
            do: "App created successfully",
            else: "App updated successfully"

        {:noreply, socket |> put_flash(:info, message) |> push_navigate(to: ~p"/apps")}

      {:error, %AshPhoenix.Form{} = invalid_form} ->
        {:noreply, assign(socket, :form, to_form(invalid_form))}

      # Ash may roll back the enclosing transaction directly on a database constraint.
      {:error, %Ash.Changeset{resource: App, errors: errors}} ->
        form = AshPhoenix.Form.validate(form, app_params)
        invalid_form = Enum.reduce(errors, form, &AshPhoenix.Form.add_error(&2, &1))
        {:noreply, assign(socket, :form, to_form(invalid_form))}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           form: to_form(AshPhoenix.Form.validate(form, app_params)),
           store_link_error: link_error(reason)
         )}
    end
  end

  defp link_error({:store_link, index, %Ash.Error.Invalid{}}) do
    "Store link #{index + 1} is invalid. Choose a store and enter an http:// or https:// URL."
  end

  defp link_error(_reason) do
    "Could not save the app and its store links. No changes were saved."
  end

  defp get_platforms_from_params(params) do
    case params do
      %{"app" => %{"platforms" => platforms}} when is_list(platforms) ->
        valid = ~w(ios android macos windows linux)

        platforms
        |> Enum.filter(&(&1 in valid))
        |> Enum.map(&String.to_existing_atom/1)

      _ ->
        []
    end
  end

  defp assign_store_links(socket, %{"store_links" => links}) do
    if is_map(links) and Enum.all?(links, &valid_link_row?/1) do
      store_links =
        links
        |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
        |> Enum.map(fn {_, row} ->
          type =
            Enum.find_value(@store_types, fn {_label, value} ->
              if to_string(value) == row["store_type"], do: value
            end)

          %{store_type: type, url: row["url"]}
        end)

      assign(socket, store_links: store_links, store_link_error: nil)
    else
      assign(socket, :store_link_error, "Invalid store link data. No changes were saved.")
    end
  end

  # Removing the last row already cleared the assign via remove_store_link.
  defp assign_store_links(socket, _params), do: assign(socket, :store_link_error, nil)

  defp valid_link_row?({index, %{"store_type" => type, "url" => url}}) do
    is_binary(index) and String.match?(index, ~r/^[0-9]+\z/) and is_binary(type) and
      is_binary(url)
  end

  defp valid_link_row?(_row), do: false

  defp maybe_set_display_order(params, socket) do
    if socket.assigns.live_action == :new &&
         (is_nil(params["display_order"]) || params["display_order"] == "") do
      Map.put(params, "display_order", Apps.next_display_order())
    else
      params
    end
  end

  defp format_errors(errors) do
    Enum.map_join(errors, ", ", fn {msg, _} -> msg end)
  end
end
