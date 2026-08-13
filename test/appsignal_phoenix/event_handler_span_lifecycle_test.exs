defmodule Appsignal.Phoenix.EventHandlerSpanLifecycleTest do
  @moduledoc """
  Regressions for the span stack that `Appsignal.Phoenix.EventHandler` keeps in
  `Appsignal.Tracer`'s registry.

  The registry is keyed on the process, and servers like Bandit serve every
  request on a keep-alive connection from one process, so a span that is not
  closed does not disappear when the request ends: it stays the process' root
  span, and every later request on that connection is attributed to it.
  """
  use ExUnit.Case
  alias Appsignal.{Span, Test, Tracer}

  setup do
    start_supervised!(Test.Tracer)
    start_supervised!(Test.Span)

    :ok
  end

  describe "when the response is sent from within another span" do
    setup do
      endpoint_start()
      router_dispatch_start()

      # `render(conn, :home)` or `redirect(conn, to: "/") |> halt()` inside
      # `Appsignal.instrument/2` -- which is what `@decorate transaction_event()`
      # compiles to -- sends the response while the instrumented span is the
      # current span. `Plug.Telemetry` emits `[:phoenix, :endpoint, :stop]` from
      # a `register_before_send/2` callback, so it fires from inside that span.
      Appsignal.instrument("instrumented_work", fn ->
        endpoint_stop(conn("PageController#index", %{"foo" => "bar"}))
      end)

      router_dispatch_stop(conn("PageController#index", %{"foo" => "bar"}))
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "still names the root span" do
      assert {:ok, [{%Span{}, "PageController#index"}]} = Test.Span.get(:set_name_if_nil)
    end
  end

  describe "after two sequential requests in the same process" do
    setup do
      request("FirstController#index", %{"first" => "1"})
      request("SecondController#index", %{"second" => "2"})
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "names each request's own root span" do
      assert {:ok, [{second, "SecondController#index"}, {first, "FirstController#index"}]} =
               Test.Span.get(:set_name_if_nil)

      refute first == second
    end

    test "sets each request's own parameters" do
      assert [%{"second" => "2"}, %{"first" => "1"}] == sample_data("params")
    end
  end

  describe "after a request that leaked a span, followed by an ordinary request" do
    setup do
      # The first request sends its response from inside an `Appsignal.instrument/2`
      # span, which is what leaks its root span in issue #115.
      endpoint_start()
      router_dispatch_start()

      Appsignal.instrument("instrumented_work", fn ->
        endpoint_stop(conn("FirstController#index", %{"first" => "1"}))
      end)

      router_dispatch_stop(conn("FirstController#index", %{"first" => "1"}))

      request("SecondController#index", %{"second" => "2"})
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "does not report the second request under the first request's name" do
      assert {:ok, [{second, "SecondController#index"}, {first, "FirstController#index"}]} =
               Test.Span.get(:set_name_if_nil)

      refute first == second
    end

    test "does not report the second request with the first request's parameters" do
      assert [%{"second" => "2"}, %{"first" => "1"}] == sample_data("params")
    end
  end

  describe "when a span is left over from an earlier request" do
    setup do
      stale = Tracer.create_span("http_request")
      endpoint_start()

      [stale: stale]
    end

    test "discards it", %{stale: stale} do
      refute stale in Enum.map(Tracer.lookup(self()), fn {_pid, span} -> span end)
    end

    test "starts the request's span as a root span" do
      assert {:ok, [{"http_request", nil}]} = Test.Tracer.get(:create_span)
    end
  end

  describe "when the process was ignored by an earlier request" do
    setup do
      Tracer.ignore()
      endpoint_start()

      :ok
    end

    test "traces the new request" do
      assert [{_pid, %Span{}}] = Tracer.lookup(self())
    end
  end

  describe "when the response is sent without a router dispatch" do
    setup do
      endpoint_start()
      endpoint_stop(conn("PageController#index", %{"foo" => "bar"}))
    end

    test "closes the root span" do
      assert [] == Tracer.lookup(self())
    end
  end

  describe "when a router pipeline plug raises" do
    setup do
      # `Phoenix.Router.__call__/5` emits `router_dispatch:start` before running
      # the pipeline, but only wraps the controller call in its `try/rescue`, so
      # a raise in a pipeline plug emits neither `router_dispatch:stop` nor
      # `router_dispatch:exception`. `Phoenix.Endpoint.RenderErrors` renders the
      # error page -- emitting `endpoint:stop` -- and then `error_rendered`.
      endpoint_start()
      router_dispatch_start()

      # The conn carries no controller or action: the raise happened before
      # `Phoenix.Controller.Pipeline` invoked one.
      endpoint_stop(unrouted_conn())
      error_rendered(unrouted_conn())
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    # Nothing named the root span: the dispatch never finished, and
    # `Phoenix.Controller.Pipeline` only puts `:phoenix_controller` and
    # `:phoenix_action` on the conn once it invokes the action. Closing it would
    # report an action-less transaction that carries no error either.
    test "discards the root span instead of reporting it" do
      assert :error == Test.Tracer.get(:close_span)
    end
  end

  describe "after a router_dispatch-exception event" do
    setup do
      endpoint_start()
      router_dispatch_start()

      :telemetry.execute(
        [:phoenix, :router_dispatch, :exception],
        %{duration: 49_474_000},
        %{
          conn: conn("PageController#index", %{"foo" => "bar"}, 500),
          reason: %RuntimeError{},
          stacktrace: [],
          options: []
        }
      )
    end

    test "closes both the dispatch span and the root span" do
      assert {:ok, [{%Span{}}, {%Span{}}]} = Test.Tracer.get(:close_span)
    end

    test "leaves no span registered for the process" do
      # The process is ignored, so that the error page `Phoenix.Endpoint.RenderErrors`
      # renders after this event is not reported as a request of its own.
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  defp request(name, params) do
    conn = conn(name, params)

    endpoint_start()
    router_dispatch_start()
    endpoint_stop(conn)
    router_dispatch_stop(conn)
  end

  defp endpoint_start do
    :telemetry.execute(
      [:phoenix, :endpoint, :start],
      %{time: -576_460_736_044_040_000},
      %{
        conn: %Plug.Conn{private: %{phoenix_endpoint: PhoenixWeb.Endpoint}},
        options: []
      }
    )
  end

  defp endpoint_stop(conn) do
    :telemetry.execute(
      [:phoenix, :endpoint, :stop],
      %{duration: 49_474_000},
      %{conn: conn, options: []}
    )
  end

  defp router_dispatch_start do
    :telemetry.execute(
      [:phoenix, :router_dispatch, :start],
      %{time: -576_460_736_044_040_000},
      %{
        conn: %Plug.Conn{private: %{phoenix_endpoint: PhoenixWeb.Endpoint}},
        plug: PhoenixWeb.Controller,
        plug_opts: :index,
        route: "/",
        path_params: %{},
        pipe_through: [:browser],
        log: :info
      }
    )
  end

  defp router_dispatch_stop(conn) do
    :telemetry.execute(
      [:phoenix, :router_dispatch, :stop],
      %{duration: 49_474_000},
      %{
        conn: conn,
        plug: PhoenixWeb.Controller,
        plug_opts: :index,
        route: "/",
        path_params: %{},
        pipe_through: [:browser],
        log: :info
      }
    )
  end

  defp error_rendered(conn) do
    :telemetry.execute(
      [:phoenix, :error_rendered],
      %{duration: 49_474_000},
      %{
        conn: conn,
        status: 500,
        kind: :error,
        reason: %RuntimeError{},
        stacktrace: [],
        log: :debug
      }
    )
  end

  # What the conn looks like when a router pipeline plug raises: the router has
  # run `prepare/1`, but no controller action has been invoked.
  defp unrouted_conn do
    %Plug.Conn{
      params: %{"foo" => "bar"},
      private: %{phoenix_router: PhoenixWeb.Router},
      port: 80,
      request_path: "/",
      status: 500
    }
  end

  defp conn(name, params, status \\ 200) do
    %Plug.Conn{
      params: params,
      private: %{appsignal_name: name},
      port: 80,
      request_path: "/",
      status: status
    }
  end

  defp sample_data(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    calls
    |> Enum.filter(fn {_span, call_key, _value} -> call_key == key end)
    |> Enum.map(fn {_span, _key, value} -> value end)
  end
end
