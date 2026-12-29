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
