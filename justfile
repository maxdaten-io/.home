default:
    update-switch

# `just switch --commit` commits without asking
[arg("commit", long="commit", value="y")]
switch commit="": _require-current
    NIX_CONFIG="access-tokens = github.com=$(gh auth token)" sudo --preserve-env=NIX_CONFIG darwin-rebuild switch --flake .
    @just _prompt-commit {{commit}}

# Stop if main has commits this checkout lacks: switch builds only local files.
# Offline it compares with the last fetched state.
_require-current:
    #!/usr/bin/env bash
    set -euo pipefail
    timeout 10 git fetch --quiet origin main 2>/dev/null \
        || echo "Warning: could not fetch origin; comparing with the last known main." >&2
    behind=$(git rev-list --count HEAD..origin/main)
    if [ "$behind" -gt 0 ]; then
        {
            echo "Not switching: this checkout lacks $behind commit(s) from main:"
            git log --format='  %h %s' HEAD..origin/main
            echo "Run: git pull --rebase --autostash"
        } >&2
        exit 1
    fi

_prompt-commit answer="":
    #!/usr/bin/env bash
    set -euo pipefail
    echo ""
    echo "Darwin rebuild complete: $(readlink /nix/var/nix/profiles/system)"
    echo ""
    if [ -n "$(git status --porcelain)" ]; then
        answer="{{answer}}"
        if [ -z "$answer" ]; then
            echo "Changes detected. Would you like to commit them? (y/n)"
            read -r answer
        fi
        if [ "$answer" = "y" ]; then
            # Parallel sessions share this checkout: stage by name, never the whole tree.
            SECURITY_GUIDANCE_DISABLE=1 claude \
              -p "Commit the changes from this darwin switch as conventional commits. Run git status, stage only the paths you are committing by name, and leave changes that look unrelated unstaged; list them in your reply." \
              --allow-dangerously-skip-permissions --dangerously-skip-permissions \
              --model haiku
            echo "Changes committed!"
        else
            echo "Skipping commit"
        fi
    fi

update:
    devenv update
    git add devenv.lock && git commit -m "chore(devenv): Update devenv.lock" || true
    NIX_CONFIG="access-tokens = github.com=$(gh auth token)" nix flake update --commit-lock-file
    just _update-and-commit-npm claude-code
    just _update-and-commit-pypi notebooklm

# Update flake inputs and switch in one command
update-switch: update fmt switch

# List all secrets in the flake
sops-list-secrets:
    find . -type f \
        | grep -E "$(yq -r '.creation_rules[].path_regex' .sops.yaml | paste -sd '|')"

# Format all files
fmt:
    treefmt

# Check formatting without changing files
check-fmt:
    treefmt --fail-on-change

run-hooks:
    pre-commit run --verbose

# Update claude-code to a specific version (or latest if no version given)
update-claude-code version="":
    ./scripts/update-claude-code.sh {{version}}

# Update notebooklm to a specific version (or latest if no version given)
update-notebooklm version="":
    ./scripts/update-notebooklm.sh {{version}}

# Internal: update a PyPI package to latest and commit atomically if changed
_update-and-commit-pypi name:
    #!/usr/bin/env bash
    set -euo pipefail
    nix_file="modules/home/claude-code.nix"
    old_version=$(awk '/pname = "notebooklm-py"/{found=1} found && /version = "/{gsub(/.*version = "/,""); gsub(/".*/,""); print; exit}' "$nix_file")
    ./scripts/update-{{name}}.sh latest
    new_version=$(awk '/pname = "notebooklm-py"/{found=1} found && /version = "/{gsub(/.*version = "/,""); gsub(/".*/,""); print; exit}' "$nix_file")
    if [[ "$old_version" != "$new_version" ]]; then
        git add "$nix_file"
        git commit -m "build({{name}}): ${old_version} → ${new_version}"
    fi

# Internal: update an npm package to latest and commit atomically if changed
_update-and-commit-npm name:
    #!/usr/bin/env bash
    set -euo pipefail
    nix_file="modules/home/{{name}}.nix"
    lock_file="modules/home/{{name}}/package-lock.json"
    # Extract version scoped to the right pname block.
    # Also matches `<name>Version = "…"` let-bindings (e.g. claudeCodeVersion)
    # since some packages stash the version above the pname anchor.
    extract_version() {
        awk -v anchor='pname = "{{name}}"' '
            /[a-zA-Z]+Version = "/ {
                line = $0; sub(/.*Version = "/, "", line); sub(/".*/, "", line)
                last_let_version = line
            }
            index($0, anchor) { found=1 }
            found && /version = "/ { gsub(/.*version = "/, ""); gsub(/".*/, ""); print; exit }
            END { if (!found || last_let_version != "") print last_let_version }
        ' "$1" | head -1
    }
    old_version=$(extract_version "$nix_file")
    ./scripts/update-{{name}}.sh latest
    new_version=$(extract_version "$nix_file")
    if [[ "$old_version" != "$new_version" ]]; then
        git add "$nix_file" "$lock_file"
        git commit -m "build({{name}}): ${old_version} → ${new_version}"
    fi
