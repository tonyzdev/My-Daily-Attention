#!/bin/zsh
# Install the coding-agent skills in this folder by symlinking them into the agent's skills directory,
# so a `git pull` keeps them current.
#   agent-skills/install.sh                 → ~/.claude/skills (Claude Code)
#   agent-skills/install.sh ~/.other/skills → any agent that reads SKILL.md folders
set -e
src="${0:A:h}"
dest="${1:-$HOME/.claude/skills}"
mkdir -p "$dest"
for d in "$src"/*/(N); do
  name="${d:t}"; d="${d%/}"
  [[ -f "$d/SKILL.md" ]] || continue
  chmod +x "$d"/*.sh(N)
  target="$dest/$name"
  if [[ -L "$target" ]]; then rm "$target"
  elif [[ -e "$target" ]]; then mv "$target" "$target.bak.$(date +%Y%m%d%H%M%S)"; echo "existing $target moved aside"
  fi
  ln -s "$d" "$target"
  echo "installed $name → $target"
done
