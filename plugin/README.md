# Building the plugin

Needs [Rojo](https://rojo.space/docs) 7.8.1 and Git. On Windows, use Git Bash.

    ./build.sh        # downloads Rojo's source, applies rojo.patch, makes RojoGitHub.rbxm

- `src/` is the GitHub sync code.
- `rojo.patch` is every change made to Rojo's own files.
- To change Rojo's files, edit `build/rojo/plugin/src`, then run `./save-patch.sh`
  **before** `./build.sh`. The build starts again from Rojo's originals, so edits you have
  not saved into the patch are lost.

## Test

    rojo build test/test.project.json -o test.rbxl

Open `test.rbxl` in Studio and run this in the command bar:

    print(table.concat(require(game.ServerStorage.GitHubSyncTests)(game.ServerStorage.GitHubSync), "\n"))

`test/fake-github.mjs` is a local stand-in for GitHub, for trying the plugin by hand. Run
`node test/fake-github.mjs <folder>`, where the folder holds bare repositories such as
`t/game.git`. Use `http://localhost:8931/t/game` as the link and `good-token` as the token.
