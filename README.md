# Rojo + GitHub Sync

An unofficial, remastered version of the [Rojo](https://github.com/rojo-rbx/rojo) Studio
plugin. Save a script once and it goes to **Roblox Studio and GitHub**, and you can
watch each script get its tick.

**[Download the latest release](https://github.com/HarveyDodieReid/rojo-github-sync/releases/latest)**

| Uploading | On GitHub |
| --- | --- |
| ![Three changed scripts with loading circles](docs/changes-syncing.png) | ![The same scripts with green ticks](docs/changes-synced.png) |

> This is a modified copy of Rojo 7.8.1. It is not made, checked or supported by the Rojo
> team. If something breaks here, please report it here and not to them.

## Why I made this

I write my game's code on my computer, and I wanted one save to do two things: update
Studio straight away, the way Rojo normally does, and update GitHub too.

My first version could do one or the other. With GitHub sync on, Rojo's Connect button
was blocked, so my local edits had no quick way into Studio. This version lets both run
together.

I also wanted to *see* it working. Rojo's connected page told me when the last change
arrived, but not whether it was safely on GitHub. Now it does, for every script.

## Features

- **One save, two places.** Edits in your code editor go to Studio through Rojo and to
  GitHub a few seconds later.
- **Live status.** A GitHub icon beside "7 seconds ago" shows a loading circle, then a tick.
- **A changes window.** Click that time to see the folders and the scripts that changed,
  each with its own loading circle or tick.
- **A GitHub button while connected**, next to Settings and Disconnect.
- **Works without Rojo running too.** Connect Studio directly to a repository and script
  edits sync both ways, with nothing to install except the plugin.
- **Built for teams.** In that mode, when a teammate changes scripts, a card shows their Roblox
  avatar and the files, and waits for you to press Sync.
- **Combines edits.** Changes to different parts of the same script merge by themselves. If
  you both changed the same lines, it asks which to keep and saves the other version.
- **Careful with deletions.** When Studio syncs directly, more than 5 deletions at once wait for a yes.
- **Different folder layouts.** A teammate can keep their own folder structure; scripts are
  matched by where they sit in the game.
- **Everything Rojo does.** `rojo serve` and Connect still work as before.

![The connected page, with the GitHub button and a tick](docs/connected-synced.png)

## Install the plugin

1. Download `RojoGitHub.rbxm` from the
   [latest release](https://github.com/HarveyDodieReid/rojo-github-sync/releases/latest).
2. Remove the normal Rojo plugin, or you will see two: `rojo plugin uninstall`, or remove it
   in Studio under **Plugins > Manage Plugins**.
3. In Studio, open **Plugins > Plugins Folder** and put the file in there.
4. Restart Studio.

## Set it up

### 1. Connect Studio to GitHub

1. Make a new, **empty**, private repository on GitHub.
2. Make a token. If you own the repository, use a
   [fine-grained token](https://github.com/settings/personal-access-tokens/new) for only that
   repository, with **Contents: Read and write**. A collaborator on someone's personal
   repository needs a [classic token](https://github.com/settings/tokens/new) with **repo** ticked.
3. In Studio, open **Rojo > GitHub**, paste the repository link and token, and press Connect.
4. It lists what it would change and waits for your yes. An empty repository is then filled
   with your game's scripts and a `default.project.json`.

If you only edit scripts in Studio, you are finished.

### 2. Work in a code editor as well

You need [Node.js](https://nodejs.org), [Git](https://git-scm.com/downloads) 2.38 or newer
(signed in to GitHub), and [Rojo](https://rojo.space/docs) 7.8.1.

1. Download your repository: `git clone https://github.com/YOU/YOUR-GAME.git`
2. Download `project-kit.zip` from the release and unzip its contents into that folder, next to
   `default.project.json`.
3. Double-click **Start Rojo + GitHub** (`.command` on Mac, `.bat` on Windows) and leave the
   window open. If a Mac refuses to open it, run `node tools/team-sync/team-sync.mjs --yes` in
   that folder instead.
4. In Studio, open the Rojo plugin, check the address is `localhost` and `34872`, and press
   Connect.

Now edit and save. The starter uploads without asking, including any changes already in the
folder. To be asked first, run the command above without `--yes`.

Already have a Rojo project on GitHub? Start at step 2.

## Working as a team

Two or more people can work on the same game, and everyone ends up with the same scripts.
Say Alex and Sam both use the plugin, connected to the same repository:

1. Alex edits a script. About 3 seconds after Alex stops typing, it uploads to GitHub.
2. Sam's plugin looks at GitHub every 6 seconds, so it notices soon after.
3. A card appears in Sam's Studio with Alex's Roblox avatar and the scripts that changed.
4. Sam presses **Sync** and the changes go into Sam's Studio. The card ticks off each place as
   they arrive. **Always sync** stops it asking until Studio closes.

It works the same the other way round.

| How you work | What happens |
| --- | --- |
| **Together in one Team Create place** | Roblox already shows you each other's edits. The plugin uploads them to GitHub, and having it open on both computers does not cause clashes. |
| **In separate copies of the place** | Changes travel through GitHub, and the card asks before they go into your Studio. If the project file lists `servePlaceIds`, add each copy's place ID. |
| **In a code editor, with Start Rojo + GitHub** | Teammates' changes come into your folder within about 10 seconds, **without asking**, and Rojo passes them to Studio. |

**Two people can be connected to Rojo in the same Team Create place.** Ordinary Rojo allows
one at a time ("user is already syncing"). Here, both can connect as long as each has this plugin
and runs **Start Rojo + GitHub**. If your folder is missing a teammate's newest scripts, or either of
you runs plain `rojo serve`, the second person is told why and what to do, because connecting then
could put old scripts over the other person's work.

You can mix these: one person can write in VS Code while another edits in Studio.

**If you both edit the same script**, changes to different parts are combined. If you changed the
same lines, the second person is asked which version to keep, and the other one can
still be found in the repository's history or on a backup branch.

**To add someone**, invite them as a collaborator on the GitHub repository. They install the plugin
and connect with their own token. Never share yours.

Only scripts travel this way. Parts, models and UI need Team Create.

## How it works

```mermaid
flowchart LR
    A[Your code editor] -->|save| B[Project folder]
    B -->|Rojo| C[Roblox Studio]
    B <-->|Team Sync, using git| D[GitHub]
    D -.->|which scripts have arrived| C
```

There are two parts.

**The plugin** is Rojo's own Studio plugin plus the GitHub pages. On its own, it talks to
GitHub's API from Studio. For each script it remembers the last version both sides agreed
on. That is how it knows who changed what, and when two edits can be combined.

**Team Sync** is a small Node program with no packages to install. It starts `rojo serve`,
watches the folder, and commits, pulls and pushes with your normal git login. It waits for
3 seconds without edits before uploading, and checks for teammates' changes every 10 seconds.

When you press Connect, the folder is in charge, so the plugin stops its own uploads and Team
Sync takes over. That way the two never upload the same edit twice. The plugin asks Team Sync,
on your computer only, which scripts GitHub does not have yet. **A tick means that
script in your folder matches GitHub**, not just that an upload was started.

| Mark | Meaning |
| --- | --- |
| Loading circle | Saved, and on its way to GitHub |
| Green tick | On GitHub |
| `!` | Not uploading. Team Sync is closed, offline, or needs a choice from you |

More detail: [Team Sync](project-kit/tools/team-sync/README.md) and
[building the plugin](plugin/README.md).

## Good to know

- **Scripts only.** Parts, models and UI built in Studio are not uploaded. Use Team Create for those.
- **Your token is saved unencrypted** in Studio's plugin settings on your computer. Limit it to
  one repository where you can, and never share it.
- While Rojo is connected, edit in your code editor. Script edits made in Studio wait until you
  disconnect, and Rojo can overwrite them.
- Every save is shared with your team, including unfinished code.
- Stop Team Sync with Ctrl+C so your last edits upload first. If you just close the window, they
  upload the next time you start it.
- A script's Enabled setting is not carried over. Scripts with a RunContext of Client or Server are
  skipped, unless your project sets `emitLegacyScripts` to false.
- When Studio syncs directly, `globIgnorePaths` and nested project files are not read.
- It has been used by hand on a Mac. Team Sync's automated tests also run on Windows and Linux, but the
  Windows starter and plugin have not been tried by hand there yet, so reports are welcome.

## Help out

Issues and pull requests are welcome. Please say which system you are on and paste any message
from Studio's Output or the Team Sync window. Remove your token first if it appears anywhere.

## Credits and licence

- [Rojo](https://github.com/rojo-rbx/rojo) and its contributors made the plugin this is built on.
  If you find this useful, go and star theirs.
- The GitHub icon is from [Octicons](https://github.com/primer/octicons).
- Built with help from Claude.

Released under the [Mozilla Public License 2.0](LICENSE), the same as Rojo. The built plugin also
contains [other open source work](THIRD_PARTY_LICENSES.txt). Not affiliated with Rojo,
Roblox or GitHub.
