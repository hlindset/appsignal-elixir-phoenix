---
bump: patch
type: fix
---

Fix the root span leaking between requests on a keep-alive connection. When a
response was sent from inside another span -- `render(conn, :home)` or
`redirect(conn, to: "/")` inside `Appsignal.instrument/2`, which is what
`@decorate transaction_event()` compiles to -- the `[:phoenix, :endpoint, :stop]`
event closed that span instead of the one it opened, and the request's root span
was never closed.

Because `Appsignal.Tracer`'s registry is keyed on the process, and servers such
as Bandit serve every request on a keep-alive connection from a single process,
that root span stayed the process' root span: later requests on the connection
were reported under the leaking request's action, parameters and session data,
and produced no transaction of their own.

Each handler now closes the span it opened, the root span's lifetime is the
request rather than the endpoint plug, and any span left over from an earlier
request is discarded when the next one starts. Spans are tracked per event as a
stack, so that a request through a `forward`ed router -- which dispatches inside
another dispatch -- closes both of them, and only spans still registered are
closed, so that `Appsignal.Tracer.ignore/0` keeps suppressing a request.
