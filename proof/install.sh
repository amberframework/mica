set -euo pipefail
brew tap "$COMPILER_TAP"; D="$(brew --repository "$COMPILER_TAP")"
git -C "$D" fetch --quiet origin "$COMPILER_TAP_COMMIT"; git -C "$D" checkout --quiet --detach "$COMPILER_TAP_COMMIT"
brew trust --tap "$COMPILER_TAP"; brew install --force-bottle "$COMPILER_TAP/agent-crystal"
brew tap amberframework/amber_cli; T="$(brew --repository amberframework/amber_cli)"
git -C "$T" fetch --quiet origin 049471b65156b44cc92b864d4e9d767ebf26fed9; git -C "$T" checkout --quiet --detach 049471b65156b44cc92b864d4e9d767ebf26fed9
brew trust --tap amberframework/amber_cli; brew install --force-bottle amberframework/amber_cli/minecart
crystal-alpha --version
rm -rf w && mkdir -p w out && git worktree add -q --detach "$PWD/w/before" "$BEFORE" && git worktree add -q --detach "$PWD/w/after" "$AFTER"
