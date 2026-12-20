# Claude Code accounts, one per CLAUDE_CONFIG_DIR: managed files plus the
# Nix-owned keys of each mutable settings.json.
#
# Files (`files`, relative to configDir) go through home.file as usual.
#
# Home Manager's upstream `programs.claude-code` links settings.json read-only
# into the store, which breaks as soon as Claude saves a permission. Instead each
# profile's patch is deep-merged into the file on activation (jq `*`): keys set
# here are owned by Nix (arrays such as permissions.deny are replaced wholesale),
# everything else Claude writes (permissions.allow, model, hooks) is left alone.
# Removing a key here does NOT remove it from the file; set it to false instead.
#
# `autoMode` (allow / soft_deny / environment) is deliberately left unmanaged:
# it names work-internal repos, buckets and hosts, and this repo is public. Edit
# it in the live settings.json. Owning any `autoMode` array here would replace
# the hand-written one wholesale on the next switch.
#
# Profiles are declared in ./claude-code.nix.
{
  flake.modules.homeManager.claude-code =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      json = pkgs.formats.json { };

      profile =
        { name, ... }:
        {
          options = {
            configDir = lib.mkOption {
              type = lib.types.str;
              default = ".${name}";
              description = "CLAUDE_CONFIG_DIR, relative to $HOME.";
            };
            settings = lib.mkOption {
              inherit (json) type;
              default = { };
              description = "settings.json keys owned by Nix.";
            };
            tools = lib.mkOption {
              type = lib.types.attrsOf lib.types.bool;
              default = { };
              description = "Built-in tool name -> enabled; false becomes a permissions.deny entry.";
            };
            files = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
              description = "home.file entries, keyed relative to configDir.";
            };
            mcpServers = lib.mkOption {
              type = lib.types.attrsOf json.type;
              default = { };
              description = "User-scope MCP servers (`claude mcp add-json -s user`), name -> entry.";
            };
            mcpRemove = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "User-scope MCP server names to remove (hand-added ones Nix retires).";
            };
          };
        };

      patchFor =
        p:
        p.settings
        // {
          permissions.deny = lib.attrNames (lib.filterAttrs (_: enabled: !enabled) p.tools);
        };
    in
    {
      options.claude.profiles = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule profile);
        default = { };
        description = "Claude Code accounts, one per CLAUDE_CONFIG_DIR.";
      };

      config.home.file = lib.mkMerge (
        lib.mapAttrsToList (
          _: p: lib.mapAttrs' (path: lib.nameValuePair "${p.configDir}/${path}") p.files
        ) config.claude.profiles
      );

      config.home.activation.claudeSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] (
        lib.concatStrings (
          lib.mapAttrsToList (name: p: ''
            f="$HOME/${p.configDir}/settings.json"
            tmp=$(mktemp)
            { [ -s "$f" ] && cat "$f" || echo '{}'; } \
              | ${pkgs.jq}/bin/jq --slurpfile p ${json.generate "claude-settings-${name}.json" (patchFor p)} \
                  '. * $p[0]' > "$tmp"
            if cmp -s "$tmp" "$f"; then
              rm "$tmp"
            else
              run mkdir -p "$HOME/${p.configDir}"
              chmod 644 "$tmp"
              run mv "$tmp" "$f"
            fi
          '') config.claude.profiles
        )
      );

      # User-scope MCP servers live in .claude.json, which Claude rewrites
      # constantly, so they go through Claude's own writer: an entry whose stored
      # JSON differs is removed and re-added. Like settings keys, a server
      # dropped from mcpServers stays until it is listed in mcpRemove.
      #
      # .claude.json follows CLAUDE_CONFIG_DIR: unset reads ~/.claude.json, set
      # reads $CLAUDE_CONFIG_DIR/.claude.json. The private profile is started
      # both ways (plain `claude`; cs/cw/rex resume with
      # CLAUDE_CONFIG_DIR=~/.claude), so it is written to both files.
      config.home.activation.claudeMcp = lib.hm.dag.entryAfter [ "claudeSettings" ] (
        lib.concatStrings (
          lib.mapAttrsToList (
            name: p:
            let
              servers = json.generate "claude-mcp-${name}.json" p.mcpServers;
              # "" = CLAUDE_CONFIG_DIR unset, i.e. ~/.claude.json.
              dirs = [ "$HOME/${p.configDir}" ] ++ lib.optional (p.configDir == ".claude") "";
              envFor = dir: if dir == "" then "-u CLAUDE_CONFIG_DIR" else ''CLAUDE_CONFIG_DIR="${dir}"'';
            in
            lib.optionalString (p.mcpServers != { } || p.mcpRemove != [ ]) (
              lib.concatMapStrings (dir: ''
                claude="${config.home.profileDirectory}/bin/claude"
                cfg="${if dir == "" then "$HOME" else dir}/.claude.json"
                if [ ! -x "$claude" ]; then
                  echo "claude-code: $claude not found; MCP servers in $cfg not updated" >&2
                else
                  for n in ${lib.escapeShellArgs p.mcpRemove}; do
                    ${pkgs.jq}/bin/jq -e --arg n "$n" '.mcpServers[$n]' "$cfg" >/dev/null 2>&1 || continue
                    run env ${envFor dir} "$claude" mcp remove -s user "$n" >/dev/null \
                      || echo "claude-code: removing MCP server $n from $cfg failed" >&2
                  done
                  for n in $(${pkgs.jq}/bin/jq -r 'keys[]' ${servers}); do
                    want=$(${pkgs.jq}/bin/jq -cS --arg n "$n" '.[$n]' ${servers})
                    have=$(${pkgs.jq}/bin/jq -cS --arg n "$n" '.mcpServers[$n] // empty' "$cfg" 2>/dev/null || true)
                    [ "$want" = "$have" ] && continue
                    if [ -n "$have" ]; then
                      run env ${envFor dir} "$claude" mcp remove -s user "$n" >/dev/null || true
                    fi
                    run env ${envFor dir} "$claude" mcp add-json -s user "$n" "$want" >/dev/null \
                      || echo "claude-code: adding MCP server $n to $cfg failed" >&2
                  done
                fi
              '') dirs
            )
          ) config.claude.profiles
        )
      );

      # enabledPlugins only switches on what is already installed, and the
      # marketplace clones under plugins/ never refresh themselves. So for each
      # plugin this module enables that a profile has not installed yet, update
      # its marketplace once and install it. Installed plugins cost nothing (no
      # network); a failure only warns, since it needs GitHub access.
      config.home.activation.claudePlugins = lib.hm.dag.entryAfter [ "claudeSettings" ] (
        lib.concatStrings (
          lib.mapAttrsToList (
            _: p:
            let
              ids = lib.attrNames (lib.filterAttrs (_: on: on == true) (p.settings.enabledPlugins or { }));
              # Marketplace name -> `claude plugin marketplace add` source, for
              # a profile that has never registered it (update fails there).
              sources = json.generate "claude-marketplaces.json" (
                lib.mapAttrs (_: m: if m.source.source == "github" then m.source.repo else m.source.url) (
                  p.settings.extraKnownMarketplaces or { }
                )
              );
            in
            lib.optionalString (ids != [ ]) ''
              claude="${config.home.profileDirectory}/bin/claude"
              installed="$HOME/${p.configDir}/plugins/installed_plugins.json"
              updated=" "
              for id in ${lib.escapeShellArgs ids}; do
                ${pkgs.jq}/bin/jq -e --arg id "$id" '.plugins[$id]' "$installed" >/dev/null 2>&1 && continue
                if [ ! -x "$claude" ]; then
                  echo "claude-code: $claude not found; install $id into ${p.configDir} by hand" >&2
                  break
                fi
                m="''${id#*@}"
                case "$updated" in
                  *" $m "*) ;;
                  *)
                    src=$(${pkgs.jq}/bin/jq -r --arg m "$m" '.[$m] // empty' ${sources})
                    run env CLAUDE_CONFIG_DIR="$HOME/${p.configDir}" "$claude" plugin marketplace update "$m" 2>/dev/null \
                      || { [ -n "$src" ] && run env CLAUDE_CONFIG_DIR="$HOME/${p.configDir}" "$claude" plugin marketplace add "$src"; } \
                      || echo "claude-code: updating marketplace $m in ${p.configDir} failed" >&2
                    updated="$updated$m "
                    ;;
                esac
                run env CLAUDE_CONFIG_DIR="$HOME/${p.configDir}" "$claude" plugin install "$id" \
                  || echo "claude-code: installing $id into ${p.configDir} failed; run: claude plugin install $id" >&2
              done
            ''
          ) config.claude.profiles
        )
      );
    };
}
