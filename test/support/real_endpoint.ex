defmodule PhoenixWeb.RealErrorView do
  @moduledoc false
  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end
end

defmodule PhoenixWeb.InstrumentedController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  # Sends the response inside `Appsignal.instrument/2`, which is what
  # `@decorate transaction_event()` compiles to. `Plug.Telemetry`'s `before_send`
  # callback -- and with it `[:phoenix, :endpoint, :stop]` -- then fires while
  # the instrumented span is the current span. This is issue #115.
  def index(conn, _params) do
    Appsignal.instrument("instrumented_work", fn ->
      conn
      |> put_resp_header("location", "/ok")
      |> send_resp(302, "")
      |> halt()
    end)
  end
end

defmodule PhoenixWeb.NestedInstrumentController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  # The response is sent from the innermost of two nested instrumented spans, so
  # `[:phoenix, :endpoint, :stop]` fires two frames below the dispatch span.
  def index(conn, _params) do
    Appsignal.instrument("outer_work", fn ->
      Appsignal.instrument("inner_work", fn ->
        send_resp(conn, 200, "nested")
      end)
    end)
  end
end

defmodule PhoenixWeb.IgnoringController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  # `Appsignal.Tracer.ignore/0` is the documented way to skip a request. It only
  # clears the registry, so closing a span struct held elsewhere would still
  # report it.
  def index(conn, _params) do
    Appsignal.Tracer.ignore()
    send_resp(conn, 200, "ignored")
  end
end

defmodule PhoenixWeb.IgnoringRaisingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  # What `Appsignal.Phoenix.LiveView.instrument/5` does when a disconnected
  # mount raises: it reports the error on its own span, ignores the process, and
  # re-raises -- all in the request process.
  def index(_conn, _params) do
    Appsignal.Tracer.ignore()
    raise("raised after ignoring the process")
  end
end

defmodule PhoenixWeb.ControllerPlugRaisingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  # A `plug` in the controller runs inside `Phoenix.Controller.Pipeline.call/2`,
  # which `Phoenix.Router.__call__/5` invokes from inside its `try/rescue` -- so
  # unlike a router pipeline plug, a raise here does emit
  # `[:phoenix, :router_dispatch, :exception]`.
  plug(:raise_before_action)

  def index(conn, _params), do: Plug.Conn.send_resp(conn, 200, "unreachable")

  defp raise_before_action(_conn, _opts), do: raise("raised in a controller plug")
end

defmodule PhoenixWeb.ControllerPlugHaltingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  # Responds and halts before the action, like an authentication plug.
  plug(:halt_before_action)

  def index(conn, _params), do: send_resp(conn, 200, "unreachable")

  defp halt_before_action(conn, _opts) do
    conn
    |> send_resp(401, "denied")
    |> halt()
  end
end

defmodule PhoenixWeb.RenderingView do
  @moduledoc false
  def render("index.html", _assigns), do: "rendered"
end

defmodule PhoenixWeb.RenderingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  # Renders a template rather than calling `send_resp/3`, so Phoenix emits
  # `[:phoenix, :controller, :render, :start | :stop]` around it.
  def index(conn, _params) do
    conn
    # Phoenix 1.7 derives a default layout from the controller's namespace, which
    # this test app has no module for.
    |> put_layout(false)
    |> put_view(PhoenixWeb.RenderingView)
    |> put_format("html")
    |> render("index.html")
  end
end

defmodule PhoenixWeb.ThrowingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  def index(_conn, _params), do: throw(:thrown_from_controller)
end

defmodule PhoenixWeb.ExitingController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  def index(_conn, _params), do: exit(:exited_from_controller)
end

defmodule PhoenixWeb.TaskController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  # Instruments work inside a `Task`. The span registry is keyed by pid and the
  # handler's own state lives in the request process, so the Task's span lives
  # under the Task's pid: a separate `background_job` root, opened and closed by
  # `Appsignal.instrument/2` itself, invisible to the request's bookkeeping.
  def index(conn, _params) do
    Task.async(fn ->
      Appsignal.instrument("task_work", fn -> :done end)
    end)
    |> Task.await()

    send_resp(conn, 200, "ok")
  end
