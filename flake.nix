{
  description = "fx development shell";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Official Zig release binaries, pinned by version.
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, zig-overlay, ... }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system} system);
    in
    {
      devShells = forAllSystems (pkgs: system: {
        default = pkgs.mkShell {
          packages = [
            # Keep in step with `minimum_zig_version` in build.zig.zon.
            zig-overlay.packages.${system}."0.17.1"
            # The end-to-end tests under tests/e2e.
            pkgs.bun
            pkgs.tmux
          ];
        };
      });
    };
}
