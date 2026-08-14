defmodule Appsignal.Phoenix.RealEndpointTest do
  @moduledoc """
  The same span-lifetime properties as
  `Appsignal.Phoenix.EventHandlerSpanLifecycleTest`, but driven through a real
  `Phoenix.Endpoint` with a real `Plug.Telemetry` and a real router, rather than
  by firing telemetry events by hand.

  Hand-fired events can only ever encode our reading of Phoenix: if the order we
  believe in is wrong, those tests confirm the mistake. These call
  `PhoenixWeb.RealEndpoint.call/2` and let Phoenix emit the events, so they hold
  against whichever Phoenix version the suite runs on.

  Everything happens in the test process, which is also what a keep-alive
  connection looks like: one process serving request after request.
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
      get("/instrumented?first=1")
      get("/ok?second=2")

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

  # `Appsignal.Tracer.ignore/0` only clears the registry. A span struct held
  # anywhere else still closes, and closing is reporting, so the handler must
  # check the registry before closing what it opened.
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

  # The pipeline plug sends the response and then raises, so
  # `RenderErrors.__catch__/5` short-circuits on `{:plug_conn, :sent}` and emits
  # no `error_rendered`, and the raise happens outside `__call__/5`\'s
  # `try/rescue` so no dispatch terminal event fires either. Nothing ends the
  # request, which is why the discard at `endpoint:start` is load-bearing.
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

  # Without `Plug.Telemetry` there are no endpoint events, so the dispatch span
  # is the request\'s root span and `error_rendered` is the only cleanup there is.
  describe "an endpoint that emits no endpoint events" do
    setup do
      start_supervised!(PhoenixWeb.NoTelemetryEndpoint)

      :ok
    end

    test "reports a request under the dispatch span" do
      get("/ok", PhoenixWeb.NoTelemetryEndpoint)

      assert [] == Tracer.lookup(self())
      assert {:ok, [{_span, "PhoenixWeb.Controller#index"}]} = Test.Span.get(:set_name_if_nil)
    end

    test "discards a request whose router pipeline plug raises" do
      assert_raise RuntimeError, fn -> get("/pipeline/raise", PhoenixWeb.NoTelemetryEndpoint) end

      assert [] == Tracer.lookup(self())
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
      refute :error == Test.Tracer.get(:close_span)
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

  defp get(path, endpoint \\ PhoenixWeb.RealEndpoint) do
    endpoint.call(Plug.Test.conn(:get, path), endpoint.init([]))
  end

  defp sample_data(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    calls
    |> Enum.filter(fn {_span, call_key, _value} -> call_key == key end)
    |> Enum.map(fn {_span, _key, value} -> value end)
  end
end
