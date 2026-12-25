#!/usr/bin/env bash
# Back up the running ExcaliDash database into this repo, then commit and push.
#
#   ./backup.sh            snapshot, compress, commit "Backup YYYY-MM-DD", push
#   ./backup.sh --no-push  same, but leave the commit local
#
# Run from Git Bash. Writes excalidash.db.gz (the SQLite file) and
# excalidash.sql.gz (a plain SQL dump). Restore:
#   gunzip -k excalidash.db.gz   -> copy to /app/prisma/dev.db in the backend volume
#   gunzip -c excalidash.sql.gz | sqlite3 new.db
set -euo pipefail

repo="$(cd "$(dirname "$0")" && pwd)"
container="excalidash-backend"
push=1
[ "${1:-}" = "--no-push" ] && push=0

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. Consistent online snapshot (VACUUM INTO works while the app is running).
docker exec "$container" node -e "
const {DatabaseSync}=require('node:sqlite');const fs=require('fs');
const out='/tmp/excalidash-snapshot.db';
try{fs.unlinkSync(out)}catch{}
const db=new DatabaseSync('/app/prisma/dev.db',{readOnly:true});
db.exec(\"VACUUM INTO '\"+out+\"'\");db.close();
" 2> >(grep -vi experimental >&2)
MSYS_NO_PATHCONV=1 docker cp "$container:/tmp/excalidash-snapshot.db" "$(cygpath -m "$tmp")/snapshot.db"
docker exec "$container" rm -f /tmp/excalidash-snapshot.db

# 2. Check it, then write both gzip files. mtime=0 keeps identical data byte-identical.
python -I - "$(cygpath -m "$tmp")/snapshot.db" "$(cygpath -m "$repo")" <<'EOF'
import gzip, io, os, shutil, sqlite3, sys
src, repo = sys.argv[1], sys.argv[2]
c = sqlite3.connect(f"file:{src}?mode=ro", uri=True)
ok = c.execute("PRAGMA integrity_check").fetchone()[0]
if ok != "ok":
    sys.exit(f"integrity_check failed: {ok}")
counts = {t: c.execute(f'select count(*) from "{t}"').fetchone()[0] for t in ("User", "Collection", "Drawing")}

def gz(name):
    raw = open(os.path.join(repo, name + ".tmp"), "wb")
    return raw, gzip.GzipFile(filename=name.removesuffix(".gz"), mode="wb", fileobj=raw, mtime=0, compresslevel=9)

raw, z = gz("excalidash.db.gz")
with open(src, "rb") as f:
    shutil.copyfileobj(f, z)
z.close(); raw.close()

raw, z = gz("excalidash.sql.gz")
t = io.TextIOWrapper(z, encoding="utf-8", newline="\n")
t.write("PRAGMA foreign_keys=OFF;\n")
for line in c.iterdump():
    t.write(line + "\n")
t.close(); raw.close()
c.close()

for name in ("excalidash.db.gz", "excalidash.sql.gz"):
    os.replace(os.path.join(repo, name + ".tmp"), os.path.join(repo, name))
    print(f"{name}: {os.path.getsize(os.path.join(repo, name)) / 1e6:.1f} MB")
print("integrity ok;", ", ".join(f"{k} {v}" for k, v in counts.items()))
EOF

# 3. Commit and push (only if something changed).
cd "$repo"
git add excalidash.db.gz excalidash.sql.gz
if git diff --cached --quiet; then
  echo "No changes since the last backup."
  exit 0
fi
git commit -q -m "Backup $(date +%F)"
git log -1 --format='%h %an %s'
if [ "$push" = 1 ]; then
  git push -q origin HEAD
  echo "Pushed to $(git remote get-url origin)"
fi
