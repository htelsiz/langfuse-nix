# Minimal example wiring. Drop this into your flake's modules list (or
# import it from your hosts/<host>/default.nix). Front it with a reverse
# proxy that terminates TLS for both vhosts.
{ ... }:
{
  services.langfuse = {
    enable = true;
    url = "https://langfuse.example.com";
    s3Url = "https://s3.langfuse.example.com";
    # envFile defaults to /etc/langfuse/.env. Create it from
    # example/.env.example in this flake (mode 0600, owned by root).
  };

  # Two vhosts behind the same reverse proxy:
  # services.caddy = {
  #   enable = true;
  #   virtualHosts."langfuse.example.com".extraConfig = ''
  #     reverse_proxy localhost:3000
  #   '';
  #   virtualHosts."s3.langfuse.example.com".extraConfig = ''
  #     reverse_proxy localhost:3090
  #   '';
  # };

  virtualisation.docker.enable = true;
}
