defmodule Appsignal.Phoenix.EventHandler do
  @tracer Application.compile_env(:appsignal, :appsignal_tracer, Appsignal.Tracer)
  @span Application.compile_env(:appsignal, :appsignal_span, Appsignal.Span)

  # Innermost first: the order spans are closed in when a request is closed or
  # discarded as a whole.
  @span_keys [:render, :router_dispatch, :endpoint]

  @moduledoc false

  require Logger

  def attach do
    handlers = %{
      [:phoenix, :endpoint, :start] => &__MODULE__.phoenix_endpoint_start/4,
      [:phoenix, :endpoint, :stop] => &__MODULE__.phoenix_endpoint_stop/4,
      [:phoenix, :router_dispatch, :start] => &__MODULE__.phoenix_router_dispatch_start/4,
      [:phoenix, :router_dispatch, :stop] => &__MODULE__.phoenix_router_dispatch_stop/4,
      [:phoenix, :router_dispatch, :exception] => &__MODULE__.phoenix_router_dispatch_exception/4,
      [:phoenix, :error_rendered] => &__MODULE__.phoenix_error_rendered/4,
      [:phoenix, :controller, :render, :start] => &__MODULE__.phoenix_template_render_start/4,
      [:phoenix, :controller, :render, :stop] => &__MODULE__.phoenix_template_render_stop/4,
      [:phoenix, :controller, :render, :exception] => &__MODULE__.phoenix_template_render_stop/4
    }

    for {event, fun} <- handlers do
      case :telemetry.attach({__MODULE__, event}, event, fun, :ok) do
        :ok ->
          _ =
            Appsignal.IntegrationLogger.debug(
              "Appsignal.Phoenix.EventHandler attached to #{inspect(event)}"
            )

          :ok

        {:error, _} = error ->
          Logger.warning(
            "Appsignal.Phoenix.EventHandler not attached to #{inspect(event)}: #{inspect(error)}"
          )

          error
      end
    end
  end

  def phoenix_endpoint_start(_event, _measurements, _metadata, _config) do
    # This event starts a request, and `discard_stale_spans/0` leaves nothing
    # registered for the process, so this span is the request's root span.
    #
    # Unconditionally, rather than skipping when a span is already open: a span
    # left open by a request that produced no terminal event is indistinguishable
    # from one belonging to an enclosing request, and recovering from the former
    # matters more than nesting the latter. The cost is that a Phoenix endpoint
    # forwarded to from another loses the outer request's span.
    discard_stale_spans()

    span =
      "http_request"
      |> @tracer.create_span(nil)
      |> @span.set_attribute("appsignal:category", "call.phoenix_endpoint")

    push_span(:endpoint, span)
  end

  def phoenix_endpoint_stop(_event, _measurements, _metadata, _config) do
    # `Plug.Telemetry` emits this event from a `Plug.Conn.register_before_send/2`
    # callback, so it fires during `send_resp/3` -- while the controller action
    # is still running, and before `[:phoenix, :router_dispatch, :stop]`, which
    # is the event that names the transaction and sets its parameters. The root
    # span has to outlive this event whenever a dispatch is in flight, and that
    # dispatch's own terminal event closes it.
    #
    # Without a dispatch, the response came from the endpoint itself -- a plug
    # that halted before the router, `Plug.Static`, or an error page rendered by
    # `Phoenix.Endpoint.RenderErrors` for a `Phoenix.Router.NoRouteError` -- and
    # this is the last event for the request.
    if not open?(:router_dispatch) do
      close_spans([pop_span(:endpoint)])
    end
  end

  def phoenix_router_dispatch_start(_event, _measurements, _metadata, _config) do
    parent = @tracer.current_span()

    span =
      "http_request"
      |> @tracer.create_span(parent)
      |> @span.set_attribute("appsignal:category", "call.phoenix_router_dispatch")

    push_span(:router_dispatch, span)
  end

  def phoenix_router_dispatch_stop(_event, _measurements, metadata, _config) do
    close_spans([pop_span(:router_dispatch)])

    # The root span outlives every other span this module opens, and is closed
    # by whichever of this event and `[:phoenix, :endpoint, :stop]` arrives with
    # no dispatch left in flight. A `forward`ed router dispatches inside another
    # dispatch and each level emits its own stop event, so only the outermost
    # one closes the root span -- and only it describes the root span, too: its
    # conn is the one the response was sent on, and `set_span_data/2` overwrites
    # the metadata block, so an inner dispatch's write would be replaced anyway.
    if not open?(:router_dispatch) do
      _ = set_span_data(@tracer.root_span(), metadata)
      close_spans([pop_span(:endpoint)])
    end
  end

  def phoenix_router_dispatch_exception(
        _event,
        _measurements,
        %{reason: %Plug.Conn.WrapperError{conn: conn, reason: reason, stack: stack}},
        _config
      ) do
    add_error(@tracer.root_span(), conn, reason, stack)
  end

  def phoenix_router_dispatch_exception(
        _event,
        _measurements,
        %{conn: conn, reason: reason, stacktrace: stack},
        _config
      ) do
    add_error(@tracer.root_span(), conn, reason, stack)
  end

  def phoenix_error_rendered(_event, _measurements, _metadata, _config) do
    # `Phoenix.Endpoint.RenderErrors` has rendered an error page, so the request
    # is over. Every other path has closed the root span by the time this event
    # arrives, so what is left here is the one exception
    # `Phoenix.Router.__call__/5` reports through neither dispatch event: a raise
    # inside a router pipeline plug, which emits
    # `[:phoenix, :router_dispatch, :start]` and then neither `:stop` nor
    # `:exception`, because only the controller call is wrapped in its
    # `try/rescue`.
    #
    # Discard the span rather than close it. The dispatch never finished, so
    # nothing has named the root span -- `Phoenix.Controller.Pipeline` only puts
    # `:phoenix_controller` and `:phoenix_action` on the conn once it invokes the
    # action, and the router puts no route on it -- so closing it would report a
    # transaction with no action and no error. These raises were not reported
    # before either; reporting them is a separate decision, and this handler
    # only keeps the spans from outliving the request.
    if in_request?() do
      discard_request()
    end
  end

  defp add_error(
         span,
         conn,
         %Phoenix.ActionClauseError{module: module, function: function} = reason,
         stack
       ) do
    span
    |> @span.set_name_if_nil("#{module}##{function}")
    |> do_add_error(conn, reason, stack)
  end

  defp add_error(span, conn, reason, stack), do: do_add_error(span, conn, reason, stack)

  defp do_add_error(span, conn, reason, stack) do
    _ =
      span
      |> @span.add_error(:error, reason, stack)
      |> set_span_data(%{conn: conn})

    close_spans(take_spans() ++ [span])

    # `Phoenix.Endpoint.RenderErrors` renders an error page after this event,
    # which emits render and endpoint events of its own. Ignoring the process
    # keeps that from being reported as a request of its own.
    @tracer.ignore()
  end

  def phoenix_template_render_start(_event, _measurements, metadata, _config) do
    parent = @tracer.current_span()

    _ =
      @span.set_sample_data_if_nil(@tracer.root_span(), "tags", %{
        "phoenix_template" => metadata.template,
        "phoenix_format" => metadata.format,
        "phoenix_view" => module_name(metadata.view)
      })

    span =
      "http_request"
      |> @tracer.create_span(parent)
      |> @span.set_name(
        "Render #{inspect(metadata.template)} (#{metadata.format}) template from #{module_name(metadata.view)}"
      )
      |> @span.set_attribute("appsignal:category", "render.phoenix_template")

    push_span(:render, span)
  end

  def phoenix_template_render_stop(_event, _measurements, _metadata, _config) do
    close_spans([pop_span(:render)])
  end

  defp set_span_data(span, %{conn: conn} = metadata) do
    appsignal_metadata = Appsignal.Metadata.metadata(conn)

    span
    |> @span.set_name_if_nil(name(metadata))
    |> @span.set_sample_data_if_nil("params", Appsignal.Metadata.params(conn))
    |> @span.set_sample_data_if_nil("environment", appsignal_metadata)
    |> @span.set_sample_data_if_nil("session_data", Appsignal.Metadata.session(conn))
    |> @span.set_sample_data("metadata", %{
      "request_method" => appsignal_metadata["method"],
      "request_path" => appsignal_metadata["request_path"],
      "request_id" => appsignal_metadata["request_id"],
      "response_status" => appsignal_metadata["status"]
    })
  end

  defp name(%{conn: conn} = metadata) do
    Appsignal.Metadata.name(conn) || extract_name(metadata)
  end

  defp extract_name(%{conn: %{method: method}, route: route}) do
    "#{method} #{route}"
  end

  defp extract_name(_) do
    nil
  end

  defp module_name("Elixir." <> module), do: module
  defp module_name(module) when is_binary(module), do: module
  defp module_name(module), do: module |> to_string() |> module_name()

  # Telemetry handlers are given no per-invocation state, so a `*_stop` handler
  # cannot tell which span its matching `*_start` handler opened. Closing
  # `Appsignal.Tracer.current_span/0` instead only works as long as every span
  # in the process is opened and closed in perfect stack order: a single
  # mismatch -- a response sent from inside another span, say -- shifts every
  # later close by one, and `Appsignal.Tracer.deregister/1` no-ops silently when
  # the span it is given was already removed by someone else.
  #
  # Stash the span in the process dictionary instead, so that each handler
  # closes the span it opened. All of a request's events are emitted from the
  # process serving it, and `[:phoenix, :endpoint, :start]` clears these keys, so
  # a process serving one request after another does not carry them over.
  # A stack rather than a slot per event, because these events nest: `forward`ing
  # to another router runs a second `router_dispatch` inside the first.
  #
  # `nil` is not pushed: `create_span/2` returns `nil` for an ignored process, and
  # tracking a span that was never created would make `open?/1` and `in_request?/0`
  # claim a request is being traced when it is not -- `phoenix_error_rendered/4`
  # would then discard the registry, `:ignore` marker included.
  defp push_span(_key, nil), do: nil
  defp push_span(key, span), do: Process.put(pdict_key(key), [span | stack(key)])

  defp pop_span(key) do
    case stack(key) do
      [] ->
        nil

      [span | rest] ->
        _ = Process.put(pdict_key(key), rest)
        span
    end
  end

  defp stack(key), do: Process.get(pdict_key(key), [])

  defp open?(key), do: stack(key) != []

  defp in_request?, do: open?(:endpoint) or open?(:router_dispatch)

  defp pdict_key(key), do: {__MODULE__, key}

  # Removes and returns every span still open for the request, innermost first.
  defp take_spans do
    spans = Enum.flat_map(@span_keys, &stack/1)
    clear_spans()
    spans
  end

  defp clear_spans do
    Enum.each(@span_keys, &Process.delete(pdict_key(&1)))
  end

  # Only spans that are still registered get closed. `Appsignal.Span.close/1`
  # goes straight to the extension, so closing a struct we happen to be holding
  # would report a span that `Appsignal.Tracer.ignore/0` had deliberately
  # dropped -- the documented way for an application to skip a request, and what
  # `Appsignal.Phoenix.LiveView` does when a disconnected mount raises.
  defp close_spans(spans) do
    registered = Enum.map(@tracer.lookup(self()), fn {_pid, span} -> span end)

    spans
    |> Enum.uniq()
    |> Enum.filter(&(&1 in registered))
    |> Enum.each(fn span -> @tracer.close_span(span) end)
  end

  # Drops the request's spans without closing them, so that nothing is reported
  # for it.
  defp discard_request do
    clear_spans()
    delete_spans()
  end

  # A request is starting on this process, so anything still registered for it
  # is left over from an earlier one. Servers such as Bandit serve every request
  # on a keep-alive connection from a single process, and `Appsignal.Monitor`
  # only clears the registry once that process dies, so an unclosed span stays
  # the process' root span: later requests are attributed to it, and their own
  # spans become its children.
  #
  # This cannot be left to the terminal events, because none is guaranteed:
  # `Phoenix.Endpoint.RenderErrors.__catch__/5` short-circuits on the
  # `{:plug_conn, :sent}` message, so an error raised after the response was sent
  # emits no `error_rendered` either. Dropping the leftovers here limits any such
  # sequence to the one request it happened in.
  defp discard_stale_spans do
    clear_spans()

    case @tracer.lookup(self()) do
      [] ->
        :ok

      # The process is ignored. That may be left over from an earlier request on
      # this connection that ended in an exception, or the application may have
      # called `Appsignal.Tracer.ignore/0` for this one -- from a plug ahead of
      # `Plug.Telemetry`, say. Nothing distinguishes the two, and clearing a
      # deliberate one would report a request we were asked to skip, so leave it.
      [{_pid, :ignore}] ->
        :ok

      stale ->
        _ =
          Appsignal.IntegrationLogger.warn(
            "Appsignal.Phoenix.EventHandler: discarding #{length(stale)} span(s) left over " <>
              "from a previous request in #{inspect(self())}"
          )

        delete_spans()
    end
  end

  # Deliberately not called through `@tracer`: the test double does not wrap
  # `delete/1`. It reads the same registry as `Appsignal.Tracer` does, so tests
  # assert on the registry itself rather than on a recorded call.
  defp delete_spans, do: Appsignal.Tracer.delete(self())
end
