{
  flake.modules.homeManager.agent-logs =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.agentLogs;
      home = config.home.homeDirectory;
      strings = lib.types.listOf lib.types.str;

      configFile = pkgs.writeText "agent-logs.json" (
        builtins.toJSON {
          inherit (cfg) dataDir tenants;
        }
      );

      # Session logs of coding agents in DuckDB: raw lines (bronze), shared
      # tables (silver), one view per question (gold). See agent-logs/.
      agent-logs = pkgs.writeShellApplication {
        name = "agent-logs";
        runtimeEnv = {
          AGENT_LOGS_CONFIG = configFile;
          AGENT_LOGS_DUCKDB = lib.getExe pkgs.duckdb;
          AGENT_LOGS_SQL = ./agent-logs/sql;
        };
        text = ''exec ${lib.getExe pkgs.python3} ${./agent-logs/agent_logs.py} "$@"'';
      };
    in
    {
      options.agentLogs = {
        dataDir = lib.mkOption {
          type = lib.types.str;
          default = "${home}/.local/share/agent-logs";
          description = "Holds one folder per tenant. Contains secrets the tools printed; never sync it.";
        };
        tenants = lib.mkOption {
          default = { };
          description = "Separate stores. Tenants never share a file.";
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                claude = lib.mkOption {
                  type = strings;
                  default = [ ];
                  description = "Claude Code `projects` folders.";
                };
                codex = lib.mkOption {
                  type = strings;
                  default = [ ];
                  description = "Codex session folders.";
                };
                include = lib.mkOption {
                  type = strings;
                  description = "A session must start in one of these; others are counted as unclear and not stored.";
                };
                exclude = lib.mkOption {
                  type = lib.types.str;
                  default = "";
                  description = "Regex; a session with any matching working directory or git remote is not stored.";
                };
                excludeCalls = lib.mkOption {
                  type = lib.types.str;
                  default = "";
                  description = "Regex over raw log lines of tool calls; a session with a match is not stored.";
                };
              };
            }
          );
        };
      };

      config = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
        home.packages = [ agent-logs ];

        # The skill reads the store of the account it is installed for, so excerpts
        # only ever go back to that account.
        claude.profiles.private.files."skills/retro-trends/SKILL.md".text =
          builtins.replaceStrings [ "@tenant@" "@dataDir@" ] [ "private" cfg.dataDir ]
            (builtins.readFile ./agent-logs/skill/SKILL.md);

        # Neither tool separates accounts reliably: Codex has one folder, and
        # Claude picks the account by path, which Orca worktrees fall outside of.
        # Hence `exclude`. A Front Row tenant would be a second entry here; ask
        # first whether keeping its transcripts is allowed.
        agentLogs.tenants.private = {
          claude = [ "${home}/.claude/projects" ];
          codex = [
            "${home}/.codex/sessions"
            "${home}/.codex/archived_sessions"
          ];
          include =
            map (dir: "${home}/${dir}") [
              "Developer/.home"
              "Developer/maxdaten-io"
              "Developer/MaxDaten"
              "Developer/3rd-party"
              "Documents"
              "Library/Application Support/Claude"
              # Not .orca/bots: the bot reports on Front Row pull requests.
              # Listed per repo, so a new client repo is not picked up unnoticed.
              "orca/workspaces/.home"
              "orca/workspaces/betrieb.systems"
              "orca/workspaces/gitops"
              "orca/workspaces/haskell-tech"
              "orca/workspaces/home.betrieb.systems"
            ]
            ++ [ "/private/tmp" ];
          exclude = "(?i)front[-_]*row";
          # Work on Front Row from a private folder: a file or repo inside it. The
          # bare folder is allowed, as this config and CLAUDE.md mention it.
          excludeCalls = ''(?i)(github\.com[/:]|-R |--repo[ =]|repos/|(Developer|workspaces)/)\\?["']?front[-_]*row[-_a-z0-9]*/[a-z0-9]'';
        };

        launchd.agents.agent-logs = {
          enable = true;
          config = {
            ProgramArguments = [
              (lib.getExe agent-logs)
              "refresh"
              "--notify"
            ];
            StartInterval = 3600;
            RunAtLoad = true;
            ProcessType = "Background";
            LowPriorityIO = true;
            StandardOutPath = "${home}/Library/Logs/agent-logs.log";
            StandardErrorPath = "${home}/Library/Logs/agent-logs.log";
          };
        };
      };
    };
}
