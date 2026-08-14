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

  # The shape `@decorate transaction_event()` compiles to: the response is sent
  # while the instrumented span is the current span, so `Plug.Telemetry`'s
  # `before_send` callback -- and with it `[:phoenix, :endpoint, :stop]` -- fires
  # from inside it. This is issue #115.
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

  scope "/" do
    pipe_through(:browser)

    get("/ok", PhoenixWeb.Controller, :index)
    get("/instrumented", PhoenixWeb.InstrumentedController, :index)
    get("/nested-instrumented", PhoenixWeb.NestedInstrumentController, :index)
    get("/raise", PhoenixWeb.Controller, :exception)
    forward("/forwarded", PhoenixWeb.ForwardedRouter)
  end

  scope "/pipeline" do
    pipe_through(:raising)

    get("/raise", PhoenixWeb.Controller, :index)
  end

  def passthrough(conn, _opts), do: conn

  def raise_in_pipeline(_conn, _opts), do: raise("raised in a router pipeline plug")
end

defmodule PhoenixWeb.RealEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :phoenix_web

  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])
  plug(PhoenixWeb.RealRouter)
end
