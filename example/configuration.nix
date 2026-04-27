# Minimal example wiring. Drop this into your flake's modules list (or
# import it from your hosts/<host>/default.nix) and front it with a reverse
# proxy that terminates TLS and forwards to localhost:3000.
{ ... }:
{
  services.langfuse = {
    enable = true;
    publicUrl = "https://langfuse.example.com";
    # envFile defaults to /etc/langfuse/.env. Create it from
    # example/.env.example in this flake (mode 0600, owned by root).
  };

  # Example reverse proxy. Replace with whatever you use.
  # services.caddy = {
  #   enable = true;
  #   virtualHosts."langfuse.example.com".extraConfig = ''
  #     reverse_proxy localhost:3000
  #   '';
  # };

  # Required for the Docker containers used by this module.
  virtualisation.docker.enable = true;
}
