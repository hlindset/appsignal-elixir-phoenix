defmodule Appsignal.Phoenix.RealEndpointTest do
  @moduledoc """
  What `Appsignal.Phoenix.EventHandler` records for a request, and when it opens
  and closes the spans it records it on, driven through a real `Phoenix.Endpoint`
  with a real `Plug.Telemetry` and a real router.

  The tests call `PhoenixWeb.RealEndpoint.call/2` directly -- no server, no
  port -- and let Phoenix emit the telemetry events, so the event order comes
  from Phoenix rather than from the test. Behaviour that only exists in newer
  Phoenix versions is tagged and excluded in `test/test_helper.exs`.

  Everything runs in the test process. That also matches a keep-alive
  connection, where one process serves request after request.
  """
  use ExUnit.Case
  alias Appsignal.{Test, Tracer}

  setup do
    start_supervised!(Test.Tracer)
    start_supervised!(Test.Span)
    start_supervised!(PhoenixWeb.RealEndpoint)

    :ok
  end

  describe "an ordinary request" do
    setup do: [conn: get("/ok")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    # The span closed last is the request's root span, and it is the one the
    # transaction is named after.
    test "names the span it closes last" do
      assert {:ok, [{root} | _]} = Test.Tracer.get(:close_span)
      assert {:ok, [{^root, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  describe "the spans an ordinary request opens" do
    setup do
      get("/ok?query=value", session: %{"user" => "alice"})

      :ok
    end

    # Recorded newest first: the dispatch span is opened as a child of the
    # endpoint span, which is opened as a root span.
    test "opens the dispatch span as a child of the root span" do
      root = endpoint_span()

      assert {:ok, [{"http_request", ^root}, {"http_request", nil}]} =
               Test.Tracer.get(:create_span)
    end

    test "categorises both spans" do
      root = endpoint_span()

      assert {:ok,
              [
                {_dispatch, "appsignal:category", "call.phoenix_router_dispatch"},
                {^root, "appsignal:category", "call.phoenix_endpoint"}
              ]} = Test.Span.get(:set_attribute)
    end

    test "records the request's parameters" do
      assert [%{"query" => "value"}] == sample_data("params")
    end

    test "records the request's session" do
      assert [%{"user" => "alice"}] == sample_data("session_data")
    end

    test "records the request's environment" do
      assert [
               %{
                 "host" => "www.example.com",
                 "method" => "GET",
                 "port" => 80,
                 "request_path" => "/ok",
                 "status" => 200
               }
             ] = sample_data("environment")
    end

    test "records the response as metadata" do
      {:ok, calls} = Test.Span.get(:set_sample_data)

      assert [
               {_span, "metadata",
                %{
                  "request_method" => "GET",
                  "request_path" => "/ok",
                  "response_status" => 200
                }}
             ] = calls
    end
  end

  # Issue #115. `PhoenixWeb.InstrumentedController` sends its response from
  # inside `Appsignal.instrument/2`, which is what `@decorate transaction_event()`
  # compiles to, so `[:phoenix, :endpoint, :stop]` fires from within that span.
  describe "a request whose response is sent from inside another span" do
    setup do: [conn: get("/instrumented")]

    test "responds", %{conn: conn} do
      assert conn.status == 302
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names the span it closes last" do
      assert {:ok, [{root} | _]} = Test.Tracer.get(:close_span)

      assert {:ok, [{^root, "PhoenixWeb.InstrumentedController#index"}]} =
               Test.Span.get(:set_name_if_nil)
    end
  end

  describe "a request whose response is sent from inside nested spans" do
    setup do: [conn: get("/nested-instrumented")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names the span it closes last" do
      assert {:ok, [{root} | _]} = Test.Tracer.get(:close_span)

      assert {:ok, [{^root, "PhoenixWeb.NestedInstrumentController#index"}]} =
               Test.Span.get(:set_name_if_nil)
    end
  end

  describe "two requests served by one process" do
    setup do
      get("/instrumented?first=1", session: %{"user" => "first"})
      get("/ok?second=2", session: %{"user" => "second"})

      :ok
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "reports each request under its own root span" do
      assert {:ok,
              [
                {second, "PhoenixWeb.Controller#index"},
                {first, "PhoenixWeb.InstrumentedController#index"}
              ]} = Test.Span.get(:set_name_if_nil)

      refute first == second
    end

    test "reports each request with its own parameters" do
      assert [%{"second" => "2"}, %{"first" => "1"}] == sample_data("params")
    end

    test "reports each request with its own session" do
      assert [%{"user" => "second"}, %{"user" => "first"}] == sample_data("session_data")
    end

    # `set_span_data/2` writes the environment with `set_sample_data_if_nil`, so
    # a root span shared between requests would keep the first request's path
    # and status.
    test "reports each request with its own environment" do
      assert ["/ok", "/instrumented"] ==
               Enum.map(sample_data("environment"), & &1["request_path"])

      assert [200, 302] == Enum.map(sample_data("environment"), & &1["status"])
    end

    # The metadata block is written with `set_sample_data`, which overwrites.
    # On a leaked root span it followed the newest request while the other
    # fields kept the first one, so the leak combined one request's action with
    # another's response status.
    test "reports each request's response status as metadata" do
      {:ok, calls} = Test.Span.get(:set_sample_data)

      assert [200, 302] ==
               for({_span, "metadata", data} <- calls, do: data["response_status"])
    end

    # The test doubles record `set_sample_data_if_nil` calls even when they have
    # no effect, so the value assertions above pass on a leaked root span too.
    # Also assert the writes went to two different spans.
    test "writes each request's data to its own root span" do
      for key <- ["params", "session_data", "environment"] do
        assert [second, first] = sample_data_spans(key)
        refute first == second, "#{key} was written to the same span twice"
      end

      {:ok, calls} = Test.Span.get(:set_sample_data)
      assert [second, first] = for({span, "metadata", _data} <- calls, do: span)
      refute first == second
    end
  end

  # `forward/2` runs a second `Phoenix.Router.__call__/5` inside the first, so
  # one request emits two nested `router_dispatch` pairs.
  describe "a request through a forwarded router" do
    setup do: [conn: get("/forwarded/ok")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "closes the root span last, after both dispatch spans" do
      root = endpoint_span()

      assert {:ok, [{^root}, {_}, {_}]} = Test.Tracer.get(:close_span)
      assert {:ok, [{^root, "PhoenixWeb.Controller#index"} | _]} = Test.Span.get(:set_name_if_nil)
    end
  end

  describe "a request whose controller raises" do
    setup do
      assert_raise RuntimeError, fn -> get("/raise") end

      :ok
    end

    test "reports the error on the named root span" do
      assert {:ok, [{root, :error, %RuntimeError{}, _stack}]} = Test.Span.get(:add_error)

      assert {:ok, [{^root, "PhoenixWeb.Controller#exception"}]} =
               Test.Span.get(:set_name_if_nil)
    end

    # `Phoenix.Endpoint.RenderErrors` renders an error page after the exception,
    # emitting render and endpoint events of its own. Ignoring the process keeps
    # that from being reported as a request in its own right.
    test "ignores the process rather than leaving a span registered" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end

    test "closes the dispatch span before the root span" do
      root = endpoint_span()

      assert {:ok, [{^root}, {_}]} = Test.Tracer.get(:close_span)
    end
  end

  # `Appsignal.Tracer.ignore/0` only clears the registry. Closing a span struct
  # held elsewhere still reports it, so the handler has to check the registry
  # before closing the spans it opened.
  describe "a request that ignores itself" do
    setup do: [conn: get("/ignored")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "reports nothing" do
      assert [] == closed_spans()
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  describe "a request against an already-ignored process" do
    setup do
      Tracer.ignore()
      get("/ok")

      :ok
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end

    test "reports nothing" do
      assert [] == closed_spans()
    end
  end

  # No span is created for an ignored process. If the handler still tracked one,
  # the `error_rendered` cleanup would see an open request and delete the
  # process' registry entries, `:ignore` marker included.
  describe "a request against an already-ignored process whose pipeline plug raises" do
    setup do
      Tracer.ignore()
      assert_raise RuntimeError, fn -> get("/pipeline/raise") end

      :ok
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  # The pipeline plug sends the response and then raises. The raise happens
  # outside `__call__/5`\'s `try/rescue`, so no dispatch `:stop` or `:exception`
  # fires, and `RenderErrors.__catch__/5` short-circuits on `{:plug_conn, :sent}`,
  # so no `error_rendered` fires either. No event ends the request; its spans are
  # only cleaned up when the next request starts.
  describe "a request that ends with no terminal event, followed by another" do
    setup do
      assert_raise RuntimeError, fn -> get("/sent/raise") end
      get("/ok?second=2")

      :ok
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "reports the second request under its own root span" do
      assert {:ok, [{_span, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)
      assert [%{"second" => "2"}] == sample_data("params")
    end
  end

  # A span registered for the process when a request starts can only be left over
  # from an earlier one -- the registry is only cleaned up when the process dies,
  # and one process serves every request on a keep-alive connection.
  describe "a request on a process with a span left over from an earlier one" do
    setup do
      stale = Tracer.create_span("http_request")
      get("/ok")

      [stale: stale]
    end

    test "discards the leftover span", %{stale: stale} do
      assert [] == Tracer.lookup(self())
      refute stale == endpoint_span()
    end

    test "reports the request under its own root span" do
      root = endpoint_span()

      assert {:ok, [{^root, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  # `Appsignal.Phoenix.LiveView.instrument/5` ignores the process and re-raises
  # when a disconnected mount raises, which runs in the request process, so the
  # exception reaches `router_dispatch:exception` with nothing registered.
  describe "a request that ignores itself and then raises" do
    setup do
      assert_raise RuntimeError, fn -> get("/ignored-raise") end

      :ok
    end

    test "reports nothing" do
      assert [] == closed_spans()
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  # An endpoint-level plug responds before the router, so there are no
  # `router_dispatch` events and `endpoint:stop` is the request\'s last event.
  describe "a request answered before the router runs" do
    setup do: [conn: get("/halted")]

    test "responds", %{conn: conn} do
      assert conn.status == 204
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "closes the root span" do
      root = endpoint_span()

      assert {:ok, [{^root}]} = Test.Tracer.get(:close_span)
    end
  end

  # Without `Plug.Telemetry` there are no endpoint events: the dispatch span is
  # the request\'s root span, and after a pipeline raise `error_rendered` is the
  # only event left to clean up on.
  describe "an endpoint that emits no endpoint events" do
    setup do
      start_supervised!(PhoenixWeb.NoTelemetryEndpoint)

      :ok
    end

    test "reports a request under the dispatch span" do
      get("/ok", endpoint: PhoenixWeb.NoTelemetryEndpoint)

      assert [] == Tracer.lookup(self())
      assert {:ok, [{_span, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)
    end

    test "discards a request whose router pipeline plug raises" do
      assert_raise RuntimeError, fn ->
        get("/pipeline/raise", endpoint: PhoenixWeb.NoTelemetryEndpoint)
      end

      assert [] == Tracer.lookup(self())
    end

    # A `forward`ed router emits a `router_dispatch:stop` per level. Without an
    # endpoint span, the outer dispatch span is the root span, and only the
    # outermost stop event describes it: the metadata block is written with
    # `set_sample_data`, so a second write would overwrite the first.
    test "describes a request through a forwarded router once" do
      get("/forwarded/ok", endpoint: PhoenixWeb.NoTelemetryEndpoint)

      assert [] == Tracer.lookup(self())
      assert {:ok, [{_root, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)

      {:ok, calls} = Test.Span.get(:set_sample_data)
      assert [{_root, "metadata", _data}] = calls
    end
  end

  # `Phoenix.Controller.render/3` emits `[:phoenix, :controller, :render, :*]`
  # around the template render, which the handler turns into a child span. Those
  # events do not exist before Phoenix 1.7.
  describe "a request that renders a template" do
    @describetag :phoenix_render_telemetry

    setup do: [conn: get("/rendered")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
      assert conn.resp_body == "rendered"
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names and categorises the render span" do
      assert {:ok, [{span, "Render \"index\" (html) template from PhoenixWeb.RenderingView"}]} =
               Test.Span.get(:set_name)

      assert {:ok, [{^span, "appsignal:category", "render.phoenix_template"} | _]} =
               Test.Span.get(:set_attribute)
    end

    test "records the template as tags on the root span" do
      assert [
               %{
                 "phoenix_template" => "index",
                 "phoenix_format" => "html",
                 "phoenix_view" => "PhoenixWeb.RenderingView"
               }
             ] == sample_data("tags")

      assert [endpoint_span()] == sample_data_spans("tags")
    end

    test "closes the render span before the root span" do
      root = endpoint_span()

      assert {:ok, [{^root}, {_dispatch}, {_render}]} = Test.Tracer.get(:close_span)
    end
  end

  # A `plug` in a controller runs inside `Phoenix.Controller.Pipeline.call/2`,
  # which `Phoenix.Router.__call__/5` invokes from inside its `try/rescue`. So
  # unlike a raise in a *router pipeline* plug -- which emits no dispatch
  # terminal event and is discarded -- this one is reported.
  describe "a request whose controller plug raises" do
    setup do
      assert_raise RuntimeError, fn -> get("/controller-plug-raise") end

      :ok
    end

    test "reports the error" do
      assert {:ok, [{_span, :error, %RuntimeError{}, _stack}]} = Test.Span.get(:add_error)
    end

    test "closes the dispatch span and the root span" do
      assert 2 == length(closed_spans())
    end

    test "ignores the process" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end

    # The error is reported without an action name. A raise in the controller
    # *action* arrives as a `Plug.Conn.WrapperError` whose conn has
    # `:phoenix_controller` and `:phoenix_action` set; a raise in a controller
    # plug arrives unwrapped, with the conn from before the controller ran, so
    # `Appsignal.Metadata.name/1` finds nothing. The dispatch metadata does carry
    # `:route`, which `extract_name/1` could use, but `do_add_error/4` rebuilds
    # the metadata as `%{conn: conn}` and drops it.
    test "does not name the transaction" do
      assert {:ok, [{_span, nil}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  # A controller plug that responds and halts, like an authentication plug. The
  # controller pipeline halts, `Phoenix.Router.__call__/5` takes its ordinary
  # `else` branch and emits `router_dispatch:stop`: a normal request, not an
  # error.
  describe "a request halted by a controller plug" do
    setup do: [conn: get("/controller-plug-halt")]

    test "responds", %{conn: conn} do
      assert conn.status == 401
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names the transaction after the controller it halted in" do
      assert {:ok, [{root, "PhoenixWeb.ControllerPlugHaltingController#index"}]} =
               Test.Span.get(:set_name_if_nil)

      assert root == endpoint_span()
    end

    test "records the response status" do
      assert [401] == Enum.map(sample_data("environment"), & &1["status"])
    end
  end

  # The registry is keyed by pid and the handler's stacks live in the request
  # process, so spans opened in a spawned process stay under that process' pid:
  # the request is unaffected, and the Task's span is reported as its own
  # `background_job` transaction. (`Appsignal.Tracer.register_current/1` is the
  # upstream API for parenting cross-process work onto the request instead.)
  describe "a request that instruments work inside a Task" do
    setup do: [conn: get("/task")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "leaves no span registered for the request process" do
      assert [] == Tracer.lookup(self())
    end

    test "opens the Task's span as a root under the Task's pid" do
      assert {:ok, [_root_close, _dispatch_close, _task_close] = _closes} =
               Test.Tracer.get(:close_span)

      assert {:ok, creates} = Test.Tracer.get(:create_span)

      assert [{"background_job", nil}] =
               for({"background_job", p} <- creates, do: {"background_job", p})
    end

    test "names the request's transaction as usual" do
      root = endpoint_span()

      assert {:ok, [{^root, "PhoenixWeb.TaskController#index"}]} =
               Test.Span.get(:set_name_if_nil)
    end
  end

  # `Plug.Conn.WrapperError.reraise/4` only wraps `:error`, so a `throw` reaches
  # `router_dispatch:exception` as the raw thrown value, with the conn from
  # before the controller ran. The handler reports it -- with the kind recorded
  # as `:error` and without an action name, like any unwrapped exception.
  describe "a request whose controller throws" do
    setup do
      assert :thrown_from_controller == catch_throw(get("/throw"))

      :ok
    end

    test "reports the thrown value as an error" do
      assert {:ok, [{_span, :error, :thrown_from_controller, _stack}]} =
               Test.Span.get(:add_error)
    end

    test "closes the dispatch span and the root span, then ignores the process" do
      assert 2 == length(closed_spans())
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  describe "a request whose controller exits" do
    setup do
      assert :exited_from_controller == catch_exit(get("/exit"))

      :ok
    end

    test "reports the exit reason as an error" do
      assert {:ok, [{_span, :error, :exited_from_controller, _stack}]} =
               Test.Span.get(:add_error)
    end

    test "closes the dispatch span and the root span, then ignores the process" do
      assert 2 == length(closed_spans())
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  # The raise happens after `Plug.Telemetry` but before the router, so no
  # dispatch events fire. It also reaches `Phoenix.Endpoint`'s own `catch`
  # unwrapped, which hands `Phoenix.Endpoint.RenderErrors` the conn from before
  # the plug pipeline ran -- without the `before_send` callback `Plug.Telemetry`
  # registered -- so the error page's send fires no `endpoint:stop` either.
  # `error_rendered` is the only event that ends the request, and it discards.
  describe "a request whose endpoint plug raises" do
    setup do
      assert_raise RuntimeError, fn -> get("/endpoint-raise") end

      :ok
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "reports no transaction" do
      refute endpoint_span() in closed_spans()
      assert :error == Test.Span.get(:set_name_if_nil)
      assert :error == Test.Span.get(:add_error)
    end
  end

  # `forward/2` to a plug that is not a router: one dispatch pair, and the conn
  # never gets `:phoenix_controller`, so the transaction is named from the
  # dispatch metadata's route via `extract_name/1`.
  describe "a request forwarded to a plain plug" do
    setup do: [conn: get("/bare/anything")]

    test "responds", %{conn: conn} do
      assert conn.status == 200
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names the transaction after the route" do
      root = endpoint_span()

      assert {:ok, [{^root, "GET /bare"}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  # The pipeline halts without sending a response, so `endpoint:stop` never
  # fires: `Phoenix.Router.__call__/5` takes its halted branch and
  # `router_dispatch:stop` is the request's only terminal event.
  describe "a request halted without a response" do
    setup do: [conn: get("/silent/halt")]

    test "sends no response", %{conn: conn} do
      assert conn.state == :unset
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "closes the root span, named after the route" do
      root = endpoint_span()

      assert root in closed_spans()
      assert {:ok, [{^root, "GET /silent/halt"}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  # `Phoenix.Router.NoRouteError` never reaches a dispatch. Phoenix 1.7 added the
  # `maybe_raise/3` clause that swallows it; 1.6's `__catch__/5` re-raises
  # unconditionally. Either way the error page is rendered and sent, so
  # `endpoint:stop` closes the root span.
  describe "a request that matches no route" do
    setup do
      try do
        get("/no-such-route")
      rescue
        Phoenix.Router.NoRouteError -> :ok
      end

      :ok
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "reports the request" do
      refute [] == closed_spans()
    end

    @tag :phoenix_renders_not_found
    test "renders the error page" do
      assert %Plug.Conn{status: 404} = get("/no-such-route")
    end
  end

  # `Phoenix.Router.__call__/5` emits `router_dispatch:start` before running the
  # pipeline but only wraps the controller call in its `try/rescue`, so this
  # raise emits neither `router_dispatch:stop` nor `:exception`.
  describe "a request whose router pipeline plug raises" do
    setup do
      assert_raise RuntimeError, fn -> get("/pipeline/raise") end

      :ok
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    # Nothing named the root span, and no dispatch event carried the error, so
    # closing it would report an action-less, error-less transaction.
    #
    # Phoenix 1.7 and later also open and close a span for the error page's own
    # render -- `[:phoenix, :controller, :render, :*]` does not exist in 1.6 --
    # whose parent is discarded along with the rest of the request. That is the
    # cost of not reporting a nameless transaction.
    test "reports no transaction" do
      assert :error == Test.Span.get(:set_name_if_nil)
      assert :error == Test.Span.get(:add_error)
    end
  end

  # The span opened for `[:phoenix, :endpoint, :start]` -- the request's root
  # span -- identified by the attribute the handler sets on it, so that close
  # order can be asserted rather than assumed.
  defp endpoint_span do
    {:ok, calls} = Test.Span.get(:set_attribute)

    [span] =
      for {span, "appsignal:category", "call.phoenix_endpoint"} <- calls, do: span

    span
  end

  # Spans actually closed. `Appsignal.Tracer.close_span/1` accepts `nil` and does
  # nothing with it, so a recorded call does not mean a span was reported --
  # only a call carrying a real span does.
  defp closed_spans do
    case Test.Tracer.get(:close_span) do
      {:ok, calls} -> for {%Appsignal.Span{} = span} <- calls, do: span
      :error -> []
    end
  end

  defp get(path, opts \\ []) do
    endpoint = Keyword.get(opts, :endpoint, PhoenixWeb.RealEndpoint)

    conn =
      case Keyword.get(opts, :session) do
        nil -> Plug.Test.conn(:get, path)
        session -> Plug.Test.init_test_session(Plug.Test.conn(:get, path), session)
      end

    endpoint.call(conn, endpoint.init([]))
  end

  # Which span each piece of sample data was written to. `set_sample_data_if_nil`
  # is still *called* with the newest request's data on a stale root span; it
  # simply has no effect, so asserting the values alone cannot tell the leak
  # apart from the fix.
  defp sample_data_spans(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    for {span, call_key, _value} <- calls, call_key == key, do: span
  end

  defp sample_data(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    calls
    |> Enum.filter(fn {_span, call_key, _value} -> call_key == key end)
    |> Enum.map(fn {_span, _key, value} -> value end)
  end
end
