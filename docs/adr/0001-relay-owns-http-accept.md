---
status: accepted
date: 2026-12-18
---

# 0001. The sync relay owns TCP accept and the HTTP request head

- **Context:**
  - The sync relay (`packages/whph_sync_relay`) must bound the memory, CPU and connection slots that a client can use before it shows a group token.
  - `dart:io` `HttpServer` reads and parses the whole request head before it hands over a request. It has no option for a header size limit and no hook before parsing. So every relay limit runs only after the head is in memory.
  - Today a client without a token can hold all member slots and can fill the relay's memory with large headers.
  - The relay already implements the server side of RFC 6455 (WebSocket) itself, because `dart:io` `WebSocket` buffers whole messages.
- **Decision:**
  - `RelayServer` accepts sockets from `ServerSocket` and enforces the pending-connection caps when it accepts a socket.
  - It reads at most 8 KiB of request head within 2 s.
  - It serves only `/health` and the `/sync` WebSocket upgrade, with fixed `HTTP/1.1` responses and `connection: close`.
  - The upgraded socket goes to `RelayWebSocketTransport` together with any bytes that came after the head.
- **Alternatives:**
  - *`HttpServer` with `idleTimeout` and shorter slot timers:* shortens how long a connection can hold a slot. But the head is still buffered in full, and a slot is still taken before any limit runs.
  - *`HttpServer.listenOn` with a filtering `ServerSocket` wrapper:* can cap the connection count when a socket is accepted, but not the bytes in the head. It also has to wrap a wide `dart:io` interface.
  - *Rely on the reverse proxy:* the plain `docker-compose.yml` exposes the relay directly, so the relay must be safe on its own.
- **Consequences:**
  - The relay owns strict request-head parsing and the socket lifecycle. This code must keep the protections that `HttpServer` gave for free:
    - track every socket and timer, and destroy them on `stop()`;
    - keep accepting after an accept error, such as running out of file descriptors;
    - handle every socket error and write failure.
  - The relay has no keep-alive, no chunked bodies and no TLS. TLS stays in the reverse proxy.
  - `/health` shares the pending pool. Because the pool drops its oldest connection when it is full, `/health` stays reachable during a flood.
