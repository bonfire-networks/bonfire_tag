# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Tag do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Arrows
  import Untangle
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  # alias Bonfire.Common.Types

  # warning: do not move after we alias Needle
  alias Needle.Pointer
  # warning: do not move before we alias Pointer
  alias Bonfire.Common.Needles
  # alias Bonfire.Me.Characters
  alias Bonfire.Tag.Queries

  alias Bonfire.Tag.Tagged
  alias Bonfire.Tag.Hashtag

  # import Bonfire.Common.Config, only: [repo: 0]
  # alias Ecto.Changeset
  # alias Needle.Changesets

  @behaviour Bonfire.Common.SchemaModule
  def context_module, do: Bonfire.Tag
  def query_module, do: Bonfire.Tag.Queries

  @doc """
  Retrieves a single tag by arbitrary filters.
  Used by:
  * GraphQL Item queries
  * ActivityPub integration
  * Various parts of the codebase that need to query for tags (inc. tests)
  """
  def one(filters, opts \\ []),
    do: repo().single(Queries.query(e(opts, :pointable, Pointer), filters))

  def get(id, opts \\ []) do
    if is_uid?(id),
      do: one([id: id], opts),
      else: one([username: id], opts)

    # else: maybe_apply(Characters, :by_username, id) <~> one(username: id)
    # TODO: lookup Peered with canonical_uri if id is a URL
  end

  def get_hashtag(name) do
    Hashtag.normalize_name(name)
    |> do_get_hashtag()
  end

  def find(id, types \\ nil) do
    if is_uid?(id),
      do: one(id: id, type: types),
      # TODO: lookup Peered with canonical_uri if id is a URL
      else: many(autocomplete: id, type: types)
  end

  @doc """
  Retrieves a list of tags by arbitrary filters.
  Used by:
  * Various parts of the codebase that need to query for tags (inc. tests)
  """
  def many(filters \\ [], opts \\ []),
    do: {:ok, repo().many(Queries.query(e(opts, :pointable, Pointer), filters))}

  defp do_get_hashtag(name) do
    repo().single(
      Hashtag
      |> proload(:named)
      |> where([named: named], named.name == ^name)
    )
  end

  def search_hashtag(text, opts \\ [])

  def search_hashtag(text, opts) do
    text
    |> search_hashtag_query(opts)
    |> then(&if(limit = opts[:limit], do: limit(&1, ^limit), else: &1))
    |> repo().many()
  end

  def search_hashtag_query(text, opts) do
    text = Hashtag.normalize_name(text)

    (opts[:query] || Hashtag)
    |> proload([:named])
    |> or_where(
      [named: n],
      ilike(n.name, ^"#{text}%") or ilike(n.name, ^"_#{text}%")
    )
    |> prepend_order_by([named: n], [
      {:desc, fragment("? % ?", ^text, n.name)}
    ])
  end

  def get_or_create_hashtag(name) do
    name = Hashtag.normalize_name(name)

    case do_get_hashtag(name) do
      {:ok, hashtag} ->
        {:ok, hashtag}

      {:error, :not_found} ->
        Hashtag.changeset(%{named: %{name: name}})
        |> repo().insert(
          # on_conflict: [set: [name: Needle.Changesets.get_field(changeset, :name)]],
          # conflict_target: :name,
          returning: true
        )
        |> tap(fn
          {:ok, hashtag} -> maybe_index_hashtag(hashtag)
          _ -> nil
        end)
    end
  end

  @doc "The document a hashtag is indexed as: its name, under its own index type."
  def hashtag_indexing_object_format(%{id: id} = hashtag) do
    %{
      "id" => id,
      "index_type" => Types.module_to_str(Hashtag),
      "tags" => [e(repo().maybe_preload(hashtag, :named), :named, :name, nil)]
    }
  end

  @doc "Puts a hashtag in the public search index, as anyone may see a hashtag's name."
  def maybe_index_hashtag(%{id: _} = hashtag) do
    maybe_apply(Bonfire.Search, :maybe_index, [
      hashtag_indexing_object_format(hashtag),
      :public,
      []
    ])
  end

  def maybe_index_hashtag(_), do: nil

  @doc """
  The `Hashtag`s for an incoming AS2 `tag` list, keyed by the href (or the name, where the sender gave no href) that they appear as in the content.

  Keyed rather than a plain list because a body's anchors are rewritten to point at the local hashtag, which needs matching back by the URL the sender used. Callers that only want to attach the tags can take `Map.values/1`.
  """
  def ap_receive_hashtags(tags) do
    for %{"type" => "Hashtag", "name" => name} = tag <- List.wrap(tags) do
      with {:ok, hashtag} <- get_or_create_hashtag(name) do
        {String.downcase(tag["href"] || name), hashtag}
      else
        none ->
          warn(none, "could not create Hashtag for #{tag["name"]}")
          nil
      end
    end
    |> filter_empty([])
    |> Map.new()
  end

  # 1 hour # NOTE: these are just defaults but the UI checks for overrides in settings
  @default_cache_ttl 1_000 * 60 * 60
  @default_in_last_x_days 30
  @default_limit 10

  @doc """
  Lists trending tags (cached). Pass the standard `:cache` opt to control caching —
  `cache: :refresh` busts + recomputes (what the widget's refresh button calls),
  `cache: :reset` clears, `cache: false` bypasses.
  """
  def list_trending(
        in_last_x_days \\ @default_in_last_x_days,
        limit \\ @default_limit,
        opts \\ []
      ) do
    Cache.maybe_apply_cached(
      &list_trending_without_cache/2,
      [in_last_x_days || @default_in_last_x_days, limit || @default_limit],
      Keyword.put_new(opts, :expire, @default_cache_ttl)
    )
  end

  def list_trending_without_cache(
        in_last_x_days \\ @default_in_last_x_days,
        limit \\ @default_limit
      ) do
    only_table_types =
      Bonfire.Common.Config.get(
        [Bonfire.Tag, :trending, :only_table_types],
        [Bonfire.Tag.Hashtag],
        name: l("Trending Tags"),
        description: l("Set object types to include.")
      )

    exclude_object_types =
      Bonfire.Common.Config.get(
        [Bonfire.Tag, :trending, :exclude_object_types],
        [Bonfire.Data.Identity.User],
        name: l("Trending Tags"),
        description: l("Set object types to exclude.")
      )

    exclude_ids =
      Bonfire.Common.Config.get(
        [Bonfire.Tag, :trending, :exclude_object_ids],
        maybe_apply(Bonfire.Label.ContentLabels, :built_in_ids, [], fallback_return: []),
        name: l("Trending Tags"),
        description: l("Set object IDs to exclude.")
      )

    opts = [
      only_table_ids: Enum.map(only_table_types, & &1.__pointers__(:table_id)),
      exclude_table_ids: Enum.map(exclude_object_types, & &1.__pointers__(:table_id)),
      exclude_ids: exclude_ids,
      limit: limit || @default_limit
    ]

    # |> debug()

    DateTime.now!("Etc/UTC")
    |> DateTime.add(-(in_last_x_days || @default_in_last_x_days) * 24 * 60 * 60, :second)
    |> Queries.list_trending(opts)
    |> repo().all()
    |> Enum.map(fn tag -> struct(Tagged, tag) end)
    |> repo().maybe_preload(tag: [:profile, :character, :named])
    |> repo().maybe_preload(:tag, skip_boundary_check: true)

    # |> debug
  end

  @doc """
  Try to find one (best-match) tag
  """
  def maybe_find_tag(current_user, id_or_username_or_url, types \\ nil)

  def maybe_find_tag(current_user, id_or_username_or_url, _types)
      when is_binary(id_or_username_or_url) do
    debug(id_or_username_or_url)
    # check if tag already exists
    get(id_or_username_or_url)
    <~> if is_uid?(id_or_username_or_url) do
      debug("try by ID")

      Needles.one(id_or_username_or_url,
        current_user: current_user,
        skip_boundary_check: true
      )
    else
      # only attempt remote lookup for federated references (user@domain or URLs)
      if String.contains?(id_or_username_or_url, "@") or
           String.starts_with?(id_or_username_or_url, "http") do
        debug("try get_by_url_ap_id_or_username")

        with adapter_utils when not is_nil(adapter_utils) <-
               maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
             {:ok, federated_object_or_character} <-
               adapter_utils.get_by_url_ap_id_or_username(id_or_username_or_url) do
          debug("federated_object_or_character: #{inspect(federated_object_or_character)}")

          {:ok, federated_object_or_character}
        else
          _ ->
            error("no such federated remote tag found")
            nil
        end
      end
    end
  end

  def maybe_find_tag(_, _, _), do: nil

  @doc """
  Search / autocomplete for tags by name
  """
  def maybe_find_tags(current_user, id_or_username_or_url, types \\ nil)
      when is_binary(id_or_username_or_url) do
    debug(id_or_username_or_url)

    find(id_or_username_or_url, types)
    # if couldn't find, try lookup one
    <~> [maybe_find_tag(current_user, id_or_username_or_url, types)]
  end

  @doc """
  Lookup a single for a tag by its name/username
  """
  def maybe_lookup_tag(id_or_username_or_url, _prefix \\ "@")
      when is_binary(id_or_username_or_url) do
    with {:ok, tag_object} <- maybe_find_tag(nil, id_or_username_or_url) do
      # consumers (e.g. the mention linkifier) generate the tag's canonical URL, which needs the actor type + locality preloaded at the source; superset across possible tag types (users, categories, characters...), fitted per schema via `prune: true`
      {:ok,
       repo().maybe_preload(tag_object, [:shared_user, :peered, :character, created: [:peered]],
         prune: true
       )}
    end
  end

  def maybe_taxonomy_tag(user, id) do
    if taxonomy_tags = maybe_module(Bonfire.TaxonomySeeder.TaxonomyTags) do
      taxonomy_tags.maybe_make_category(user, id)
    end
  end

  ### Functions for tagging things ###

  def get_mentions_from_changeset(%{changes: %{post_content: %{changes: %{mentions: mentions}}}}),
    do: mentions || []

  def get_mentions_from_changeset(_), do: []

  def get_hashtags_from_changeset(changeset),
    do: e(changeset, :changes, :post_content, :changes, :hashtags, [])

  def format_tag(%{} = obj), do: obj

  def format_tag(id) when is_binary(id) do
    if Types.is_uid?(id), do: %{tag_id: id}
  end

  def format_tag(other) do
    warn(other, "unsupported")
    nil
  end

  def format_tags(tags) do
    Enum.map(tags, &format_tag/1)
    |> filter_empty([])
    |> Enums.uniq_by_id()
  end

  @doc "For using on changesets (eg in epics)"
  def cast(changeset, attrs, creator, opts \\ []) do
    # with true <- module_enabled?(Bonfire.Tag, creator),
    # tag any mentions that were found in the text and injected into the changeset by PostContents (NOTE: this doesn't necessarily mean they should be included in boundaries or notified)
    # tag any hashtags that were found in the text and injected into the changeset by PostContents
    # TODO: what fields to look for should be defined by the caller ^
    # always apply tree parent even when there are no tags (eg. posting in a group with no @mentions)
    changeset = maybe_put_tree_parent(changeset, opts[:put_tree_parent], creator)

    with tags when is_list(tags) and length(tags) > 0 <-
           (get_mentions_from_changeset(changeset) ++
              get_hashtags_from_changeset(changeset) ++
              e(attrs, :tags, []))
           |> format_tags()
           |> debug(label: "cast tags") do
      changeset
      |> Changeset.cast(%{tagged: tags}, [])
      |> debug("before cast assoc")
      |> Changeset.cast_assoc(:tagged, with: &Bonfire.Tag.Tagged.changeset/2)
      |> debug("changeset with :tagged")
    else
      _ ->
        debug("not casting any tags")
        changeset
    end
  end

  def maybe_update_tags(creator, object, attrs, opts \\ []) do
    # Use the already prepared hashtags, mentions, and quote tags from attrs
    new_hashtags = Map.get(attrs, :hashtags, %{}) |> Map.values()
    new_mentions = Map.get(attrs, :mentions, %{}) |> Map.values()
    # Include quote tags so they aren't removed during Update processing
    extra_tags = Map.get(attrs, :tags, []) |> List.wrap()
    all_new_tags = new_hashtags ++ new_mentions ++ extra_tags

    # Compare with current tags to find what needs to be added/removed
    current_tag_ids = (object.tags || []) |> Enums.ids() |> MapSet.new()
    new_tag_ids = all_new_tags |> Enums.ids() |> MapSet.new()

    if not MapSet.equal?(current_tag_ids, new_tag_ids) do
      # Find tags to remove and tags to add
      tags_to_remove_ids = MapSet.difference(current_tag_ids, new_tag_ids)
      tags_to_add_ids = MapSet.difference(new_tag_ids, current_tag_ids)

      # Remove tags that are no longer present
      if not Enum.empty?(tags_to_remove_ids) do
        Tagged.thing_tags_remove(object, MapSet.to_list(tags_to_remove_ids))
      end

      # Add only the new tags (we already have them in all_new_tags)
      if not Enum.empty?(tags_to_add_ids) do
        tags_to_add = all_new_tags |> Enum.filter(&(Enums.id(&1) in tags_to_add_ids))
        tag_something(creator, object, tags_to_add, true, opts)
        # Bonfire.Tag.Tagged.thing_tags_insert(object, tags_to_add)
      end
    end || {:ok, object}
  end

  def maybe_put_tree_parent(changeset, category, creator)
      when is_map(category) or is_binary(category) do
    custodian =
      e(category, :tree, :custodian, nil) ||
        e(category, :tree, :custodian_id, nil) || creator

    with {:error, _} <-
           Utils.maybe_apply(
             Bonfire.Classify.Tree,
             :put_tree,
             [
               changeset,
               custodian,
               category
             ],
             custodian
           ) do
      changeset
    end
  end

  def maybe_put_tree_parent(changeset, _, _), do: changeset

  @doc """
  Maybe tag something
  """
  def maybe_tag(user, thing, tags \\ nil, boost_category_mentions? \\ true, opts \\ [])

  def maybe_tag(user, thing, %{tags: tags}, boost_category_mentions?, opts),
    do: maybe_tag(user, thing, tags, boost_category_mentions?, opts)

  def maybe_tag(user, thing, %{tag: tag}, boost_category_mentions?, opts),
    do: maybe_tag(user, thing, tag, boost_category_mentions?, opts)

  def maybe_tag(user, thing, tags, boost_category_mentions?, opts) when is_list(tags),
    do: tag_something(user, thing, tags, boost_category_mentions?, opts)

  def maybe_tag(user, thing, %{__struct__: _} = tag, boost_category_mentions?, opts),
    do: tag_something(user, thing, tag, boost_category_mentions?, opts)

  def maybe_tag(user, thing, tag_string, boost_category_mentions?, opts)
      when is_binary(tag_string) do
    String.split(tag_string, ",")
    |> tag_something(user, thing, ..., boost_category_mentions?, opts)
  end

  # def maybe_tag(user, thing, text, boost_category_mentions?) when is_binary(text) do
  #   tags = if text != "", do: Bonfire.Tag.Autocomplete.find_all_tags(text) |> debug # TODO, switch to TextContent.Process?
  #   if is_map(tags) or (is_list(tags) and tags != []) do
  #     maybe_tag(user, thing, tags, boost_category_mentions?)
  #   else
  #     debug("Bonfire.Tag - no matches in '#{text}'")
  #     {:ok, thing}
  #   end
  # end
  # otherwise maybe we have tagnames inline in the text assocs of the object?
  def maybe_tag(user, obj, _, boost_category_mentions?, opts),
    do:
      maybe_tag(
        user,
        obj,
        Bonfire.Common.Utils.maybe_apply(Bonfire.Social.PostContents, :all_text_content, [obj]),
        boost_category_mentions?,
        opts
      )

  # def maybe_tag(_user, thing, _maybe_tags, boost_category_mentions?) do
  #   #debug(maybe_tags: maybe_tags)
  #   {:ok, thing}
  # end

  @doc """
  Boosts a thing into the feed of each category it is already tagged with, as far as the user may `:tag` those categories.

  It is the boost half of `tag_something/4`, for a thing that was tagged as it was made, so the tag rows are not written again.

  Pass the incoming AP object it was made from as `ap_object:`, and that is linked to the thing first. The boost federates an `Announce` that is resolved through the AP object, and boosting before the link relays nothing (see `Bonfire.Federate.ActivityPub.Incoming.link_and_tag/5`).
  """
  def maybe_boost_tagged(user, thing, opts \\ []) do
    tags = thing |> repo().maybe_preload(:tags) |> e(:tags, [])

    if tags != [] and module_enabled?(Bonfire.Social.Tags, user) do
      if opts[:ap_object] do
        Bonfire.Common.Utils.maybe_apply(
          Bonfire.Federate.ActivityPub.Incoming,
          :link_ap_object,
          [opts[:ap_object], Enums.id(thing)],
          fallback_return: nil
        )
      end

      Bonfire.Common.Utils.maybe_apply(Bonfire.Social.Tags, :maybe_auto_boost, [
        user,
        tags,
        thing
      ])
    end

    {:ok, thing}
  end

  @doc """
  tag existing thing with one or multiple Tags, Needle, or anything that can be made into a tag, if the user may `:tag` the thing (or made it).

  Pass `skip_boundary_check: true` in `opts` for callers that have checked already (federation, imports, labelling). A fourth argument of `:skip_boundary_check` does so too.
  """
  # def tag_something(user, thing, tags) when is_struct(thing) do
  #   with {:ok, tagged} <- do_tag_thing(user, thing, tags) do
  #     {:ok, Map.put(thing, :tags, Map.get(tagged, :tags, []))}
  #   end
  # end
  def tag_something(user, thing, tags, boost_or_label_category_tags? \\ true, opts \\ []) do
    boundaries = maybe_module(Bonfire.Boundaries)

    if boost_or_label_category_tags? == :skip_boundary_check or
         Keyword.get(opts, :skip_boundary_check) == true or
         (not is_nil(user) and not is_nil(boundaries) and
            boundaries.can?(user, :tag, thing, Keyword.take(opts, [:skip_boundary_check])) ==
              true) do
      do_tag_something(user, thing, tags, boost_or_label_category_tags?)
    else
      error(thing, "No permission to tag this")
      {:error, :not_permitted}
    end
  end

  # for internal use, please call `tag_something/5` which checks for permission
  def do_tag_something(user, thing, tags, boost_or_label_category_tags?) do
    with {:ok, thing} <- do_tag_thing(user, thing, tags) do
      if boost_or_label_category_tags? &&
           module_enabled?(Bonfire.Social.Tags, user) do
        tags = e(thing, :tags, nil) || tags

        debug(tags, "Bonfire.Tag: try to boost mentions to the category's feed, as permitted")

        if boost_or_label_category_tags? == :skip_boundary_check do
          Bonfire.Common.Utils.maybe_apply(Bonfire.Social.Tags, :auto_boost, [tags, thing])
        else
          Bonfire.Common.Utils.maybe_apply(Bonfire.Social.Tags, :maybe_auto_boost, [
            user,
            tags,
            thing
          ])
        end
      end

      {:ok, thing}
    end
  end

  # doc """ Add tag(s) to a pointable thing. Will replace any existing tags. """
  defp do_tag_thing(user, thing, tags) when is_list(tags) do
    pointer =
      thing
      # |> debug("thing")
      |> thing_to_pointer()
      |> debug("thing pointer")

    if pointer do
      tags =
        Enum.map(tags, &resolve_tag(user, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(&Enums.id/1)

      # |> debug("tags")

      # |> debug("tags")
      with {:ok, _tagged} <- thing_tags_save(pointer, tags) |> debug("saved") do
        {:ok, if(is_map(thing), do: thing, else: pointer) |> Map.merge(%{tags: tags})}
      end

      # repo().maybe_preload(thing, :tags)
    else
      error(thing, "Tags: nothing to tag, no pointer found for the thing")
      {:error, :not_found}
    end
  end

  defp do_tag_thing(user, thing, tag), do: do_tag_thing(user, thing, [tag])

  @doc "Turns a tag (a struct, ULID, username, or URL) into a pointer to use as a tag, loading, fetching or making what it names if needed, or nil."
  def resolve_tag(_user, %{__struct__: _} = tag),
    do: thing_to_pointer(tag)

  def resolve_tag(_, tag) when is_nil(tag) or tag == "", do: nil

  def resolve_tag(_user, {:error, e}) do
    error(e, "Tags: invalid tag")
    nil
  end

  def resolve_tag(user, {_at_mention, tag}), do: resolve_tag(user, tag)
  def resolve_tag(user, "@" <> tag), do: resolve_tag(user, tag)
  def resolve_tag(user, "+" <> tag), do: resolve_tag(user, tag)
  def resolve_tag(user, "&" <> tag), do: resolve_tag(user, tag)

  # a URL is tagged as a link in a post is: the object it names (found here or fetched), else its link Media
  def resolve_tag(user, "http" <> _ = url) do
    # an object of this instance is found without fetching anything, as the preview does not look for those
    found =
      with true <- String.starts_with?(url, Bonfire.Common.URIs.base_url()),
           {:ok, _} = object <- maybe_find_tag(user, url) do
        object
      else
        # a URL with no object or preview to fetch is still kept as a link Media, with no preview
        _ ->
          maybe_apply(Bonfire.Files.Media, :maybe_fetch_and_save, [user, url]) ||
            maybe_apply(Bonfire.Files.Media, :maybe_save, [user, url, %{}])
      end

    case found do
      {:ok, object} ->
        thing_to_pointer(object)

      %{__struct__: Bonfire.Files.Media} = media ->
        thing_to_pointer(media)

      other ->
        error(other, "Tags: no object or link Media for the URL, so it is not tagged")
        nil
    end
  end

  # TODO: tag a plain string that is not a URL (eg. a classification such as "food")
  def resolve_tag(_user, tag) when is_binary(tag),
    do: get(tag) |> from_ok(on_error: nil) |> thing_to_pointer()

  def resolve_tag(_user, tag) do
    error(tag, "didn't recognise this as a tag")

    nil
  end

  def tag_ids(tags) when is_list(tags), do: Enum.map(tags, &tag_ids(&1))
  def tag_ids({_at_mention, %{id: tag_id}}), do: tag_id
  def tag_ids(%{id: tag_id}), do: tag_id

  defp thing_tags_save(%{} = thing, tags)
       when is_list(tags) and length(tags) > 0 do
    tags
    # |> debug("tags")
    |> Bonfire.Tag.Tagged.thing_tags_insert(thing, ...)

    # |> thing_tags_changeset(thing, ...)
    # |> debug("changeset")
    # |> repo().transact_with(fn -> repo().update(..., on_conflict: :nothing) end)
  end

  defp thing_tags_save(thing, _tags), do: {:ok, thing}

  defp thing_to_pointer({:ok, thing}), do: thing_to_pointer(thing)
  defp thing_to_pointer(%{} = thing), do: Needles.maybe_forge(thing)

  defp thing_to_pointer(pointer_id) when is_binary(pointer_id),
    do:
      Needles.one(pointer_id, skip_boundary_check: true)
      |> thing_to_pointer()

  defp thing_to_pointer({:error, e}) do
    error(e, "Tags: could not get a pointer for the thing to tag")
    nil
  end

  # nil rather than the value itself, which a caller would take as a pointer found
  defp thing_to_pointer(other) do
    warn(other, "dunno how to get a pointer from")
    nil
  end

  @doc """
  Add things (Pointer objects) to a tag. You usually want to add tags to a thing instead, see `thing_tags_changeset`
  """
  def tag_things_changeset(
        %{} = tag,
        things
      ) do
    debug(things, "things to tag")

    tag
    |> repo().maybe_preload(:tagged)
    # |> Changeset.change()
    # Set the association
    |> Needle.Changesets.put_assoc(:tagged, things)
  end

  @doc """
  Add tags to a thing (any Pointer object which defines a many_to_many relation to tag). This function applies to your object schema but is here for convenience.
  """

  def thing_tags_changeset(
        %{id: _thing_id} = thing,
        tags
      ) do
    debug(tags, "tags to add to thing")
    # FIXME...
    thing
    |> repo().maybe_preload(:tags)
    |> Changeset.change()
    # Set the association
    |> Changeset.put_assoc(:tags, tags)

    # |> Map.put(:tags, tags)
    # |> Changesets.cast_assoc(:tags, tags)
  end

  def indexing_object_format(object) do
    # debug(indexing_object_format: object)
    %{
      "id" => Enums.id(object),
      "index_type" => Types.module_to_str(Tag),
      "name" => indexing_object_format_name(object),
      "summary" => e(object, :profile, :summary, nil)
      # TODO: add url/username
    }
  end

  def indexing_object_format_name(object), do: e(object, :profile, :name, nil)
end
