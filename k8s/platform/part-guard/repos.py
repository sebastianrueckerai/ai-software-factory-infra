# Puts the repositories of a Forgejo dump in the place of those on Forgejo's
# volume while Forgejo is stopped. guard.sh runs it in a Job of namespace
# forgejo with the restore's key. A run that died is taken up by the next: the
# marker says that the unpacked tree is whole.
import os
import shutil
import sys
import zipfile

ROOT = os.environ.get("GIT_ROOT", "/data/git")
DUMP = os.environ.get("DUMP_FILE", "/dump/forgejo-dump.zip")
key = sys.argv[1]
live, new, moved = (
    os.path.join(ROOT, "gitea-repositories" + s) for s in ("", ".new", ".moved")
)
MARK = ".part-guard"


def marked(tree):
    try:
        with open(os.path.join(tree, MARK)) as f:
            return f.read() == key
    except FileNotFoundError:
        return False


if marked(live):
    print("the repositories of this backup are in place already")
    sys.exit()
if not marked(new):
    shutil.rmtree(new, ignore_errors=True)
    count = 0
    with zipfile.ZipFile(DUMP) as z:
        for m in z.infolist():
            top, _, rest = m.filename.partition("/")
            if top != "repos" or not rest:
                continue
            m.filename = rest
            # extract checks each file's CRC and drops the mode, which a hook needs
            path = z.extract(m, new)
            mode = m.external_attr >> 16 & 0o777
            if mode and not m.is_dir():
                os.chmod(path, mode)
            count += rest.endswith(".git/HEAD")
    if not count:
        sys.exit("the dump holds no repository: nothing was changed")
    print(count, "repositories unpacked")
    with open(os.path.join(new, MARK), "w") as f:
        f.write(key)
if os.path.isdir(live):
    shutil.rmtree(moved, ignore_errors=True)
    os.rename(live, moved)
os.rename(new, live)
print("the repositories of the backup are in place")
