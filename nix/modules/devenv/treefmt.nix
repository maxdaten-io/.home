{
  inputs,
  pkgs,
  lib,
  ...
}:

let
  treefmtConfig = inputs.treefmt-nix.lib.evalModule pkgs {
    projectRootFile = "flake.nix";

    # Nix formatting
    programs.nixfmt.enable = true;
    programs.deadnix.enable = true;

    # JSON formatting
    programs.prettier = {
      enable = true;
      package = pkgs.prettier;
      includes = [ "*.json" ];
      excludes = [
        ".vscode/*.json"
        "secrets/*.yaml"
        "**/secrets.yaml"
      ];
    };

    # Shell formatting
    programs.shellcheck.enable = true;
    programs.shfmt.enable = true;

    # YAML formatting
    programs.yamlfmt = {
      enable = true;
      includes = [ "*.yaml" ];
      excludes = [
        ".sops.yaml"
        "secrets/*.yaml"
        "**/secrets.yaml"
      ];
    };

    # Markdown formatting
    #
    # mdformat-frontmatter teaches mdformat to preserve YAML frontmatter
    # (--- delimiters) instead of treating it as a setext horizontal rule.
    # Required for Claude skill files (.claude/skills/**/SKILL.md) and any
    # other Jekyll/Hugo/MkDocs-style markdown.
    programs.mdformat = {
      enable = true;
      # TEMPORARY: backport of NixOS/nixpkgs#607819; 2.0.10 rejects flit-core 4.
      # Drop the override once nixpkgs-unstable contains it.
      plugins = ps: [
        (ps.mdformat-frontmatter.overridePythonAttrs rec {
          version = "2.3.0";
          src = pkgs.fetchFromGitHub {
            owner = "butler54";
            repo = "mdformat-frontmatter";
            tag = "v${version}";
            hash = "sha256-qFHYU49jiJaxJxxv84RUcdo6ktbwfnJMowLTIvVAw+I=";
          };
          build-system = [ ps.hatchling ];
        })
      ];
    };
  };
in
{
  packages = [
    treefmtConfig.config.build.wrapper
  ]
  ++ (lib.attrValues treefmtConfig.config.build.programs);

  git-hooks.hooks.treefmt = {
    enable = true;
    package = treefmtConfig.config.build.wrapper;
  };
}
