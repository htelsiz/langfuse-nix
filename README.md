<div align="center">

# langfuse-nix

**Self-hosted [Langfuse](https://langfuse.com) v3 as a single NixOS module.**

[![Nix Flake](https://img.shields.io/badge/nix-flake-blue?logo=nixos&logoColor=white)](https://nixos.wiki/wiki/Flakes)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

</div>

---

## What you get

A NixOS module that brings up the full Langfuse v3 stack on one host:

- **PostgreSQL 17** (native) — primary database
- **ClickHouse** (native) — OLAP for trace analytics
- **Redis** (native, port 6380) — dedicated instance
- **MinIO** (Docker) — S3-compatible blob storage
- **Langfuse Web** (Docker) — UI + API
- **Langfuse Worker** (Docker) — async ingestion

All wired together. Open one option, point a reverse proxy at `localhost:3000`,
done.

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
# configuration.nix
{
  services.langfuse = {
    enable = true;
    publicUrl = "https://langfuse.example.com";
  };

  virtualisation.docker.enable = true;
}
```

### 3. Drop in the env file

`/etc/langfuse/.env`, mode `0600`, owned by root. See
[`example/.env.example`](example/.env.example) for the full list with one-liner
generators for every secret. Minimum:

```bash
NEXTAUTH_SECRET=$(openssl rand -base64 32)
SALT=$(openssl rand -base64 32)
ENCRYPTION_KEY=$(openssl rand -hex 32)
POSTGRES_PASSWORD=$(openssl rand -hex 16)
DATABASE_URL=postgresql://langfuse:$POSTGRES_PASSWORD@host.docker.internal:5432/langfuse
CLICKHOUSE_PASSWORD=$(openssl rand -hex 16)
CLICKHOUSE_MIGRATION_URL=clickhouse://langfuse:$CLICKHOUSE_PASSWORD@host.docker.internal:9000
MINIO_ROOT_PASSWORD=$(openssl rand -hex 16)
LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY=$MINIO_ROOT_PASSWORD
LANGFUSE_S3_MEDIA_UPLOAD_SECRET_ACCESS_KEY=$MINIO_ROOT_PASSWORD
```

### 4. Front it with a reverse proxy

```nix
services.caddy = {
  enable = true;
  virtualHosts."langfuse.example.com".extraConfig = ''
    reverse_proxy localhost:3000
  '';
};
```

### 5. Rebuild and verify

```bash
sudo nixos-rebuild switch --flake .#myhost
systemctl status postgresql clickhouse redis-langfuse
docker ps | grep langfuse
curl http://localhost:3000/api/public/health
# → {"status":"OK"}
```

Open `https://langfuse.example.com`, create the first admin account, copy your
public/secret keys, and start sending traces.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `services.langfuse.enable` | `false` | Turn the stack on. |
| `services.langfuse.publicUrl` | *required* | Public URL (sets `NEXTAUTH_URL`). |
| `services.langfuse.envFile` | `/etc/langfuse/.env` | Path to the secrets env file. |
| `services.langfuse.bind` | `127.0.0.1` | Host interface for `langfuse-web`/`langfuse-worker`. |
| `services.langfuse.webImage` | `langfuse/langfuse:3` | Pin the web image to a specific tag if you want. |
| `services.langfuse.workerImage` | `langfuse/langfuse-worker:3` | Same for the worker. |
| `services.langfuse.minioImage` | `minio/minio:latest` | MinIO image. |
| `services.langfuse.ports.web` | `3000` | langfuse-web host port. |
| `services.langfuse.ports.worker` | `3030` | langfuse-worker host port. |
| `services.langfuse.ports.minio` | `9090` | MinIO S3 API port. |
| `services.langfuse.ports.minioConsole` | `9091` | MinIO console port. |
| `services.langfuse.ports.redis` | `6380` | Dedicated Redis port. |
| `services.langfuse.postgresqlPackage` | `pkgs.postgresql_17` | PostgreSQL package. |
| `services.langfuse.openClickHouseFirewall` | `true` | Open `8123`/`9000` so containers can reach ClickHouse. |
| `services.langfuse.telemetry` | `false` | Anonymous Langfuse usage telemetry. |

## Why each port is bound the way it is

A few non-obvious choices that bit me before I extracted this module:

- **MinIO and ClickHouse listen on `0.0.0.0`.** The Langfuse containers
  reach them via `host.docker.internal` which resolves to the docker bridge
  (e.g. `172.17.0.1`). Loopback-only binds are unreachable from there.
- **Redis runs in `protected-mode = no`.** Docker containers connect from
  `172.17.0.0/16` (non-loopback) and protected mode would deny them even
  though the bind is `0.0.0.0`.
- **`langfuse-web` and `-worker` only bind to `127.0.0.1`** by default. They
  expect to be fronted by a reverse proxy that terminates TLS.

## Caveats

- **Single host only.** No HA, no clustered ClickHouse/Postgres. Fine for a
  team-sized self-hosted deployment; not designed for production-scale tenants.
- **No SOPS integration.** Bring your own secrets management for `envFile` —
  pair this module with [`sops-nix`](https://github.com/Mic92/sops-nix) or
  agenix and have it write `/etc/langfuse/.env`.
- **Pinned to Langfuse v3.** v4 changes the deployment topology; this module
  doesn't track it.

## Status

Used in production by the author. Battle-tested by:

- [`glyx-jr`](https://github.com/htelsiz) — a Slack bot that traces every
  Claude Agent SDK call into Langfuse.

If something doesn't work in your setup, open an issue.
