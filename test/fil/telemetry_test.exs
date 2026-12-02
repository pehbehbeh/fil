defmodule Fil.TelemetryTest do
  alias Fil.Adapter.Memory
  alias Fil.Op
  alias Fil.TelemetryHelper

  use ExUnit.Case, async: true

  @events [
    [:fil, :op, :start],
    [:fil, :op, :stop],
    [:fil, :op, :exception],
    [:fil, :stream, :start],
    [:fil, :stream, :stop],
    [:fil, :stream, :exception]
  ]

  @start_keys [:adapter, :dest, :dest_disk, :disk, :op, :path, :streaming, :telemetry_span_context]

  setup do
    :ok = Memory.checkout()
    :ok = TelemetryHelper.attach(@events)
    {:ok, disk: Fil.disk(adapter: Memory)}
  end

  describe "operation events" do
    test "start and stop pair up, with the same metadata", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "reports/q3.txt", "content")

      assert [
               {[:fil, :op, :start], start_measurements, start},
               {[:fil, :op, :stop], stop_measurements, stop}
             ] = TelemetryHelper.events()

      assert start_measurements
             |> Map.keys()
             |> Enum.sort() == [:monotonic_time, :system_time]

      assert stop_measurements
             |> Map.keys()
             |> Enum.sort() == [:bytes, :duration, :monotonic_time]

      assert start
             |> Map.keys()
             |> Enum.sort() == @start_keys

      assert stop == Map.put(start, :error, nil)

      assert %{
               op: :write,
               disk: ^disk,
               adapter: Memory,
               path: "reports/q3.txt",
               dest: nil,
               dest_disk: nil,
               streaming: false
             } = start
    end

    test "copies and renames have a destination", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "a.txt", "content")
      _ = TelemetryHelper.events()

      assert {:ok, _} = Fil.cp(disk, "a.txt", "./copies//b.txt")
      assert [_start, {[:fil, :op, :stop], _, stop}] = TelemetryHelper.events()
      assert %{op: :cp, path: "a.txt", dest: "copies/b.txt", dest_disk: ^disk} = stop
    end

    test "bytes are the caller's content on a successful read or write", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "a.txt", ["ab", ["c", ?d]])
      assert {:ok, _} = Fil.write(disk, "b.txt", Stream.map(["ab", "cde"], & &1))
      assert {:ok, _} = Fil.write(disk, "c.txt", Stream.map(["ab", "cde"], & &1), size: 5)
      assert {:ok, "abcd"} = Fil.read(disk, "a.txt")
      assert {:ok, _} = Fil.stat(disk, "a.txt")

      assert [{:write, 4}, {:write, 5}, {:write, 5}, {:read, 4}, {:stat, nil}] =
               Enum.map(stops(), fn {measurements, metadata} -> {metadata.op, measurements[:bytes]} end)
    end

    @tag :tmp_dir
    test "bytes are the size a write found for a stream", %{disk: disk, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")

      assert {:ok, _} = Fil.write(disk, "a.txt", File.stream!(path, 2))
      assert {:ok, _} = Fil.write(disk, "b.txt", Fil.stream!(disk, "a.txt"))

      assert [{:write, 7}, {:read, nil}, {:write, 7}] =
               Enum.map(stops(), fn {measurements, metadata} -> {metadata.op, measurements[:bytes]} end)
    end

    test "content that isn't iodata raises before any event, whatever the plugins do", %{disk: disk} do
      answered =
        Fil.attach(disk, :answer, fn op, _next, _opts -> Op.put_result(op, {:ok, Fil.ref(op.disk, op.path)}) end)

      replaced = Fil.attach(disk, :replace, fn op, next, _opts -> next.(%{op | content: "replaced"}) end)

      for disk <- [disk, answered, replaced], content <- [[70_000], ~c"日本", ["a", :b]] do
        assert_raise ArgumentError, ~r/got a list that isn't iodata/, fn -> Fil.write(disk, "a.txt", content) end
      end

      assert TelemetryHelper.events() == []
    end

    test "bytes count what a plugin read of the caller's stream", %{disk: disk} do
      compressed =
        Fil.attach(disk, :gzip, fn op, next, _opts ->
          op
          |> Op.update_content(iodata: &:zlib.gzip/1)
          |> next.()
        end)

      answered =
        Fil.attach(disk, :answer, fn op, _next, _opts -> Op.put_result(op, {:ok, Fil.ref(op.disk, op.path)}) end)

      content = Stream.map(["ab", "cde"], & &1)

      assert {:ok, _} = Fil.write(compressed, "a.txt", content)
      assert {:ok, _} = Fil.write(answered, "b.txt", content)

      assert [{%{bytes: 5}, %{op: :write}}, {%{bytes: 0}, %{op: :write}}] = stops()
    end

    test "an error is in the stop's metadata, with its context", %{disk: disk} do
      assert {:error, %Fil.NotFoundError{} = error} = Fil.read(disk, "nope.txt")

      assert [{measurements, %{error: ^error}}] = stops()
      assert %Fil.NotFoundError{op: :read, path: "nope.txt", disk: ^disk} = error
      refute Map.has_key?(measurements, :bytes)
    end

    test "bang variants emit a stop, not an exception", %{disk: disk} do
      assert_raise Fil.NotFoundError, fn -> Fil.read!(disk, "nope.txt") end

      assert [{[:fil, :op, :start], _, _}, {[:fil, :op, :stop], _, %{error: %Fil.NotFoundError{}}}] =
               TelemetryHelper.events()
    end

    test "exists? and dir? are a stat", %{disk: disk} do
      refute Fil.exists?(disk, "nope.txt")
      refute Fil.dir?(disk, "nope")

      assert [
               {_, %{op: :stat, path: "nope.txt", error: %Fil.NotFoundError{}}},
               {_, %{op: :stat, path: "nope", error: %Fil.NotFoundError{}}}
             ] = stops()
    end

    test "a plugin that raises ends the span with an exception", %{disk: disk} do
      raising = Fil.attach(disk, :broken, fn _op, _next, _opts -> raise "broken" end)
      returning = Fil.attach(disk, :broken, fn _op, _next, _opts -> :nope end)

      assert_raise RuntimeError, "broken", fn -> Fil.read(raising, "a.txt") end

      assert [
               {[:fil, :op, :start], _, %{telemetry_span_context: context}},
               {[:fil, :op, :exception], measurements, exception}
             ] = TelemetryHelper.events()

      assert %{kind: :error, reason: %RuntimeError{message: "broken"}, stacktrace: [_ | _]} = exception
      assert %{op: :read, path: "a.txt", telemetry_span_context: ^context} = exception
      assert %{duration: _, monotonic_time: _} = measurements

      assert_raise ArgumentError, ~r/must return a %Fil.Op{}/, fn -> Fil.read(returning, "a.txt") end
      assert [_start, {[:fil, :op, :exception], _, %{reason: %ArgumentError{}}}] = TelemetryHelper.events()
    end

    test "a plugin that answers itself emits the same events", %{disk: disk} do
      cached =
        Fil.attach(disk, :cache, fn
          %Op{name: :read} = op, _next, _opts -> Op.put_result(op, {:ok, ["cac", "hed"]})
          op, next, _opts -> next.(op)
        end)

      assert {:ok, _} = Fil.read(cached, "a.txt")

      assert [{%{bytes: 6}, %{op: :read, disk: ^cached, adapter: Memory, error: nil}}] = stops()
    end

    test "the path is the caller's, even when a plugin rewrote it", %{disk: disk} do
      prefixed = Fil.attach(disk, :prefix, fn op, next, _opts -> next.(%{op | path: "tenant/" <> op.path}) end)

      assert {:ok, _} = Fil.write(prefixed, "a.txt", "content")
      assert {:error, _} = Fil.read(prefixed, "nope.txt")

      assert [{_, %{path: "a.txt"}}, {_, %{path: "nope.txt", error: %{path: "nope.txt"}}}] = stops()
    end

    test "a stream that raises while it's written ends the write with an exception", %{disk: disk} do
      content = Stream.map([:boom], fn _ -> raise "the upload broke off" end)

      assert_raise RuntimeError, fn -> Fil.write(disk, "a.txt", content) end
      assert [_start, {[:fil, :op, :exception], _, %{op: :write, reason: %RuntimeError{}}}] = TelemetryHelper.events()
    end

    test "a throw from the content ends the write with an exception and is thrown again", %{disk: disk} do
      # `Fil.Plug` stops an upload that's too large this way.
      content = Stream.map([:too_large], fn reason -> throw({:upload, reason}) end)

      assert catch_throw(Fil.write(disk, "a.txt", content)) == {:upload, :too_large}

      assert [
               _start,
               {[:fil, :op, :exception], _, %{op: :write, kind: :throw, reason: {:upload, :too_large}}}
             ] = TelemetryHelper.events()
    end
  end

  describe "stream events" do
    setup %{disk: disk} do
      {:ok, _} = Fil.write(disk, "a.txt", "content")
      _ = TelemetryHelper.events()
      :ok
    end

    test "a source that changes size is a conflict on the write's stop, not a stream exception", %{disk: disk} do
      other = Fil.disk(adapter: Memory, root: "other")

      for {changed, halted} <- [{"more content", true}, {"short", false}] do
        source = Fil.stream!(disk, "a.txt")
        {:ok, _} = Fil.write(disk, "a.txt", changed)
        _ = TelemetryHelper.events()

        assert {:error, %Fil.ConflictError{op: :read, path: "a.txt"} = error} = Fil.write(other, "b.txt", source)

        assert [
                 {[:fil, :op, :start], _, %{op: :write}},
                 {[:fil, :stream, :start], _, %{op: :read}},
                 {[:fil, :stream, :stop], _, %{op: :read, halted: ^halted}},
                 {[:fil, :op, :stop], _, %{op: :write, error: ^error}}
               ] = TelemetryHelper.events()

        {:ok, _} = Fil.write(disk, "a.txt", "content")
      end
    end

    test "the op ends when the stream is handed out, the stream span when it's read", %{disk: disk} do
      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      assert [{[:fil, :op, :start], _, op_start}, {[:fil, :op, :stop], op_measurements, op_stop}] =
               TelemetryHelper.events()

      assert %{op: :read, streaming: true, path: "a.txt"} = op_start
      assert op_stop.error == nil
      refute Map.has_key?(op_measurements, :bytes)

      assert Enum.join(stream) == "content"

      assert [
               {[:fil, :stream, :start], start_measurements, start},
               {[:fil, :stream, :stop], stop_measurements, stop}
             ] = TelemetryHelper.events()

      assert %{monotonic_time: _, system_time: _} = start_measurements
      assert %{duration: _, monotonic_time: _, bytes: 7} = stop_measurements
      assert start.telemetry_span_context != op_start.telemetry_span_context
      assert stop == Map.put(start, :halted, false)
      assert Map.delete(start, :telemetry_span_context) == Map.delete(op_start, :telemetry_span_context)
    end

    test "a stream the consumer stops early is halted, with the bytes it read", %{disk: disk} do
      chunked = answering(disk, fn -> Stream.map(["ab", "cd", "ef"], & &1) end)

      assert {:ok, stream} = Fil.stream(chunked, "a.txt")
      assert Enum.take(stream, 2) == ["ab", "cd"]

      assert [{%{bytes: 4}, %{halted: true}}] = stream_stops()
    end

    test "an error of the source is an exception", %{disk: disk} do
      failing =
        answering(disk, fn ->
          Stream.map([:ok, :error], fn
            :ok -> "ab"
            :error -> raise %Fil.UnavailableError{reason: :closed}
          end)
        end)

      assert {:ok, stream} = Fil.stream(failing, "a.txt")
      _ = TelemetryHelper.events()

      assert_raise Fil.UnavailableError, fn -> Enum.to_list(stream) end

      assert [
               {[:fil, :stream, :start], _, _},
               {[:fil, :stream, :exception], %{duration: _}, %{kind: :error, reason: reason}}
             ] = TelemetryHelper.events()

      assert %Fil.UnavailableError{op: :read, path: "a.txt", disk: ^failing} = reason
    end

    test "a throw or an exit of the source is an exception of that kind", %{disk: disk} do
      throwing = answering(disk, fn -> Stream.map([:ok], fn _ -> throw(:closed) end) end)
      exiting = answering(disk, fn -> Stream.map([:ok], fn _ -> exit(:closed) end) end)

      assert {:ok, stream} = Fil.stream(throwing, "a.txt")
      assert catch_throw(Enum.to_list(stream)) == :closed
      assert {:ok, stream} = Fil.stream(exiting, "a.txt")
      assert catch_exit(Enum.to_list(stream)) == :closed

      assert [
               {[:fil, :stream, :exception], %{duration: _}, %{kind: :throw, reason: :closed, stacktrace: [_ | _]}},
               {[:fil, :stream, :exception], %{duration: _}, %{kind: :exit, reason: :closed}}
             ] = for({[:fil, :stream, :exception], _, _} = event <- TelemetryHelper.events(), do: event)
    end

    test "an error of the consumer halts the stream", %{disk: disk} do
      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      assert_raise RuntimeError, "consumer", fn -> Enum.each(stream, fn _chunk -> raise "consumer" end) end
      assert [{%{bytes: 7}, %{halted: true}}] = stream_stops()
    end

    test "every enumeration is a span of its own", %{disk: disk} do
      assert {:ok, stream} = Fil.stream(disk, "a.txt")
      assert Enum.join(stream) == "content"
      assert Enum.join(stream) == "content"

      assert [{%{bytes: 7}, %{telemetry_span_context: first}}, {%{bytes: 7}, %{telemetry_span_context: second}}] =
               stream_stops()

      assert first != second
    end

    test "a stream read in another process emits there", %{disk: disk} do
      assert {:ok, stream} = Fil.stream(disk, "a.txt")

      assert "content" ==
               fn -> Enum.join(stream) end
               |> Task.async()
               |> Task.await()

      assert [{%{bytes: 7}, %{halted: false}}] = stream_stops()
    end

    test "a plugin's answer in memory is streamed with events", %{disk: disk} do
      cached = answering(disk, fn -> ["cac", "hed"] end)

      assert {:ok, stream} = Fil.stream(cached, "a.txt")
      assert Enum.to_list(stream) == ["cached"]
      assert [{%{bytes: 6}, %{halted: false}}] = stream_stops()
    end

    test "a stream written to a file counts on the write", %{disk: disk} do
      assert {:ok, stream} = Fil.stream(disk, "a.txt")
      assert {:ok, _} = Fil.write(disk, "b.txt", stream)

      assert [
               {[:fil, :op, :start], _, %{op: :read}},
               {[:fil, :op, :stop], _, %{op: :read}},
               {[:fil, :op, :start], _, %{op: :write}},
               {[:fil, :stream, :start], _, %{op: :read}},
               {[:fil, :stream, :stop], %{bytes: 7}, %{op: :read}},
               {[:fil, :op, :stop], %{bytes: 7}, %{op: :write}}
             ] = TelemetryHelper.events()
    end
  end

  describe "paths that escape the disk root" do
    test "are a failed operation", %{disk: disk} do
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.read(disk, "../escape.txt")
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.signed_url(disk, "../escape.txt")

      assert [
               {[:fil, :op, :start], _, %{op: :read, path: "../escape.txt"}},
               {[:fil, :op, :stop], %{duration: _}, %{op: :read, error: read_error}},
               {[:fil, :op, :start], _, %{op: :signed_url}},
               {[:fil, :op, :stop], _, %{op: :signed_url, error: %{reason: :ebadpath}}}
             ] = TelemetryHelper.events()

      assert %Fil.InvalidPathError{op: :read, path: "../escape.txt", disk: ^disk} = read_error
    end

    test "a copy to one keeps the source's path and names the destination in the error", %{disk: disk} do
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.cp(disk, "a.txt", "../escape.txt")

      assert [{_, %{op: :cp, path: "a.txt", dest: "../escape.txt", dest_disk: ^disk, error: error}}] = stops()
      assert %Fil.InvalidPathError{op: :cp, path: "../escape.txt"} = error
    end
  end

  describe "copies and renames across disks" do
    setup %{disk: disk} do
      {:ok, _} = Fil.write(disk, "a.txt", "content")
      _ = TelemetryHelper.events()
      {:ok, other: Fil.disk(adapter: Memory, root: "other")}
    end

    test "are an operation with the read and the write nested in it", %{disk: disk, other: other} do
      test = self()

      other =
        Fil.attach(other, :size, fn op, next, _opts ->
          send(test, {:size, Op.get_option(op, :size)})
          next.(op)
        end)

      assert {:ok, _} = Fil.cp(disk, "a.txt", Fil.ref(other, "b.txt"))
      assert_received {:size, 7}

      assert [
               {[:fil, :op, :start], _, %{op: :cp, path: "a.txt", dest: "b.txt", dest_disk: ^other} = cp},
               {[:fil, :op, :start], _, %{op: :read, disk: ^disk}},
               {[:fil, :op, :stop], _, %{op: :read}},
               {[:fil, :op, :start], _, %{op: :write, disk: ^other, path: "b.txt"}},
               {[:fil, :stream, :start], _, %{op: :read}},
               {[:fil, :stream, :stop], %{bytes: 7}, %{op: :read, halted: false}},
               {[:fil, :op, :stop], %{bytes: 7}, %{op: :write}},
               {[:fil, :op, :stop], cp_measurements, %{op: :cp, error: nil} = cp_stop}
             ] = TelemetryHelper.events()

      assert cp_stop.telemetry_span_context == cp.telemetry_span_context
      refute Map.has_key?(cp_measurements, :bytes)
    end

    test "a rename deletes the source inside its span", %{disk: disk, other: other} do
      assert {:ok, _} = Fil.rename(disk, "a.txt", Fil.ref(other, "b.txt"))

      assert [:read, :write, :rm, :rename] = Enum.map(stops(), fn {_measurements, metadata} -> metadata.op end)
    end

    test "a rename off a read-only disk is refused without nested operations", %{disk: disk, other: other} do
      disk = Fil.Plugin.ReadOnly.attach(disk)

      assert {:error, _} = Fil.rename(disk, "a.txt", Fil.ref(other, "b.txt"))

      assert [
               {[:fil, :op, :start], _, %{op: :rename, path: "a.txt", dest: "b.txt", dest_disk: ^other}},
               {[:fil, :op, :stop], _, %{op: :rename, error: error}}
             ] = TelemetryHelper.events()

      assert error == %Fil.AccessDeniedError{op: :rename, path: "a.txt", disk: disk, reason: :read_only}
    end

    test "an error names the call", %{disk: disk, other: other} do
      assert {:error, %Fil.NotFoundError{}} = Fil.cp(disk, "nope.txt", Fil.ref(other, "b.txt"))

      assert [{_, %{op: :read}}, {_, %{op: :cp, error: %Fil.NotFoundError{op: :cp, path: "nope.txt"}}}] = stops()
    end
  end

  describe "privacy" do
    test "neither content nor signed URLs are in the events", %{disk: disk} do
      disk =
        Fil.Plugin.URL.attach(disk, base_url: "http://localhost/storage", secret: "test-secret-of-at-least-32-bytes")

      marker = "content-#{System.unique_integer([:positive])}"

      assert {:ok, _} = Fil.write(disk, "a.txt", marker)
      assert {:ok, ^marker} = Fil.read(disk, "a.txt")
      assert {:ok, stream} = Fil.stream(disk, "a.txt")
      assert Enum.join(stream) == marker
      assert {:ok, url} = Fil.signed_url(disk, "a.txt")

      for {_event, measurements, metadata} <- TelemetryHelper.events() do
        refute inspect({measurements, metadata}) =~ marker
        refute inspect({measurements, metadata}) =~ url
      end
    end
  end

  # A disk whose plugin answers every streamed read with `content.()`.
  defp answering(disk, content) do
    Fil.attach(disk, :answer, fn
      %Op{name: :read, streaming: true} = op, _next, _opts -> Op.put_result(op, {:ok, content.()})
      op, next, _opts -> next.(op)
    end)
  end

  defp stops,
    do: for({[:fil, :op, :stop], measurements, metadata} <- TelemetryHelper.events(), do: {measurements, metadata})

  defp stream_stops do
    for {[:fil, :stream, :stop], measurements, metadata} <- TelemetryHelper.events(), do: {measurements, metadata}
  end
end
