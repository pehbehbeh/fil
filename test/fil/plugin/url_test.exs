defmodule Fil.Plugin.URLTest do
  alias Fil.Plugin.URL

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @secret "test-secret-of-at-least-32-bytes"

  setup %{tmp_dir: tmp_dir} do
    disk =
      [adapter: Fil.Adapter.Local, root: tmp_dir]
      |> Fil.disk()
      |> URL.attach(base_url: "http://localhost/storage/", secret: @secret)

    {:ok, disk: disk}
  end

  describe "url/2" do
    test "builds a public URL under the base URL", %{disk: disk} do
      assert Fil.url(disk, "reports/q3 final.pdf") == {:ok, "http://localhost/storage/reports/q3%20final.pdf"}
    end

    test "works without a secret", %{tmp_dir: tmp_dir} do
      disk =
        [adapter: Fil.Adapter.Local, root: tmp_dir]
        |> Fil.disk()
        |> URL.attach(base_url: "http://localhost")

      assert Fil.url(disk, "a.txt") == {:ok, "http://localhost/a.txt"}
    end

    test "replaces the bucket URL of an S3 disk" do
      disk =
        [adapter: Fil.Adapter.S3, bucket: "bucket", region: "eu-central-1"]
        |> Fil.disk()
        |> URL.attach(base_url: "https://cdn.example.com")

      assert Fil.url(disk, "logo.png") == {:ok, "https://cdn.example.com/logo.png"}
    end

    test "rejects paths escaping the root", %{disk: disk} do
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.url(disk, "../a.txt")
    end
  end

  describe "signed_url/3" do
    test "signs a URL under the base URL", %{disk: disk} do
      assert {:ok, url} = Fil.signed_url(disk, "reports/q3 final.pdf")

      uri = URI.parse(url)
      query = URI.decode_query(uri.query)
      now = System.os_time(:second)

      assert "#{uri.scheme}://#{uri.host}#{uri.path}" == "http://localhost/storage/reports/q3%20final.pdf"
      assert String.to_integer(query["expires"]) in (now + 890)..(now + 900)
      assert query["signature"] =~ ~r/^[A-Za-z0-9_-]{43}$/
    end

    test "expires expires_in after the end of the window, or after signed_at", %{disk: disk} do
      {window_start, expires} = Fil.WindowHelper.within(3600, fn -> expires(disk, window: 3600, expires_in: 1800) end)
      signed_at = System.os_time(:second) - 60
      signed_at_time = DateTime.from_unix!(signed_at)

      assert expires == window_start + 3600 + 1800
      assert expires(disk, signed_at: signed_at_time, expires_in: 300) == signed_at + 300
    end

    test "signs GET and PUT differently", %{disk: disk} do
      assert {:ok, get_url} = Fil.signed_url(disk, "a.txt")
      assert {:ok, %{url: put_url}} = Fil.signed_upload(disk, "a.txt")

      assert get_url != put_url
    end

    test "puts the query parameters between the expiry and the signature", %{disk: disk} do
      assert {:ok, url} = Fil.signed_url(disk, "a.txt", disposition: :inline, query: [{"trackingInfo", "a b&c"}])

      assert [{"expires", _}, {"disposition", "inline"}, {"trackingInfo", "a b&c"}, {"signature", _}] =
               url
               |> URI.parse()
               |> Map.fetch!(:query)
               |> URI.query_decoder()
               |> Enum.to_list()
    end

    test "signs an upload's content type, size and if_exists as query parameters", %{disk: disk} do
      opts = [content_type: "image/png", size: 48_213, if_exists: :error, query: [{"v", "2"}]]
      assert {:ok, %{url: url, headers: headers}} = Fil.signed_upload(disk, "a.png", opts)
      assert headers == %{"content-type" => "image/png", "if-none-match" => "*"}
      %URI{path: path, query: query} = URI.parse(url)

      assert [
               {"expires", _},
               {"content_type", "image/png"},
               {"size", "48213"},
               {"if_exists", "error"},
               {"v", "2"},
               {"signature", _}
             ] =
               query
               |> URI.query_decoder()
               |> Enum.to_list()

      assert URL.verify(@secret, :put, path, query) == :ok

      for {name, changed} <- [{"content_type=image%2Fpng", "content_type=text%2Fhtml"}, {"size=48213", "size=1"}] do
        assert URL.verify(@secret, :put, path, String.replace(query, name, changed)) ==
                 {:error, :invalid_signature}
      end

      assert URL.verify(@secret, :put, path, String.replace(query, "&if_exists=error", "")) ==
               {:error, :invalid_signature}
    end

    test "leaves if_exists out of the URL unless it's :error", %{disk: disk} do
      assert {:ok, %{url: url}} = Fil.signed_upload(disk, "a.png", if_exists: :overwrite)

      refute url =~ "if_exists"
    end

    test "keeps verifying URLs signed by 0.1" do
      # 0.1 signed the method, the URL path and the expiry, and nothing else.
      expires = System.os_time(:second) + 60

      signature =
        :hmac
        |> :crypto.mac(:sha256, @secret, "GET\n/storage/a.txt\n#{expires}")
        |> Base.url_encode64(padding: false)

      assert URL.verify(
               @secret,
               :get,
               "/storage/a.txt",
               "expires=#{expires}&signature=#{signature}"
             ) == :ok
    end

    test "caps the expiry at 7 days, as on S3", %{disk: disk} do
      assert {:ok, _url} = Fil.signed_url(disk, "a.txt", expires_in: 7 * 24 * 60 * 60)

      assert_raise ArgumentError, ~r/expires_in/, fn ->
        Fil.signed_url(disk, "a.txt", expires_in: 7 * 24 * 60 * 60 + 1)
      end
    end

    test "rejects paths escaping the root", %{disk: disk} do
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.signed_url(disk, "../a.txt")
    end

    test "leaves signing to the adapter without a secret", %{tmp_dir: tmp_dir} do
      local =
        [adapter: Fil.Adapter.Local, root: tmp_dir]
        |> Fil.disk()
        |> URL.attach(base_url: "http://localhost")

      assert {:error, %Fil.UnsupportedError{op: :signed_url, reason: :no_callback}} = Fil.signed_url(local, "a.txt")

      s3 =
        [adapter: Fil.Adapter.S3, bucket: "bucket", region: "eu-central-1", access_key_id: "a", secret_access_key: "s"]
        |> Fil.disk()
        |> URL.attach(base_url: "https://cdn.example.com")

      assert {:ok, "https://bucket.s3.eu-central-1.amazonaws.com/a.txt?" <> _} = Fil.signed_url(s3, "a.txt")
    end
  end

  test "passes every other operation on", %{disk: disk} do
    assert {:ok, _} = Fil.write(disk, "a.txt", "a")
    assert Fil.read(disk, "a.txt") == {:ok, "a"}
  end

  test "needs a base URL", %{tmp_dir: tmp_dir} do
    disk = Fil.disk(adapter: Fil.Adapter.Local, root: tmp_dir)

    assert_raise NimbleOptions.ValidationError, ~r/required :base_url option not found/, fn ->
      URL.attach(disk, secret: @secret)
    end
  end

  test "needs a secret of at least 32 bytes", %{tmp_dir: tmp_dir} do
    disk = Fil.disk(adapter: Fil.Adapter.Local, root: tmp_dir)

    for secret <- ["", String.duplicate("s", 31)] do
      assert_raise NimbleOptions.ValidationError, ~r/at least 32 bytes/, fn ->
        URL.attach(disk, base_url: "http://localhost", secret: secret)
      end

      from_config =
        Fil.disk(
          adapter: Fil.Adapter.Local,
          root: tmp_dir,
          plugins: [{URL, :call, base_url: "http://localhost", secret: secret}]
        )

      assert_raise NimbleOptions.ValidationError, ~r/at least 32 bytes/, fn -> Fil.signed_url(from_config, "a.txt") end
      assert_raise NimbleOptions.ValidationError, ~r/at least 32 bytes/, fn -> URL.secret(from_config) end
    end
  end

  test "secret/1 reads the secret from the disk", %{disk: disk, tmp_dir: tmp_dir} do
    plain = Fil.disk(adapter: Fil.Adapter.Local, root: tmp_dir)

    assert URL.secret(disk) == @secret
    assert URL.secret(plain) == nil

    assert plain
           |> URL.attach(base_url: "http://localhost")
           |> URL.secret() == nil
  end

  test "doesn't show the secret", %{disk: disk} do
    refute inspect(disk) =~ "secret"
    refute inspect(Fil.ref(disk, "a.txt")) =~ "secret"
  end

  test "Local and Memory build no URLs without it", %{tmp_dir: tmp_dir} do
    for disk <- [Fil.disk(adapter: Fil.Adapter.Local, root: tmp_dir), Fil.disk(adapter: Fil.Adapter.Memory)] do
      assert {:error, %Fil.UnsupportedError{op: :url, reason: :no_callback}} = Fil.url(disk, "a.txt")
      assert {:error, %Fil.UnsupportedError{op: :signed_url, reason: :no_callback}} = Fil.signed_url(disk, "a.txt")
    end
  end

  defp expires(disk, opts) do
    disk
    |> Fil.signed_url!("a.txt", opts)
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.fetch!("expires")
    |> String.to_integer()
  end
end
