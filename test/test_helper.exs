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

# Some behaviour only exists in newer Phoenix versions, and the suite runs
# against 1.6, 1.7 and 1.8 (see `.github/workflows/ci.yml`). Tests that depend on
# it are tagged and excluded rather than written to tolerate both, so that what
# is not covered on a given version is reported instead of silently weakened.
phoenix_version = :phoenix |> Application.spec(:vsn) |> to_string()

exclude =
  if Version.match?(phoenix_version, ">= 1.7.0") do
    []
  else
    [
      # `[:phoenix, :controller, :render, :*]` was added to `Phoenix.Controller`
      # in 1.7; 1.6 emits no render events at all.
      {:phoenix_render_telemetry, true},
      # `RenderErrors.maybe_raise/3`, which stops a `Phoenix.Router.NoRouteError`
      # from being re-raised after the error page is rendered, arrived in 1.7.
      # 1.6's `__catch__/5` re-raises unconditionally.
      {:phoenix_renders_not_found, true}
    ]
  end

ExUnit.start(exclude: exclude)
