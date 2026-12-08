set -euo pipefail
brew tap "$COMPILER_TAP"; D="$(brew --repository "$COMPILER_TAP")"
git -C "$D" fetch --quiet origin "$COMPILER_TAP_COMMIT"; git -C "$D" checkout --quiet --detach "$COMPILER_TAP_COMMIT"
brew trust --tap "$COMPILER_TAP"; brew install --force-bottle "$COMPILER_TAP/agent-crystal"
brew tap amberframework/amber_cli; T="$(brew --repository amberframework/amber_cli)"
git -C "$T" fetch --quiet origin 0f11fb13d9fa686e45ac775ffbb21e8a83a2e81d; git -C "$T" checkout --quiet --detach 0f11fb13d9fa686e45ac775ffbb21e8a83a2e81d
brew trust --tap amberframework/amber_cli; brew install --force-bottle amberframework/amber_cli/minecart
crystal-alpha --version
rm -rf w && mkdir -p w out && git worktree add -q --detach "$PWD/w/before" "$BEFORE" && git worktree add -q --detach "$PWD/w/after" "$AFTER"
