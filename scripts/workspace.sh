#!/usr/bin/env bash
# Clone any missing GPU Cloud repo next to this one, then write ../go.work
# so the Go repos build against each other's local code (spec 11 §4).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
parent="$(dirname "$here")"
owner="${GPUCLOUD_GITHUB_OWNER:-jxdn}"

repos=(gpucloud-api gpucloud-hub gpucloud-agent gpucloud-cli gpucloud-portal gpucloud-platform)
go_repos=(gpucloud-api gpucloud-hub gpucloud-agent gpucloud-cli)

for repo in "${repos[@]}"; do
  if [ -d "$parent/$repo/.git" ]; then
    echo "ok     $repo"
  else
    echo "clone  $repo"
    git clone --quiet "https://github.com/$owner/$repo.git" "$parent/$repo"
  fi
done

cd "$parent"
rm -f go.work go.work.sum
go work init
for repo in "${go_repos[@]}"; do
  go work use "./$repo"
done
echo "wrote $parent/go.work"