end

defmodule PhoenixWeb.BarePlug do
  @moduledoc false
  def init(opts), do: opts
  def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "bare")
end

defmodule PhoenixWeb.ForwardedRouter do
  @moduledoc false
  use Phoenix.Router

  get("/ok", PhoenixWeb.Controller, :index)
end

defmodule PhoenixWeb.RealRouter do
  @moduledoc false
  use Phoenix.Router

  pipeline :browser do
    plug(:passthrough)
  end

  pipeline :raising do
    plug(:raise_in_pipeline)
  end

  pipeline :sending_then_raising do
    plug(:send_then_raise)
  end

  pipeline :halting_silently do
    plug(:halt_without_response)
  end

  scope "/" do
    pipe_through(:browser)

    get("/ok", PhoenixWeb.Controller, :index)
    get("/instrumented", PhoenixWeb.InstrumentedController, :index)
    get("/nested-instrumented", PhoenixWeb.NestedInstrumentController, :index)
    get("/raise", PhoenixWeb.Controller, :exception)
    get("/rendered", PhoenixWeb.RenderingController, :index)
    get("/controller-plug-raise", PhoenixWeb.ControllerPlugRaisingController, :index)
    get("/controller-plug-halt", PhoenixWeb.ControllerPlugHaltingController, :index)
    get("/ignored", PhoenixWeb.IgnoringController, :index)
    get("/ignored-raise", PhoenixWeb.IgnoringRaisingController, :index)
    get("/task", PhoenixWeb.TaskController, :index)
    get("/throw", PhoenixWeb.ThrowingController, :index)
    get("/exit", PhoenixWeb.ExitingController, :index)
    forward("/forwarded", PhoenixWeb.ForwardedRouter)
    forward("/bare", PhoenixWeb.BarePlug)
  end

  scope "/pipeline" do
    pipe_through(:raising)

    get("/raise", PhoenixWeb.Controller, :index)
  end

  scope "/sent" do
    pipe_through(:sending_then_raising)

    get("/raise", PhoenixWeb.Controller, :index)
  end

  scope "/silent" do
    pipe_through(:halting_silently)

    get("/halt", PhoenixWeb.Controller, :index)
  end

  def passthrough(conn, _opts), do: conn

  # Halts without sending a response, so `endpoint:stop` never fires and
  # `Phoenix.Router.__call__/5` takes its halted branch: `router_dispatch:stop`
  # is the request's only terminal event.
  def halt_without_response(conn, _opts), do: Plug.Conn.halt(conn)

  def raise_in_pipeline(_conn, _opts), do: raise("raised in a router pipeline plug")

  # Sends the response and then raises, so `Phoenix.Endpoint.RenderErrors`
  # short-circuits on the `{:plug_conn, :sent}` message and emits no
  # `error_rendered`, and the pipeline raise emits no dispatch terminal event.
  # The request therefore ends with no terminal event at all.
  def send_then_raise(conn, _opts) do
    Plug.Conn.send_resp(conn, 200, "sent")
    raise("raised after the response was sent")
  end
end

defmodule PhoenixWeb.RealEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :phoenix_web

  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
  plug(:halt_before_router)
  plug(PhoenixWeb.RealRouter)

  # An endpoint-level plug that responds before the router runs, so the request
  # produces no `router_dispatch` events at all.
  def halt_before_router(%Plug.Conn{request_path: "/halted"} = conn, _opts) do
    conn
    |> Plug.Conn.send_resp(204, "")
    |> Plug.Conn.halt()
  end

  # An endpoint-level plug that raises before the router runs.
  # `Phoenix.Endpoint.RenderErrors` renders the error page and re-raises.
  def halt_before_router(%Plug.Conn{request_path: "/endpoint-raise"}, _opts) do
    raise("raised in an endpoint plug")
  end

  def halt_before_router(conn, _opts), do: conn
end

# An endpoint that does not plug `Plug.Telemetry`, so it emits no endpoint
# events and the dispatch span is the request\'s root span.
defmodule PhoenixWeb.NoTelemetryEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :phoenix_web

  plug(PhoenixWeb.RealRouter)
end
