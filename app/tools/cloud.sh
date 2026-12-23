#!/bin/bash
# Free cloud Mac: copies only the app and the server of the last commit into the open repository and starts a check there.
# The main repository stays private. Usage: bash app/tools/cloud.sh ios.yml server|walks|other-walks|all   or   bash app/tools/cloud.sh iphone.yml
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
open=TryHanger/ryadom-cloud
[ -z "$(git status --porcelain -- app server .github)" ] || { echo "commit first"; exit 1; }
login=$(gh api user --jq .login); id=$(gh api user --jq .id)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
git clone -q --depth 1 "https://github.com/$open.git" "$d/r" 2>/dev/null || { git init -q -b main "$d/r"; git -C "$d/r" remote add origin "https://github.com/$open.git"; }
find "$d/r" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
git archive HEAD app server .github | tar -x -C "$d/r"
echo "Build copy of an app in development. All rights reserved, no licence is given." > "$d/r/README.md"
# nothing private may leave: values of the local secrets, own addresses, mail
if [ -f server/.env ]; then
  while IFS='=' read -r k v; do v=$(tr -d '\r"' <<<"$v"); if [ ${#v} -ge 6 ] && grep -rqF --exclude-dir=.git -- "$v" "$d/r"; then echo "secret $k is in the code"; exit 1; fi; done < <(grep -vE '^#|^\s*$' server/.env)
fi
if grep -rIlE --exclude-dir=.git "\.ts\.net|C:.Users|BEGIN [A-Z ]*PRIVATE KEY" "$d/r" | grep -v 'tools/cloud.sh$'; then echo "private address or key"; exit 1; fi
if grep -rIlF --exclude-dir=.git -- "$(git config user.email)" "$d/r"; then echo "own mail"; exit 1; fi
cd "$d/r"
git config user.name "$login"; git config user.email "$id+$login@users.noreply.github.com"
git -c core.safecrlf=false add -A
git diff --cached --quiet || git commit -qm "Build copy"
if [ "${DRY:-}" ]; then git log -1 --format='%an <%ae>'; git ls-files; exit; fi
git push -q origin main
if [ "$1" = ios.yml ]; then gh workflow run ios.yml -R $open --ref main -f part="${2:-all}"; else gh workflow run "$1" -R $open --ref main; fi
