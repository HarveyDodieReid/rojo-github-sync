# Team Sync

Runs Rojo and keeps everyone's scripts matched through one shared git repository.
Save a script and it uploads a few seconds later; teammates receive it within
about 10 seconds, and their Rojo passes it to Studio.

## Everyone needs

- [Node.js](https://nodejs.org), [Git](https://git-scm.com/downloads) 2.38 or newer, and [Rojo](https://rojo.space/docs)
- Write access to the repository, and git signed in on their computer

## Start

First time, with the repository link:

    node team-sync.mjs https://github.com/OWNER/REPO.git

That downloads the project and starts syncing. After that, from the project folder:

    node tools/team-sync/team-sync.mjs

Then press Connect in the Rojo plugin in Studio. Ctrl+C uploads your last edits and stops.

With the [Rojo + GitHub plugin](https://github.com/HarveyDodieReid/rojo-github-sync), the command above
also gives Studio its ticks. To let the plugin do the syncing and only keep this folder
matched, without starting Rojo, use this instead:

    node tools/team-sync/team-sync.mjs --studio

It does not start Rojo. It shows who changed what and waits for `yes`, or for the Sync
button in Studio.

## Your own folder uses different paths

Download the shared project as above, and leave your own folder where it is. Then, from
the downloaded project, point at your own folder:

    node tools/team-sync/team-sync.mjs --studio --folder "/path/to/my game"

Scripts are matched by where they sit in the game (ServerScriptService > Server > Doors),
read from each folder's `default.project.json`, so both keep their own layout, in both
directions. The first time it lists every difference and waits for `github` or `folder`.
Versions of yours that get replaced are saved next to your folder first.

Scripts only. One that sits in a different place in the game counts as a different script,
and one the other project file has no place for is left alone and listed. If more than 5
scripts disappear at once it waits for you to type `delete`.

## Two people change the same lines

Edits to different scripts, or different parts of one script, combine by themselves.
If the same lines clash, sharing pauses for the person who uploaded second. They type
`mine` or `theirs`. Their work from before the choice stays on a local
`team-sync-backup/...` branch.

## Good to know

- Only files named in `default.project.json` are uploaded. Maps, models and UI built
  in Studio are not; use Roblox Team Create for those.
- Edit scripts in a code editor. Script edits made in Studio are not uploaded, and
  Rojo can overwrite them.
- Two people can press Connect in one Team Create place if both have the Rojo + GitHub plugin
  and both started Rojo through Team Sync.
- Leave Rojo's Two-Way Sync off when several people share one Team Create place.
- Every save goes to everyone, including unfinished code. Save when it runs.

## Test

    node tools/team-sync/test.mjs
    node tools/team-sync/test-folder.mjs
