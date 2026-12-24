# shellcheck shell=bash
# Sourced by the claude wrapper: Front Row work runs on the work account. A
# pre-set CLAUDE_CONFIG_DIR always wins.
#
# The folder alone is not enough. Orca and other tools put worktrees outside
# ~/Developer/frontrow, so ask git where the main repository lives. The
# workspace names cover folders that are not a git checkout.
if [ -z "${CLAUDE_CONFIG_DIR:-}" ]; then
	_claude_repo=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR \
		@git@/bin/git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || _claude_repo=
	for _claude_dir in "$PWD/" "$_claude_repo/"; do
		case "$_claude_dir" in
		"$HOME/Developer/frontrow/"* | "$HOME/orca/workspaces/frontrow/"* | "$HOME/orca/workspaces/front-row"*)
			export CLAUDE_CONFIG_DIR="$HOME/.claude-frontrow"
			;;
		esac
	done
	unset _claude_repo _claude_dir
fi
