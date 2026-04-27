# Self-hosted Langfuse v3 — NixOS module.
#
# Mirrors the upstream `docker-compose.yml` from langfuse/langfuse: every
# service runs in a Docker container on a user-defined `langfuse` network
# and references peers by their Docker DNS service name (`postgres:5432`,
# `clickhouse:8123`, `redis:6379`, `minio:9000`).
#
# The module exposes exactly two ports to the host, both bound to
# 127.0.0.1: `langfuse-web` on 3000 and `langfuse-minio` on 3090. Front
# both with a reverse proxy. Everything else stays inside the docker
# network and is unreachable from the host.
#
# Upstream compose: https://github.com/langfuse/langfuse/blob/main/docker-compose.yml
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.langfuse;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    genAttrs
    ;

  network = "langfuse";

  # Container short names. We give them `langfuse-*` Docker names (so they
  # don't collide with anything else on the host) and use --network-alias
  # to expose them as `postgres`, `clickhouse`, etc. on the network — the
  # same DNS names the upstream compose file uses.
  backends = {
    postgres = "langfuse-postgres";
    clickhouse = "langfuse-clickhouse";
    redis = "langfuse-redis";
    minio = "langfuse-minio";
  };

  containerNames = builtins.attrValues backends ++ [
    "langfuse-web"
    "langfuse-worker"
  ];

  netOpts = alias: [
    "--network=${network}"
    "--network-alias=${alias}"
  ];

  # Common environment shared by langfuse-web and langfuse-worker.
  # Anything that contains a secret (DATABASE_URL, CLICKHOUSE_MIGRATION_URL,
  # CLICKHOUSE_PASSWORD, REDIS_AUTH, the S3 secret keys) is supplied by
  # the env file — Docker does not interpolate variables across env keys.
  langfuseAppEnv = {
    NEXTAUTH_URL = cfg.url;

    CLICKHOUSE_URL = "http://clickhouse:8123";
    CLICKHOUSE_USER = "clickhouse";
    CLICKHOUSE_CLUSTER_ENABLED = "false";

    REDIS_HOST = "redis";
    REDIS_PORT = "6379";

    # Server-to-MinIO (inside the docker network).
    LANGFUSE_S3_EVENT_UPLOAD_ENABLED = "true";
    LANGFUSE_S3_EVENT_UPLOAD_BUCKET = "langfuse";
    LANGFUSE_S3_EVENT_UPLOAD_REGION = "auto";
    LANGFUSE_S3_EVENT_UPLOAD_ENDPOINT = "http://minio:9000";
    LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID = "minio";
    LANGFUSE_S3_EVENT_UPLOAD_FORCE_PATH_STYLE = "true";
    LANGFUSE_S3_EVENT_UPLOAD_PREFIX = "events/";

    LANGFUSE_S3_MEDIA_UPLOAD_ENABLED = "true";
    LANGFUSE_S3_MEDIA_UPLOAD_BUCKET = "langfuse";
    LANGFUSE_S3_MEDIA_UPLOAD_REGION = "auto";
    LANGFUSE_S3_MEDIA_UPLOAD_ENDPOINT = "http://minio:9000";
    LANGFUSE_S3_MEDIA_UPLOAD_ACCESS_KEY_ID = "minio";
    LANGFUSE_S3_MEDIA_UPLOAD_FORCE_PATH_STYLE = "true";
    LANGFUSE_S3_MEDIA_UPLOAD_PREFIX = "media/";

    # Browser-to-MinIO (presigned URLs). Must be reachable from the user's
    # browser, so it points at the reverse-proxied MinIO endpoint, not the
    # docker-internal hostname.
    LANGFUSE_S3_MEDIA_UPLOAD_EXTERNAL_ENDPOINT = cfg.s3Url;

    TELEMETRY_ENABLED = if cfg.telemetry then "true" else "false";
    LANGFUSE_ENABLE_EXPERIMENTAL_FEATURES = "false";
  };
