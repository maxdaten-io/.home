{
  perSystem =
    { pkgs, ... }:
    {
      # Which account the claude wrapper picks, per working directory.
      checks.claude-account =
        pkgs.runCommand "claude-account-tests" { nativeBuildInputs = [ pkgs.git ]; }
          ''
            mkdir home && export HOME=$(cd home && pwd -P)
            export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t
            repo() { git init -q "$1" && git -C "$1" commit -q --allow-empty -m x; }
            repo "$HOME/Developer/frontrow/app"
            repo "$HOME/Developer/mine/app"
            git -C "$HOME/Developer/frontrow/app" worktree add -q "$HOME/elsewhere/work"
            git -C "$HOME/Developer/mine/app" worktree add -q "$HOME/elsewhere/mine"
            mkdir -p "$HOME"/orca/workspaces/{frontrow/triage,front-row-ai/x,gitops/x} \
              "$HOME/elsewhere/work/sub" "$HOME/Developer/frontrow-notes"

            expect() { # expected account, directory, then env assignments
              local want=$1 dir=$2 got
              shift 2
              got=$(cd "$HOME/$dir" && env "$@" ${pkgs.bash}/bin/bash -ec \
                '. ${
                  pkgs.replaceVars ../../home/claude-code/account.sh { inherit (pkgs) git; }
                }; echo "''${CLAUDE_CONFIG_DIR:-private}"')
              [ "$got" = "$want" ] || { echo "$dir $*: got $got, want $want"; exit 1; }
            }
            work=$HOME/.claude-frontrow
            expect "$work" Developer/frontrow
            expect "$work" Developer/frontrow/app
            expect "$work" elsewhere/work
            expect "$work" elsewhere/work/sub
            expect "$work" elsewhere/work GIT_DIR="$HOME/Developer/mine/app/.git"
            expect "$work" orca/workspaces/frontrow/triage
            expect "$work" orca/workspaces/front-row-ai/x
            expect private Developer/mine/app
            expect private elsewhere/mine
            expect private orca/workspaces/gitops/x
            expect private Developer/frontrow-notes
            expect private .
            expect /preset elsewhere/work CLAUDE_CONFIG_DIR=/preset
            touch $out
          '';
    };
}
