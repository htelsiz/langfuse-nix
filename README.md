<div align="center">

# langfuse-nix

**Self-hosted [Langfuse](https://langfuse.com) v3 as a single NixOS module.**

[![Nix Flake](https://img.shields.io/badge/nix-flake-blue?logo=nixos&logoColor=white)](https://nixos.wiki/wiki/Flakes)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

</div>

---

Brings up the full Langfuse v3 stack on one host with one option flip:

- **PostgreSQL 17**, **ClickHouse 24**, **Redis 7**, **MinIO** — backing services
- **Langfuse Web** — UI + API
- **Langfuse Worker** — async ingestion

All six services run as Docker containers on a private `langfuse` network and
reach each other by service name. Only two ports are published to the host —
`langfuse-web` on `127.0.0.1:3000` and the MinIO S3 API on `127.0.0.1:3090` —
both meant to be fronted by a reverse proxy.

## Quick start

### 1. Add to your flake

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    langfuse-nix = {
      url = "github:htelsiz/langfuse-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, langfuse-nix, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        langfuse-nix.nixosModules.default
        ./configuration.nix
      ];
    };
  };
}
```

### 2. Enable it

```nix
{
  services.langfuse = {
    enable = true;
    url   = "https://langfuse.example.com";
    s3Url = "https://s3.langfuse.example.com";
  };

  virtualisation.docker.enable = true;
}
```

### 3. Drop in the env file

`/etc/langfuse/.env`, mode `0600`, owned by root. See
[`example/.env.example`](example/.env.example) for the full set with
one-liner generators.

### 4. Reverse-proxy both vhosts

```nix
services.caddy = {
  enable = true;
  virtualHosts."langfuse.example.com".extraConfig = ''
    reverse_proxy localhost:3000
  '';
  virtualHosts."s3.langfuse.example.com".extraConfig = ''
    reverse_proxy localhost:3090
  '';
};
```

### 5. Rebuild and verify

```bash
sudo nixos-rebuild switch --flake .#myhost
docker ps --filter name=langfuse
curl http://localhost:3000/api/public/health   # → {"status":"OK"}
```

Open `https://langfuse.example.com`, create an admin account, copy the public
and secret keys, start sending traces.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `services.langfuse.enable` | `false` | Bring the stack up. |
| `services.langfuse.url` | *required* | Public URL of the Langfuse UI/API. Reverse-proxy to `localhost:3000`. |
| `services.langfuse.s3Url` | *required* | Public URL of the MinIO S3 API. Reverse-proxy to `localhost:3090`. Must be a separate vhost from `url`. |
| `services.langfuse.envFile` | `/etc/langfuse/.env` | Path to the secrets env file. |
| `services.langfuse.webImage` | `docker.io/langfuse/langfuse:3` | Web image. |
| `services.langfuse.workerImage` | `docker.io/langfuse/langfuse-worker:3` | Worker image. |
| `services.langfuse.telemetry` | `false` | Anonymous Langfuse usage telemetry. |

That's it. Bind interface, host ports, and backend image versions are
hardcoded; if you need to change them, fork the module.

## Why each choice is the way it is

### Why **v3** and not v4?

Langfuse v4 is **Cloud-only beta** as of writing (April 2026). Maintainer
[@maxdeichmann confirmed](https://github.com/orgs/langfuse/discussions/12518)
that *"v4 is currently available on Langfuse Cloud as public Beta… we are
still working on the migration path for OSS and self-hosted deployments,"*
with no committed ETA. There is no `langfuse:4` image you can self-host yet.
This module will move to v4 when upstream ships self-hosted images.

### Why **all six services in containers**?

The [official Langfuse docker-compose](https://github.com/langfuse/langfuse/blob/main/docker-compose.yml)
runs every service in a container on a shared Compose network and uses
service-name DNS. We mirror that. The alternative — running Postgres,
ClickHouse, and Redis as native NixOS services and reaching them from
containers via `host.docker.internal` — forces three workarounds:
backend services binding `0.0.0.0`, Redis with `protected-mode = no`, and
MinIO published on every host interface. The container-based approach
side-steps every one of them.

### Why **`s3Url` is required**?

Langfuse generates **presigned S3 URLs that the browser fetches directly**
for media uploads/downloads. Those URLs embed whatever we tell Langfuse the
"external" S3 endpoint is. If we left it as `http://minio:9000` (the
docker-network hostname), the browser would fail to resolve it. So `s3Url`
is required and is set as `LANGFUSE_S3_MEDIA_UPLOAD_EXTERNAL_ENDPOINT`.

Use a **separate vhost** (`s3.langfuse.example.com`) — proxying MinIO
under a path prefix breaks S3 request signing. The reverse proxy must
also preserve the `Host` header and `X-Forwarded-Proto`.

### Why **only two host ports, both on `127.0.0.1`**?

Postgres, ClickHouse, Redis, and `langfuse-worker` only need to be reachable
from peers on the docker network — there's no reason to publish them to the
host at all. `langfuse-web` and MinIO have to publish *somewhere* so the
reverse proxy can reach them; loopback is the safe default. The bind
interface isn't a configurable option because there's no good reason to
make it anything else: if you don't run a reverse proxy, you shouldn't be
exposing Langfuse to anything.

### Are all backend services authenticated?

Yes. Each service requires credentials supplied via the env file:

- **PostgreSQL** — `POSTGRES_PASSWORD` enables md5 password auth; clients
  authenticate via the password embedded in `DATABASE_URL`.
- **ClickHouse** — `CLICKHOUSE_USER`/`CLICKHOUSE_PASSWORD` are required;
  the migration runner uses `CLICKHOUSE_MIGRATION_URL` (with the password
  baked in).
- **Redis** — started with `--requirepass "$REDIS_AUTH"`. Clients pass the
  same value via the `REDIS_AUTH` env var. With a password set, Redis's
  default
  [protected-mode](https://redis.io/docs/latest/operate/oss_and_stack/management/security/#protected-mode)
  accepts authenticated connections from any source — no bind/protected-mode
  tweaks needed.
- **MinIO** — `MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD` lock the root
  account; the langfuse containers use the same key as their
  `LANGFUSE_S3_*_SECRET_ACCESS_KEY`.

### Why **no `networking.firewall` rules**?

Loopback bind on every published port is the actual control. Docker manages
its own iptables for published ports, and NixOS firewall rules either
duplicate that or fight it. Silence is correct.

## Caveats

- **Single host only.** No HA, no clustered ClickHouse/Postgres.
- **Pinned to Langfuse v3.** Will move to v4 when upstream ships
  self-hosted images.
- **Docker required.** `virtualisation.docker.enable = true;`.
- **First boot is noisy.** `langfuse-web` may log connection retries for
  ~30s while ClickHouse/Postgres start. The app retries on its own; no
  action needed.
