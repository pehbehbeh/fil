defmodule Fil.Adapter.S3Test do
  alias Fil.Adapter.S3
  alias Fil.Adapter.S3Test.LargeCopy
  alias Fil.AdapterCase
  alias Fil.ReqStub

  use ExUnit.Case, async: true

  import Plug.Conn

  setup {Req.Test, :verify_on_exit!}

  @mib 1_048_576
  @part 5 * @mib
  @large 6 * 1024 ** 3

  @access_key_id "AKIDEXAMPLE"
  @secret_access_key "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"

  describe "same storage" do
    test "compares endpoint, region, bucket and prefix, not how the storage is reached" do
      base = [adapter: S3, bucket: "b", region: "eu-central-1", endpoint: "http://localhost:9000", root: "uploads"]
      uploads = Fil.disk(base)

      reached_otherwise = [
        access_key_id: @access_key_id,
        secret_access_key: @secret_access_key,
        session_token: "token",
        public_endpoint: "http://localhost:9090",
        path_style: false,
        part_size: 2 * @part,
        stream_idle_timeout: 1_000,
        req_options: [receive_timeout: 1_000]
      ]

      for {key, value} <- reached_otherwise do
        assert Fil.Disk.same_storage?(uploads, Fil.disk([{key, value} | base])), "#{key} changed the storage"
      end

      assert Fil.Disk.same_storage?(uploads, Fil.disk(Keyword.put(base, :root, "/uploads/")))

      addressing = [bucket: "c", region: "us-east-1", endpoint: "http://localhost:9001", root: "other"]

      for {key, value} <- addressing do
        refute Fil.Disk.same_storage?(uploads, Fil.disk(Keyword.put(base, key, value))), "#{key} kept the storage"
      end
    end
  end

  describe "init/1" do
    test "requires a bucket" do
      assert_raise ArgumentError, ~r/required :bucket option not found/, fn ->
        Fil.disk(adapter: S3, req_options: req_options())
      end
    end

    test "rejects an endpoint that is not a URL" do
      assert_raise ArgumentError, ~r/invalid_option/, fn ->
        Fil.disk(adapter: S3, bucket: "b", endpoint: "localhost:9000", req_options: req_options())
      end
    end

    test "defaults the region" do
      {:ok, state} = S3.init(bucket: "b")

      assert state.region == "us-east-1"
      assert state.path_style == false
      assert state.req_options == []
    end

    test "an endpoint turns on path style" do
      {:ok, state} = S3.init(bucket: "b", endpoint: "http://localhost:9000")

      assert state.path_style == true
    end

    test "passes req_options to every request" do
      stub([response(200, "content")])

      disk = disk(req_options: [{:params, [extra: "1"]} | req_options()])

      assert {:ok, "content"} = Fil.read(disk, "a.txt")
      assert request!().query_params == %{"extra" => "1"}
    end

    test "rejects a stream_idle_timeout that isn't a positive integer or :infinity" do
      for timeout <- [-1, 0, 1.5, "60000"] do
        assert_raise ArgumentError, ~r/invalid value for :stream_idle_timeout/, fn ->
          Fil.disk(adapter: S3, bucket: "b", stream_idle_timeout: timeout)
        end
      end
    end

    test "rejects req_options that aren't a keyword list" do
      assert {:error, %NimbleOptions.ValidationError{key: :req_options}} = S3.init(bucket: "b", req_options: "nope")
    end
  end

  describe "addressing" do
    test "virtual-hosted by default" do
      stub([response(200, "content")])

      assert {:ok, "content"} = Fil.read(disk(), "a.txt")

      assert request_url(request!()) == "https://bucket.s3.eu-central-1.amazonaws.com/a.txt"
    end

    test "path style on request" do
      stub([response(200, "content")])

      disk = disk(path_style: true)

      assert {:ok, "content"} = Fil.read(disk, "a.txt")

      assert request_url(request!()) == "https://s3.eu-central-1.amazonaws.com/bucket/a.txt"
    end

    test "a custom endpoint" do
      stub([response(200, "content")])

      disk = disk(endpoint: "http://localhost:9000")

      assert {:ok, "content"} = Fil.read(disk, "a.txt")

      assert request_url(request!()) == "http://localhost:9000/bucket/a.txt"
    end

    test "an endpoint with a base path" do
      stub([response(200, "content")])

      disk = disk(endpoint: "https://s3.example.com/storage/")

      assert {:ok, "content"} = Fil.read(disk, "a.txt")

      assert request_url(request!()) == "https://s3.example.com/storage/bucket/a.txt"
    end

    test "encodes each path segment" do
      stub([response(200, "content")])

      assert {:ok, "content"} = Fil.read(disk(), "a b/ünï/#hash.txt")

      assert request_url(request!()) ==
               "https://bucket.s3.eu-central-1.amazonaws.com/a%20b/%C3%BCn%C3%AF/%23hash.txt"
    end
  end

  describe "root" do
    test "prefixes every key" do
      stub([response(200, "content"), response(200)])

      avatars = disk(root: "uploads/avatars")
      uploads = disk(root: "/uploads/")

      assert {:ok, "content"} = Fil.read(avatars, "a.png")
      assert {:ok, _} = Fil.write(uploads, "b.png", "content")

      assert Enum.map(requests(), & &1.request_path) == ["/uploads/avatars/a.png", "/uploads/b.png"]
    end

    test "lists under the root and strips it from the paths" do
      stub([response(200, list_under_root())])

      disk = disk(root: "uploads")

      assert {:ok, refs} = Fil.ls(disk, "photos")

      assert Enum.map(refs, & &1.path) == ["photos/2026", "photos/a.jpg"]

      assert request!().query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "uploads/photos/",
               "delimiter" => "/"
             }
    end

    test "the disk root lists the root prefix" do
      stub([response(200, empty_list())])

      disk = disk(root: "uploads")

      assert {:ok, []} = Fil.ls(disk)

      assert request!().query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "uploads/",
               "delimiter" => "/"
             }
    end

    test "rm_rf deletes by full key" do
      stub([response(404), response(200, keys_page(["uploads/photos/a.jpg"], nil)), response(204)])

      disk = disk(root: "uploads")

      assert {:ok, 1} = Fil.rm_rf(disk, "photos")

      [file, list, delete] = requests()

      assert file.request_path == "/uploads/photos"
      assert list.query_params == %{"list-type" => "2", "encoding-type" => "url", "prefix" => "uploads/photos/"}
      assert delete.request_path == "/uploads/photos/a.jpg"
    end

    test "copies from a key under the root" do
      stub([response(200, "<CopyObjectResult/>")])

      disk = disk(root: "uploads")

      assert {:ok, _} = Fil.cp(disk, "a.jpg", "b.jpg")

      request = request!()

      assert request.request_path == "/uploads/b.jpg"
      assert header(request, "x-amz-copy-source") == "/bucket/uploads/a.jpg"
    end

    test "presigns the full key" do
      disk = disk(root: "uploads")

      assert {:ok, url} = Fil.signed_url(disk, "cv.pdf")
      assert URI.parse(url).path == "/uploads/cv.pdf"
    end

    test "rejects a root that climbs out of the bucket" do
      assert {:error, {:invalid_option, {:root, "../x"}}} = S3.init(bucket: "b", root: "../x")
    end
  end

  describe "signing" do
    test "signs every request and sends the payload hash" do
      stub([response(200, "content")])

      assert {:ok, _} = Fil.read(disk(), "a.txt")

      request = request!()
      authorization = header(request, "authorization")

      assert authorization =~ ~r"^AWS4-HMAC-SHA256 Credential=#{@access_key_id}/\d{8}/eu-central-1/s3/aws4_request"
      assert authorization =~ ~r/SignedHeaders=host;x-amz-content-sha256;x-amz-date/
      assert authorization =~ ~r/Signature=[0-9a-f]{64}$/
      assert header(request, "x-amz-content-sha256") =~ ~r/^[0-9a-f]{64}$/
      assert header(request, "x-amz-date") =~ ~r/^\d{8}T\d{6}Z$/
      assert header(request, "host") == "bucket.s3.eu-central-1.amazonaws.com"
    end

    test "a session token is signed and sent" do
      stub([response(200, "content")])

      disk = disk(session_token: "SESSION")

      assert {:ok, _} = Fil.read(disk, "a.txt")

      request = request!()

      assert header(request, "x-amz-security-token") == "SESSION"
      assert header(request, "authorization") =~ "x-amz-security-token"
    end

    test "a bucket without credentials is read unsigned" do
      stub([response(200, "content")])

      disk = Fil.disk(adapter: S3, bucket: "public", req_options: req_options())

      assert {:ok, "content"} = Fil.read(disk, "a.txt")
      assert header(request!(), "authorization") == nil
    end
  end

  describe "errors" do
    test "map the status when there's no error code" do
      for {status, error} <- [
            {404, Fil.NotFoundError},
            {403, Fil.AccessDeniedError},
            {409, Fil.AlreadyExistsError},
            {412, Fil.AlreadyExistsError},
            {429, Fil.UnavailableError},
            {503, Fil.UnavailableError},
            {418, Fil.UnknownError}
          ] do
        stub([response(status)])

        assert {:error, %^error{reason: {:http_status, ^status}}} = Fil.read(disk(), "a.txt")
      end
    end

    test "map the error code whatever the status" do
      for {code, error} <- [
            {"NoSuchKey", Fil.NotFoundError},
            {"AccessDenied", Fil.AccessDeniedError},
            {"InvalidRequest", Fil.UnknownError},
            {"EntityTooLarge", Fil.InvalidContentError},
            {"KeyTooLongError", Fil.InvalidPathError},
            {"PreconditionFailed", Fil.AlreadyExistsError},
            {"ConditionalRequestConflict", Fil.AlreadyExistsError},
            {"BadDigest", Fil.ChecksumMismatchError},
            {"NoSuchBucket", Fil.ConfigurationError},
            {"SlowDown", Fil.UnavailableError},
            {"OperationAborted", Fil.UnavailableError},
            {"InternalError", Fil.UnavailableError},
            {"ServiceUnavailable", Fil.UnavailableError}
          ] do
        stub([response(400, error_xml(code))])

        assert {:error, %^error{reason: ^code}} = Fil.read(disk(), "a.txt")
      end
    end

    test "a 409 with another code doesn't mean the file exists" do
      stub([response(409, error_xml("BucketNotEmpty"))])

      assert {:error, %Fil.UnknownError{reason: "BucketNotEmpty"}} = Fil.read(disk(), "a.txt")
    end

    test "an unknown code is an unknown error that keeps it" do
      stub([response(400, error_xml("InvalidArgument"))])

      assert {:error, %Fil.UnknownError{reason: "InvalidArgument"}} = Fil.read(disk(), "a.txt")
    end

    test "a client failure is unavailable" do
      stub([{:error, :timeout}])

      assert {:error, %Fil.UnavailableError{reason: :timeout} = error} = Fil.read(disk(), "a.txt")
      assert Exception.message(error) =~ "the storage is unavailable (:timeout)"
    end

    test "no free connection in the pool is unavailable" do
      %{endpoint: endpoint, req_options: req_options} = Fil.PoolHelper.exhaust(__MODULE__.Finch)
      disk = disk(endpoint: endpoint, req_options: req_options)

      assert {:error, %Fil.UnavailableError{reason: :pool_timeout, op: :stat, path: "a.txt", disk: ^disk}} =
               Fil.stat(disk, "a.txt")

      assert_raise Fil.UnavailableError, ~r/:pool_timeout/, fn -> Fil.stat!(disk, "a.txt") end
    end

    test "bad req_options raise" do
      disk = disk(req_options: [bogus: 1])

      assert_raise ArgumentError, ~r/unknown option :bogus/, fn -> Fil.stat(disk, "a.txt") end
    end

    test "a redirect or a 400 that names a region is a configuration error" do
      stub([response(301, "", [{"x-amz-bucket-region", "us-west-2"}])])
      assert {:error, %Fil.ConfigurationError{reason: {:wrong_region, "us-west-2"}}} = Fil.read(disk(), "a.txt")

      stub([response(400, error_xml("AuthorizationHeaderMalformed"), [{"x-amz-bucket-region", "us-west-2"}])])
      assert {:error, %Fil.ConfigurationError{reason: {:wrong_region, "us-west-2"}}} = Fil.read(disk(), "a.txt")

      stub([response(400, error_xml("IllegalLocationConstraintException"), [{"x-amz-bucket-region", "ap-east-1"}])])
      assert {:error, %Fil.ConfigurationError{reason: {:wrong_region, "ap-east-1"}}} = Fil.read(disk(), "a.txt")
    end

    test "a HEAD without a body is a configuration error if it names a region" do
      stub([response(400, "", [{"x-amz-bucket-region", "us-west-2"}])])
      assert {:error, %Fil.ConfigurationError{reason: {:wrong_region, "us-west-2"}}} = Fil.stat(disk(), "a.txt")
    end

    test "a 400 with another code is that error, even if it names a region" do
      stub([response(400, error_xml("InvalidArgument"), [{"x-amz-bucket-region", "us-east-1"}])])
      assert {:error, %Fil.UnknownError{reason: "InvalidArgument"}} = Fil.read(disk(), "a.txt")
    end

    test "the disk's own region is never a wrong region" do
      own = [{"x-amz-bucket-region", "eu-central-1"}]

      stub([response(400, "", own)])
      assert {:error, %Fil.UnknownError{reason: {:http_status, 400}}} = Fil.stat(disk(), "a.txt")

      stub([response(400, "Bad Request", own)])
      assert {:error, %Fil.UnknownError{reason: {:http_status, 400}}} = Fil.read(disk(), "a.txt")

      stub([response(301, "", own)])
      assert {:error, %Fil.UnknownError{reason: {:http_status, 301}}} = Fil.read(disk(), "a.txt")
    end

    test "AuthorizationHeaderMalformed names the region in its body when the header is missing" do
      body = """
      <?xml version="1.0" encoding="UTF-8"?>
      <Error><Code>AuthorizationHeaderMalformed</Code><Region>us-west-2</Region><RequestId>ABC</RequestId></Error>
      """

      stub([response(400, body)])
      assert {:error, %Fil.ConfigurationError{reason: {:wrong_region, "us-west-2"}}} = Fil.read(disk(), "a.txt")
    end
  end

  describe "create_bucket/2" do
    test "creates the disk's bucket in its region and returns the disk" do
      stub([response(200)])
      uploads = disk(root: "uploads")

      assert S3.create_bucket(uploads) == {:ok, uploads}

      request = request!()

      assert {request.method, request.host, request.request_path} ==
               {"PUT", "bucket.s3.eu-central-1.amazonaws.com", "/"}

      assert header(request, "authorization") =~ "AWS4-HMAC-SHA256"
      assert request.assigns.body =~ "<LocationConstraint>eu-central-1</LocationConstraint>"
    end

    test "sends no location in us-east-1" do
      stub([response(200)])

      us_east = disk(region: "us-east-1")
      assert {:ok, _disk} = S3.create_bucket(us_east)
      assert request!().assigns.body == ""
    end

    test "public_read: allows anonymous reads of the whole bucket after creating it" do
      stub([response(200), response(204)])

      uploads = disk(root: "uploads")
      assert {:ok, _disk} = S3.create_bucket(uploads, public_read: true)

      [_create, policy] = requests()
      assert {policy.method, policy.request_path, policy.query_string} == {"PUT", "/", "policy="}

      assert JSON.decode!(policy.assigns.body) == %{
               "Version" => "2012-10-17",
               "Statement" => [
                 %{
                   "Effect" => "Allow",
                   "Principal" => "*",
                   "Action" => ["s3:GetObject"],
                   "Resource" => ["arn:aws:s3:::bucket/*"]
                 }
               ]
             }
    end

    test "a bucket of its own is created, and is left as it is" do
      stub([response(409, error_xml("BucketAlreadyOwnedByYou"))])

      assert {:ok, _disk} = S3.create_bucket(disk(), public_read: true)
    end

    test "a refused policy returns its error" do
      stub([response(200), response(403, error_xml("AccessDenied"))])

      assert {:error, %Fil.AccessDeniedError{reason: "AccessDenied"}} = S3.create_bucket(disk(), public_read: true)
    end

    test "returns the mapped error with only its reason" do
      for {code, error} <- [
            {"BucketAlreadyExists", Fil.AlreadyExistsError},
            {"InvalidBucketName", Fil.ConfigurationError},
            {"AccessDenied", Fil.AccessDeniedError}
          ] do
        stub([response(409, error_xml(code))])

        assert {:error, %^error{reason: ^code, op: nil, path: nil, disk: nil}} = S3.create_bucket(disk())
      end
    end

    test "the bang variant returns the disk or raises the error" do
      stub([response(200)])
      assert S3.create_bucket!(disk()) == disk()

      stub([response(409, error_xml("BucketAlreadyExists"))])
      assert_raise Fil.AlreadyExistsError, fn -> S3.create_bucket!(disk()) end
    end

    test "raises for another adapter or an unknown option" do
      memory = Fil.disk(adapter: Fil.Adapter.Memory)
      assert_raise ArgumentError, ~r/Fil.Adapter.S3/, fn -> S3.create_bucket(memory) end
      assert_raise NimbleOptions.ValidationError, fn -> S3.create_bucket(disk(), public_read: :yes) end
    end
  end

  describe "write/3" do
    test "sends a PutObject" do
      stub([response(200)])

      assert {:ok, ref} = Fil.write(disk(), "a.txt", ["Hello", ", World"])

      request = request!()

      assert ref.path == "a.txt"
      assert request.method == "PUT"
      assert request.assigns.body == "Hello, World"
      assert header(request, "x-amz-content-sha256") == sha256("Hello, World")
    end

    test "sends the content type when asked" do
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", "x", content_type: "text/plain")

      assert header(request!(), "content-type") == "text/plain"
    end

    test "if_exists: :error becomes If-None-Match: *" do
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", "x", if_exists: :error)

      assert header(request!(), "if-none-match") == "*"
    end

    test "a lost race means the file already exists" do
      stub([response(412, error_xml("PreconditionFailed"))])

      assert {:error, %Fil.AlreadyExistsError{reason: "PreconditionFailed"}} =
               Fil.write(disk(), "a.txt", "x", if_exists: :error)
    end
  end

  describe "streamed writes" do
    test "a stream with a size is sent as it's read" do
      stub([response(200)])

      stream = Stream.map(["Hello", ", ", "World"], & &1)

      assert {:ok, _} = Fil.write(disk(), "a.txt", stream, size: 12, content_type: "text/plain")

      request = request!()

      assert request.assigns.body == "Hello, World"
      assert header(request, "content-length") == "12"
      assert header(request, "content-type") == "text/plain"
      assert header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
      assert header(request, "authorization") =~ "x-amz-content-sha256"
    end

    test "a stream a plugin scans is still sent as it's read, with its size" do
      stub([response(200)])

      scanning =
        Fil.attach(disk(), :scan, fn op, next, _opts ->
          op
          |> Fil.Op.scan_content(0, fn chunk, size -> size + byte_size(chunk) end)
          |> next.()
        end)

      assert {:ok, _} = Fil.write(scanning, "a.txt", Stream.map(["Hello", ", ", "World"], & &1), size: 12)

      request = request!()
      assert {request.assigns.body, header(request, "content-length")} == {"Hello, World", "12"}
      assert header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
    end

    test "a stream without a size is collected and sent as one binary" do
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", Stream.map(["Hello", ", World"], & &1))

      request = request!()

      assert request.assigns.body == "Hello, World"
      assert header(request, "x-amz-content-sha256") == sha256("Hello, World")
    end

    @tag :tmp_dir
    test "a file stream and {:file, path} are sent as they're read, with the file's size", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "Hello, World")
      stub([response(200), response(200), response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", File.stream!(path, 5))
      assert {:ok, _} = Fil.write(disk(), "b.txt", File.stream!(path, 5, read_offset: 7))
      assert {:ok, _} = Fil.write(disk(), "c.txt", {:file, path})

      assert [whole, offset, file] = requests()
      assert {whole.assigns.body, header(whole, "content-length")} == {"Hello, World", "12"}
      assert {offset.assigns.body, header(offset, "content-length")} == {"World", "5"}
      assert {file.method, file.assigns.body, header(file, "content-length")} == {"PUT", "Hello, World", "12"}

      for request <- [whole, offset, file], do: assert(header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD")
    end

    test "a stream from Fil.stream/3 is sent as it's read, with the size its adapter found" do
      :ok = Fil.Adapter.Memory.checkout()
      source = Fil.disk(adapter: Fil.Adapter.Memory)
      {:ok, _} = Fil.write(source, "a.txt", "Hello, World")
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", Fil.stream!(source, "a.txt"))

      request = request!()
      assert {request.assigns.body, header(request, "content-length")} == {"Hello, World", "12"}
      assert header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
    end

    @tag :tmp_dir
    test "a file stream of lines, or with :compressed, has no size", %{tmp_dir: tmp_dir} do
      lines = Path.join(tmp_dir, "lines.txt")
      File.write!(lines, "one\ntwo\n")
      compressed = Path.join(tmp_dir, "lines.txt.gz")
      File.write!(compressed, :zlib.gzip("one\ntwo\n"))
      stub([response(200), response(200)])

      assert {:ok, _} = Fil.write(disk(), "lines.txt", File.stream!(lines))
      assert {:ok, _} = Fil.write(disk(), "gunzipped.txt", File.stream!(compressed, 4, [:compressed]))

      # Collected and sent as one binary, signed with its SHA-256.
      assert [_lines, _gunzipped] = requests = requests()

      for request <- requests do
        assert request.assigns.body == "one\ntwo\n"
        assert header(request, "x-amz-content-sha256") == sha256("one\ntwo\n")
      end
    end

    @tag :tmp_dir
    test "a file stream a plugin transforms is sent without the file's size", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")
      stub([response(200)])

      transforming =
        Fil.attach(disk(), :upcase, fn op, next, _opts ->
          op
          |> Fil.Op.update_content(stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))
          |> next.()
        end)

      assert {:ok, _} = Fil.write(transforming, "a.txt", File.stream!(path, 2))

      # Collected and sent as one binary, signed with its SHA-256.
      request = request!()
      assert request.assigns.body == "CONTENT"
      assert header(request, "x-amz-content-sha256") == sha256("CONTENT")
    end

    @tag :tmp_dir
    test "a size a plugin declares after a transform is sent, also when it equals the file's", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")
      stub([response(200)])

      declaring =
        Fil.attach(disk(), :upcase, fn op, next, _opts ->
          op
          |> Fil.Op.update_content(stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))
          |> Fil.Op.put_option(:size, 7)
          |> next.()
        end)

      assert {:ok, _} = Fil.write(declaring, "a.txt", {:file, path})

      request = request!()
      assert {request.assigns.body, header(request, "content-length")} == {"CONTENT", "7"}
      assert header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
    end

    test "a stream from Fil.stream/3 keeps its size through a plugin that leaves it as it is" do
      :ok = Fil.Adapter.Memory.checkout()
      source = Fil.disk(adapter: Fil.Adapter.Memory)
      {:ok, _} = Fil.write(source, "a.txt", "content")

      transform = fn fun ->
        Fil.attach(source, :transform, fn op, next, _opts ->
          op
          |> next.()
          |> Fil.Op.update_result(stream: fun)
        end)
      end

      stub([response(200), response(200)])

      identity = transform.(& &1)
      assert {:ok, _} = Fil.write(disk(), "same.txt", Fil.stream!(identity, "a.txt"))

      upcased = transform.(&Stream.map(&1, fn chunk -> String.upcase(chunk) end))
      assert {:ok, _} = Fil.write(disk(), "upcased.txt", Fil.stream!(upcased, "a.txt"))

      assert [same, upcased] = requests()
      assert {same.assigns.body, header(same, "content-length")} == {"content", "7"}
      assert header(same, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
      assert upcased.assigns.body == "CONTENT"
      assert header(upcased, "x-amz-content-sha256") == sha256("CONTENT")
    end

    @tag :tmp_dir
    test "a stream a plugin put in place of a file stream is sent without the file's size", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")
      stub([response(200)])

      replacing =
        Fil.attach(disk(), :replace, fn op, next, _opts -> next.(%{op | content: Stream.map(["replaced"], & &1)}) end)

      assert {:ok, _} = Fil.write(replacing, "a.txt", File.stream!(path, 2))

      request = request!()
      assert request.assigns.body == "replaced"
      assert header(request, "x-amz-content-sha256") == sha256("replaced")
    end

    @tag :tmp_dir
    test "an empty file stream has no size, and is one PutObject", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "empty.txt")
      File.write!(path, "")
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "empty.txt", File.stream!(path, 2))

      request = request!()
      assert request.assigns.body == ""
      assert header(request, "x-amz-content-sha256") == sha256("")
    end

    @tag :tmp_dir
    test "a file that changes size while it's sent is a conflict", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")

      for change <- [&File.write!(&1, "more", [:append]), &File.write!(&1, "short")] do
        File.write!(path, "content")
        stub([])

        changing =
          Fil.attach(disk(), :change, fn op, next, _opts ->
            change.(path)
            next.(op)
          end)

        assert {:error, %Fil.ConflictError{op: :write, path: "a.txt", reason: :size_changed}} =
                 Fil.write(changing, "a.txt", File.stream!(path, 2))

        assert requests() == []
      end
    end

    test "a small stream with a checksum is sent as one PutObject" do
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", Stream.map(["He", "llo"], & &1), size: 5, checksum: :crc32)

      request = request!()

      assert header(request, "x-amz-checksum-crc32") == "99GJgg=="
      assert header(request, "x-amz-content-sha256") == sha256("Hello")
    end

    test "if_exists: :error still sends If-None-Match: *" do
      stub([response(412, error_xml("PreconditionFailed"))])

      assert {:error, %Fil.AlreadyExistsError{}} =
               Fil.write(disk(), "a.txt", Stream.map(["x"], & &1), size: 1, if_exists: :error)

      assert header(request!(), "if-none-match") == "*"
    end
  end

  describe "uploads in parts" do
    test "a stream without a size larger than a part is uploaded in parts" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      content = :crypto.strong_rand_bytes(@part + 1)

      assert {:ok, ref} =
               Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(content, @mib), content_type: "video/mp4")

      assert ref.path == "a.bin"

      [create, first, second, complete] = requests()

      assert {create.method, create.request_path, create.query_params} == {"POST", "/a.bin", %{"uploads" => ""}}
      assert header(create, "content-type") == "video/mp4"
      assert header(create, "content-length") == "0"

      assert {first.method, first.query_params} == {"PUT", %{"partNumber" => "1", "uploadId" => "UP"}}
      assert first.assigns.body == binary_part(content, 0, @part)
      assert header(first, "x-amz-content-sha256") == sha256(first.assigns.body)

      assert second.query_params == %{"partNumber" => "2", "uploadId" => "UP"}
      assert second.assigns.body == binary_part(content, @part, 1)

      assert {complete.method, complete.query_params} == {"POST", %{"uploadId" => "UP"}}
      assert completed_parts(complete) == [{"1", ~s("e1")}, {"2", ~s("e2")}]

      # The guard creates the upload, and the writer (the test) sends the parts.
      assert create.assigns.label == {S3, :upload_guard, "a.bin"}
      refute match?({S3, _op, _key}, first.assigns.label)

      for request <- [create, first, second, complete], do: assert(header(request, "if-none-match") == nil)
    end

    test "a stream of whole parts has no empty last part" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(:binary.copy("a", 2 * @part), @mib))

      assert [_create, _first, second, complete] = requests()
      assert byte_size(second.assigns.body) == @part
      assert length(completed_parts(complete)) == 2
    end

    test "a stream that fits in one part is one PutObject" do
      stub([response(200)])
      content = :binary.copy("a", @part)

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(content, @mib), content_type: "video/mp4")

      request = request!()
      assert {request.method, request.query_params} == {"PUT", %{}}
      assert request.assigns.body == content
      assert header(request, "content-type") == "video/mp4"
    end

    test "if_exists: :error is checked when the upload completes" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", large_stream(), if_exists: :error)
      assert Enum.map(requests(), &header(&1, "if-none-match")) == [nil, nil, nil, "*"]

      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(412, error_xml("PreconditionFailed")),
        response(204)
      ])

      assert {:error, %Fil.AlreadyExistsError{reason: "PreconditionFailed", op: :write, path: "a.bin"}} =
               Fil.write(parts_disk(), "a.bin", large_stream(), if_exists: :error)

      assert_aborted(requests())
    end

    test "a failed part aborts the upload and closes the stream" do
      test = self()
      stub([response(200, initiate_xml("UP")), response(500), response(503, error_xml("SlowDown")), response(204)])

      stream =
        Stream.resource(
          fn -> 0 end,
          fn count -> {[:binary.copy("a", @mib)], count + 1} end,
          fn _count -> send(test, :closed) end
        )

      assert {:error, %Fil.UnavailableError{reason: "SlowDown"}} = Fil.write(parts_disk(), "a.bin", stream)
      assert_received :closed

      requests = requests()
      assert Enum.map(requests, & &1.method) == ["POST", "PUT", "PUT", "DELETE"]
      assert_aborted(requests)
    end

    test "a part that fails with an unavailable storage is sent once more" do
      stub([
        response(200, initiate_xml("UP")),
        {:error, :closed},
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", large_stream())

      assert [_create, failed, retried, _second, complete] = requests()
      assert failed.assigns.body == retried.assigns.body
      assert retried.query_params["partNumber"] == "1"
      assert completed_parts(complete) == [{"1", ~s("e1")}, {"2", ~s("e2")}]
    end

    test "a failed part waits before it's sent again" do
      test = self()
      disk = put_state(parts_disk(), retry_delay: 50)

      Req.Test.verify!(__MODULE__)
      Req.Test.expect(__MODULE__, &respond(&1, response(200, initiate_xml("UP")), test))

      Req.Test.expect(__MODULE__, fn conn ->
        send(test, {:sent, System.monotonic_time(:millisecond)})
        respond(conn, response(503, error_xml("SlowDown")), test)
      end)

      Req.Test.expect(__MODULE__, fn conn ->
        send(test, {:sent, System.monotonic_time(:millisecond)})
        respond(conn, part_response("e1"), test)
      end)

      for response <- [part_response("e2"), response(200, completed_xml())] do
        Req.Test.expect(__MODULE__, &respond(&1, response, test))
      end

      assert {:ok, _} = Fil.write(disk, "a.bin", large_stream())
      assert_received {:sent, failed}
      assert_received {:sent, retried}
      assert retried - failed >= 50
    end

    test "a stream that raises after a part aborts the upload" do
      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert_raise RuntimeError, "the upload broke off", fn ->
        Fil.write(parts_disk(), "a.bin", raising_after(@part + 1, fn -> raise "the upload broke off" end))
      end

      assert_aborted(requests())

      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert {:error, %Fil.ConflictError{reason: :size_changed}} =
               Fil.write(
                 parts_disk(),
                 "a.bin",
                 raising_after(@part + 1, fn -> raise %Fil.ConflictError{reason: :size_changed} end)
               )

      assert_aborted(requests())
    end

    test "an error inside the 200 of the completion aborts the upload" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, "\n   \n" <> error_xml("InternalError")),
        response(204)
      ])

      assert {:error, %Fil.UnavailableError{reason: "InternalError"}} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert_aborted(requests())
    end

    test "a completion with a result after whitespace succeeds" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, "\n  " <> completed_xml())
      ])

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", large_stream())
    end

    test "a failed create has nothing to abort" do
      stub([response(403, error_xml("AccessDenied"))])
      assert {:error, %Fil.AccessDeniedError{reason: "AccessDenied"}} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert [%{method: "POST"}] = requests()

      stub([response(200, "<InitiateMultipartUploadResult/>")])
      assert {:error, %Fil.UnavailableError{reason: :invalid_xml}} = Fil.write(parts_disk(), "a.bin", large_stream())
    end

    test "a failed abort still returns the error of the write" do
      stub([response(200, initiate_xml("UP")), response(400, error_xml("InvalidArgument")), response(500)])

      assert {:error, %Fil.UnknownError{reason: "InvalidArgument"}} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert_aborted(requests())
    end

    test "an upload aborted from outside is a conflict" do
      stub([response(200, initiate_xml("UP")), response(404, error_xml("NoSuchUpload")), response(404)])

      assert {:error, %Fil.ConflictError{reason: "NoSuchUpload"}} = Fil.write(parts_disk(), "a.bin", large_stream())
    end

    test "a part without an ETag is an unknown error" do
      stub([response(200, initiate_xml("UP")), response(200), response(204)])

      assert {:error, %Fil.UnknownError{reason: :missing_etag}} = Fil.write(parts_disk(), "a.bin", large_stream())
    end

    test "a stream that needs more parts than S3 allows stops before the last one" do
      disk = max_parts(parts_disk(), 2)

      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      assert {:ok, _} = Fil.write(disk, "a.bin", AdapterCase.chunked(:binary.copy("a", 2 * @part), @mib))

      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert {:error, %Fil.InvalidContentError{reason: :too_many_parts}} =
               Fil.write(disk, "a.bin", AdapterCase.chunked(:binary.copy("a", 2 * @part + 1), @mib))

      assert_aborted(requests())
    end

    test "the upload of a killed writer is aborted" do
      test = self()
      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])
      disk = parts_disk()

      writer =
        spawn(fn ->
          Process.put(:"$callers", [test])
          Fil.write(disk, "a.bin", raising_after(@part + 1, fn -> Process.sleep(:infinity) end))
        end)

      assert_receive {__MODULE__, %{method: "PUT", query_params: %{"partNumber" => "1"}}}, 5_000
      Process.exit(writer, :kill)

      assert_receive {__MODULE__, %{method: "DELETE"} = abort}, 5_000
      assert abort.query_params == %{"uploadId" => "UP"}
    end

    test "a stream over 5 GiB is uploaded in parts, even with its size" do
      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert_raise RuntimeError, "the upload broke off", fn ->
        Fil.write(parts_disk(), "a.bin", raising_after(@part + 3 * @mib, fn -> raise "the upload broke off" end),
          size: 6 * 1024 ** 3
        )
      end

      assert [create, first, _abort] = requests()
      assert create.query_params == %{"uploads" => ""}
      assert byte_size(first.assigns.body) == @part
    end

    test "a known size gets parts large enough to fit S3's limit on parts" do
      # 6 GiB in at most 1,000 parts needs 6.4 MiB each, rounded up to 7 MiB.
      disk = max_parts(parts_disk(), 1_000)
      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert_raise RuntimeError, fn ->
        Fil.write(disk, "a.bin", raising_after(10 * @mib, fn -> raise "the upload broke off" end), size: 6 * 1024 ** 3)
      end

      assert [_create, first, _abort] = requests()
      assert byte_size(first.assigns.body) == 7 * @mib
    end

    test "a size over 5 TiB is refused before the stream is read" do
      stub([])

      stream = Stream.map([:never], fn _chunk -> flunk("the stream was read") end)

      assert {:error, %Fil.InvalidContentError{reason: "EntityTooLarge"}} =
               Fil.write(parts_disk(), "a.bin", stream, size: 5 * 1024 ** 4 + 1)

      assert requests() == []
    end

    test "a CRC32 covers the parts and the whole object" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      content = :crypto.strong_rand_bytes(@part + 1)
      first_part = binary_part(content, 0, @part)

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(content, @mib), checksum: :crc32)

      [create, first, second, complete] = requests()

      assert header(create, "x-amz-checksum-algorithm") == "CRC32"
      assert header(create, "x-amz-checksum-type") == "FULL_OBJECT"
      assert header(first, "x-amz-checksum-crc32") == crc32(first_part)
      assert header(second, "x-amz-checksum-crc32") == crc32(binary_part(content, @part, 1))
      assert header(complete, "x-amz-checksum-crc32") == crc32(content)
      assert header(complete, "x-amz-checksum-type") == "FULL_OBJECT"

      assert completed_checksums(complete, "ChecksumCRC32") == [
               crc32(first_part),
               crc32(binary_part(content, @part, 1))
             ]
    end

    test "a SHA-256 covers each part" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      content = :crypto.strong_rand_bytes(@part + 1)
      digests = Enum.map([binary_part(content, 0, @part), binary_part(content, @part, 1)], &sha256_base64/1)

      assert {:ok, _} =
               Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(content, @mib), checksum: :sha256, size: @part + 1)

      [create, first, second, complete] = requests()

      assert header(create, "x-amz-checksum-algorithm") == "SHA256"
      assert header(create, "x-amz-checksum-type") == nil
      assert [header(first, "x-amz-checksum-sha256"), header(second, "x-amz-checksum-sha256")] == digests
      assert completed_checksums(complete, "ChecksumSHA256") == digests
      assert header(complete, "x-amz-checksum-sha256") == nil
      assert header(complete, "x-amz-checksum-type") == nil
    end

    test "a completion whose content doesn't match its checksum is aborted" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(400, error_xml("BadDigest")),
        response(204)
      ])

      assert {:error, %Fil.ChecksumMismatchError{reason: "BadDigest"}} =
               Fil.write(parts_disk(), "a.bin", large_stream(), checksum: :crc32)

      assert_aborted(requests())
    end

    test "a stream whose size turns out wrong after the first part aborts the upload" do
      # With `size:`, `Fil` and `Fil.Op` each hold a chunk back until the next one arrives, so part 1 goes out after
      # seven chunks of 1 MiB.
      nine_mib = :binary.copy("a", 9 * @mib)

      for {opts, message} <- [
            {[size: 8 * @mib, checksum: :crc32],
             "the content has more than 8388608 bytes, but the :size option is 8388608"},
            {[size: 10 * @mib, checksum: :crc32], "the content has 9437184 bytes, but the :size option is 10485760"},
            {[size: 6 * 1024 ** 3], "the content has 9437184 bytes, but the :size option is 6442450944"}
          ] do
        stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

        assert_raise ArgumentError, message, fn ->
          Fil.write(parts_disk(), "a.bin", AdapterCase.chunked(nine_mib, @mib), opts)
        end

        requests = requests()
        assert Enum.map(requests, & &1.method) == ["POST", "PUT", "DELETE"]
        assert_aborted(requests)
      end
    end

    test "only parts are sent again" do
      stub([response(503, error_xml("SlowDown"))])
      assert {:error, %Fil.UnavailableError{reason: "SlowDown"}} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert Enum.map(requests(), & &1.method) == ["POST"]

      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(500),
        response(503)
      ])

      assert {:error, %Fil.UnavailableError{reason: {:http_status, 500}}} =
               Fil.write(parts_disk(), "a.bin", large_stream())

      assert Enum.map(requests(), & &1.method) == ["POST", "PUT", "PUT", "POST", "DELETE"]

      # A second abort would take the spare response, which is used up by hand afterwards.
      stub([
        response(200, initiate_xml("UP")),
        response(400, error_xml("InvalidArgument")),
        response(503),
        response(204)
      ])

      assert {:error, %Fil.UnknownError{}} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert Enum.map(requests(), & &1.method) == ["POST", "PUT", "DELETE"]

      assert {:ok, %{status: 204}} = Req.request([url: "https://spare.example.com/"] ++ req_options())
    end

    test "leaves nothing in the writer's mailbox" do
      stub([
        response(200, initiate_xml("UP")),
        part_response("e1"),
        part_response("e2"),
        response(200, completed_xml())
      ])

      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert_empty_mailbox()

      stub([response(200, initiate_xml("UP")), response(400, error_xml("InvalidArgument")), response(204)])
      assert {:error, _} = Fil.write(parts_disk(), "a.bin", large_stream())
      assert_empty_mailbox()

      stub([response(200, initiate_xml("UP")), part_response("e1"), response(204)])

      assert_raise RuntimeError, fn ->
        Fil.write(parts_disk(), "a.bin", raising_after(@part + 1, fn -> raise "the upload broke off" end))
      end

      assert_empty_mailbox()

      stub([response(200)])
      assert {:ok, _} = Fil.write(parts_disk(), "a.bin", AdapterCase.chunked("small", 2))
      assert_empty_mailbox()
    end

    test "the part size is at least 5 MiB" do
      assert_raise ArgumentError, ~r/invalid value for :part_size option/, fn -> disk(part_size: @part - 1) end
    end
  end

  describe "copies from another disk" do
    setup do
      Fil.Adapter.Memory.checkout()
      {:ok, memory: Fil.disk(adapter: Fil.Adapter.Memory)}
    end

    test "stream with the source's size", %{memory: memory} do
      stub([response(200)])
      {:ok, source} = Fil.write(memory, "a.txt", "Hello, World")

      assert {:ok, _} = Fil.cp(source, Fil.ref(disk(), "b.txt"))

      request = request!()

      assert request.assigns.body == "Hello, World"
      assert header(request, "content-length") == "12"
      assert header(request, "x-amz-content-sha256") == "UNSIGNED-PAYLOAD"
    end

    test "are collected when a plugin on the source changes the content", %{memory: memory} do
      stub([response(200)])
      {:ok, _} = Fil.write(memory, "a.txt", "Hello")

      shouting =
        Fil.attach(memory, :shout, fn
          %Fil.Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Fil.Op.update_result(stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))

          op, next, _opts ->
            next.(op)
        end)

      assert {:ok, _} = Fil.cp(shouting, "a.txt", Fil.ref(disk(), "b.txt"))

      request = request!()

      assert request.assigns.body == "HELLO"
      assert header(request, "x-amz-content-sha256") == sha256("HELLO")
    end
  end

  describe "stream/2" do
    test "checks with HeadObject and downloads with GetObject when the stream is read" do
      stub([response(200), response(200, ["Hel", "lo"])])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt")
      assert [%{method: "HEAD", request_path: "/a.txt"}] = requests()

      assert Enum.to_list(stream) == ["Hel", "lo"]
      assert [%{method: "GET", request_path: "/a.txt"} = get] = requests()
      assert header(get, "x-amz-checksum-mode") == nil
      assert get.assigns.label == {S3, :stream, "a.txt"}
    end

    test "downloads again each time the stream is read" do
      stub([response(200), response(200, "one"), response(200, "two")])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt")
      assert Enum.join(stream) == "one"
      assert Enum.join(stream) == "two"
    end

    test "stops the download when the stream is halted" do
      test = self()

      Req.Test.verify!(__MODULE__)
      Req.Test.expect(__MODULE__, &send_resp(&1, 200, ""))

      Req.Test.expect(__MODULE__, fn conn ->
        send(test, {:download, self()})
        reply(conn, response(200, ["a", "b", "c"]))
      end)

      assert {:ok, stream} = Fil.stream(disk(), "a.txt")
      assert Enum.take(stream, 1) == ["a"]

      assert_received {:download, download}
      monitor = Process.monitor(download)
      assert_receive {:DOWN, ^monitor, :process, ^download, _reason}
      refute_received _leftover
    end

    test "a reader idle for longer than :stream_idle_timeout ends the download and gets Fil.UnavailableError" do
      disk = disk(stream_idle_timeout: 50)
      test = self()

      Req.Test.verify!(__MODULE__)
      Req.Test.expect(__MODULE__, &send_resp(&1, 200, ""))

      Req.Test.expect(__MODULE__, fn conn ->
        send(test, {:download, self()})
        reply(conn, response(200, ["a", "b", "c"]))
      end)

      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      error =
        assert_raise Fil.UnavailableError, fn ->
          Enum.each(stream, fn "a" ->
            assert_received {:download, download}
            monitor = Process.monitor(download)
            assert_receive {:DOWN, ^monitor, :process, ^download, _reason}, 1_000
          end)
        end

      assert {error.op, error.path, error.disk, error.reason} == {:read, "a.txt", disk, :idle_timeout}
    end

    test "a reader that keeps within :stream_idle_timeout gets the whole content, however long it takes" do
      chunks = Enum.map(1..30, &Integer.to_string/1)
      stub([response(200), response(200, chunks)])

      disk = disk(stream_idle_timeout: 100)
      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      assert stream
             |> Stream.each(fn _chunk -> Process.sleep(20) end)
             |> Enum.to_list() == chunks
    end

    test "stream_idle_timeout: :infinity never ends the download" do
      test = self()

      Req.Test.verify!(__MODULE__)
      Req.Test.expect(__MODULE__, &send_resp(&1, 200, ""))

      Req.Test.expect(__MODULE__, fn conn ->
        send(test, {:download, self()})
        reply(conn, response(200, ["a", "b"]))
      end)

      disk = disk(stream_idle_timeout: :infinity)
      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      read =
        Enum.map(stream, fn
          "a" ->
            assert_received {:download, download}
            monitor = Process.monitor(download)
            refute_receive {:DOWN, ^monitor, :process, ^download, _reason}, 200
            "a"

          chunk ->
            chunk
        end)

      assert read == ["a", "b"]
    end

    test "a missing object is asked again with GetObject, for the error code" do
      stub([response(404), response(404, error_xml("NoSuchBucket"))])

      assert {:error, %Fil.ConfigurationError{op: :read, reason: "NoSuchBucket"}} = Fil.stream(disk(), "a.txt")
      assert Enum.map(requests(), & &1.method) == ["HEAD", "GET"]

      stub([response(404), response(404, error_xml("NoSuchKey"))])
      assert {:error, %Fil.NotFoundError{reason: "NoSuchKey"}} = Fil.stream(disk(), "a.txt")
    end

    test "another HeadObject failure is returned right away" do
      stub([response(403)])

      assert {:error, %Fil.AccessDeniedError{reason: {:http_status, 403}}} = Fil.stream(disk(), "a.txt")
    end

    test "a failed download raises with the context" do
      disk = disk()
      stub([response(200), response(503, error_xml("SlowDown"))])

      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      error = assert_raise Fil.UnavailableError, fn -> Enum.to_list(stream) end
      assert {error.op, error.path, error.disk, error.reason} == {:read, "a.txt", disk, "SlowDown"}
    end

    test "a lost connection raises" do
      stub([response(200), {:error, :closed}])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt")
      assert_raise Fil.UnavailableError, ~r/:closed/, fn -> Enum.to_list(stream) end
    end

    test "verify_checksum: true checks the download against the stored checksum" do
      checksum = [{"x-amz-checksum-crc32", "99GJgg=="}]

      stub([response(200, "", checksum), response(200, ["Hel", "lo"], checksum)])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)
      assert Enum.join(stream) == "Hello"
      assert Enum.map(requests(), &header(&1, "x-amz-checksum-mode")) == ["ENABLED", "ENABLED"]

      stub([response(200, "", checksum), response(200, ["Hel", "lø"], checksum)])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)

      assert_raise Fil.ChecksumMismatchError, ~r/could not read "a.txt"/, fn -> Enum.to_list(stream) end
    end

    test "verify_checksum: true reads objects without a checksum unchecked" do
      stub([response(200), response(200, "Hellø")])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)
      assert Enum.join(stream) == "Hellø"
    end
  end

  describe "ranges" do
    test "a read sends a Range header" do
      stub([response(206, "234"), response(206, "789")])

      assert Fil.read(disk(), "a.txt", offset: 2, length: 3) == {:ok, "234"}
      assert Fil.read(disk(), "a.txt", offset: 7) == {:ok, "789"}
      assert Enum.map(requests(), &header(&1, "range")) == ["bytes=2-4", "bytes=7-"]
    end

    test "a range from the end on is empty" do
      stub([response(416, error_xml("InvalidRange"))])

      assert Fil.read(disk(), "a.txt", offset: 10) == {:ok, ""}
    end

    test "a server that ignores the Range header sends the whole object, which is cut" do
      stub([response(200, "0123456789")])

      assert Fil.read(disk(), "a.txt", offset: 2, length: 3) == {:ok, "234"}
    end

    test "a stream clamps the range to the size from the HeadObject" do
      stub([response(200, "", [{"content-length", "10"}]), response(206, ["78", "9"])])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 7, length: 5)
      assert Enum.join(stream) == "789"
      assert [%{method: "HEAD"}, %{method: "GET"} = get] = requests()
      assert header(get, "range") == "bytes=7-9"
    end

    test "a stream cuts the range from a 200 of a server that ignores the Range header, and stops the download" do
      stub([response(200, "", [{"content-length", "10"}]), response(200, ["01", "2345", "6789"])])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 3, length: 2)
      assert Enum.join(stream) == "34"
    end

    test "a stream cuts a 206 that holds more than the range to the range" do
      stub([response(200, "", [{"content-length", "10"}]), response(206, ["34", "567"])])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 3, length: 3)
      assert Enum.join(stream) == "345"
    end

    test "a stream without a size from the HeadObject sends the range as it is" do
      stub([response(200), response(206, "789")])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 7)
      assert Enum.join(stream) == "789"
      assert [%{method: "HEAD"}, get] = requests()
      assert header(get, "range") == "bytes=7-"
    end

    test "a stream of an empty range downloads nothing" do
      stub([response(200, "", [{"content-length", "10"}])])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 10)
      assert Enum.to_list(stream) == []
      assert [%{method: "HEAD"}] = requests()
    end

    test "a stream of a range that fails raises with the error" do
      stub([response(200, "", [{"content-length", "10"}]), response(403, error_xml("AccessDenied"))])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", offset: 2)
      assert_raise Fil.AccessDeniedError, fn -> Enum.to_list(stream) end
    end
  end

  describe "rm/1" do
    test "is idempotent" do
      stub([response(204), response(404)])

      assert {:ok, _} = Fil.rm(disk(), "a.txt")
      assert {:ok, _} = Fil.rm(disk(), "a.txt")

      assert Enum.map(requests(), & &1.method) == ["DELETE", "DELETE"]
    end

    test "a missing bucket is still an error" do
      stub([response(404, error_xml("NoSuchBucket"))])

      assert {:error, %Fil.ConfigurationError{reason: "NoSuchBucket"}} = Fil.rm(disk(), "a.txt")
    end
  end

  describe "cp/2 and rename/2" do
    test "copy sends the source as a header" do
      stub([response(200, "<CopyObjectResult/>")])

      assert {:ok, ref} = Fil.cp(disk(), "a b.txt", "copies/a.txt")

      request = request!()

      assert ref.path == "copies/a.txt"
      assert request.method == "PUT"
      assert request_url(request) == "https://bucket.s3.eu-central-1.amazonaws.com/copies/a.txt"
      assert header(request, "x-amz-copy-source") == "/bucket/a%20b.txt"
    end

    test "copy notices a failure reported inside a 200" do
      stub([response(200, error_xml("InternalError"))])

      assert {:error, %Fil.UnavailableError{reason: "InternalError"}} = Fil.cp(disk(), "a.txt", "b.txt")
    end

    test "copy notices a failure after the whitespace that kept the connection alive" do
      stub([response(200, "\n  \n" <> error_xml("InternalError"))])

      assert {:error, %Fil.UnavailableError{reason: "InternalError"}} = Fil.cp(disk(), "a.txt", "b.txt")
    end

    test "copy succeeds when the 200 has a result, or a body that can't be read" do
      stub([response(200, "\n  <CopyObjectResult><ETag>\"a\"</ETag></CopyObjectResult>"), response(200, "<Err")])

      assert {:ok, _} = Fil.cp(disk(), "a.txt", "b.txt")
      assert {:ok, _} = Fil.cp(disk(), "a.txt", "b.txt")
    end

    test "a missing source is not found" do
      stub([response(404, error_xml("NoSuchKey")), response(400, error_xml("NoSuchKey"))])

      assert {:error, %Fil.NotFoundError{path: "a.txt"}} = Fil.cp(disk(), "a.txt", "b.txt")
      assert {:error, %Fil.NotFoundError{path: "a.txt"}} = Fil.cp(disk(), "a.txt", "b.txt")
    end

    test "a plain 400 checks whether the source exists" do
      stub([response(400, error_xml("InvalidArgument")), response(404)])

      assert {:error, %Fil.NotFoundError{reason: {:http_status, 404}}} = Fil.cp(disk(), "a.txt", "b.txt")
      assert [%{method: "PUT"}, %{method: "HEAD"} = head] = requests()
      assert request_url(head) == "https://bucket.s3.eu-central-1.amazonaws.com/a.txt"

      stub([response(400, error_xml("InvalidArgument")), response(200)])

      assert {:error, %Fil.UnknownError{reason: "InvalidArgument"}} = Fil.cp(disk(), "a.txt", "b.txt")
    end

    test "rename copies and then deletes" do
      stub([response(200, "<CopyObjectResult/>"), response(204)])

      assert {:ok, ref} = Fil.rename(disk(), "a.txt", "b.txt")

      assert ref.path == "b.txt"
      assert Enum.map(requests(), & &1.method) == ["PUT", "DELETE"]
    end

    test "if_exists: :error sends If-None-Match: * with the copy" do
      stub([response(200, "<CopyObjectResult/>"), response(200, "<CopyObjectResult/>")])

      assert {:ok, _} = Fil.cp(disk(), "a.txt", "b.txt", if_exists: :error)
      assert header(request!(), "if-none-match") == "*"

      assert {:ok, _} = Fil.cp(disk(), "a.txt", "b.txt")
      assert header(request!(), "if-none-match") == nil
    end

    test "a copy that finds the destination fails with its path" do
      stub([response(412, error_xml("PreconditionFailed")), response(409, error_xml("ConditionalRequestConflict"))])

      assert {:error, %Fil.AlreadyExistsError{op: :cp, path: "b.txt", reason: "PreconditionFailed"}} =
               Fil.cp(disk(), "a.txt", "b.txt", if_exists: :error)

      assert {:error, %Fil.AlreadyExistsError{op: :cp, path: "b.txt", reason: "ConditionalRequestConflict"}} =
               Fil.cp(disk(), "a.txt", "b.txt", if_exists: :error)
    end

    test "a rename that finds the destination keeps the source" do
      stub([response(412, error_xml("PreconditionFailed"))])

      assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "b.txt"}} =
               Fil.rename(disk(), "a.txt", "b.txt", if_exists: :error)

      assert [%{method: "PUT"} = copy] = requests()
      assert header(copy, "if-none-match") == "*"
    end
  end

  describe "copies over 5 GiB" do
    test "a copy that CopyObject refuses is copied in parts when the source is over 5 GiB" do
      for code <- ["InvalidRequest", "EntityTooLarge"] do
        stub([response(400, error_xml(code)), large_head() | large_copy_responses()])

        assert {:ok, ref} = Fil.cp(disk(), "a.bin", "copy.bin")
        assert ref.path == "copy.bin"

        [copy_object, head, create | rest] = requests()
        {parts, [complete]} = Enum.split(rest, -1)

        assert header(copy_object, "x-amz-copy-source") == "/bucket/a.bin"
        assert {head.method, head.request_path} == {"HEAD", "/a.bin"}
        assert {create.method, create.request_path, create.query_params} == {"POST", "/copy.bin", %{"uploads" => ""}}

        for {part, number} <- Enum.with_index(parts, 1) do
          assert {part.method, part.request_path} == {"PUT", "/copy.bin"}
          assert part.query_params == %{"partNumber" => Integer.to_string(number), "uploadId" => "UP"}
          assert header(part, "x-amz-copy-source") == "/bucket/a.bin"
          assert header(part, "x-amz-copy-source-if-match") == ~s("source-etag")
          assert part.assigns.body == ""
        end

        # Equal parts of 512 MiB that cover the object without gaps or overlaps.
        ranges = Enum.map(parts, &copied_range/1)
        assert ranges == for(first <- 0..(@large - 1)//(512 * @mib), do: {first, first + 512 * @mib - 1})

        assert {complete.method, complete.request_path, complete.query_params} ==
                 {"POST", "/copy.bin", %{"uploadId" => "UP"}}

        assert completed_parts(complete) == for(number <- 1..12, do: {Integer.to_string(number), ~s("e#{number}")})
        assert header(complete, "if-none-match") == nil
      end
    end

    test "the upload keeps the content type, the metadata and the content headers of the source" do
      disk = disk(req_options: [adapter: LargeCopy])
      assert {:ok, _} = Fil.cp(disk, "a.bin", "copy.bin")

      assert_received {LargeCopy, :post, "uploads=", headers}

      assert %{
               "content-type" => ["video/mp4"],
               "x-amz-meta-owner" => ["ada"],
               "cache-control" => ["max-age=60"],
               "content-disposition" => ["attachment"],
               "content-encoding" => ["gzip"]
             } = headers

      refute Map.has_key?(headers, "etag")
      refute Map.has_key?(headers, "last-modified")
    end

    test "if_exists: :error is checked when the upload completes" do
      stub(
        [response(400, error_xml("InvalidRequest")), large_head(), response(200, initiate_xml("UP"))] ++
          copy_part_responses(12) ++ [response(412, error_xml("PreconditionFailed")), response(204)]
      )

      assert {:error, %Fil.AlreadyExistsError{op: :cp, path: "copy.bin"}} =
               Fil.cp(disk(), "a.bin", "copy.bin", if_exists: :error)

      [copy_object | requests] = requests()
      assert header(copy_object, "if-none-match") == "*"

      assert [complete, abort] = Enum.take(requests, -2)
      assert header(complete, "if-none-match") == "*"
      assert {abort.method, abort.query_params} == {"DELETE", %{"uploadId" => "UP"}}
    end

    test "a source that changes during the copy aborts the upload and is a conflict" do
      for failed <- [response(412, error_xml("PreconditionFailed")), response(200, error_xml("PreconditionFailed"))] do
        stub([
          response(400, error_xml("InvalidRequest")),
          large_head(),
          response(200, initiate_xml("UP")),
          copy_part_response("e1"),
          failed,
          response(204)
        ])

        assert {:error, %Fil.ConflictError{reason: :source_changed, op: :cp, path: "a.bin"}} =
                 Fil.cp(disk(), "a.bin", "copy.bin")

        abort = List.last(requests())
        assert {abort.method, abort.request_path, abort.query_params} == {"DELETE", "/copy.bin", %{"uploadId" => "UP"}}
      end
    end

    test "a part that fails aborts the upload" do
      stub([
        response(400, error_xml("InvalidRequest")),
        large_head(),
        response(200, initiate_xml("UP")),
        response(403, error_xml("AccessDenied")),
        response(204)
      ])

      assert {:error, %Fil.AccessDeniedError{reason: "AccessDenied"}} = Fil.cp(disk(), "a.bin", "copy.bin")

      assert ["PUT", "HEAD", "POST", "PUT", "DELETE"] == Enum.map(requests(), & &1.method)
    end

    test "a refused copy of a source of 5 GiB or less or without an ETag fails, and a missing source is not found" do
      head = response(200, "", [{"content-length", Integer.to_string(5 * 1024 ** 3)}])
      stub([response(400, error_xml("InvalidRequest")), head])

      assert {:error, %Fil.UnknownError{reason: "InvalidRequest"}} = Fil.cp(disk(), "a.bin", "copy.bin")

      stub([response(400, error_xml("EntityTooLarge")), head])

      assert {:error, %Fil.InvalidContentError{reason: "EntityTooLarge"}} = Fil.cp(disk(), "a.bin", "copy.bin")

      without_etag = response(200, "", [{"content-length", Integer.to_string(@large)}])
      stub([response(400, error_xml("InvalidRequest")), without_etag])

      assert {:error, %Fil.UnknownError{reason: "InvalidRequest"}} = Fil.cp(disk(), "a.bin", "copy.bin")

      stub([response(400, error_xml("InvalidRequest")), response(404)])

      assert {:error, %Fil.NotFoundError{reason: {:http_status, 404}}} = Fil.cp(disk(), "a.bin", "copy.bin")
    end

    test "a rename copies in parts and then deletes the source" do
      stub(
        Enum.concat([
          [response(400, error_xml("InvalidRequest")), large_head()],
          large_copy_responses(),
          [response(204)]
        ])
      )

      assert {:ok, ref} = Fil.rename(disk(), "a.bin", "copy.bin")
      assert ref.path == "copy.bin"

      delete = List.last(requests())
      assert {delete.method, delete.request_path, delete.query_params} == {"DELETE", "/a.bin", %{}}
    end
  end

  describe "ls/2" do
    test "asks for one level and pages through the results" do
      stub([response(200, list_page_one()), response(200, list_page_two())])

      assert {:ok, refs} = Fil.ls(disk(), "photos")

      assert Enum.map(refs, & &1.path) == [
               "photos/2025",
               "photos/2026",
               "photos/a.jpg",
               "photos/b.jpg"
             ]

      assert Enum.map(refs, & &1.stat.type) == [:directory, :directory, :regular, :regular]

      [first, second] = requests()

      assert first.query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "photos/",
               "delimiter" => "/"
             }

      assert second.query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "photos/",
               "delimiter" => "/",
               "continuation-token" => "1ueGcxLPRx1Tr"
             }
    end

    test "fills in the stat snapshot from the listing" do
      stub([response(200, list_page_two())])

      assert {:ok, [directory, ref]} = Fil.ls(disk(), "photos")

      assert directory.path == "photos/2026"
      assert directory.stat == %Fil.Stat{type: :directory}
      assert ref.path == "photos/b.jpg"
      assert ref.stat.size == 2048
      assert ref.stat.etag == "b0b0b0"
      assert ref.stat.mtime == ~U[2026-02-03 04:05:06Z]
      assert ref.disk == disk()
    end

    test "recursive listings drop the delimiter" do
      stub([response(200, list_page_two())])

      assert {:ok, _} = Fil.ls(disk(), "photos", recursive: true)

      assert request!().query_params == %{"list-type" => "2", "encoding-type" => "url", "prefix" => "photos/"}
    end

    test "the disk root lists without a prefix" do
      stub([response(200, list_page_two())])

      assert {:ok, _} = Fil.ls(disk())

      assert request!().query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "",
               "delimiter" => "/"
             }
    end

    test "skips the directory marker object" do
      stub([response(200, list_with_marker())])

      assert {:ok, refs} = Fil.ls(disk(), "photos")

      assert Enum.map(refs, & &1.path) == ["photos/a.jpg"]
    end

    test "a recursive listing lists directory markers as directories" do
      stub([response(200, list_recursive_with_marker()), response(200, list_recursive_with_marker())])

      assert {:ok, refs} = Fil.ls(disk(), "photos", recursive: true)
      assert Enum.map(refs, & &1.path) == ["photos/2026/b.jpg", "photos/a.jpg"]

      assert {:ok, refs} = Fil.ls(disk(), "photos", recursive: true, type: :directory)
      assert Enum.map(refs, & &1.path) == ["photos/2026", "photos/empty"]
    end

    test "lists a name that's a file and a directory once per type" do
      stub([response(200, file_and_directory_page())])

      assert {:ok, refs} = Fil.ls(disk(), "dir")
      assert Enum.map(refs, &{&1.path, &1.stat.type}) == [{"dir/x", :regular}, {"dir/x", :directory}]

      stub([response(200, file_and_directory_page())])

      assert {:ok, [directory]} = Fil.ls(disk(), "dir", type: :directory)
      assert directory.path == "dir/x"
    end

    test "a wildcard finds the files under a directory named like a file" do
      stub([response(200, file_and_directory_page()), response(200, keys_page(["dir/x/y"], nil))])

      assert {:ok, refs} = Fil.wildcard(disk(), "dir/*/y")
      assert Enum.map(refs, & &1.path) == ["dir/x/y"]
    end

    test "leaves out keys with an empty segment or a leading slash, so no ref names another key" do
      stub([
        response(200, keys_page(["lead"], nil, ["/", "dir/"])),
        response(200, keys_page(["dir/x"], nil, ["dir//"])),
        response(200, keys_page(["/lead", "dir//x", "dir/x", "lead"], nil))
      ])

      assert {:ok, refs} = Fil.ls(disk(), ".")
      assert Enum.map(refs, & &1.path) == ["dir", "lead"]

      assert {:ok, refs} = Fil.ls(disk(), "dir")
      assert Enum.map(refs, & &1.path) == ["dir/x"]

      assert {:ok, refs} = Fil.wildcard(disk(), "**")
      assert Enum.map(refs, & &1.path) == ["dir", "dir/x", "lead"]
    end

    test "an unparsable body is unavailable" do
      stub([response(200, "not xml at all")])

      assert {:error, %Fil.UnavailableError{reason: :invalid_xml}} = Fil.ls(disk(), "photos")
    end

    test "asks for URL-encoded keys and decodes them, so a key with a control character doesn't break the listing" do
      stub([response(200, list_url_encoded())])

      assert {:ok, refs} = Fil.ls(disk(), "photos")

      assert Enum.map(refs, & &1.path) == ["photos/a b+c.jpg", "photos/sub dir"]
      assert request!().query_params["encoding-type"] == "url"
    end
  end

  describe "stat/1 and dir?/1" do
    test "reads the object headers" do
      stub([
        response(200, "", [
          {"content-length", "1024"},
          {"content-type", "image/jpeg"},
          {"etag", "\"d41d8cd98f00b204e9800998ecf8427e\""},
          {"last-modified", "Wed, 21 Oct 2015 07:28:00 GMT"}
        ])
      ])

      assert {:ok, stat} = Fil.stat(disk(), "a.jpg")

      assert stat.size == 1024
      assert stat.type == :regular
      assert stat.content_type == "image/jpeg"
      assert stat.etag == "d41d8cd98f00b204e9800998ecf8427e"
      assert stat.mtime == ~U[2015-10-21 07:28:00Z]
      assert request!().method == "HEAD"
    end

    test "falls back to a prefix probe" do
      stub([response(404), response(200, list_page_two())])

      assert {:ok, %Fil.Stat{type: :directory}} = Fil.stat(disk(), "photos")
      assert Enum.map(requests(), & &1.method) == ["HEAD", "GET"]
    end

    test "dir? lists the prefix without a HEAD" do
      stub([response(200, list_page_two())])
      assert Fil.dir?(disk(), "photos")

      assert [request] = requests()
      assert request.method == "GET"

      assert request.query_params == %{
               "list-type" => "2",
               "encoding-type" => "url",
               "prefix" => "photos/",
               "delimiter" => "/",
               "max-keys" => "2"
             }

      stub([response(200, empty_list())])
      refute Fil.dir?(disk(), "a.jpg")
      assert [%{method: "GET"}] = requests()
    end

    test "dir? doesn't count the directory's own marker" do
      stub([response(200, list_with_marker())])
      assert Fil.dir?(disk(), "photos")

      stub([response(200, list_only_marker())])
      refute Fil.dir?(disk(), "photos")
    end

    test "regular? sends one HEAD and no prefix probe" do
      stub([response(404)])
      refute Fil.regular?(disk(), "photos")
      assert [%{method: "HEAD"}] = requests()

      stub([response(200, "", [{"content-length", "1"}])])
      assert Fil.regular?(disk(), "a.jpg")
      assert [%{method: "HEAD"}] = requests()
    end

    test "stat with type: :regular is not found without a probe" do
      stub([response(404)])

      assert {:error, %Fil.NotFoundError{reason: {:http_status, 404}}} = Fil.stat(disk(), "photos", type: :regular)
      assert [%{method: "HEAD"}] = requests()
    end

    test "a missing key with nothing under it is not found" do
      stub([response(404), response(200, empty_list())])

      assert {:error, %Fil.NotFoundError{reason: {:http_status, 404}}} = Fil.stat(disk(), "photos")
    end

    test "the disk root is always a directory" do
      stub([])

      assert {:ok, %Fil.Stat{type: :directory}} = Fil.stat(disk(), ".")
      assert requests() == []
    end
  end

  describe "rm_rf/1" do
    test "lists and then deletes every key underneath" do
      stub([response(404), response(200, list_recursive()), response(204), response(204)])

      assert {:ok, 2} = Fil.rm_rf(disk(), "photos")

      [file, list, first, second] = requests()

      assert {file.method, file.request_path} == {"HEAD", "/photos"}
      assert list.query_params == %{"list-type" => "2", "encoding-type" => "url", "prefix" => "photos/"}
      assert Enum.map([first, second], & &1.method) == ["DELETE", "DELETE"]

      assert Enum.map([first, second], & &1.request_path) == [
               "/photos/a.jpg",
               "/photos/2026/b.jpg"
             ]
    end

    test "removes a file named like the directory" do
      stub([
        response(200, "", [{"content-length", "1"}]),
        response(204),
        response(200, keys_page(["photos/a.jpg"], nil)),
        response(204)
      ])

      assert {:ok, 2} = Fil.rm_rf(disk(), "photos")

      [file, first, _list, second] = requests()

      assert {file.method, file.request_path} == {"HEAD", "/photos"}
      assert Enum.map([first, second], & &1.request_path) == ["/photos", "/photos/a.jpg"]
    end

    test "lists the directory with a slash, so siblings that only share a name prefix stay" do
      stub([response(404), response(200, empty_list())])

      assert {:ok, 0} = Fil.rm_rf(disk(), "photos")

      [file, list] = requests()

      assert {file.method, file.request_path} == {"HEAD", "/photos"}
      assert list.query_params == %{"list-type" => "2", "encoding-type" => "url", "prefix" => "photos/"}
    end

    test "stops at the first key it cannot delete" do
      stub([response(404), response(200, list_recursive()), response(403, error_xml("AccessDenied"))])

      assert {:error, %Fil.AccessDeniedError{reason: "AccessDenied"}} = Fil.rm_rf(disk(), "photos")
    end

    test "deletes the keys of each page before it lists the next" do
      stub([
        response(404),
        response(200, keys_page(["photos/c.jpg", "photos/d.jpg"], "token-2")),
        response(204),
        response(204),
        response(200, keys_page(["photos/a.jpg"], nil)),
        response(204)
      ])

      assert {:ok, 3} = Fil.rm_rf(disk(), "photos")

      [_file, _first, c, d, second, a] = requests()

      assert second.query_params["continuation-token"] == "token-2"
      assert Enum.map([c, d, a], & &1.request_path) == ["/photos/c.jpg", "/photos/d.jpg", "/photos/a.jpg"]
    end

    test "deletes nothing when there is nothing" do
      stub([response(404), response(200, empty_list())])

      assert {:ok, 0} = Fil.rm_rf(disk(), "photos")
      assert length(requests()) == 2
    end
  end

  describe "url/2" do
    test "builds the object URL without a signature" do
      assert Fil.url(disk(), "reports/q3 final.pdf") ==
               {:ok, "https://bucket.s3.eu-central-1.amazonaws.com/reports/q3%20final.pdf"}

      disk = disk(root: "uploads")

      assert Fil.url(disk, "cv.pdf") ==
               {:ok, "https://bucket.s3.eu-central-1.amazonaws.com/uploads/cv.pdf"}

      assert requests() == []
    end

    test "puts the bucket in the path of a custom endpoint" do
      disk = disk(endpoint: "http://localhost:9000")

      assert Fil.url(disk, "cv.pdf") == {:ok, "http://localhost:9000/bucket/cv.pdf"}
    end

    test "needs no credentials" do
      disk = Fil.disk(adapter: S3, bucket: "public", region: "eu-central-1", req_options: req_options())

      assert Fil.url(disk, "cv.pdf") == {:ok, "https://public.s3.eu-central-1.amazonaws.com/cv.pdf"}
    end
  end

  describe "signed_url/2" do
    test "presigns a GET" do
      assert {:ok, url} = Fil.signed_url(disk(), "cv.pdf", expires_in: 300)

      query = query(url)

      assert String.starts_with?(url, "https://bucket.s3.eu-central-1.amazonaws.com/cv.pdf?")
      assert query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256"
      assert query["X-Amz-Credential"] =~ "#{@access_key_id}/"
      assert query["X-Amz-Expires"] == "300"
      assert query["X-Amz-SignedHeaders"] == "host"
      assert query["X-Amz-Signature"] =~ ~r/^[0-9a-f]{64}$/
      assert requests() == []
    end

    test "presigns at the start of the window, until expires_in after its end" do
      {window_start, url} =
        Fil.WindowHelper.within(3600, fn -> Fil.signed_url!(disk(), "logo.png", window: 3600, expires_in: 1800) end)

      query = query(url)

      assert signed_at(query) == DateTime.from_unix!(window_start)
      assert query["X-Amz-Expires"] == "5400"
    end

    test "presigns at signed_at" do
      signed_at =
        :second
        |> System.os_time()
        |> Kernel.-(60)
        |> DateTime.from_unix!()

      query =
        disk()
        |> Fil.signed_url!("logo.png", signed_at: signed_at, expires_in: 300)
        |> query()

      assert signed_at(query) == signed_at
      assert query["X-Amz-Expires"] == "300"
    end

    test "presigns a PUT differently" do
      assert {:ok, get} = Fil.signed_url(disk(), "upload.bin")
      assert {:ok, %{url: put}} = Fil.signed_upload(disk(), "upload.bin")

      refute signature(get) == signature(put)
      assert query(get)["X-Amz-Expires"] == "900"
    end

    test "encodes the key and includes the session token" do
      disk = disk(session_token: "SESSION")

      assert {:ok, url} = Fil.signed_url(disk, "reports/q3 final.pdf")

      uri = URI.parse(url)

      assert uri.path == "/reports/q3%20final.pdf"
      assert URI.decode_query(uri.query)["X-Amz-Security-Token"] == "SESSION"
    end

    test "validates the expiry" do
      assert_raise ArgumentError, ~r/invalid value for :expires_in option/, fn ->
        Fil.signed_url(disk(), "cv.pdf", expires_in: 8 * 24 * 60 * 60)
      end

      assert_raise ArgumentError, ~r/invalid value for :expires_in option/, fn ->
        Fil.signed_upload(disk(), "cv.pdf", expires_in: 8 * 24 * 60 * 60)
      end
    end

    test "needs credentials" do
      disk = Fil.disk(adapter: S3, bucket: "public", req_options: req_options())

      assert {:error, %Fil.UnsupportedError{op: :signed_url, reason: :missing_credentials}} =
               Fil.signed_url(disk, "cv.pdf")

      assert {:error, %Fil.UnsupportedError{op: :signed_upload, reason: :missing_credentials}} =
               Fil.signed_upload(disk, "cv.pdf")
    end

    test "signs the disposition as response-content-disposition" do
      assert {:ok, plain} = Fil.signed_url(disk(), "cv.pdf")
      assert {:ok, inline} = Fil.signed_url(disk(), "cv.pdf", disposition: :inline)
      assert {:ok, attachment} = Fil.signed_url(disk(), "cv.pdf", disposition: :attachment)

      refute plain
             |> query()
             |> Map.has_key?("response-content-disposition")

      assert query(inline)["response-content-disposition"] == "inline"

      # Encoded the way SigV4 canonicalizes it (`%20`, not `+`), so the URL S3 receives matches the signed query.
      assert URI.parse(attachment).query =~
               "&response-content-disposition=attachment%3B%20filename%3D%22cv.pdf%22&"

      assert [plain, inline, attachment]
             |> Enum.map(&signature/1)
             |> Enum.uniq()
             |> length() == 3

      assert requests() == []
    end

    test "takes the file name from the normalized path" do
      disposition = fn path, opts ->
        {:ok, url} = Fil.signed_url(disk(), path, opts)
        query(url)["response-content-disposition"]
      end

      assert disposition.("docs/../cv.pdf", disposition: :attachment) == ~s(attachment; filename="cv.pdf")

      assert_raise ArgumentError, ~r/can't be empty/, fn ->
        Fil.signed_url(disk(), "cv.pdf", disposition: {:attachment, ""})
      end
    end

    test "signs extra query parameters" do
      assert {:ok, plain} = Fil.signed_url(disk(), "index.html")
      assert {:ok, tracked} = Fil.signed_url(disk(), "index.html", query: [{"trackingInfo", "7-42-a b"}])

      assert query(tracked)["trackingInfo"] == "7-42-a b"
      assert URI.parse(tracked).query =~ "&trackingInfo=7-42-a%20b&"
      refute signature(plain) == signature(tracked)
    end

    test "signs an upload's content type, size and if_exists as headers" do
      opts = [content_type: "image/png", size: 48_213, if_exists: :error]

      assert {:ok, %{method: :put, url: url, headers: upload_headers}} =
               Fil.signed_upload(disk(), "avatars/7f3a.png", opts)

      assert {:ok, %{url: plain, headers: %{}}} = Fil.signed_upload(disk(), "avatars/7f3a.png")
      assert upload_headers == %{"content-type" => "image/png", "if-none-match" => "*"}

      query = query(url)
      assert query["X-Amz-SignedHeaders"] == "content-length;content-type;host;if-none-match"
      assert query(plain)["X-Amz-SignedHeaders"] == "host"

      # Signing again at the same time with the headers the client sends gives the same URL, and with another content
      # type or length another signature, so S3 refuses those.
      headers = [{"content-type", "image/png"}, {"content-length", "48213"}, {"if-none-match", "*"}]
      assert presign_again(url, headers) == url
      refute presign_again(url, List.keyreplace(headers, "content-type", 0, {"content-type", "text/html"})) == url
      refute presign_again(url, List.keyreplace(headers, "content-length", 0, {"content-length", "1"})) == url
      assert requests() == []
    end

    test "signs only the upload options it gets" do
      assert {:ok, %{url: url}} = Fil.signed_upload(disk(), "a.png", content_type: "image/png")
      assert query(url)["X-Amz-SignedHeaders"] == "content-type;host"

      assert {:ok, %{url: url}} = Fil.signed_upload(disk(), "a.png", if_exists: :overwrite)
      assert query(url)["X-Amz-SignedHeaders"] == "host"
    end

    test "encodes a filename that isn't ASCII" do
      assert {:ok, url} = Fil.signed_url(disk(), "7f3a.pdf", disposition: {:attachment, ~s(Rechnung "März".pdf)})

      assert query(url)["response-content-disposition"] ==
               ~s(attachment; filename="Rechnung _M_rz_.pdf"; filename*=UTF-8''Rechnung%20%22M%C3%A4rz%22.pdf)
    end
  end

  describe "public_endpoint" do
    setup do
      {:ok, disk: disk(endpoint: "http://s3mock:9090", public_endpoint: "http://localhost:9090/")}
    end

    test "builds public and signed URLs", %{disk: disk} do
      assert Fil.url(disk, "cv.pdf") == {:ok, "http://localhost:9090/bucket/cv.pdf"}
      assert {:ok, "http://localhost:9090/bucket/cv.pdf?" <> _query} = Fil.signed_url(disk, "cv.pdf")
    end

    test "leaves the requests on the endpoint", %{disk: disk} do
      stub([response(200, "content")])

      assert Fil.read(disk, "cv.pdf") == {:ok, "content"}
      assert "http://s3mock:9090/bucket/cv.pdf" <> _ = request_url(request!())
    end

    test "follows path_style" do
      disk = disk(public_endpoint: "https://bucket.cdn.example.com", path_style: false)

      assert Fil.url(disk, "cv.pdf") == {:ok, "https://bucket.cdn.example.com/cv.pdf"}
    end

    test "must be a URL" do
      assert {:error, {:invalid_option, {:public_endpoint, "localhost:9090"}}} =
               S3.init(bucket: "b", public_endpoint: "localhost:9090")
    end
  end

  describe "telemetry" do
    setup do
      :ok = Fil.TelemetryHelper.attach([[:fil, :op, :stop], [:fil, :stream, :stop]])
    end

    test "counts the bytes written, read and streamed" do
      stub([
        response(200),
        response(200, "content"),
        response(200, "", [{"content-length", "7"}]),
        response(200, ["con", "tent"])
      ])

      assert {:ok, _} = Fil.write(disk(), "a.txt", "content")
      assert {:ok, "content"} = Fil.read(disk(), "a.txt")
      assert {:ok, stream} = Fil.stream(disk(), "a.txt")
      assert Enum.join(stream) == "content"

      assert [
               {[:fil, :op, :stop], %{bytes: 7}, %{op: :write, adapter: S3, error: nil}},
               {[:fil, :op, :stop], %{bytes: 7}, %{op: :read, streaming: false}},
               {[:fil, :op, :stop], stream_check, %{op: :read, streaming: true}},
               {[:fil, :stream, :stop], %{bytes: 7}, %{op: :read, halted: false}}
             ] = Fil.TelemetryHelper.events()

      refute Map.has_key?(stream_check, :bytes)
    end

    test "a failed part halts the stream it reads and fails the write" do
      :ok = Fil.Adapter.Memory.checkout()
      source = Fil.disk(adapter: Fil.Adapter.Memory)
      {:ok, _} = Fil.write(source, "a.bin", :binary.copy("a", @part + 1))
      _ = Fil.TelemetryHelper.events()

      stub([response(200, initiate_xml("UP")), response(500), response(503, error_xml("SlowDown")), response(204)])

      # Without its size, so the stream goes up in parts.
      assert {:ok, stream} = Fil.stream(source, "a.bin")
      assert {:error, %Fil.UnavailableError{} = error} = Fil.write(parts_disk(), "a.bin", stream, size: :unknown)

      assert [
               {[:fil, :op, :stop], _, %{op: :read, streaming: true}},
               {[:fil, :stream, :stop], %{bytes: bytes}, %{op: :read, disk: ^source, halted: true}},
               {[:fil, :op, :stop], write, %{op: :write, adapter: S3, error: ^error}}
             ] = Fil.TelemetryHelper.events()

      assert bytes > @part
      refute Map.has_key?(write, :bytes)
      assert_aborted(requests())
    end
  end

  ## ------------------------------------------------------------------
  ## Fixtures
  ## ------------------------------------------------------------------

  describe "checksums" do
    @checksums [
      sha256: "GF+NsyJx/iX1Yab8k4suJkMG7DBO2lGAB9F2SCY4GWk=",
      sha1: "9/+ei3uy4Jtwk1pdeF4MxdnQq/A=",
      crc32: "99GJgg=="
    ]

    test "a write sends the checksum of the content" do
      for {algorithm, checksum} <- @checksums do
        stub([response(200)])

        assert {:ok, _} = Fil.write(disk(), "a.txt", ["He", "llo"], checksum: algorithm)

        assert header(request!(), "x-amz-checksum-#{algorithm}") == checksum
      end
    end

    test "a write without the option sends no checksum" do
      stub([response(200)])

      assert {:ok, _} = Fil.write(disk(), "a.txt", "Hello")

      refute Enum.any?(request!().req_headers, fn {name, _value} -> name =~ "x-amz-checksum" end)
    end

    test "BadDigest is a checksum mismatch" do
      stub([response(400, error_xml("BadDigest"))])

      assert {:error, %Fil.ChecksumMismatchError{reason: "BadDigest"}} =
               Fil.write(disk(), "a.txt", "Hello", checksum: :sha256)
    end

    test "stat returns the stored checksum" do
      stub([response(200, "", [{"content-length", "5"}, {"x-amz-checksum-crc32", "99GJgg=="}])])

      assert {:ok, %Fil.Stat{checksum: {:crc32, "99GJgg=="}}} = Fil.stat(disk(), "a.txt", checksum: :crc32)
      assert header(request!(), "x-amz-checksum-mode") == "ENABLED"
    end

    test "stat without a stored checksum for the algorithm" do
      stub([response(200, "", [{"x-amz-checksum-crc32", "99GJgg=="}])])
      assert {:ok, %Fil.Stat{checksum: nil}} = Fil.stat(disk(), "a.txt", checksum: :sha256)

      stub([response(200, "", [{"x-amz-checksum-crc32", "99GJgg=="}])])
      assert {:ok, %Fil.Stat{checksum: nil}} = Fil.stat(disk(), "a.txt")
      assert header(request!(), "x-amz-checksum-mode") == nil
    end

    test "stat has no checksum for a composite one" do
      stub([response(200, "", [{"x-amz-checksum-sha256", composite(:sha256, ["Hello", ", World"])}])])

      assert {:ok, %Fil.Stat{checksum: nil}} = Fil.stat(disk(), "a.txt", checksum: :sha256)
    end

    test "a read verifies the stored checksum when asked" do
      stub([response(200, "Hello", [{"x-amz-checksum-sha256", @checksums[:sha256]}])])

      assert Fil.read(disk(), "a.txt", verify_checksum: true) == {:ok, "Hello"}
      assert header(request!(), "x-amz-checksum-mode") == "ENABLED"
    end

    test "a read with a mismatching checksum fails" do
      stub([response(200, "Hellø", [{"x-amz-checksum-sha256", @checksums[:sha256]}])])

      assert {:error, %Fil.ChecksumMismatchError{reason: :checksum_mismatch}} =
               Fil.read(disk(), "a.txt", verify_checksum: true)
    end

    test "a read skips checksums it can't verify" do
      # CRC64NVME isn't supported.
      stub([response(200, "Hello", [{"x-amz-checksum-crc64nvme", "AAAAAAAAAAA="}])])

      assert Fil.read(disk(), "a.txt", verify_checksum: true) == {:ok, "Hello"}
    end

    test "a read checks a composite checksum with the size of the first part" do
      headers = [{"x-amz-checksum-sha256", composite(:sha256, ["Hello", ", Wor", "ld"])}, {"etag", ~s("e-3")}]

      stub([response(200, "Hello, World", headers), response(206, "", [{"content-length", "5"}])])

      assert Fil.read(disk(), "a.txt", verify_checksum: true) == {:ok, "Hello, World"}

      assert [_get, head] = requests()
      assert {head.method, head.query_params} == {"HEAD", %{"partNumber" => "1"}}
      assert header(head, "if-match") == ~s("e-3")

      stub([response(200, "Hello, Wørld", headers), response(206, "", [{"content-length", "5"}])])

      assert {:error, %Fil.ChecksumMismatchError{reason: :checksum_mismatch}} =
               Fil.read(disk(), "a.txt", verify_checksum: true)
    end

    test "a composite CRC32 is checked the same way" do
      headers = [{"x-amz-checksum-crc32", composite(:crc32, ["Hello", ", Wor", "ld"])}]

      stub([response(200, "Hello, World", headers), response(206, "", [{"content-length", "5"}])])

      assert Fil.read(disk(), "a.txt", verify_checksum: true) == {:ok, "Hello, World"}
    end

    test "a composite checksum whose parts can't be found is read without a check" do
      headers = [{"x-amz-checksum-sha256", composite(:sha256, ["Hello", ", Wor", "ld"])}]

      # A server that ignores partNumber answers with the whole object, parts of other sizes don't add up, an object
      # replaced or removed since the read has no part 1 of its own, and a server may refuse partNumber.
      for head <- [
            response(200, "", [{"content-length", "12"}]),
            response(206, "", [{"content-length", "4"}]),
            response(412),
            response(404),
            response(400),
            response(501)
          ] do
        stub([response(200, "Hellø, World", headers), head])

        assert Fil.read(disk(), "a.txt", verify_checksum: true) == {:ok, "Hellø, World"}
      end
    end

    test "a failed request for the part size fails the read" do
      headers = [{"x-amz-checksum-sha256", composite(:sha256, ["Hello", ", Wor", "ld"])}]

      stub([response(200, "Hello, World", headers), {:error, :timeout}])

      assert {:error, %Fil.UnavailableError{reason: :timeout}} = Fil.read(disk(), "a.txt", verify_checksum: true)

      stub([response(200, "Hello, World", headers), response(503)])

      assert {:error, %Fil.UnavailableError{reason: {:http_status, 503}}} =
               Fil.read(disk(), "a.txt", verify_checksum: true)
    end

    test "a stream checks a composite checksum while it's read" do
      checksum = composite(:sha256, ["Hello", ", Wor", "ld"])
      headers = [{"x-amz-checksum-sha256", checksum}, {"content-length", "12"}, {"etag", ~s("e-3")}]
      part = response(206, "", [{"content-length", "5"}])

      stub([response(200, "", headers), part, response(200, ["Hel", "lo, World"], headers)])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)
      assert Enum.join(stream) == "Hello, World"
      assert [_head, %{query_params: %{"partNumber" => "1"}}, _get] = requests()

      stub([response(200, "", headers), part, response(200, ["Hel", "lø, World"], headers)])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)
      assert_raise Fil.ChecksumMismatchError, fn -> Enum.to_list(stream) end
    end

    test "a stream of an object replaced since it was checked is read without a check" do
      headers = [{"x-amz-checksum-sha256", composite(:sha256, ["Hello", ", Wor", "ld"])}, {"content-length", "12"}]
      replaced = [{"x-amz-checksum-sha256", composite(:sha256, ["Hellø", ", Wor", "ld"])}]

      stub([
        response(200, "", headers),
        response(206, "", [{"content-length", "5"}]),
        response(200, "Hellø, World", replaced)
      ])

      assert {:ok, stream} = Fil.stream(disk(), "a.txt", verify_checksum: true)
      assert Enum.join(stream) == "Hellø, World"
    end

    test "a read without the option doesn't verify" do
      stub([response(200, "Hellø", [{"x-amz-checksum-sha256", @checksums[:sha256]}])])

      assert Fil.read(disk(), "a.txt") == {:ok, "Hellø"}
      assert header(request!(), "x-amz-checksum-mode") == nil
    end
  end

  defp disk(opts \\ []) do
    [
      adapter: S3,
      bucket: "bucket",
      region: "eu-central-1",
      access_key_id: @access_key_id,
      secret_access_key: @secret_access_key,
      req_options: req_options()
    ]
    |> Keyword.merge(opts)
    |> Fil.disk()
  end

  # A failed part is sent again without the second's wait.
  defp parts_disk(opts \\ []) do
    [part_size: @part]
    |> Kernel.++(opts)
    |> disk()
    |> put_state(retry_delay: 0)
  end

  # The adapter's limit of 10,000 parts can't be reached in a unit test, so the tests lower it in the disk's state.
  defp max_parts(disk, max_parts), do: put_state(disk, max_parts: max_parts)

  defp put_state(%Fil.Disk{adapter: {S3, state}} = disk, fields), do: %{disk | adapter: {S3, struct!(state, fields)}}

  # Two parts: a whole one and a byte.
  defp large_stream do
    @part
    |> Kernel.+(1)
    |> then(&:binary.copy("a", &1))
    |> AdapterCase.chunked(@mib)
  end

  # `size` bytes in chunks of 1 MiB, then calls `fun` for the next chunk.
  defp raising_after(size, fun) do
    size
    |> then(&:binary.copy("a", &1))
    |> AdapterCase.chunked(@mib)
    |> Stream.concat(Stream.map([:next], fn _next -> fun.() end))
  end

  # The stubs message the test each request, so those are taken out first.
  defp assert_empty_mailbox do
    _requests = requests()
    assert {:message_queue_len, 0} = Process.info(self(), :message_queue_len)
  end

  defp assert_aborted(requests) do
    abort = List.last(requests)

    assert {abort.method, abort.request_path, abort.query_params} == {"DELETE", "/a.bin", %{"uploadId" => "UP"}}
  end

  defp part_response(etag), do: response(200, "", [{"etag", ~s("#{etag}")}])

  # The HeadObject of a source of 6 GiB, too large for one CopyObject.
  defp large_head do
    response(200, "", [
      {"content-length", Integer.to_string(@large)},
      {"content-type", "video/mp4"},
      {"etag", ~s("source-etag")},
      {"last-modified", "Wed, 21 Oct 2015 07:28:00 GMT"},
      {"x-amz-meta-owner", "ada"},
      {"cache-control", "max-age=60"},
      {"content-disposition", "attachment"}
    ])
  end

  # The 12 parts of 512 MiB that copy 6 GiB, between the creation and the completion of the upload.
  defp large_copy_responses do
    [response(200, initiate_xml("UP")) | copy_part_responses(12)] ++ [response(200, completed_xml())]
  end

  defp copy_part_responses(count), do: for(number <- 1..count, do: copy_part_response("e#{number}"))

  defp copy_part_response(etag) do
    response(200, ~s(<CopyPartResult><ETag>"#{etag}"</ETag></CopyPartResult>))
  end

  defp copied_range(request) do
    ["bytes=" <> first, last] =
      request
      |> header("x-amz-copy-source-range")
      |> String.split("-")

    {String.to_integer(first), String.to_integer(last)}
  end

  defp initiate_xml(id) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <Bucket>bucket</Bucket><Key>a.bin</Key><UploadId>#{id}</UploadId>
    </InitiateMultipartUploadResult>
    """
  end

  defp completed_xml do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <Bucket>bucket</Bucket><Key>a.bin</Key><ETag>"3858f62230ac3c915f300c664312c11f-2"</ETag>
    </CompleteMultipartUploadResult>
    """
  end

  # The part numbers and ETags of a CompleteMultipartUpload request, in order.
  defp completed_parts(request) do
    {:ok, completion} = Fil.Support.XML.parse(request.assigns.body)

    for part <- Fil.Support.XML.children(completion, "Part") do
      {Fil.Support.XML.text(part, "PartNumber"), Fil.Support.XML.text(part, "ETag")}
    end
  end

  # The composite checksum S3 stores for content uploaded in these parts.
  defp composite(algorithm, parts) do
    digests = Enum.map(parts, &raw_digest(algorithm, &1))

    checksum =
      algorithm
      |> raw_digest(digests)
      |> Base.encode64()

    checksum <> "-#{length(parts)}"
  end

  defp raw_digest(:crc32, content), do: <<:erlang.crc32(content)::32>>
  defp raw_digest(:sha256, content), do: :crypto.hash(:sha256, content)

  defp crc32(content), do: Base.encode64(<<:erlang.crc32(content)::32>>)

  defp sha256_base64(content) do
    :sha256
    |> :crypto.hash(content)
    |> Base.encode64()
  end

  # The checksums named `element` of the parts of a CompleteMultipartUpload request, in order.
  defp completed_checksums(request, element) do
    {:ok, completion} = Fil.Support.XML.parse(request.assigns.body)

    for part <- Fil.Support.XML.children(completion, "Part"), do: Fil.Support.XML.text(part, element)
  end

  defp sha256(content) do
    :sha256
    |> :crypto.hash(content)
    |> Base.encode16(case: :lower)
  end

  defp query(url) do
    url
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
  end

  defp signed_at(query) do
    {:ok, signed_at, 0} = DateTime.from_iso8601(query["X-Amz-Date"], :basic)
    signed_at
  end

  # Presigns the URL's PUT again, at the time it was signed, with `headers`.
  defp presign_again(url, headers) do
    uri = URI.parse(url)
    {:ok, datetime, 0} = DateTime.from_iso8601(query(url)["X-Amz-Date"], :basic)

    [
      access_key_id: @access_key_id,
      secret_access_key: @secret_access_key,
      region: "eu-central-1",
      service: :s3,
      datetime: datetime,
      method: :put,
      url: URI.to_string(%{uri | query: nil}),
      expires: 900,
      headers: headers
    ]
    |> Req.Utils.aws_sigv4_url()
    |> URI.to_string()
  end

  defp signature(url) do
    url
    |> query()
    |> Map.fetch!("X-Amz-Signature")
  end

  defp error_xml(code) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <Error><Code>#{code}</Code><Message>Nope</Message><RequestId>ABC</RequestId></Error>
    """
  end

  defp list_page_one do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <Name>bucket</Name>
      <Prefix>photos/</Prefix>
      <Delimiter>/</Delimiter>
      <KeyCount>2</KeyCount>
      <MaxKeys>1000</MaxKeys>
      <IsTruncated>true</IsTruncated>
      <NextContinuationToken>1ueGcxLPRx1Tr</NextContinuationToken>
      <Contents>
        <Key>photos/a.jpg</Key>
        <LastModified>2026-01-02T03:04:05.000Z</LastModified>
        <ETag>&quot;a0a0a0&quot;</ETag>
        <Size>1024</Size>
        <StorageClass>STANDARD</StorageClass>
      </Contents>
      <CommonPrefixes><Prefix>photos/2025/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """
  end

  defp list_page_two do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <Name>bucket</Name>
      <Prefix>photos/</Prefix>
      <IsTruncated>false</IsTruncated>
      <Contents>
        <Key>photos/b.jpg</Key>
        <LastModified>2026-02-03T04:05:06.000Z</LastModified>
        <ETag>&quot;b0b0b0&quot;</ETag>
        <Size>2048</Size>
      </Contents>
      <CommonPrefixes><Prefix>photos/2026/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """
  end

  # A listing page of bare keys and prefixes, with `next` as its continuation token. The fixtures above are fixed pages
  # with stats.
  defp keys_page(keys, next, prefixes \\ []) do
    contents = Enum.map_join(keys, &"<Contents><Key>#{&1}</Key><Size>1</Size></Contents>")
    prefixes = Enum.map_join(prefixes, &"<CommonPrefixes><Prefix>#{&1}</Prefix></CommonPrefixes>")
    token = if next, do: "<NextContinuationToken>#{next}</NextContinuationToken>", else: ""

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>#{next != nil}</IsTruncated>
      #{token}
      #{contents}
      #{prefixes}
    </ListBucketResult>
    """
  end

  defp file_and_directory_page do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>dir/x</Key><Size>1</Size></Contents>
      <CommonPrefixes><Prefix>dir/x/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """
  end

  # What S3 sends with `encoding-type=url`: names percent-encoded, with `+` for a space.
  defp list_url_encoded do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <Prefix>photos%2F</Prefix>
      <EncodingType>url</EncodingType>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>photos/a+b%2Bc.jpg</Key><Size>1</Size></Contents>
      <Contents><Key>photos/x%01y.jpg</Key><Size>1</Size></Contents>
      <CommonPrefixes><Prefix>photos/sub+dir/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """
  end

  defp list_with_marker do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>photos/</Key><Size>0</Size></Contents>
      <Contents><Key>photos/a.jpg</Key><Size>1</Size></Contents>
    </ListBucketResult>
    """
  end

  defp list_recursive do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>photos/a.jpg</Key><Size>1</Size></Contents>
      <Contents><Key>photos/2026/b.jpg</Key><Size>2</Size></Contents>
    </ListBucketResult>
    """
  end

  defp list_only_marker do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>photos/</Key><Size>0</Size></Contents>
    </ListBucketResult>
    """
  end

  defp list_recursive_with_marker do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>photos/</Key><Size>0</Size></Contents>
      <Contents><Key>photos/a.jpg</Key><Size>1</Size></Contents>
      <Contents><Key>photos/empty/</Key><Size>0</Size></Contents>
      <Contents><Key>photos/2026/b.jpg</Key><Size>2</Size></Contents>
    </ListBucketResult>
    """
  end

  defp list_under_root do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult>
      <IsTruncated>false</IsTruncated>
      <Contents><Key>uploads/photos/a.jpg</Key><Size>1</Size></Contents>
      <CommonPrefixes><Prefix>uploads/photos/2026/</Prefix></CommonPrefixes>
    </ListBucketResult>
    """
  end

  defp empty_list do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult><KeyCount>0</KeyCount><IsTruncated>false</IsTruncated></ListBucketResult>
    """
  end

  ## ------------------------------------------------------------------
  ## Stubbed requests (see `Fil.ReqStub`)
  ## ------------------------------------------------------------------

  defp req_options, do: ReqStub.req_options(__MODULE__)
  defp stub(responses), do: ReqStub.stub(__MODULE__, responses)
  defp respond(conn, response, test), do: ReqStub.respond(conn, response, __MODULE__, test)
  defp reply(conn, response), do: ReqStub.reply(conn, response)
  defp response(status, body \\ "", headers \\ []), do: ReqStub.response(status, body, headers)
  defp requests, do: ReqStub.requests(__MODULE__)
  defp request!, do: ReqStub.request!(__MODULE__)
  defp header(request, name), do: ReqStub.header(request, name)

  defmodule LargeCopy do
    @moduledoc false

    # A Req adapter that answers a copy of 6 GiB in parts and sends the test each request's headers. `Req.Test` can't
    # stand in: it takes `content-encoding` off every request, to decompress the body.

    @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t()}
    def run(request) do
      # The upload's guard knows the test as its first caller.
      callers = Process.get(:"$callers", [])
      test = List.first(callers) || self()
      send(test, {__MODULE__, request.method, request.url.query, request.headers})

      {request, response(request.method, request.url.query)}
    end

    defp response(:put, nil), do: Req.Response.new(status: 400, body: "<Error><Code>InvalidRequest</Code></Error>")

    defp response(:head, nil) do
      Req.Response.new(
        status: 200,
        headers: [
          {"content-length", Integer.to_string(6 * 1024 ** 3)},
          {"content-type", "video/mp4"},
          {"etag", ~s("source-etag")},
          {"last-modified", "Wed, 21 Oct 2015 07:28:00 GMT"},
          {"x-amz-meta-owner", "ada"},
          {"cache-control", "max-age=60"},
          {"content-disposition", "attachment"},
          {"content-encoding", "gzip"}
        ]
      )
    end

    defp response(:post, "uploads="),
      do:
        Req.Response.new(
          status: 200,
          body: "<InitiateMultipartUploadResult><UploadId>UP</UploadId></InitiateMultipartUploadResult>"
        )

    defp response(:put, "partNumber=" <> _rest),
      do: Req.Response.new(status: 200, body: ~s(<CopyPartResult><ETag>"e"</ETag></CopyPartResult>))

    defp response(:post, "uploadId=UP"), do: Req.Response.new(status: 200, body: "<CompleteMultipartUploadResult/>")
  end
end
