{
  flake.modules.homeManager.claude-code =
    { pkgs, ... }:
    let
      claude-statusline-unwrapped = pkgs.writers.writeHaskellBin "claude-statusline" {
        libraries = [
          pkgs.haskellPackages.aeson
          pkgs.haskellPackages.terminal-size
        ];
        ghcArgs = [
          "-O2"
          "-with-rtsopts=-G1 -A128k -H4m -I0"
        ];
        threadedRuntime = false;
      } (builtins.readFile ./claude-code/statusline.hs);

      # TEMPORARY: backport of NixOS/nixpkgs#607860 (darwin sandbox test failure).
      # Drop the override once nixpkgs-unstable contains it.
      claude-python = pkgs.python3.withPackages (ps: [
        (ps.anthropic.overridePythonAttrs (old: {
          disabledTests = old.disabledTests ++ [
            "test_aiohttp_refused_connection_is_not_a_timeout"
          ];
          __darwinAllowLocalNetworking = true;
        }))
      ]);

      notebooklm = pkgs.python3Packages.buildPythonApplication rec {
        pname = "notebooklm-py";
        version = "0.8.7";
        pyproject = true;

        src = pkgs.fetchPypi {
          pname = "notebooklm_py";
          inherit version;
          hash = "sha256-WaHSa4fG/uPOGAnrs/+zZDVWf9qzVefkd1Gojk6+eXY=";
        };

        build-system = with pkgs.python3Packages; [
          hatchling
          hatch-fancy-pypi-readme
        ];

        dependencies = with pkgs.python3Packages; [
          httpx
          click
          rich
          playwright
          filelock
        ];

        doCheck = false;

        nativeBuildInputs = [ pkgs.makeWrapper ];

        postInstall = ''
          wrapProgram $out/bin/notebooklm \
            --set PLAYWRIGHT_BROWSERS_PATH "${pkgs.playwright-driver.browsers}"
        '';

        meta = with pkgs.lib; {
          description = "Unofficial Python API for Google NotebookLM";
          homepage = "https://github.com/teng-lin/notebooklm-py";
          license = licenses.mit;
          mainProgram = "notebooklm";
        };
      };

      # Claude Code skill: SKILL.md + Node ESM scripts, no runtime npm deps.
      # Pinned to the release zip (1.3 MB) rather than the repo, which carries
      # docs/GIFs. Bump: change the tag, clear the hash, re-eval.
      archify = pkgs.fetchzip {
        url = "https://github.com/tt-a1i/archify/releases/download/v2.16.0/archify.zip";
        hash = "sha256-IAhAOmb4nCequTMtOIHp9bRNLTvJKy66NNBYJHGd28M=";
      };

      # Skills for the `spark` CLI (Spark Mail). Only `use-spark` is linked: it's
      # the command reference every recipe/persona in the repo depends on. The
      # `spark` binary itself is not packaged here — Spark Desktop installs it to
      # /usr/local/bin/spark via Settings → AI Agents → Spark CLI Setup, and it
      # only works over IPC against the running app. Bump: change the tag, clear
      # the hash, re-eval.
      spark-cli-skills = pkgs.fetchFromGitHub {
        owner = "readdle";
        repo = "spark-cli-skills";
        rev = "1.3.1";
        hash = "sha256-YgeRMtDoBiWad5jJ1OLaxJx238iwxOSlT3SHvL2ms0o=";
      };

      claude-statusline = pkgs.symlinkJoin {
        name = "claude-statusline-wrapped";
        paths = [ claude-statusline-unwrapped ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram $out/bin/claude-statusline \
            --set STARSHIP_BIN "${pkgs.starship}/bin/starship" \
            --prefix PATH : "${pkgs.git}/bin"
        '';
      };
      # Hook: Rex context; session named by profile, tab named by task (see script).
      # rex comes from PATH: nixpkgs doesn't ship it.
      claude-rex-session-start = pkgs.writeShellApplication {
        name = "claude-rex-session-start";
        runtimeInputs = [ pkgs.jq ];
        text = builtins.readFile ./claude-code/rex-session-start.sh;
      };
      # Manual picker: resume the sessions the hook above recorded per pane
      # after a restart (see script; init.lua's claude_restore opens it).
      rex-claude-restore = pkgs.writeShellApplication {
        name = "rex-claude-restore";
        runtimeInputs = [
          pkgs.fzf
          pkgs.jq
        ];
        text = builtins.readFile ./claude-code/rex-claude-restore.sh;
      };
      claudeMd = ''
        # User Instructions

        > Managed by Home Manager. Edit `~/Developer/.home/modules/home/claude-code.nix`,
        > then apply with `just switch` in that repo. There is no `homeConfigurations`
        > output — Home Manager is a nix-darwin module here, so `home-manager switch` fails.

        ## Shell — there are two, don't mix them

        - **Your Bash tool runs bash** (pinned via `CLAUDE_CODE_SHELL`), not fish. Never emit
          fish syntax (`end`, `and`/`or`, `set -x FOO val`, `string`, `psub`) in tool calls.
          Coreutils on PATH are GNU (nix) even on macOS — use GNU flags (`sed -i` with no
          suffix arg, `date -d`; not BSD `sed -i '''` / `date -v`).
        - **`! <cmd>` snippets run in your bash**, not my shell — write them in bash syntax.
        - **My interactive shell is fish.** Only commands I type in my own terminal (docs,
          READMEs, copy-paste instructions) must be valid fish: no `<<<`, heredocs, or
          `[[ ]]`.

        ## Tools and CLIs

        - Missing tool? `nix shell nixpkgs#<pkg> -c <cmd>`.
        - Never guess CLI flags, values, or separators — confirm with `--help`, `man`, or docs
          before writing them into config.
        - GitHub work goes through `gh` (`gh api` when there's no subcommand), not raw URLs or
          scraping.
        - `devenv` is the project-environment tool here; `devenv init` scaffolds one.
        - Subagents default to Opus (`CLAUDE_CODE_SUBAGENT_MODEL=opus` in settings.json).
          Never pass `model: "fable"` to the Agent tool unless I explicitly ask for Fable.

        ## Directory Structure

        Git checkouts live under `~/Developer`:

        - `maxdaten-io/` — repos of the `maxdaten-io` GitHub organization
        - `MaxDaten/` — repos of my personal `MaxDaten` GitHub account
        - `frontrow/` — Front Row Group work repos (work account, see below)
        - `3rd-party/` — unrelated and external projects

        ## Claude Accounts

        Two Claude Code accounts are isolated via `CLAUDE_CONFIG_DIR`, selected by
        the wrapped `claude` binary itself (works from any shell or GUI): plain
        `claude` = private account (`~/.claude`); launched in
        `~/Developer/frontrow/`, or in a worktree of a repo from there, = Front Row
        work account (`~/.claude-frontrow`).
        A pre-set `CLAUDE_CONFIG_DIR` always wins:
        `env CLAUDE_CONFIG_DIR=$HOME/.claude claude` forces private.
      '';

      # Verbatim from `rex skill setup`, so `rex skill status` reports it current.
      # The guide itself comes from the installed Rex at run time.
      rexSkill = ''
        ---
        name: rex
        description: Use the rex CLI to manage Rex sessions, open tabs, arrange panes, run commands, inspect terminal output, and control connected Rex apps.
        metadata:
          rex-stub: "2"
        ---
        <!-- Installed by "rex skill setup". Remove it with "rex skill remove". -->

        Run `rex __internal skill` and follow the guide it prints. The guide comes from
        the installed Rex CLI, so it describes the commands available in that version.

        If the command fails, the installed Rex version predates the guide. Start with
        `rex whoami --json`, then use `rex --help` and `rex COMMAND --help`.
      '';

      # home.file entries, relative to each profile's configDir.
      claudeUserFiles = {
        "CLAUDE.md".text = claudeMd;
        "statusline-command" = {
          source = "${claude-statusline}/bin/claude-statusline";
          executable = true;
        };
        "skills/archify".source = archify;
        "skills/use-spark".source = "${spark-cli-skills}/skills/use-spark";
        "skills/rex/SKILL.md".text = rexSkill;
      };

      # Trims the system prompt sent on every request — recipe:
      # https://aihero.dev/s/D9UXCK (Matt Pocock). Measure with `/context` before
      # and after a change.
      #
      # Every prompt-affecting settings key as of claude-code 2.1.283 (read from
      # the binary's settings schema), written out so a profile only flips values.
      claudeSettings = {
        enableArtifact = true; # replaces the deprecated disableArtifact
        disableWorkflows = false; # Workflow tool; used for multi-agent runs
        # true: bundled skills/workflows removed; built-in slash commands stay
        # typable but hidden from the model.
        disableBundledSkills = false;
        disableClaudeAiConnectors = true; # claude.ai cloud MCP connectors
        disableRemoteControl = false; # claude.ai/code, `claude remote-control`
        disableAgentView = false; # `claude agents`, --bg, /background
        includeGitInstructions = true; # built-in commit/PR workflow prompt
        # Per skill: "on" | "name-only" (no description) | "user-invocable-only"
        # (hidden from model, /name still works) | "off".
        skillOverrides = { };
        # security-guidance otherwise reviews every turn's diff; in shared
        # checkouts that ran 8 reviews in 10 min, all empty, two on one diff.
        # Commit/push reviews stay on.
        env.ENABLE_STOP_REVIEW = "0";
        # Default model for subagents; claudeMd above tells Claude about it.
        env.CLAUDE_CODE_SUBAGENT_MODEL = "opus";
        # Injects "explanatory" insight boxes on SessionStart, fighting
        # "brutally direct" in CLAUDE.md.
        enabledPlugins."explanatory-output-style@claude-plugins-official" = false;
        # Own marketplace (submodule ./claude-plugins). Declared here so every
        # profile gets it; other plugins from it stay installed by hand.
        extraKnownMarketplaces.maxdaten-io-plugins.source = {
          source = "git";
          url = "git@github.com:maxdaten-io/claude-plugins.git";
        };
        enabledPlugins."dev-team@maxdaten-io-plugins" = true;
        enabledPlugins."flight-plan@maxdaten-io-plugins" = true;
        # Its skills call the `bbq-me` command in home.packages below.
        extraKnownMarketplaces.bbq-me.source = {
          source = "github";
          repo = "christ0pher/bbq-me";
        };
        enabledPlugins."bbq-me@bbq-me" = true;
        # Events nothing else uses: jq `*` replaces arrays wholesale, and
        # Stop/PostToolUse hold superset's and the statusline's hooks.
        # `rex skill setup` can't add its SessionStart hook for the same reason:
        # the next switch would replace the array.
        hooks = {
          SessionStart = [
            {
              hooks = [
                {
                  type = "command";
                  command = "${claude-rex-session-start}/bin/claude-rex-session-start";
                  timeout = 5;
                }
              ];
            }
          ];
        };
        # Orca's CLI needs its runtime socket, whose name changes per launch, so
        # allowUnixSockets can't pin it. Browser commands only: `orca *` would
        # also cover terminals and agents, i.e. arbitrary commands outside the
        # sandbox.
        sandbox.excludedCommands = [
          "orca status *"
          "orca tab *"
          "orca snapshot *"
          "orca screenshot *"
          "orca goto *"
          "orca reload *"
          "orca click *"
          "orca fill *"
          "orca scroll *"
          "orca wait *"
          "orca console *"
          "orca network *"
        ];
        statusLine = {
          type = "command";
          command = "~/.claude/statusline-command";
          padding = 0;
          # Re-runs only on state events (tokens, model, mode, …), never on
          # resize, so the $fill-padded line keeps the old width and gets cut
          # to "…". Polling re-fits it; one run ≈ 50 ms (starship + git).
          refreshInterval = 2;
        };
      };

      # Built-in tools; false = bare-name permissions.deny entry, which drops the
      # schema from the payload (a scoped rule like "Bash(rm *)" only blocks calls).
      # Deferred tools (loaded via ToolSearch) cost ~a name each until loaded, so
      # denying them saves little; the always-loaded ones are marked (L).
      # Glob/Grep are absent: the native binary folds them into Bash.
      claudeTools = {
        Agent = true; # (L)
        Artifact = true; # (L) gated by enableArtifact above
        ArtifactComments = true;
        ArtifactData = true;
        AskUserQuestion = false; # (L)
        Bash = true; # (L)
        CronCreate = true; # /loop <interval>
        CronDelete = true;
        CronList = true;
        DesignSync = false;
        Edit = true; # (L)
        EndConversation = true;
        EnterPlanMode = true;
        EnterWorktree = true; # (L)
        ExitPlanMode = true;
        ExitWorktree = true;
        LSP = true;
        ListAgents = true; # (L)
        ListMcpResourcesTool = true;
        Monitor = true;
        NotebookEdit = false;
        PushNotification = true;
        Read = true; # (L)
        ReadMcpResourceDirTool = true;
        ReadMcpResourceTool = true;
        RemoteTrigger = false; # /schedule cloud routines
        ReportFindings = true; # (L) /code-review
        ScheduleWakeup = true; # (L) dynamic /loop
        SendFeedback = false; # (L)
        SendMessage = true;
        Skill = true; # (L)
        TaskCreate = true; # Task*: bg jobs, progress tracking
        TaskGet = true;
        TaskList = true;
        TaskStop = true;
        TaskUpdate = true;
        ToolSearch = true; # (L) never deny: loads every deferred tool
        WebFetch = true;
        WebSearch = true;
        Workflow = true; # (L)
        Write = true; # (L)
      };
      # ADR-0002 MCP hub: OAuth (CIMD, DCR fallback) on first use via /mcp,
      # no static headers or keys.
      mcpHub.hub-betrieb-systems = {
        type = "http";
        url = "https://mcp.betrieb.systems/mcp";
      };
    in
    {
      # One Claude account per CLAUDE_CONFIG_DIR; the binary wrapper below picks
      # frontrow for Front Row work (./claude-code/account.sh). ./claude-code-settings.nix installs
      # `files` and merges settings/tools into each mutable settings.json.
      # Per-profile override:
      # `settings = claudeSettings // { enableArtifact = false; };`.
      claude.profiles = {
        private = {
          configDir = ".claude";
          settings = claudeSettings // {
            disableRemoteControl = false;
            disableClaudeAiConnectors = false;
            # Read-only terminal access; never `orca terminal *` (send = shell).
            sandbox = claudeSettings.sandbox // {
              excludedCommands = claudeSettings.sandbox.excludedCommands ++ [
                "orca terminal list *"
                "orca terminal read *"
              ];
            };
            # Transcripts are deleted after 30 days by default; keep a year so
            # past sessions stay available for analysis. Private account only.
            cleanupPeriodDays = 365;
          };
          tools = claudeTools;
          files = claudeUserFiles;
          mcpServers = mcpHub;
          # Hand-added user-scope servers the hub now serves (ADR-0002).
          # "hub" is the hub entry's former name.
          mcpRemove = [
            "exa"
            "hub"
          ];
        };
        # No hub on the work account until decided (ADR-0002).
        frontrow = {
          configDir = ".claude-frontrow";
          settings = claudeSettings // {
            disableClaudeAiConnectors = false;
          };
          tools = claudeTools // {
            DesignSync = true;
          };
          files = claudeUserFiles;
        };
      };

      home.packages = with pkgs; [
        notebooklm
        rex-claude-restore
        # v0.1.1. uvx because nixpkgs lacks its exact dependency pins; bump
        # together with the bbq-me plugin.
        (writeShellScriptBin "bbq-me" ''
          exec ${uv}/bin/uvx --no-python-downloads --python ${python314}/bin/python3.14 \
            --from git+https://github.com/christ0pher/bbq-me@3e2204dff176b7a67c7aa5b42c591002fb24308a \
            bbq-me "$@"
        '')
        # Rex only sets REX_BIN_DIR; the skill and hook above call a bare `rex`.
        (writeShellScriptBin "rex" ''
          exec "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex" "$@"
        '')
        (
          let
            claudeCodeVersion = "2.1.358";

            # Since 2.1.114 the npm package is a stub (`bin/claude.exe`) that a
            # postinstall script replaces with a platform-specific native binary
            # shipped via `optionalDependencies`. `buildNpmPackage` runs with
            # `--ignore-scripts` and doesn't install optional deps for the host
            # platform, so we fetch and install the native binary manually here.
            #
            # Hashes come directly from package-lock.json `integrity` fields (SRI).
            nativePlatforms = {
              "aarch64-darwin" = {
                suffix = "darwin-arm64";
                hash = "sha512-ygAGn2BPSlrr3kACiuPG5P3keIb4MEJaUFVWIdquH2Y+3cTrIwWKCowp1HqBfQi3UUS+q0YCMK0v3LqucM0Q2A==";
              };
              "x86_64-darwin" = {
                suffix = "darwin-x64";
                hash = "sha512-4+KFh39Rxp5rUTftGUZS4abMb0rtfyhvRVd/6NWoktIBsE+lmfMMVMmGipq1NKS+oUIRRyvpqfkBM54PYA9quw==";
              };
              "aarch64-linux" = {
                suffix = "linux-arm64";
                hash = "sha512-Ygp6cwBQruDgABJMGuNqU9vzBke06TY2XnS6TWr+7LgQfiKSBwqrrTFmKCICdVQRZIw1+Z8OToxAMqvUq+caEg==";
              };
              "x86_64-linux" = {
                suffix = "linux-x64";
                hash = "sha512-hJzq7K+oWwLZAe6VlpCAvk2WE3ZQKybzSveBE3a+9VD5ICQHkoc+J5wu1aiabJuTafMImHES9i9CQYI6LfF1KA==";
              };
            };

            nativePlatform =
              nativePlatforms.${pkgs.stdenv.hostPlatform.system}
                or (throw "claude-code: unsupported platform ${pkgs.stdenv.hostPlatform.system}");

            claudeCodeNative = pkgs.fetchurl {
              url = "https://registry.npmjs.org/@anthropic-ai/claude-code-${nativePlatform.suffix}/-/claude-code-${nativePlatform.suffix}-${claudeCodeVersion}.tgz";
              hash = nativePlatform.hash;
            };
          in
          pkgs.buildNpmPackage (finalAttrs: {
            pname = "claude-code";
            version = claudeCodeVersion;

            src = pkgs.fetchurl {
              url = "https://registry.npmjs.org/@anthropic-ai/claude-code/-/claude-code-${finalAttrs.version}.tgz";
              hash = "sha256-jEkcaGRVUhA7GeJf0A2RJQCTwbZYUD2w1t4rcdgwBK4=";
            };

            npmDepsHash = "sha256-iJQ1kzZHjmPz28gJRnkr/YHcbgDsDCOJG1SVKH51Ub4=";

            strictDeps = true;

            # Get with `npm install @anthropic-ai/claude-code --package-lock-only`
            postPatch = ''
              cp ${./claude-code/package-lock.json} package-lock.json
            '';

            dontNpmBuild = true;

            env.AUTHORIZED = "1";

            postInstall = ''
              # Replace the bin/claude.exe stub with the real native binary.
              # npm tgz archives extract to `package/<files>`.
              nativeDir=$(mktemp -d)
              ${pkgs.gnutar}/bin/tar -xzf ${claudeCodeNative} -C $nativeDir
              install -m 755 $nativeDir/package/claude \
                $out/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe
              rm -rf $nativeDir

              # buildNpmPackage generates $out/bin/claude as a bash wrapper that
              # invokes `node claude.exe` — which fails since claude.exe is now a
              # native binary, not JS. Replace it with a direct symlink so
              # wrapProgram wraps the binary itself, not the node-invoking wrapper.
              rm $out/bin/claude
              ln -s $out/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe \
                $out/bin/claude

              wrapProgram $out/bin/claude \
                --set DISABLE_AUTOUPDATER 1 \
                --set DISABLE_INSTALLATION_CHECKS 1 \
                --set-default CLAUDE_CODE_SHELL "${pkgs.bash}/bin/bash" \
                --run 'export GITHUB_PERSONAL_ACCESS_TOKEN=$(security find-generic-password -s "github-pat" -w 2>/dev/null)' \
                --run 'source ${pkgs.replaceVars ./claude-code/account.sh { inherit (pkgs) git; }}' \
                --run 'source ${pkgs.replaceVars ./claude-code/devenv-env.sh { inherit (pkgs) coreutils git; }}' \
                --prefix PATH : "${
                  pkgs.lib.makeBinPath (
                    [
                      pkgs.procps
                      claude-python
                    ]
                    # claude-code's sandbox mode on Linux shells out to these.
                    ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
                      pkgs.bubblewrap
                      pkgs.socat
                    ]
                  )
                }" \
                --unset DEV
            '';

            nativeBuildInputs = [ pkgs.makeWrapper ];

            # Sanity-check that `claude --version` runs and reports the expected
            # version at build time. Would have caught the 2.1.114 native-binary
            # mismatch immediately instead of at runtime.
            doInstallCheck = true;
            nativeInstallCheckInputs = [
              pkgs.versionCheckHook
              pkgs.writableTmpDirAsHomeHook
            ];
            versionCheckKeepEnvironment = [ "HOME" ];

            meta = with pkgs.lib; {
              description = "Claude Code - AI-powered coding assistant";
              homepage = "https://www.npmjs.com/package/@anthropic-ai/claude-code";
              license = licenses.unfree;
              mainProgram = "claude";
            };
          })
        )
      ];
    };
}
