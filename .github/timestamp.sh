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
#   timestamp.sh stamp     stamp HEAD (freetsa + OpenTimestamps), skipped if already stamped
#   timestamp.sh upgrade   complete pending OpenTimestamps proofs (final once Bitcoin confirms, ~hours)
#   timestamp.sh wayback   ask the Wayback Machine to save the posts changed since $BEFORE
#                          ($BEFORE empty or unknown → every post: the first run backfills)
set -euo pipefail

PROOFS=${PROOFS:-proofs}
SITE=https://rupel.xyz
FREETSA=https://freetsa.org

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
  local files=() f slug url saved=0
  if [[ -n ${BEFORE:-} ]] && git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
    mapfile -t files < <(git diff --name-only --diff-filter=AM "$BEFORE" HEAD -- 'content/writing/*.md')
  else
    mapfile -t files < <(git ls-files 'content/writing/*.md')
  fi
  local urls=()
  for f in "${files[@]}"; do
    grep -qE '^draft:[[:space:]]*true' "$f" && continue
    slug=$(sed -n 's/^slug:[[:space:]]*//p' "$f" | head -1 | tr -d "\"'")
    urls+=("$SITE/writing/${slug:-$(basename "$f" .md)}")
  done
  if ((${#urls[@]} == 0)); then echo "No posts changed; nothing to archive."; return; fi
  urls+=("$SITE/writing/" "$SITE/")

  # Cloudflare builds the same push; give it time, so the archive doesn't catch the old page.
  sleep "${WAYBACK_DELAY:-300}"
  for url in "${urls[@]}"; do
    local code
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
  stamp | upgrade | wayback) "$1" ;;
  *) echo "usage: timestamp.sh stamp|upgrade|wayback" >&2; exit 2 ;;
esac
