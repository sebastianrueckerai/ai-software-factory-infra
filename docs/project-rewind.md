# Setting a test project back in time

`scripts/project-rewind` sets one test project of the running factory back
to a past moment, so the factory's current code works on from there. It is
a tool for testing the factory. After a fault late in a long run is fixed,
the same run goes back to the moment before the fault, and no new project
has to start from nothing. Written 2026-12-24.

    scripts/project-rewind plan  whiteboard3 '2026-12-24 01:30:00+00'
    scripts/project-rewind apply whiteboard3 '2026-12-24 01:30:00+00'
    scripts/project-rewind drop

Run it where `kubectl` reaches the cluster: on the local base through
`bases/local/shell`. It needs `jq`, `python3`, `aws` and Temporal's CLI
`temporal` (the release binary of github.com/temporalio/cli) on the path.

## What it uses

Only data the factory keeps anyway:

- **The database's WAL archive.** A one-instance copy of the Postgres
  cluster (`timetravel` in `platform`) is recovered to the time beside the
  live one. Any second of the archive's 30 days works. The project's rows
  are read from the copy: the factory's own and Forgejo's.
- **Git.** Every commit a branch or a pull request pointed at is still in
  the repository, so the refs go back to the commits that Forgejo's rows
  of that time name.
- **The timelines** in the sessions bucket. They only grow, so they are
  cut at the time.

## What the verbs do

`plan` recovers the copy and rehearses both row swaps inside a transaction
that it rolls back, then lists the project's open cards at the time. It
changes nothing. `apply` does the same and then:

1. waits until no image build runs, then stops factoryd (Flux's `factory`
   Kustomization is suspended meanwhile). factoryd's stop deletes every
   build machine, and a build whose machine goes hangs until its job's
   own bound;
2. ends the project's workflows in Temporal and deletes its agent and CI
   namespaces;
3. swaps the project's rows in Forgejo's database and in the factory's, one
   transaction each;
4. sets the branches of the repository and of its forks, and the heads of
   the open pull requests, to their commits of the time;
5. cuts each card's timeline;
6. restarts the gateway and starts factoryd, whose heal pass starts a
   workflow for every card from its row and from Forgejo.

Every time stamp of the swapped rows and timelines moves forward by the
length of the rewind. A bound that had ten minutes left at the time has ten
minutes left after the rewind, so no wait is due at once.

`drop` removes the copy. Until then the same moment can be set again
without a new recovery.

Measured on the local base on 2026-12-24, project whiteboard3, 7 hours
back: recovery 4.5 minutes (one day of WAL), `plan` 3 seconds, `apply` 50
seconds, of which factoryd was away for 40. The planner's new session took
up the stored draft of the plan where the old session stood and filed the
revision 3 minutes later.

## What it does not set back

- A session's workspace. A card that was in a session starts a new one,
  from its last pushed commit.
- Money. Ledger, audit and holds are real and stay. The rows of cards made
  after the time are gone, so the project's cap counts less than was spent.
- The project's registration, image pins and builds, and its mirrors.
- A gate's artifacts in the bucket, and the timelines of cards made after
  the time.
- Times inside JSON values, commit times and the ledger's times. A
  duration that a card computes from a session's time and a ledger row's
  time can read negative after a rewind.
- CI jobs that ran at the time. Forgejo shows them as running until its
  own cleanup fails them, and the factory runs the checks again.

## Refusals

It refuses a repository of org `sf` (the factory's own), a project with a
mirror (a main set back would overwrite the mirror), a time that is not in
the past, and a project that had no card at the time. A failed swap changes
nothing in its database. The swap of Forgejo's rows runs first: if the
factory's swap then fails, run `apply` again.
