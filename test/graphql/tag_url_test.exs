if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled do
  defmodule Bonfire.Tag.GraphQL.TagUrlTest do
    # a page is served by a global mock, as its preview is fetched from processes the test does not own, so this file can't run async
    use Bonfire.Tag.DataCase, async: false

    import Bonfire.Common.Config, only: [repo: 0]

    alias Bonfire.API.GraphQL.Schema

    @moduletag :graphql

    @mutation """
    mutation($thing: String!, $tags: [String]!) {
      tag(thing: $thing, tags: $tags)
    }
    """

    setup do
      # Faviconic fetches with Req, which Tesla.Mock does not intercept: answer its requests here so no test reaches the network
      Process.put(:req_adapter, fn request -> {request, Req.Response.new(status: 404)} end)

      Tesla.Mock.mock_global(fn env ->
        %Tesla.Env{
          env
          | status: 200,
            headers: [{"content-type", "text/html"}],
            body: "<html><head><title>A page</title></head><body></body></html>"
        }
      end)

      me = Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())

      {:ok, post} =
        Bonfire.Posts.publish(
          current_user: me,
          post_attrs: %{post_content: %{html_body: "a post"}},
          boundary: "public"
        )

      {:ok, me: me, post: post}
    end

    defp tag(me, post, tags) do
      {:ok, result} =
        Absinthe.run(@mutation, Schema,
          variables: %{"thing" => post.id, "tags" => tags},
          context: %{current_user: me}
        )

      refute result[:errors]
      assert get_in(result, [:data, "tag"]) == true

      repo().preload(post, :tags).tags |> Enum.map(& &1.id)
    end

    test "a URL that is an object of this instance tags that object", %{me: me, post: post} do
      other = Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())
      url = Bonfire.Common.URIs.canonical_url(other, preload_if_needed: true)

      assert tag(me, post, [url]) == [other.id]
    end

    test "a URL that is not an object is tagged as a link Media", %{me: me, post: post} do
      url = "https://pages.example.test/page/#{System.unique_integer([:positive])}"

      assert [media_id] = tag(me, post, [url])
      assert {:ok, %{id: ^media_id, path: ^url}} = Bonfire.Files.Media.get_by_path(url)
    end
  end
end
