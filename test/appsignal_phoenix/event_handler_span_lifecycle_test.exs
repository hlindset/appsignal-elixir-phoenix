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
      root = Tracer.current_span()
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

      [root: root]
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    # The name has to land on the ROOT span. Putting it on the dispatch child
    # instead leaves the transaction unnamed, which is the failure #115 is about.
    test "names the root span, not a child span", %{root: root} do
      assert {:ok, [{^root, "PageController#index"}]} = Test.Span.get(:set_name_if_nil)
    end

    test "closes the child spans before the root span", %{root: root} do
      {:ok, closes} = Test.Tracer.get(:close_span)

      assert [{^root} | children] = closes
      refute Enum.any?(children, &match?({^root}, &1))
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

    test "does not report the second request with the first request's environment" do
      assert ["/second", "/first"] ==
               Enum.map(sample_data("environment"), & &1["request_path"])
    end

    test "does not report the second request with the first request's session" do
      assert [%{"user" => "2"}, %{"user" => "1"}] == sample_data("session_data")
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

  # `Appsignal.Tracer.ignore/0` is the documented way for an application to skip
  # a request. Nothing in the registry distinguishes an ignore left over from an
  # earlier request on this connection from one a plug ahead of `Plug.Telemetry`
  # set for this one, so the marker is left alone rather than risk reporting a
  # request that was deliberately skipped.
  describe "when the process is ignored" do
    setup do
      Tracer.ignore()
      request("PageController#index", %{"foo" => "bar"})
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end

    test "reports nothing" do
      assert :error == Test.Tracer.get(:close_span)
    end
  end

  # `Appsignal.Tracer.ignore/0` only clears the registry, so a span struct held
  # anywhere else still closes -- and closing is reporting, since
  # `Appsignal.Span.close/1` goes straight to the extension.
  describe "when the process is ignored part-way through a request" do
    setup do
      endpoint_start()
      router_dispatch_start()
      Tracer.ignore()
      endpoint_stop(conn("PageController#index", %{"foo" => "bar"}))
      router_dispatch_stop(conn("PageController#index", %{"foo" => "bar"}))
    end

    test "reports nothing" do
      assert :error == Test.Tracer.get(:close_span)
    end
  end

  # `Appsignal.Phoenix.LiveView.instrument/5` calls `Appsignal.Tracer.ignore/0`
  # and re-raises when a disconnected mount raises, which runs in the request
  # process, so the exception reaches `router_dispatch:exception` ignored.
  describe "when the process was ignored before the dispatch raised" do
    setup do
      endpoint_start()
      router_dispatch_start()
      Tracer.ignore()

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

    test "reports nothing" do
      assert :error == Test.Tracer.get(:close_span)
    end
  end

  # `forward "/admin", AdminRouter` runs a second `Phoenix.Router.__call__/5`
  # inside the first, so one request emits two nested dispatch pairs.
  describe "when a forwarded router dispatches inside another dispatch" do
    setup do
      endpoint_start()
      root = Tracer.current_span()
      router_dispatch_start()
      router_dispatch_start()
      endpoint_stop(conn("AdminController#index", %{"foo" => "bar"}))
      router_dispatch_stop(conn("AdminController#index", %{"foo" => "bar"}))
      router_dispatch_stop(conn("AdminController#index", %{"foo" => "bar"}))

      [root: root]
    end

    # Recorded newest-first, so the root span being the head means it was closed
    # last: the inner dispatch must not close the root while the outer one is
    # still in flight.
    test "closes both dispatch spans before the root span", %{root: root} do
      assert {:ok, [{^root}, {%Span{}}, {%Span{}}]} = Test.Tracer.get(:close_span)
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end
  end

  # Without `Plug.Telemetry` there are no endpoint events at all, so the dispatch
  # span is the root span and `router_dispatch:start` is where a request begins.
  describe "when the endpoint does not emit endpoint events" do
    setup do
      # A raise in a router pipeline plug: `dispatch:start` with no terminal
      # event, leaving the root span open.
      router_dispatch_start()
      error_rendered(unrouted_conn())

      router_dispatch_start()
      router_dispatch_stop(conn("PageController#index", %{"foo" => "bar"}))
    end

    test "does not leave the leaked span as the parent of the next request" do
      assert {:ok, [{"http_request", nil}, {"http_request", nil}]} =
               Test.Tracer.get(:create_span)
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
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
      root = Tracer.current_span()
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

      [root: root]
    end

    test "closes the dispatch span before the root span", %{root: root} do
      assert {:ok, [{^root}, {%Span{}}]} = Test.Tracer.get(:close_span)
    end

    test "leaves no span registered for the process" do
      # The process is ignored, so that the error page `Phoenix.Endpoint.RenderErrors`
      # renders after this event is not reported as a request of its own.
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end
  end

  # The real tail of a controller raise: `Phoenix.Endpoint.RenderErrors` renders
  # an error page, which emits render events and sends a response (so
  # `endpoint:stop` fires), and only then emits `error_rendered` from its `after`
  # block. None of that is a request of its own.
  describe "after the error page is rendered for a dispatch exception" do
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

      render_start()
      render_stop()
      endpoint_stop(unrouted_conn())
      error_rendered(unrouted_conn())
    end

    test "keeps the process ignored" do
      assert [{_pid, :ignore}] = Tracer.lookup(self())
    end

    test "names the transaction once" do
      assert {:ok, [{%Span{}, "PageController#index"}]} = Test.Span.get(:set_name_if_nil)
    end

    test "closes only the request's own spans" do
      assert {:ok, [{%Span{}}, {%Span{}}]} = Test.Tracer.get(:close_span)
    end
  end

  # A `Phoenix.Router.NoRouteError`: no dispatch runs at all, and
  # `maybe_raise/3` deliberately does not re-raise it.
  describe "when no route matches" do
    setup do
      endpoint_start()
      render_start()
      render_stop()
      endpoint_stop(unrouted_conn())
      error_rendered(unrouted_conn())
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
    end

    test "closes the render span and the root span" do
      assert {:ok, [{%Span{}}, {%Span{}}]} = Test.Tracer.get(:close_span)
    end
  end

  # `Phoenix.Endpoint.RenderErrors.__catch__/5` short-circuits on the
  # `{:plug_conn, :sent}` message, so an error raised after the response was sent
  # emits no `error_rendered`. Nothing terminates the request, which is why the
  # discard at `endpoint:start` is load-bearing rather than a backstop.
  describe "after a request that ended with no terminal event at all" do
    setup do
      endpoint_start()
      router_dispatch_start()
      endpoint_stop(conn("FirstController#index", %{"first" => "1"}))

      # The next request on the same keep-alive connection.
      endpoint_start()
      endpoint_stop(conn("SecondController#index", %{"second" => "2"}))
    end

    test "leaves no span registered for the process" do
      assert [] == Tracer.lookup(self())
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
      %{system_time: -576_460_736_044_040_000},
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
      %{system_time: -576_460_736_044_040_000},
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
    [{key, value}] = Enum.take(params, 1)

    %Plug.Conn{
      params: params,
      private: %{appsignal_name: name, plug_session: %{"user" => value}},
      port: 80,
      request_path: "/" <> key,
      status: status
    }
  end

  defp render_start do
    :telemetry.execute(
      [:phoenix, :controller, :render, :start],
      %{system_time: -576_460_736_044_040_000},
      %{view: PhoenixWeb.View, template: "500.html", format: "html"}
    )
  end

  defp render_stop do
    :telemetry.execute([:phoenix, :controller, :render, :stop], %{duration: 49_474_000}, %{})
  end

  defp sample_data(key) do
    {:ok, calls} = Test.Span.get(:set_sample_data_if_nil)

    calls
    |> Enum.filter(fn {_span, call_key, _value} -> call_key == key end)
    |> Enum.map(fn {_span, _key, value} -> value end)
  end
end
