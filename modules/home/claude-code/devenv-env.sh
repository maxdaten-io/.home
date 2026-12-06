# shellcheck shell=bash
# Sourced by the `claude` wrapper (../claude-code.nix), which runs `bash -e`.
#
# Orca and other GUIs launch claude without a shell, so hooks, the Bash tool and
# stdio MCP servers would miss the checkout's devenv tools. Load that env once
# at launch; restart claude to refresh it. Any failure starts claude without it.
#
# - `hook-should-activate`: only checkouts trusted via `devenv allow`, because
#   loading the env runs the project's enterShell.
# - `print-dev-env` (hidden command), not `devenv shell`: the latter runs all
#   tasks, 12 s+ whenever Gatekeeper rescans their scripts.
# - Throwaway bash: enterShell must not reach claude's stdin/stdout or exit the
#   wrapper. The dump holds .env secrets: keep it in memory, never print it.
__devenv=/run/current-system/sw/bin/devenv
if [ -z "${DEVENV_ROOT:-}" ] && [ "${CLAUDE_CODE_REMOTE:-}" != true ] &&
	[ "${1:-}" != --version ] && [ "${1:-}" != -v ] && [ -x "$__devenv" ]; then
	__top=$(@git@/bin/git rev-parse --show-toplevel 2>/dev/null) || __top=
	if [ -n "$__top" ] && [ -f "$__top/devenv.nix" ] &&
		[ "$(cd "$__top" && "$__devenv" hook-should-activate 2>/dev/null </dev/null)" = "$__top" ]; then
		if __dump=$(
			cd "$__top" || exit
			# `timeout` runs in its own process group, out of Ctrl-C's reach.
			trap 'kill $!; exit 130' INT
			# shellcheck disable=SC2016 # expanded by the inner bash
			DEVENV_SKIP_TASKS=1 @coreutils@/bin/timeout -k 2 20 "$BASH" -c '
        s=$("$1" print-dev-env) && eval "$s" >/dev/null &&
          unset DEVENV_SKIP_TASKS && export -p' _ "$__devenv" 2>/dev/null </dev/null &
			wait $!
		) && [ -n "$__dump" ]; then
			__pwd=$PWD
			eval "$__dump"
			cd "$__pwd" || true
		else
			echo "claude: devenv env for $__top unavailable, starting without it" >&2
		fi
	fi
fi
unset __devenv __top __dump __pwd
