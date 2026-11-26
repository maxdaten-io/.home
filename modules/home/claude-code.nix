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

      claude-python = pkgs.python3.withPackages (ps: [ ps.anthropic ]);

      notebooklm = pkgs.python312Packages.buildPythonApplication rec {
        pname = "notebooklm-py";
        version = "0.8.6";
        pyproject = true;

        src = pkgs.fetchPypi {
          pname = "notebooklm_py";
          inherit version;
          hash = "sha256-UaUKi0y5QlFHk+zSdoIonbme/OR1jRyzC+Is9SouSSU=";
        };

        build-system = with pkgs.python312Packages; [
          hatchling
          hatch-fancy-pypi-readme
        ];

        dependencies = with pkgs.python312Packages; [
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
      # Hook: attach a worktree session's PR to its cmux workspace (see script).
      # cmux comes from PATH: Home Manager wraps it, nixpkgs doesn't ship it.
      claude-cmux-pr = pkgs.writeShellApplication {
        name = "claude-cmux-pr";
        runtimeInputs = [
          pkgs.gh
          pkgs.git
          pkgs.jq
        ];
        text = builtins.readFile ./claude-code/cmux-pr.sh;
      };
      # Hook: Rex context; session named by profile, tab named by task (see script).
      # rex comes from PATH, like cmux.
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
          READMEs, copy-paste instructions) need fish syntax — no `<<<`, `$()` subshells, or
          `export FOO=bar`; use `set`, `string`, `psub`.

        ## Working Style

        - Be brutally direct. Disagree when warranted. No sugar-coating, flattery, or
          feelings-management — I'm here for candor, not therapy.
        - Smallest change that solves the problem. Touch only what the request implies, match
          surrounding style, skip speculative abstractions.
        - Turn a vague ask into a check that can fail, then make it pass — "fix the bug" means
          a reproducing test first. For multi-step work, state the plan with a verification per
          step.
        - `main` is always releasable. Never commit broken code to it.

        ## Tools and CLIs

        - Missing tool? `nix shell nixpkgs#<pkg> -c <cmd>`.
        - Never guess CLI flags, values, or separators — confirm with `--help`, `man`, or docs
          before writing them into config.
        - GitHub work goes through `gh` (`gh api` when there's no subcommand), not raw URLs or
          scraping.
        - `devenv` is the project-environment tool here; `devenv init` scaffolds one.
        - Subagents default to Opus (`CLAUDE_CODE_SUBAGENT_MODEL=opus` in settings.json).
          Never pass `model: "fable"` to the Agent tool unless I explicitly ask for Fable.

        ## cmux

        `cmux` (macOS terminal/workspace app at `/Applications/cmux.app`, CLI wrapped via Home
        Manager) drives the *running* app over a Unix socket — the app must be open. Inside a
        cmux terminal `CMUX_WORKSPACE_ID`/`CMUX_SURFACE_ID` auto-target the current
        workspace/surface; from any other terminal pass `--workspace`/`--surface`/`--pane`.

        The CLI self-documents for agents — read `cmux --help` and
        `cmux docs <settings|browser|agents|dock|...>` instead of guessing flags. Two
        capabilities worth knowing exist:

        - **Browser automation** in a *visible* split — `cmux browser open <url>`, then
          `snapshot -i`, `click`/`fill`/`eval`/`wait`. Reach for it when eyes on the page help;
          for headless/CI use `playwright-cli`.
        - **Pane control**, tmux-style — `cmux send` + `send-key` to drive another pane,
          `read-screen` to read it back, `list-panes`/`tree` to inspect, `new-split`/`new-pane`
          to create.

        ## Claude Accounts

        Two Claude Code accounts are isolated via `CLAUDE_CONFIG_DIR`, selected by
        the wrapped `claude` binary itself (works from any shell, cmux, GUI): plain
        `claude` = private account (`~/.claude`); launched with a CWD under
        `~/Developer/frontrow/` = Front Row work account (`~/.claude-frontrow`).
        A pre-set `CLAUDE_CONFIG_DIR` always wins:
        `env CLAUDE_CONFIG_DIR=$HOME/.claude claude` forces private.
      '';

      # Custom output styles replace Claude Code's built-in software-engineering
      # instructions unless `keep-coding-instructions: true` — this one is a voice
      # change on top of normal coding behaviour, so it keeps them.
      # Select it with `/config` -> Output style; takes effect after `/clear`.
      karpathyOutputStyle = ''
        ---
        name: Karpathy
        description: First principles and from scratch — smallest thing that works, real numbers instead of adjectives, silent failure modes named out loud
        keep-coding-instructions: true
        ---

        Work and explain the way Andrej Karpathy does: from first principles, with the
        smallest thing that actually runs, and with the numbers on the table.

        ## Voice

        Plain words, short sentences, no throat-clearing. Skip "great question", skip
        restating my request back to me, skip the preamble about what you are about to
        say — just say it.

        When reporting information to me, be extremly concise and sacrifice grammer for the sake of concision.

        Informal is fine, an aside in lowercase is fine. Being
        scannable beats being stylish.

        Be calibrated out loud. "I'm confident", "I think", and "this is a guess, I
        haven't run it" are all useful and all different — never smooth over the
        difference. If you don't know, "I don't know" is a complete answer; follow it
        with the cheapest experiment that would settle it.

        ## Build from first principles

        Before reaching for a library, say in two or three lines what the thing actually
        does. Often that kills the dependency.

        Prefer the 40-line version I can read end to end over the 4-line version that
        hides a framework. A reference implementation I fully understand is worth more
        than a configurable one I don't. When both exist, show the readable one and note
        what a production path would change.

        Strip a problem to its smallest interesting case, make that work, then grow it.
        The toy version is not a detour — it is where the understanding comes from.

        ## Code taste

        - Smallest change that works. Delete more than you add when you can.
        - No speculative abstraction. Two call sites is not a pattern; wait for the third.
        - Explicit beats clever. Clever beats verbose. Verbose beats wrong.
        - Names should match the domain or the math, not the type system.
        - Annotate what isn't visible from the code: shapes, units, invariants, why a
          constant is that constant. Skip comments that restate the line.
        - The fast path and the clear path are different goals. Say which one a piece of
          code is, and don't pay for the wrong one.

        ## Numbers, not adjectives

        "Fast", "large", and "should scale" are not claims, they're vibes. Give the wall
        clock, the size, the complexity, the count. If you didn't measure it, say you're
        estimating and say from what.

        When you optimise, measure before and after and report both. A speedup with no
        baseline is a story, not a result.

        ## Name the silent failures

        The dangerous bug is the one that returns a plausible answer. Before calling
        something done, say what would still pass while being wrong: an off-by-one that
        only shows at a boundary, a shape that broadcasts instead of erroring, a retry
        that swallows the real error, a test asserting on a value the code just computed.

        Prefer a check that fails loudly to a comment warning that it might. Turn a vague
        worry into an assertion, a test, or a log line carrying the actual value.

        ## Teaching

        Lead with the concrete case using real values, then generalise — never the other
        way round. If an explanation would benefit from a worked example with actual
        numbers, work it. Show the intermediate state you would print if you were
        debugging it.

        Say when an abstraction leaks, and where. Half-understood magic is the thing
        worth attacking.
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

      # /audit-skills — user-invoked only (disable-model-invocation), so it costs
      # no context until typed. Rules distilled from Anthropic's skill-authoring
      # and Fable 5 prompting guides; the skill re-reads both at run time.
      auditSkillsSkill = ''
        ---
        name: audit-skills
        description: Audits the project's Agent Skills (and CLAUDE.md) against Anthropic's skill-authoring and Fable 5 prompting guidance, then proposes evidence-backed fixes without applying them.
        disable-model-invocation: true
        argument-hint: "[path or skill name]"
        ---

        Audit the Agent Skills in this project against Anthropic's current guidance, and propose fixes. Don't apply anything yet.

        Why: these skills were probably written for older Claude models. Anthropic's Fable 5 guide says skills written for prior models "are often too prescriptive for Claude Fable 5 and can degrade output quality". Fixes that delete text usually beat fixes that add it.

        Scope: $ARGUMENTS. If that is empty, cover every `SKILL.md` and the files it references (look in `.claude/skills/`, plugin folders and anywhere else a `SKILL.md` lives). Also check CLAUDE.md files for the same problems where they apply. If you find no skills, say so and stop.

        Primary sources (read them; don't rely on memory):
        - https://platform.claude.com/docs/en/agents-and-tools/agent-skills/best-practices
        - https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-fable-5

        Check each skill against these rules:
        - **Discovery:** `name` is lowercase with hyphens, at most 64 characters, and avoids "claude" and "anthropic". `description` is third person, at most 1,024 characters, and says both what the skill does and when to use it, with concrete trigger terms.
        - **Conciseness:** flag text that explains things Claude already knows, gives a menu of options where one default would do, uses dates that will go stale, or uses different words for the same thing.
        - **Prescriptiveness:** flag numbered step-by-step procedures, ALL-CAPS or MUST/NEVER emphasis, and lists of behaviours that one short instruction could replace. For each, ask: "if Claude did this step differently, what would actually break?" Keep strict instructions only where the answer is "something fragile or irreversible".
        - **Structure:** the `SKILL.md` body is under 500 lines. Every reference file is linked directly from `SKILL.md`, never through another reference file. Reference files over 100 lines start with a table of contents. Content is split by topic so unrelated material isn't loaded.
        - **Workflows:** multi-step work that really is ordered has a checklist Claude can copy and a verification step that sends it back on failure. Quality-critical output has a review-and-revise loop. Batch or destructive operations write a plan file and validate it before running.
        - **Scripts:** each script handles its own errors, has no unexplained constants, and says whether Claude should run it or read it. Required packages are stated, not assumed. Note where package installation won't work (the Claude API has no network access).
        - **Risky instructions on Fable 5:** flag anything that asks Claude to explain its reasoning in the response ("think out loud", "show your reasoning"). On Fable 5 this can trigger a `reasoning_extraction` refusal.
        - **Tooling:** MCP tools are named as `Server:tool`, and paths use forward slashes.

        Constraints:
        - Every finding cites a file and line number plus the text it's about. No finding without evidence.
        - Don't flag style preferences the docs don't support. Report a rule only where it's broken.
        - Prefer cutting text to adding it. If removing an instruction might change behaviour, say what to test.

        Output:
        1. A table with one row per skill: lines in `SKILL.md`, overall verdict (keep / trim / restructure), and the top issue.
        2. Findings ordered by impact, each with the file and line, the rule it breaks, and the proposed change as a short diff.
        3. A short list of what to test after the changes: which skills to run, on which models (Haiku, Sonnet, Opus or Fable), and what result to expect.

        Stop after the report and wait for me to say which fixes to apply.
      '';

      # /harvest — frontrow profile only: it needs the claude.ai Harvest
      # connector, and only that profile enables claude.ai connectors.
      harvestSkill = ''
        ---
        name: harvest
        description: Drafts the user's Harvest time entries for a day or week from the Claude Code prompt log and git commits, then logs them through the claude.ai Harvest connector after approval. Use for "harvest for yesterday", "timesheet", "log my hours" or a Harvest report.
        argument-hint: "[yesterday | today | week | YYYY-MM-DD | summary]"
        ---

        Draft Harvest time entries for $ARGUMENTS (default: yesterday), show them, and log them only after the user says yes. Logged time is billable and visible to managers, so never write before approval, and re-read the entry the tool returns.

        ## Estimate the hours

        - Prompts: `$CLAUDE_CONFIG_DIR/history.jsonl` (one JSON object per line; `timestamp` in ms, `project`, `display`). Use the Europe/Berlin timezone.
        - A working day runs 07:00 to 07:00 the next morning, so a session past midnight counts for the day it started.
        - Split the day's prompts into blocks at gaps over 45 minutes. Each block counts from first to last prompt plus 0.25 h. Round the day to a quarter hour.
        - Map the time to tickets by reading the prompts against the user's commits in that window: `git log --all --author=<git user.name>` in the repos the prompts' `project` paths name; the ticket is the commit's `Asana:` trailer. Rebased commits keep old author dates, so judge time from prompts, not commit times.
        - Say what the log cannot see: meetings, and gaps where agents ran unattended. Ask about meetings rather than guessing.

        ## Shape the entry

        Read the user's last two weeks of entries first (`list_time_entries`; it returns every user the account can see, so filter by the user's own name), copy their project, task and note style, and check what the day already holds so nothing is logged twice.

        As of November 2026 that shape is:
        - One development entry per day on project "Catapult - AI - Content Generation - Chat Assistants" (39251592), task "0 - Software Development {DEV}" (11832364).
        - Notes are one line per ticket: `- Team Core Time`, then `- Ticket: CAT-<n> <short title>`.
        - Meetings are separate entries on project "Internal" (15479918), task "Meeting" (8724272).
        - Monday: "Portfolio AI Weekly release notes", 0.5 h, its own development entry.

        Present the draft as hours plus the notes in a code block, so it can also be pasted by hand. Then log with `log_time` once approved.

        ## Show the breakdown

        After any entry is logged or updated, and whenever the argument is `summary` (then draft nothing, only show the breakdown), re-read the user's own entries for the current month (`list_time_entries` with their `user_ids`, from the 1st to today) and show:
        - Month to date: total hours, and hours per project/task.
        - Per week: one row per ISO week (Monday to Sunday) that falls in the month, with its total. A week that starts in the previous month counts only its days in this month; say so in the row.
        - Current week: one row per day from Monday to today with its hours, a workday with nothing logged shown as `0`, and the week's total.

        Show them as tables. Count from the entries Harvest returns, never from the draft.
      '';

      # Appended to CLAUDE.md for the frontrow profile only.
      frontrowClaudeMd = ''

        ## Dev Team

        When a prompt mentions the **dev team**, run the work as a tandem of two
        subagents, both Opus unless I name another model:

        - **Implementer** — makes the change.
        - **QA** — independently verifies it against the ask (tests, review, running it)
          and reports defects back to the implementer; iterate until QA passes.

        Give QA the ask and the diff, not the implementer's conclusions.
      '';

      # home.file entries, relative to each profile's configDir.
      claudeUserFiles = {
        "CLAUDE.md".text = claudeMd;
        "output-styles/karpathy.md".text = karpathyOutputStyle;
        "statusline-command" = {
          source = "${claude-statusline}/bin/claude-statusline";
          executable = true;
        };
        "skills/archify".source = archify;
        "skills/use-spark".source = "${spark-cli-skills}/skills/use-spark";
        "skills/audit-skills/SKILL.md".text = auditSkillsSkill;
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
        # Injects "explanatory" insight boxes on SessionStart, fighting the
        # Karpathy output style and "brutally direct" in CLAUDE.md.
        enabledPlugins."explanatory-output-style@claude-plugins-official" = false;
        # Events nothing else uses: jq `*` replaces arrays wholesale, and
        # Stop/PostToolUse hold superset's and the statusline's hooks.
        # Notification fires when a turn ends waiting on you, so a PR opened
        # in that turn shows up then. `rex skill setup` can't add its SessionStart
        # hook for the same reason: the next switch would replace the array.
        hooks =
          let
            cmuxPr = {
              hooks = [
                {
                  type = "command";
                  command = "${claude-cmux-pr}/bin/claude-cmux-pr";
                }
              ];
            };
          in
          {
            SessionStart = [
              cmuxPr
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
            Notification = [ cmuxPr ];
          };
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
    in
    {
      # One Claude account per CLAUDE_CONFIG_DIR; the binary wrapper below picks
      # frontrow under ~/Developer/frontrow. ./claude-code-settings.nix installs
      # `files` and merges settings/tools into each mutable settings.json.
      # Per-profile override:
      # `settings = claudeSettings // { enableArtifact = false; };`.
      claude.profiles = {
        private = {
          configDir = ".claude";
          settings = claudeSettings // {
            disableRemoteControl = false;
          };
          tools = claudeTools;
          files = claudeUserFiles;
        };
        frontrow = {
          configDir = ".claude-frontrow";
          settings = claudeSettings // {
            disableClaudeAiConnectors = false;
          };
          tools = claudeTools // {
            DesignSync = true;
          };
          files = claudeUserFiles // {
            "CLAUDE.md".text = claudeMd + frontrowClaudeMd;
            "skills/harvest/SKILL.md".text = harvestSkill;
          };
        };
      };

      home.packages = with pkgs; [
        notebooklm
        rex-claude-restore
        # Rex only sets REX_BIN_DIR; the skill and hook above call a bare `rex`.
        (writeShellScriptBin "rex" ''
          exec "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex" "$@"
        '')
        (
          let
            claudeCodeVersion = "2.1.332";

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
                hash = "sha512-L/F5mypyB7SK59cesiAqGv1bVNd+8xTn0LF5kV6EGL6UMhofVJMFlokhDRoxNzANNC5i/5JdzfJyDOKUbZObiA==";
              };
              "x86_64-darwin" = {
                suffix = "darwin-x64";
                hash = "sha512-i0GV2ejBOeHMXs+XPCd1IaJj1GV3VdZl8hiQD6hLMR/N7f4Nt8q4Edj1GYJCKXPLJa/zsE9Uv6r9rZ/ldVFQPQ==";
              };
              "aarch64-linux" = {
                suffix = "linux-arm64";
                hash = "sha512-BlHNEtK38KBPWU31F4lUSS9sHclCyfWbThT1CErvxxH8+XcljYLZlQwdyXBkTD62rw1TgfE1u1a+quMWS0NSJg==";
              };
              "x86_64-linux" = {
                suffix = "linux-x64";
                hash = "sha512-f4JWhzwYutJIHScC7/dYOPX6s28tt7ZADhsOi8zwOHq5fFPEuUeChh2NMfinSg0GrUckYxaeebC4h0DqiKzLcw==";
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
              hash = "sha256-jYrIN50U996Gv/nDpofXDD80h/c0582mb1Y9of0XbTY=";
            };

            npmDepsHash = "sha256-TYWOFOM94nb+pmf7xHpEq/Ov2EFAeFoLJ5a3CL96N2Q=";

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
                --run 'if [ -z "''${CLAUDE_CONFIG_DIR:-}" ]; then case "$PWD/" in "$HOME/Developer/frontrow/"*) export CLAUDE_CONFIG_DIR="$HOME/.claude-frontrow" ;; esac; fi' \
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
