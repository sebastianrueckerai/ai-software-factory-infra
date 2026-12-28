# The repositories of a Forgejo dump, in a Job of namespace forgejo that
# guard.sh makes:
#   test               reads every file of the dump and says its hash and how
#                      many repositories it holds
#   unpack KEY SHA256  puts them beside the live ones, while Forgejo runs
#   swap KEY           puts them in the place of the live ones, while Forgejo is
#                      stopped
# A run that died is taken up by the next: the marker says that the unpacked
# tree is whole. The last word goes where Kubernetes shows it.
import hashlib
import json
import os
import shutil
import sys
import zipfile

ROOT = os.environ.get("GIT_ROOT") or "/data/git"
DUMP = os.environ.get("DUMP_FILE") or "/dump/forgejo-dump.zip"
MESSAGE = os.environ.get("MESSAGE") or "/dev/termination-log"
live, new, moved, dropped = (
    os.path.join(ROOT, "gitea-repositories" + s)
    for s in ("", ".new", ".moved", ".dropped")
)
MARK = ".part-guard"


def say(text, code=0):
    print(text)
    with open(MESSAGE, "w") as f:
        f.write(text)
    sys.exit(code)


def sha256():
    with open(DUMP, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def marked(tree, key):
    try:
        with open(os.path.join(tree, MARK)) as f:
            return f.read() == key
    except FileNotFoundError:
        return False


def files(z):
    """the dump's files under repos/, by their path below it"""
    for m in z.infolist():
        top, _, rest = m.filename.partition("/")
        if top == "repos" and rest:
            yield m, rest


def test():
    with zipfile.ZipFile(DUMP) as z:
        torn = z.testzip()
        if torn:
            say(f"{torn} does not read", 1)
        heads = [
            m
            for m, rest in files(z)
            if rest.endswith(".git/HEAD") and z.read(m).strip()
        ]
    if not heads:
        say("the dump holds no repository", 1)
    say(json.dumps({"sha256": sha256(), "repositories": len(heads)}))


def unpack(key, wanted):
    if marked(new, key):
        say("the repositories of this backup are unpacked already")
    if sha256() != wanted:
        say("the dump is not the one that the backup read", 1)
    shutil.rmtree(new, ignore_errors=True)
    with zipfile.ZipFile(DUMP) as z:
        size = sum(m.file_size for m, _ in files(z))
        free = shutil.disk_usage(ROOT).free
        # half as much again: a small file takes a whole block
        if free < size * 3 // 2:
            say(f"Forgejo's volume has {free} bytes free for {size} of files", 1)
        for m, rest in files(z):
            m.filename = rest
            # extract checks each file's CRC and drops the mode, which a hook needs
            path = z.extract(m, new)
            mode = m.external_attr >> 16 & 0o777
            if mode and not m.is_dir():
                os.chmod(path, mode)
    os.sync()
    with open(os.path.join(new, MARK), "w") as f:
        f.write(key)
    say("the repositories of the backup are unpacked")


def swap(key):
    if marked(live, key):
        say("the repositories of this backup are in place already")
    if not marked(new, key):
        say("no unpacked repositories of this backup: nothing was changed", 1)
    shutil.rmtree(dropped, ignore_errors=True)
    if os.path.exists(os.path.join(live, MARK)):
        # an earlier try's, so moved holds the ones of the new version
        os.rename(live, dropped)
    elif os.path.isdir(live):
        shutil.rmtree(moved, ignore_errors=True)
        os.rename(live, moved)
    os.rename(new, live)
    shutil.rmtree(dropped, ignore_errors=True)
    say("the repositories of the backup are in place")


command, *rest = sys.argv[1:]
if any(not a for a in rest):
    say("an argument is empty: nothing was done", 1)
try:
    {"test": test, "unpack": unpack, "swap": swap}[command](*rest)
except (OSError, zipfile.BadZipFile) as e:
    say(f"{type(e).__name__}: {e}"[:300], 1)
