#!/usr/bin/env bash
# timestamp.sh — proves when each published version of the site existed.
#
# Run by .github/workflows/timestamp.yml on every push to main. Three independent witnesses,
# because each fails differently:
#   freetsa.org     an RFC 3161 timestamp: freetsa signs "this file existed at time T" with its key
#   OpenTimestamps  the file's hash goes into the Bitcoin blockchain; no one has to be trusted later
#   Wayback Machine a readable copy of each changed post, for people who won't check a hash
#
# What gets stamped is a manifest: the commit, plus the sha256 of every file in content/writing/.
# So one proof covers every post as it stood at that commit, old ones included, and a single post
# can be checked on its own: hash it, find the line, verify the manifest. Proofs live on the
# `proofs` branch (checked out at $PROOFS), never on main: committing them there would re-trigger
# this workflow and clutter the history Enveloppe writes to.
#
#   timestamp.sh checkout  check out the proofs branch at $PROOFS (created on the first run)
#   timestamp.sh stamp     stamp HEAD (freetsa + OpenTimestamps), skipped if already stamped
#   timestamp.sh upgrade   complete pending OpenTimestamps proofs (final once Bitcoin confirms, ~hours)
#   timestamp.sh wayback   ask the Wayback Machine to save the posts changed since the last
#                          fully archived commit ($PROOFS/wayback-last-commit); none yet, or
#                          ALL=1 → every post, so the first run backfills
#   timestamp.sh push MSG  commit whatever changed in $PROOFS and push it to the proofs branch
set -euo pipefail

PROOFS=${PROOFS:-proofs}
SITE=https://rupel.xyz
FREETSA=https://freetsa.org

checkout() {
  # The proofs branch, as a second working tree at $PROOFS; created empty on the very first run.
  if git ls-remote --exit-code --heads origin proofs >/dev/null; then
    git fetch -q origin proofs:proofs
    git worktree add -q "$PROOFS" proofs
  else
    git worktree add -q --orphan -b proofs "$PROOFS"
  fi
}

stamp() {
  local sha dir manifest
  sha=$(git rev-parse HEAD)
  if compgen -G "$PROOFS/*-${sha:0:12}/manifest.txt" >/dev/null; then
    echo "HEAD ${sha:0:12} is already stamped."; return
  fi
  dir="$PROOFS/$(date -u +%Y-%m-%d)-${sha:0:12}"
  manifest="$dir/manifest.txt"
  mkdir -p "$dir"
  {
    echo "rupel.xyz, github.com/rupel190/rupelxyz"
    echo "commit $sha"
    echo
    git ls-files -z content/writing | sort -z | xargs -0 sha256sum
  } >"$manifest"

  # freetsa's certificates are needed to verify its timestamps later, so keep a copy with the proofs.
  mkdir -p "$PROOFS/freetsa"
  [[ -s $PROOFS/freetsa/cacert.pem ]] || curl -sSf --retry 3 "$FREETSA/files/cacert.pem" -o "$PROOFS/freetsa/cacert.pem"
  [[ -s $PROOFS/freetsa/tsa.crt ]] || curl -sSf --retry 3 "$FREETSA/files/tsa.crt" -o "$PROOFS/freetsa/tsa.crt"
  openssl ts -query -data "$manifest" -sha512 -cert -no_nonce -out "$dir/manifest.tsq"
  curl -sSf --retry 3 -H "Content-Type: application/timestamp-query" \
    --data-binary @"$dir/manifest.tsq" "$FREETSA/tsr" -o "$manifest.tsr"
  rm "$dir/manifest.tsq"
  openssl ts -verify -data "$manifest" -in "$manifest.tsr" \
    -CAfile "$PROOFS/freetsa/cacert.pem" -untrusted "$PROOFS/freetsa/tsa.crt"

  ots stamp "$manifest" # → manifest.txt.ots, pending until `upgrade` finds it in a Bitcoin block
  [[ -f $PROOFS/README.md ]] || readme >"$PROOFS/README.md"
  echo "Stamped ${sha:0:12} → $dir"
}

