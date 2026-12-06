# host-agent

A minimal host command agent for Docker containers. It lets a container run a
small, explicitly defined set of commands on the host via a Unix socket —
without mounting the Docker socket or granting any broad host access.

## How it works

```
container                        host
─────────                        ────────────────────────────────────────
echo "backup db1" ──socket──▶ socat ──▶ agent.sh ──▶ /root/.host-agent/backup db1
                  ◀──────────  "0" (exit code)
```

With the `+out` marker the reply also carries the hook's STDOUT/STDERR (see
[Output mode](#output-mode-out)).

1. A systemd unit ([host-agent.service](host-agent.service)) uses `socat` to
   listen on the Unix socket `/run/host-agent/agent.sock` and spawns
   [agent.sh](agent.sh) per connection.
2. The container mounts the socket directory (see
   [docker-compose.yml](docker-compose.yml)) and writes a single line to the
   socket: the first token is a command name, the rest are parameters.
3. `agent.sh` treats the first token as the name of a **hook script** in
   `/root/.host-agent/`. If an executable script with that name exists, it is
   executed with the remaining tokens as arguments; otherwise the request is
   denied.

There is no regex whitelist: **the set of allowed commands is exactly the set
of executable scripts in the hook directory.** Adding a capability means
dropping a script into `/root/.host-agent/`; removing it means deleting the
script.

## Security properties

- Hook names must match `^[A-Za-z0-9_-]+$` — no path traversal, no `/`, no
  leading dots.
- Parameters are split into an argv array and passed without shell
  interpretation (no `eval`, no word-splitting surprises beyond whitespace).
- Connections that send nothing time out after 5 seconds.
- Every request — allowed or denied — is audit-logged to journald (except the
  [health check](#health-check-ping) `+ping`):
  `journalctl -t host-agent`.
- Socket access is limited to the `docker` group (`mode=0660`); the container
  user needs a matching GID.

## Files

| File | Purpose |
|---|---|
| [agent.sh](agent.sh) | Request handler: maps the first token to a hook script and runs it |
| [host-agent.service](host-agent.service) | systemd unit that exposes the socket via `socat` |
| [client/host-agent-call](client/host-agent-call) | Optional client for containers: runs a hook in output mode like a local command |
| [docker-compose.yml](docker-compose.yml) | Snippet showing how to mount the socket directory, with a health check |
| [nfpm.yaml](nfpm.yaml) | Package definition; `packaging/` holds the systemd maintainer scripts |

## Install from package (Debian/Ubuntu)

Pick a version from the
[releases page](https://github.com/unimock/host-agent/releases) and install it
with `curl`:

```bash
VER=0.4.0
curl -fsSL "https://github.com/unimock/host-agent/releases/download/v${VER}/host-agent_${VER}_all.deb" \
  | sudo tee /tmp/host-agent.deb >/dev/null && sudo apt install -y /tmp/host-agent.deb
```

This pulls in `socat`, installs `agent.sh` and the systemd unit, creates the
empty hook directory `/root/.host-agent/`, and enables and starts the service.
The only remaining step is creating hook scripts (step 1 of the quick start).

To build the package locally: `VERSION=0.4.0 nfpm package -p deb`
(requires [nfpm](https://nfpm.goreleaser.com)). CI builds and attaches the
package to a GitHub release on every `v*` tag.

## Quick start

On the host:

```bash
# 1. create a hook script — this defines what containers may run
sudo mkdir -p /root/.host-agent
sudo tee /root/.host-agent/command >/dev/null <<'EOF'
#!/usr/bin/env bash
echo "host received: $*"
EOF
sudo chmod 750 /root/.host-agent/command

# 2. test
echo "command param1 param2" | socat -t 60 - UNIX-CONNECT:/run/host-agent/agent.sock
```

From inside a container that mounts the directory `/run/host-agent` (see
[Mounting into a container](#mounting-into-a-container)):

```bash
echo "command param1 param2" | socat -t 60 - UNIX-CONNECT:/run/host-agent/agent.sock
# or: echo "command param1 param2" | nc -U -q 60 /run/host-agent/agent.sock
```

The agent waits until the hook script has finished completely and then replies
with the hook's exit code as a string (e.g. `0` on success, `1`..`255` on
failure), or `DENIED: <reason>` if the request was rejected. The hook's STDOUT
and STDERR are discarded — they are neither returned to the client nor logged —
unless the request uses [output mode](#output-mode-out).
`journalctl -t host-agent` only shows the request (`RUN: …`) and its exit code
(`DONE: <name> (rc=N)`).

> **Important — client-side timeout:** `echo` closes its end of the connection
> as soon as the line is sent (EOF). By default `socat` then waits only `-t 0.5`
> seconds for the reply before tearing down the connection, so for any hook that
> runs longer than that you must raise the half-close timeout with `-t <seconds>`
> (with `nc`, use `-q <seconds>`). Pick a value at least as large as your
> longest-running hook (e.g. `-t 300` for a backup). Without it, the client
> disconnects before the agent sends back the exit code.

## Output mode (`+out`)

Clients that need the hook's output can prefix the request with the marker
token `+out`. Instead of a single exit-code line, the agent then streams the
hook's output while it runs, one prefixed line per output line:

```
$ echo "+out command param1" | socat -t 60 - UNIX-CONNECT:/run/host-agent/agent.sock
O host received: param1      <- STDOUT line
E some warning               <- STDERR line
X 0                          <- exit code, always the last line
```

Rejected requests still reply `DENIED: <reason>`. Requests without the marker
behave exactly as before, so existing clients are unaffected. Because `+` is
not allowed in hook names, the marker cannot collide with a hook; an agent
older than 0.3.0 answers `DENIED: invalid script name '+out'`.

[client/host-agent-call](client/host-agent-call) wraps this for use inside a
container. Copy it into the image (it needs `bash` and `socat`); it writes
`O` lines to STDOUT and `E` lines to STDERR and exits with the hook's exit code
(126 if denied, 125 if no exit code arrived):

```bash
host-agent-call backup db1 > backup.log   # STDERR stays on the terminal
echo "exit code: $?"
```

`HOST_AGENT_SOCK` overrides the socket path, `HOST_AGENT_TIMEOUT` the reply
timeout (default 3600 s; see the timeout note above).

Limitations:

- Line based, text only — not suited for binary output.
- STDOUT and STDERR travel through separate pipes, so the relative order of
  `O` and `E` lines is only approximate.
- If a hook leaves background processes holding its STDOUT/STDERR open, the
  `X` line is sent only after they exit.

## Mounting into a container

Always bind-mount the **directory** `/run/host-agent`, never the socket file
`agent.sock`:

```yaml
volumes:
  - /run/host-agent:/run/host-agent
```

A bind mount pins an inode. socat creates a new `agent.sock` every time the
service starts, so a file mount keeps pointing at the old, dead socket after
each restart. The directory itself stays the same across restarts (the unit
sets `RuntimeDirectoryPreserve=yes`; `unlink-early` removes a stale socket left
behind by a crash), so a directory mount sees the new socket immediately.

> Before 0.4.0 the unit let systemd delete and recreate `/run/host-agent` on
> every restart (e.g. by `needrestart` after a package update). Containers then
> kept the old, deleted directory and every call failed with `ENOENT` until the
> container was recreated. Containers that are already stuck that way must be
> recreated once; the upgrade itself already restarts the agent with the new
> unit and keeps the directory.

## Health check (`+ping`)

The request `+ping` (no further tokens) replies with the single line `PONG`
without running any hook and without writing to the audit log. Use it as a
container health check, so an unreachable agent turns the container
`unhealthy` instead of failing silently:

```yaml
healthcheck:
  test: ["CMD-SHELL", "echo +ping | socat -t 5 - UNIX-CONNECT:/run/host-agent/agent.sock | grep -qx PONG"]
  interval: 60s
  timeout: 10s
  retries: 3
```

An agent older than 0.4.0 answers `DENIED: invalid script name '+ping'`.

## Requirements

- `socat` on the host (and `socat` or OpenBSD `nc` in the container)
- systemd
- A `docker` group whose GID is shared with the container user

## Licence

[MIT](LICENCE)
