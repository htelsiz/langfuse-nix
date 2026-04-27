{
  description = "Self-hosted Langfuse v3 (LLM observability) as a NixOS module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
    in
    {
      nixosModules.default = import ./module.nix;

      checks = forAllSystems (system: {
        # Builds the example host's toplevel — catches eval errors on every push.
        example = (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.default
            ./example/configuration.nix
            { boot.loader.grub.enable = false; fileSystems."/" = { device = "/dev/null"; fsType = "ext4"; }; }
          ];
        }).config.system.build.toplevel;
      });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);
    };
}
