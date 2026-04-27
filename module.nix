# Self-hosted Langfuse v3 — NixOS module.
#
# Bundles PostgreSQL, ClickHouse, Redis (native), and MinIO + Langfuse Web +
# Langfuse Worker (Docker). All native services are configured to be reachable
# from the docker bridge so the containers can connect via host.docker.internal.
#
# You provide:
#   - A reverse proxy in front of localhost:<ports.web>
#   - An env file with the secrets listed in `services.langfuse.envFile`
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
    ;
in
{
  options.services.langfuse = {
    enable = mkEnableOption "self-hosted Langfuse v3";

    publicUrl = mkOption {
      type = types.str;
      example = "https://langfuse.example.com";
      description = ''
        Public URL where Langfuse is reachable from a browser. Used as
        `NEXTAUTH_URL`. Should match whatever your reverse proxy serves.
      '';
    };

    envFile = mkOption {
      type = types.path;
      default = "/etc/langfuse/.env";
      description = ''
        Path to a file containing secrets, owned by root, mode 0600. Required keys:

        - `NEXTAUTH_SECRET`     (`openssl rand -base64 32`)
        - `SALT`                (`openssl rand -base64 32`)
        - `ENCRYPTION_KEY`      (`openssl rand -hex 32`)
        - `POSTGRES_PASSWORD`   (any strong password)
        - `DATABASE_URL`        (`postgresql://langfuse:$POSTGRES_PASSWORD@host.docker.internal:5432/langfuse`)
        - `CLICKHOUSE_PASSWORD` (any strong password)
        - `CLICKHOUSE_MIGRATION_URL` (`clickhouse://langfuse:$CLICKHOUSE_PASSWORD@host.docker.internal:9000`)
        - `MINIO_ROOT_PASSWORD` (any strong password)
        - `LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY` (= `MINIO_ROOT_PASSWORD`)
        - `LANGFUSE_S3_MEDIA_UPLOAD_SECRET_ACCESS_KEY` (= `MINIO_ROOT_PASSWORD`)

        See `example/.env.example` in this flake for a working template.
      '';
    };

    bind = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Host interface to publish the langfuse-web and langfuse-worker
        containers on. Default localhost — front it with a reverse proxy.
      '';
    };

    webImage = mkOption {
      type = types.str;
      default = "langfuse/langfuse:3";
      description = "Docker image for the Langfuse web/UI container.";
    };

    workerImage = mkOption {
      type = types.str;
      default = "langfuse/langfuse-worker:3";
      description = "Docker image for the Langfuse worker container.";
    };

    minioImage = mkOption {
      type = types.str;
      default = "minio/minio:latest";
      description = "Docker image for MinIO (S3-compatible blob storage).";
    };

    ports = {
      web = mkOption {
        type = types.port;
        default = 3000;
        description = "Host port for langfuse-web (the UI + API).";
      };
      worker = mkOption {
        type = types.port;
        default = 3030;
        description = "Host port for langfuse-worker.";
      };
      minio = mkOption {
        type = types.port;
        default = 9090;
        description = "MinIO S3 API port. Bound on all interfaces so containers can reach it.";
      };
      minioConsole = mkOption {
        type = types.port;
        default = 9091;
        description = "MinIO web console port. Bound on all interfaces.";
      };
      redis = mkOption {
        type = types.port;
        default = 6380;
        description = "Dedicated Redis port for Langfuse (separate from any other Redis).";
      };
    };

    postgresqlPackage = mkOption {
      type = types.package;
      default = pkgs.postgresql_17;
      defaultText = lib.literalExpression "pkgs.postgresql_17";
      description = "PostgreSQL package. Langfuse v3 supports 12+; 17 is the default here.";
    };

    openClickHouseFirewall = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Open ports 8123/9000 in the firewall so the Docker containers can
        reach ClickHouse via the docker bridge. Only the docker bridge
        interface needs this if you have a strict firewall.
      '';
    };

    telemetry = mkOption {
      type = types.bool;
      default = false;
      description = "Whether Langfuse phones home with anonymous usage telemetry.";
    };
  };

  config = mkIf cfg.enable {
    # -------------------------------------------------------------------------
    # Native services
    # -------------------------------------------------------------------------
    services = {
      postgresql = {
        enable = true;
        package = cfg.postgresqlPackage;

        # Allow Docker containers to connect via TCP with password auth.
        authentication = ''
          local all all trust
          host  all all 127.0.0.1/32 trust
          host  all all ::1/128      trust
          host  langfuse langfuse 172.17.0.0/16 md5
        '';
        enableTCPIP = true;

        ensureDatabases = [ "langfuse" ];
        ensureUsers = [
          {
            name = "langfuse";
            ensureDBOwnership = true;
          }
        ];
      };

      clickhouse = {
        enable = true;
        # Listen on all interfaces so the docker bridge can reach via
        # host.docker.internal.
        serverConfig.listen_host = [
          "::"
          "0.0.0.0"
        ];
      };

      redis.servers.langfuse = {
        enable = true;
        port = cfg.ports.redis;
        bind = "0.0.0.0";
        settings = {
          maxmemory-policy = "noeviction";
          # Docker containers connect from 172.17.0.0/16 (non-loopback) —
          # protected mode would refuse them.
          protected-mode = "no";
        };
      };
    };

    # -------------------------------------------------------------------------
    # Init services
    # -------------------------------------------------------------------------
    systemd = {
      tmpfiles.rules = [
        "d ${builtins.dirOf (toString cfg.envFile)} 0750 root root -"
      ];

      services = {
        # Set the langfuse PostgreSQL user's password from the env file.
        langfuse-pg-init = {
          description = "Set Langfuse PostgreSQL password";
          after = [ "postgresql.service" ];
          requires = [ "postgresql.service" ];
          wantedBy = [ "multi-user.target" ];
          path = [ config.services.postgresql.package ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            EnvironmentFile = cfg.envFile;
            User = "postgres";
          };
          script = ''
            psql -c "ALTER USER langfuse WITH PASSWORD '$POSTGRES_PASSWORD';"
          '';
        };

        # Create ClickHouse database + user for Langfuse.
        langfuse-clickhouse-init = {
          description = "Init ClickHouse for Langfuse";
          after = [ "clickhouse.service" ];
          requires = [ "clickhouse.service" ];
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.clickhouse ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            EnvironmentFile = cfg.envFile;
          };
          script = ''
            # The env file sets CLICKHOUSE_PASSWORD which would make
            # clickhouse-client try to auth — we connect as default (no
            # password) here, so save and unset it.
            CH_PASS="$CLICKHOUSE_PASSWORD"
            unset CLICKHOUSE_PASSWORD

            for _ in $(seq 1 30); do
              if clickhouse-client --query "SELECT 1" >/dev/null 2>&1; then
                break
              fi
              sleep 2
            done

            clickhouse-client --multiquery <<SQL
              CREATE DATABASE IF NOT EXISTS langfuse;
              CREATE USER IF NOT EXISTS langfuse
                IDENTIFIED WITH sha256_password BY '$CH_PASS';
              GRANT ALL ON langfuse.* TO langfuse;
              GRANT ALL ON default.* TO langfuse;
            SQL
          '';
        };

        # Create the MinIO bucket Langfuse uploads to.
        langfuse-minio-init = {
          description = "Init MinIO bucket for Langfuse";
          after = [ "docker-langfuse-minio.service" ];
          requires = [ "docker-langfuse-minio.service" ];
          wantedBy = [ "multi-user.target" ];
          path = [
            pkgs.minio-client
            pkgs.getent
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            EnvironmentFile = cfg.envFile;
          };
          script = ''
            for _ in $(seq 1 30); do
              if mc alias set langfuse-local http://localhost:${toString cfg.ports.minio} \
                   minioadmin "$MINIO_ROOT_PASSWORD" >/dev/null 2>&1; then
                break
              fi
              sleep 2
            done
            mc mb --ignore-existing langfuse-local/langfuse
          '';
        };
      };
    };

    # -------------------------------------------------------------------------
    # Docker containers
    # -------------------------------------------------------------------------
    virtualisation.oci-containers.containers = {
      langfuse-minio = {
        image = cfg.minioImage;
        cmd = [
          "server"
          "--address"
          ":${toString cfg.ports.minio}"
          "--console-address"
          ":${toString cfg.ports.minioConsole}"
          "/data"
        ];
        # MinIO is bound on all interfaces because the langfuse-web and
        # -worker containers reach it via host.docker.internal. Loopback-only
        # binds are unreachable from the docker bridge.
        ports = [
          "${toString cfg.ports.minio}:${toString cfg.ports.minio}"
          "${toString cfg.ports.minioConsole}:${toString cfg.ports.minioConsole}"
        ];
        volumes = [ "langfuse-minio:/data" ];
        environmentFiles = [ cfg.envFile ];
        environment = {
          MINIO_ROOT_USER = "minioadmin";
        };
      };

      langfuse-web = {
        image = cfg.webImage;
        ports = [ "${cfg.bind}:${toString cfg.ports.web}:3000" ];
        extraOptions = [ "--add-host=host.docker.internal:host-gateway" ];
        dependsOn = [ "langfuse-minio" ];
        environmentFiles = [ cfg.envFile ];
        environment = {
          NODE_ENV = "production";
          HOSTNAME = "0.0.0.0";
          PORT = "3000";

          CLICKHOUSE_URL = "http://host.docker.internal:8123";
          CLICKHOUSE_USER = "langfuse";
          CLICKHOUSE_CLUSTER_ENABLED = "false";

          REDIS_HOST = "host.docker.internal";
          REDIS_PORT = toString cfg.ports.redis;
          REDIS_AUTH = "";

          LANGFUSE_S3_EVENT_UPLOAD_ENABLED = "true";
          LANGFUSE_S3_EVENT_UPLOAD_BUCKET = "langfuse";
          LANGFUSE_S3_EVENT_UPLOAD_REGION = "us-east-1";
          LANGFUSE_S3_EVENT_UPLOAD_ENDPOINT = "http://host.docker.internal:${toString cfg.ports.minio}";
          LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID = "minioadmin";
          LANGFUSE_S3_EVENT_UPLOAD_FORCE_PATH_STYLE = "true";

          LANGFUSE_S3_MEDIA_UPLOAD_ENABLED = "true";
          LANGFUSE_S3_MEDIA_UPLOAD_BUCKET = "langfuse";
          LANGFUSE_S3_MEDIA_UPLOAD_REGION = "us-east-1";
          LANGFUSE_S3_MEDIA_UPLOAD_ENDPOINT = "http://host.docker.internal:${toString cfg.ports.minio}";
          LANGFUSE_S3_MEDIA_UPLOAD_ACCESS_KEY_ID = "minioadmin";
          LANGFUSE_S3_MEDIA_UPLOAD_FORCE_PATH_STYLE = "true";

          NEXTAUTH_URL = cfg.publicUrl;

          TELEMETRY_ENABLED = if cfg.telemetry then "true" else "false";
          LANGFUSE_ENABLE_EXPERIMENTAL_FEATURES = "false";
        };
      };

      langfuse-worker = {
        image = cfg.workerImage;
        ports = [ "${cfg.bind}:${toString cfg.ports.worker}:3030" ];
        extraOptions = [ "--add-host=host.docker.internal:host-gateway" ];
        dependsOn = [ "langfuse-minio" ];
        environmentFiles = [ cfg.envFile ];
        environment = {
          NODE_ENV = "production";
          PORT = "3030";

          CLICKHOUSE_URL = "http://host.docker.internal:8123";
          CLICKHOUSE_USER = "langfuse";
          CLICKHOUSE_CLUSTER_ENABLED = "false";

          REDIS_HOST = "host.docker.internal";
          REDIS_PORT = toString cfg.ports.redis;
          REDIS_AUTH = "";

          LANGFUSE_S3_EVENT_UPLOAD_ENABLED = "true";
          LANGFUSE_S3_EVENT_UPLOAD_BUCKET = "langfuse";
          LANGFUSE_S3_EVENT_UPLOAD_REGION = "us-east-1";
          LANGFUSE_S3_EVENT_UPLOAD_ENDPOINT = "http://host.docker.internal:${toString cfg.ports.minio}";
          LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID = "minioadmin";
          LANGFUSE_S3_EVENT_UPLOAD_FORCE_PATH_STYLE = "true";

          LANGFUSE_S3_MEDIA_UPLOAD_ENABLED = "true";
          LANGFUSE_S3_MEDIA_UPLOAD_BUCKET = "langfuse";
          LANGFUSE_S3_MEDIA_UPLOAD_REGION = "us-east-1";
          LANGFUSE_S3_MEDIA_UPLOAD_ENDPOINT = "http://host.docker.internal:${toString cfg.ports.minio}";
          LANGFUSE_S3_MEDIA_UPLOAD_ACCESS_KEY_ID = "minioadmin";
          LANGFUSE_S3_MEDIA_UPLOAD_FORCE_PATH_STYLE = "true";

          TELEMETRY_ENABLED = if cfg.telemetry then "true" else "false";
        };
      };
    };

    # -------------------------------------------------------------------------
    # Firewall — let docker containers reach ClickHouse via the bridge
    # -------------------------------------------------------------------------
    networking.firewall.allowedTCPPorts = mkIf cfg.openClickHouseFirewall [
      8123 # ClickHouse HTTP
      9000 # ClickHouse native protocol (used by migrations)
    ];
  };
}
