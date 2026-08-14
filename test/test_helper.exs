# `PhoenixWeb.RealEndpoint` is driven directly through `call/2` in
# `Appsignal.Phoenix.RealEndpointTest`, so it needs endpoint config but no
# server. Set here rather than in `config/config.exs`, which would make Mix warn
# about configuring an application that does not exist.
Application.put_env(:phoenix_web, PhoenixWeb.RealEndpoint,
  secret_key_base: String.duplicate("a", 64),
  server: false,
  render_errors: [view: PhoenixWeb.RealErrorView, accepts: ~w(html)]
)

Application.put_env(:phoenix_web, PhoenixWeb.NoTelemetryEndpoint,
  secret_key_base: String.duplicate("a", 64),
  server: false,
  render_errors: [view: PhoenixWeb.RealErrorView, accepts: ~w(html)]
)

ExUnit.start()