in
{
  options.services.langfuse = {
    enable = mkEnableOption "self-hosted Langfuse v3 (LLM observability)";

    url = mkOption {
      type = types.str;
      example = "https://langfuse.example.com";
      description = ''
        Public URL of the Langfuse UI/API. Your reverse proxy on this host
        should forward this URL to `localhost:3000`. Used as `NEXTAUTH_URL`.
      '';
    };

    s3Url = mkOption {
      type = types.str;
      example = "https://s3.langfuse.example.com";
      description = ''
        Public URL of the MinIO S3 endpoint. Used by the *browser* to fetch
        media uploads via presigned URLs, so it must be reachable from
        outside the host. Your reverse proxy should forward this URL to
        `localhost:3090`. Use a separate vhost from `url` — proxying MinIO
        under a path prefix breaks S3 request signing.
      '';
    };

    envFile = mkOption {
      type = types.path;
      default = "/etc/langfuse/.env";
      description = ''
        Path to a file containing secrets, owned by root, mode 0600. See
        `example/.env.example` in this flake for the full set with
        one-liner generators for every value.
      '';
    };

    webImage = mkOption {
      type = types.str;
      default = "docker.io/langfuse/langfuse:3";
      description = ''
        Pinned to v3 — Langfuse v4 is not yet available for self-hosted
        deployments. See https://github.com/orgs/langfuse/discussions/12518.
      '';
    };

    workerImage = mkOption {
      type = types.str;
      default = "docker.io/langfuse/langfuse-worker:3";
      description = "See `webImage` for why we're on `:3`.";
    };

    telemetry = mkOption {
      type = types.bool;
      default = false;
      description = "Whether Langfuse phones home with anonymous usage telemetry.";
    };
  };

  config = mkIf cfg.enable {
    virtualisation.oci-containers.containers = {
      langfuse-postgres = {
        image = "docker.io/postgres:17";
        volumes = [ "langfuse-postgres:/var/lib/postgresql/data" ];
        environmentFiles = [ cfg.envFile ];
        environment = {
          POSTGRES_USER = "postgres";
          POSTGRES_DB = "postgres";
          TZ = "UTC";
          PGTZ = "UTC";
        };
        extraOptions = netOpts "postgres";
      };

      langfuse-clickhouse = {
        image = "docker.io/clickhouse/clickhouse-server:24";
        # Matches upstream — the official ClickHouse image runs as UID 101.
        user = "101:101";
        volumes = [
          "langfuse-clickhouse-data:/var/lib/clickhouse"
          "langfuse-clickhouse-logs:/var/log/clickhouse-server"
        ];
        environmentFiles = [ cfg.envFile ];
        environment = {
          CLICKHOUSE_DB = "default";
          CLICKHOUSE_USER = "clickhouse";
        };
        extraOptions = netOpts "clickhouse";
      };

      langfuse-redis = {
        image = "docker.io/redis:7";
        # `--requirepass` enforces auth; clients on the docker network
        # authenticate with the same value via REDIS_AUTH. With auth in
        # place, Redis's protected-mode default is satisfied and no
        # bind/protected-mode tweaks are needed.
        cmd = [
          "sh"
          "-c"
          "exec redis-server --requirepass \"$REDIS_AUTH\" --maxmemory-policy noeviction"
        ];
        volumes = [ "langfuse-redis:/data" ];
        environmentFiles = [ cfg.envFile ];
        extraOptions = netOpts "redis";
      };

      langfuse-minio = {
        image = "docker.io/minio/minio:latest";
        cmd = [
          "server"
          "--address"
          ":9000"
          "--console-address"
          ":9001"
          "/data"
        ];
        # Loopback-only host port. Reverse proxy this on `s3Url`.
        ports = [ "127.0.0.1:3090:9000" ];
        volumes = [ "langfuse-minio:/data" ];
        environmentFiles = [ cfg.envFile ];
        environment.MINIO_ROOT_USER = "minio";
        extraOptions = netOpts "minio";
      };

      langfuse-web = {
        image = cfg.webImage;
        # Loopback-only host port. Reverse proxy this on `url`.
        ports = [ "127.0.0.1:3000:3000" ];
        environmentFiles = [ cfg.envFile ];
        environment = langfuseAppEnv // {
          NODE_ENV = "production";
          HOSTNAME = "0.0.0.0";
          PORT = "3000";
        };
        extraOptions = [ "--network=${network}" ];
        dependsOn = builtins.attrValues backends;
      };

      langfuse-worker = {
        image = cfg.workerImage;
        environmentFiles = [ cfg.envFile ];
        environment = langfuseAppEnv // {
          NODE_ENV = "production";
          PORT = "3030";
        };
        extraOptions = [ "--network=${network}" ];
        dependsOn = builtins.attrValues backends;
      };
    };

    # `oci-containers` doesn't manage networks, so we ensure the
    # `langfuse` network exists before any container starts.
    systemd.services = {
      langfuse-network-init = {
        description = "Create Docker network for Langfuse";
        after = [ "docker.service" ];
        requires = [ "docker.service" ];
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.docker ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          docker network inspect ${network} >/dev/null 2>&1 \
            || docker network create ${network}
        '';
      };
    } // genAttrs (map (n: "docker-${n}") containerNames) (_: {
      after = [ "langfuse-network-init.service" ];
      requires = [ "langfuse-network-init.service" ];
    });

    systemd.tmpfiles.rules = [
      "d ${builtins.dirOf (toString cfg.envFile)} 0750 root root -"
    ];
  };
}
