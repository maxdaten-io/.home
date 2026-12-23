{
  flake.modules.homeManager.cs =
    { pkgs, lib, ... }:
    let
      # Claude sessions in fzf (one repo, or all with -a), resumed in place or
      # in a Rex tab; see cs/cs.sh. rex comes from PATH (./claude-code.nix).
      cs = pkgs.writeShellApplication {
        name = "cs";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.fzf
          pkgs.git
          pkgs.jq
          pkgs.ripgrep
        ];
        text = builtins.readFile ./cs/cs.sh;
      };
    in
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
      home.packages = [ cs ];
    };
}
