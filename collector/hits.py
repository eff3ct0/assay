"""Move the hits log's complete lines into SQLite, then truncate what was imported.

Writers open the log for append and hold flock on it while writing one line. The collector reads without the lock,
commits the rows with a cursor (file identity, imported end, digest of the imported prefix), and only then takes the
lock to cut the imported bytes off in place. A crash after the commit resumes at the cursor; a crash after the cut is
recognised because the file's prefix no longer matches the digest, and the import restarts at 0.
"""

import fcntl
import glob
import hashlib
import json
import os


def complete_lines(stream, start, end):
    """The complete lines between start and end, with the offset each one ends at."""
    stream.seek(start)
    while stream.tell() < end:
        line = stream.readline(end - stream.tell())
        if not line.endswith(b"\n"):
            break
        yield line, stream.tell()


def prefix_digest(stream, end):
    digest = hashlib.sha256()
    stream.seek(0)
    left = end
    while left:
        chunk = stream.read(min(left, 1 << 20))
        if not chunk:
            break
        digest.update(chunk)
        left -= len(chunk)
    return digest.hexdigest() if left == 0 else None


def store(db, line, repos):
    """Store one line; return 1 when it is not a version 1 hit and was set aside in hit_rejects."""
    text = line.strip()
    if not text:
        return 0
    try:
        event = json.loads(text)
        if not isinstance(event, dict) or event.get("v") != 1:
            raise ValueError("not a version 1 hit")
    except ValueError:
        db.execute("INSERT INTO hit_rejects VALUES (?)", (text.decode(errors="replace"),))
        return 1
    db.execute("INSERT INTO hits VALUES (?,?)", (repos.get(event.get("repo")), text.decode()))
    return 0


def import_pending(db, log, repos):
    """Batches an earlier collector renamed aside (<log>.pending-<id>): imported once, by their receipt, then removed."""
    rejected = 0
    for name in sorted(glob.glob(glob.escape(str(log)) + ".pending-*")):
        batch = log.with_name(os.path.basename(name))
        with db:
            if db.execute("INSERT OR IGNORE INTO batches VALUES (?)", (batch.name,)).rowcount:
                for line in batch.read_bytes().splitlines():
                    rejected += store(db, line, repos)
        batch.unlink()
    return rejected


def resume_position(db, path, stream, stat):
    row = db.execute("SELECT device,inode,position,digest FROM hit_cursors WHERE path=?", (path,)).fetchone()
    if not row:
        return 0
    device, inode, position, digest = row
    if (device, inode) != (stat.st_dev, stat.st_ino) or position > stat.st_size:
        return 0
    if digest is None:
        # An append-only cursor from before truncation existed: the bytes before it were imported and never cut.
        return position
    return position if prefix_digest(stream, position) == digest else 0


def cut(stream, end):
    """Remove the first end bytes in place, under the writers' lock, keeping whatever follows them."""
    fcntl.flock(stream, fcntl.LOCK_EX)
    try:
        stream.seek(end)
        rest = stream.read()
        stream.truncate(0)
        if rest:
            os.pwrite(stream.fileno(), rest, 0)
        os.fsync(stream.fileno())
    finally:
        fcntl.flock(stream, fcntl.LOCK_UN)


def import_hits(db, log, repos):
    """Import the log's complete lines; return how many lines were set aside as not being hits."""
    rejected = import_pending(db, log, repos)
    try:
        stream = log.open("r+b")
    except FileNotFoundError:
        return rejected
    with stream:
        path = str(log.absolute())
        stat = os.fstat(stream.fileno())
        start = resume_position(db, path, stream, stat)
        end = start
        with db:
            for line, end in complete_lines(stream, start, stat.st_size):
                rejected += store(db, line, repos)
            db.execute("INSERT OR REPLACE INTO hit_cursors VALUES (?,?,?,?,?)",
                       (path, stat.st_dev, stat.st_ino, end, prefix_digest(stream, end)))
        if end:
            cut(stream, end)
        with db:
            db.execute("DELETE FROM hit_cursors WHERE path=?", (path,))
    return rejected
