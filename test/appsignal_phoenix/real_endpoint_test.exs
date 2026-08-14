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
      assert {:ok, [{root}, {_}, {_}]} = Test.Tracer.get(:close_span)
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

  defp get(path) do
    PhoenixWeb.RealEndpoint.call(
      Plug.Test.conn(:get, path),
      PhoenixWeb.RealEndpoint.init([])
    )
  end

  defp sample_data(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    calls
    |> Enum.filter(fn {_span, call_key, _value} -> call_key == key end)
    |> Enum.map(fn {_span, _key, value} -> value end)
  end
end
