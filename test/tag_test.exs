defmodule Bonfire.Tag.TagTest do
  use Bonfire.Tag.DataCase, async: true
  use Bonfire.Common.Utils
  alias Bonfire.Tag
  def repo, do: Config.repo()

  test "tag creation" do
    assert {:error, _} = Tag.get("test")
    {:ok, tag_1} = Tag.get_or_create_hashtag("test")
    assert tag_1.named.name == "test"

    {:ok, tag_2} = Tag.get_or_create_hashtag("test")
    assert tag_1.id == tag_2.id
  end

  test "tagging something that does not exist returns not found instead of crashing" do
    user = Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())
    {:ok, hashtag} = Tag.get_or_create_hashtag("missingthingtag")

    assert {:error, :not_found} =
             Tag.tag_something(
               user,
               Needle.UID.generate(Bonfire.Data.Social.Post),
               [hashtag],
               true,
               skip_boundary_check: true
             )
  end

  test "tagging something that is neither an object nor an id returns not found instead of crashing" do
    user = Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())
    {:ok, hashtag} = Tag.get_or_create_hashtag("oddthingtag")

    assert {:error, :not_found} =
             Tag.tag_something(user, :not_a_thing, [hashtag], true, skip_boundary_check: true)
  end

  test "tag_things_changeset puts the given things on the tagged association" do
    user = Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())

    {:ok, post} =
      Bonfire.Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: "<p>a post</p>"}},
        boundary: "public"
      )

    {:ok, hashtag} = Tag.get_or_create_hashtag("changesettag")

    assert %Ecto.Changeset{changes: %{tagged: [tagged]}} =
             Tag.tag_things_changeset(post, [%Bonfire.Tag.Tagged{tag_id: hashtag.id}])

    assert tagged.data.tag_id == hashtag.id
  end

  # eg. the Mastodon API's search asks for `limit: 20`
  test "search_hashtag returns no more than the limit" do
    for name <- ["quokkafirst", "quokkasecond", "quokkathird"],
        do: {:ok, _} = Tag.get_or_create_hashtag(name)

    assert length(Tag.search_hashtag("quokka")) == 3, "control: all three match"
    assert length(Tag.search_hashtag("quokka", limit: 2)) == 2
  end
end
