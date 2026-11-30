{
  description = "Visor boot manager for NixOS";

  # Only for this flake's packages and checks: the module uses the pkgs of the
  # system that imports it.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      nixosModules = {
        visor = import ./modules/visor.nix;
        default = self.nixosModules.visor;
      };

      overlays.default = final: _prev: {
        visor = final.callPackage ./pkgs/visor/package.nix { };
        visor-efifs = final.callPackage ./pkgs/efifs/package.nix { };
      };

      packages = forAllSystems (pkgs: rec {
        visor = pkgs.callPackage ./pkgs/visor/package.nix { };
        visor-efifs = pkgs.callPackage ./pkgs/efifs/package.nix { };
        default = visor;
      });

      checks = forAllSystems (
        pkgs:
        {
          # The module validates settings against its own copy of the schema.
          schema-in-sync = pkgs.runCommand "visor-schema-in-sync" { } ''
            cmp ${./modules/boot.conf.schema.json} ${
              self.packages.${pkgs.stdenv.hostPlatform.system}.visor
            }/share/visor/boot.conf.schema.json
            touch $out
          '';
        }
        // nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          vm = import ./tests/vm.nix {
            inherit pkgs;
            module = self.nixosModules.visor;
          };
        }
      );

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