upgrade() {
  local f
  for f in "$PROOFS"/*/manifest.txt.ots; do
    [[ -e $f ]] || continue
    ots upgrade "$f" || true # exits non-zero while the Bitcoin block is still pending
  done
  find "$PROOFS" -name '*.ots.bak' -delete
}

wayback() {
  # The workflow waits 30 minutes before this, and a newer push cancels a run that's still
  # waiting. A cancelled run never moves the marker, so the next run's diff still covers its posts:
  # a burst of quick edits is archived once, at its final state.
  local marker="$PROOFS/wayback-last-commit" last="" files=() f slug url code saved=0
  [[ -s $marker ]] && last=$(<"$marker")
  if [[ ${ALL:-} != 1 && -n $last ]] && git cat-file -e "$last^{commit}" 2>/dev/null; then
    mapfile -t files < <(git diff --name-only --diff-filter=AM "$last" HEAD -- 'content/writing/*.md')
  else
    mapfile -t files < <(git ls-files 'content/writing/*.md')
  fi
  local urls=()
  for f in "${files[@]}"; do
    grep -qE '^draft:[[:space:]]*true' "$f" && continue
    slug=$(sed -n 's/^slug:[[:space:]]*//p' "$f" | head -1 | tr -d "\"'")
    urls+=("$SITE/writing/${slug:-$(basename "$f" .md)}")
  done
  if ((${#urls[@]} == 0)); then
    echo "No posts changed since ${last:0:12}; nothing to archive."
    git rev-parse HEAD >"$marker"
    return
  fi
  urls+=("$SITE/writing/" "$SITE/")

  for url in "${urls[@]}"; do
    if [[ -n ${ARCHIVE_KEYS:-} ]]; then # free archive.org account keys: far less likely to be refused
      code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Accept: application/json" \
        -H "Authorization: LOW $ARCHIVE_KEYS" -d "url=$url" https://web.archive.org/save || true)
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 120 "https://web.archive.org/save/$url" || true)
    fi
    echo "Wayback $code  $url"
    [[ $code == 200 ]] && saved=$((saved + 1))
    sleep 15
  done
  echo "Wayback: asked to save $saved of ${#urls[@]} pages."
  # Only a complete pass moves the marker; otherwise the next run (a publish, or the daily one)
  # retries these posts. A refusal is a warning, not a failure: the proofs are what count.
  if ((saved == ${#urls[@]})); then
    git rev-parse HEAD >"$marker"
  else
    echo "::warning title=Wayback Machine::Saved $saved of ${#urls[@]} pages; the rest are retried on the next run."
  fi
}

push() {
  local msg=${1:?commit message} try
  cd "$PROOFS"
  git add -A
  if git diff --cached --quiet; then echo "Nothing new on the proofs branch."; return; fi
  git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -q -m "$msg"
  # The stamp and wayback jobs both push here; if the other got in first, rebase onto it and retry.
  for try in 1 2 3; do
    git push -q origin HEAD:proofs && return
    git pull -q --rebase origin proofs
  done
  echo "Could not push to the proofs branch." >&2; return 1
}

readme() {
  cat <<'EOF'
# Proofs

Each folder proves that the site, as of one commit on `main`, existed by the date it was stamped.
`manifest.txt` lists the commit and the sha256 of every file in `content/writing/` at that commit.

- `manifest.txt.tsr`: an RFC 3161 timestamp from freetsa.org.
  Verify: `openssl ts -verify -data manifest.txt -in manifest.txt.tsr -CAfile ../freetsa/cacert.pem -untrusted ../freetsa/tsa.crt`
  Show the time: `openssl ts -reply -in manifest.txt.tsr -text`
- `manifest.txt.ots`: an OpenTimestamps proof, anchored in the Bitcoin blockchain.
  Verify: `ots verify manifest.txt.ots` (or drop both files on opentimestamps.org)

To prove a single post: `git show <commit>:"content/writing/<post>.md" | sha256sum`, find that hash
in the manifest, then verify the manifest as above.

Written by `.github/timestamp.sh` on `main`.
EOF
}

case ${1:-} in
  checkout | stamp | upgrade | wayback) "$1" ;;
  push) push "${2:-}" ;;
  *) echo "usage: timestamp.sh checkout|stamp|upgrade|wayback|push MSG" >&2; exit 2 ;;
esac
