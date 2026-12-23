# 0035: Metadata is changed a part at a time, by name

Status: accepted and implemented. It adds to
[0028](0028-one-replacement-and-native-controls.md), where a document was only
replaced whole, and is not v2's API, by the owner, 23 December 2026.

## Decisions

**Two verbs and a path, not a call for each kind of object.** `set` puts a part
where its path says and `remove` takes it away. A path goes down by key, and in a
list by the member's name: the names `pg-gql plan` prints. Every part of the
metadata can be changed this way, those added later too, with nothing to write
for each. v2 has calls of its own for each kind.

**The result is one document.** It is compiled and activated as a whole one is,
so a change can do nothing that replacing the document could not, and is
refused for the same reasons. All changes of a request are made or none.

**A change is made to a revision that it names.** The revision's own document is
the base, so repeating a request after a lost answer finds it made, and two
writers cannot undo each other's work unseen.

**A check is the same request to another path.** It answers with the revision
that would follow, the roles whose schema or rules would differ and the
`/api/v1/` operations that would break.

## Limits

Nothing is removed along with what it depends on: removing a table that a role
still reads is refused, and the request has to remove both. Members of lists
without names (`allowlist`, `routing`) are set as the whole list.
