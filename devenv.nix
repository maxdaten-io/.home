{
  pkgs,
  lib,
  config,
  ...
}:

let
  guard-commit = pkgs.writeShellApplication {
    name = "guard-commit";
    runtimeInputs = [ pkgs.jq ];
    text = builtins.readFile ./scripts/guard-commit.sh;
  };
in
{
  imports = [ ./nix/modules/devenv/treefmt.nix ];

  name = ".home shell";

  packages = with pkgs; [
    sops
    age
    ssh-to-age

    just
    nodejs_latest
  ];

  # Claude Code MCP server configuration
  claude.code = {
    enable = true;

    mcpServers = {
      # Local devenv MCP server (uses system-installed devenv 2.0)
      devenv = {
        type = "stdio";
        command = "devenv";
        args = [ "mcp" ];
        env = {
          DEVENV_ROOT = config.devenv.root;
        };
      };
      # Picnic groceries (unofficial API); credentials from the Keychain
      picnic = {
        type = "stdio";
        command = "${config.devenv.root}/scripts/picnic-mcp";
      };
    };

    # Picnic: Claude fills the cart, Jan checks out. Deny the tools that empty
    # the cart or fill it from Picnic recipes, change deliveries, or read
    # payment data.
    permissions.rules =
      lib.genAttrs
        (map (t: "mcp__picnic__picnic_${t}") [
          "clear_cart"
          "add_recipe_to_cart"
          "remove_recipe_from_cart"
          "set_delivery_slot"
          "cancel_delivery"
          "rate_delivery"
          "send_delivery_invoice_email"
          "get_payment_profile"
          "get_wallet_transactions"
          "get_wallet_transaction_details"
        ])
        (_: {
          deny = [ "" ];
        });

    hooks.guard-commit = {
      hookType = "PreToolUse";
      matcher = "^Bash$";
      command = "${guard-commit}/bin/guard-commit";
    };
  };

  # Pre-commit, not the Claude PostToolUse hook: most sidebar edits go through
  # sed/python in Bash, which that hook never sees.
  git-hooks.hooks.cmux-sidebar = {
    enable = true;
    name = "cmux sidebar tests";
    entry = "bash modules/home/cmux/_tests/run.sh";
    files = "^modules/home/cmux/(sidebars|_tests)/";
    pass_filenames = false;
  };
  git-hooks.hooks.guard-commit = {
    enable = true;
    name = "guard-commit tests";
    entry = "bash scripts/guard-commit-test.sh";
    files = "^scripts/guard-commit";
    pass_filenames = false;
  };
  # ~20 s, so pre-push and only when Nix inputs change. CI can't cover this:
  # `Check Flake` is red on the pi config and never builds darwin.
  git-hooks.hooks.darwin-eval = {
    enable = true;
    name = "darwin config evaluates";
    entry = ''nix eval .#darwinConfigurations."Jan-Philips-MacBook-Pro".config.system.build.toplevel.drvPath'';
    files = "(\\.nix|flake\\.lock)$";
    pass_filenames = false;
    stages = [ "pre-push" ];
  };
}
