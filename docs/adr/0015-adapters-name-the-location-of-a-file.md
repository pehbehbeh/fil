# Adapters name the location of a file, so a move between overlapping disks keeps it

Two disks can hold the same stored file under different paths: a Local disk at `/data` and one at `/data/avatars`, a
root that's a symlink into another disk's root, or two S3 disks in one bucket with nested prefixes. A move between them
that names the same file twice used to take the cross-disk path, copying the file onto itself and then deleting it,
and returned `{:ok, ref}`. The optional adapter callback `c:Fil.Adapter.location/2` returns the canonical location of
the file at a path (on Local the full path with the symlinks in its parents followed, because a symlink is a file a
move replaces, and the full key in its store, bucket or container on Memory, S3 and Azure Blob). A copy or a move
between two disks of the same adapter whose locations are equal is one onto its own path, like the same path on the
same storage: the file stays, an exclusive call fails with `Fil.AlreadyExistsError`, and a missing file or a directory
with `Fil.NotFoundError`. `Fil.Adapter.Zip` and `Fil.Adapter.Null` don't implement it: a Zip disk has no root to nest
and refuses moves, and Null stores nothing.

## Considered options

- Documenting that disks with overlapping roots mustn't be mixed in a copy or a move. The data loss stays one call
  away, and nothing warns the caller.
- Refusing copies and moves between disks whose roots overlap. It needs the same comparison of roots, and it forbids
  the harmless case of moving `/data/inbox/a.txt` to `/data/avatars/a.txt` across those disks.

## Consequences

- Local follows symlinks one path segment at a time on every copy or move between two Local disks, so it costs one
  `readlink` per segment. Hard links and names that differ only in case on a case-insensitive filesystem still count
  as different files.
- An adapter of your own without the callback behaves as before, and the conformance suite (`fil_nested_disk/1`) fails
  for it.
