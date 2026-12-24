# Mode Runner CLI

The macOS app includes `Contents/MacOS/mode-runner`. Run it directly or link it
into a directory on your PATH. For an app installed in Applications:

```sh
mkdir -p "$HOME/.local/bin"
ln -s "/Applications/Mode Runner.app/Contents/MacOS/mode-runner" "$HOME/.local/bin/mode-runner"
export PATH="$HOME/.local/bin:$PATH"
```

For a source checkout, build with `xcrun swift build --product mode-runner`. Find
the binary in the directory printed by `xcrun swift build --show-bin-path`.

```sh
mode-runner list --json
mode-runner start event-search mock --wait --timeout 30 --json
mode-runner status event-search --json
mode-runner logs event-search --tail 100
mode-runner restart event-search mock --wait --json
mode-runner stop event-search --json
```

Use the project and mode IDs returned by `list`. These are the YAML
`tabs[].id` and `buttons[].id` values. Command menus and seed menus are GUI
actions and are omitted from `list`.

Choose a YAML file with `--config FILE` or `MODE_RUNNER_CONFIG`. Otherwise the CLI
uses the GUI's saved selection under `~/.mode-runner`, then `config.yaml` if
present, then the first file in the GUI's configuration order. Use an explicit
path in automation that must always target the same projects.

## Lifecycle

Mode Runner keys runs by the configuration's canonical path and YAML project,
mode, and script IDs. GUI and CLI operations on the same configuration share
a filesystem lock. A detached worker supervises each configured command and
keeps its status and recent combined stdout and stderr under
`~/.mode-runner/runtime-v1`. The GUI picks up these runs and their logs while
open and when it reopens. Closing the terminal or quitting the app with
**Terminate processes** unchecked leaves the workers running.

`start` reuses scripts already running in the requested mode and starts missing
scripts. It stops unpinned processes from the project's previous mode.
`restart` replaces the requested mode's processes and also stops unpinned
processes from the previous mode. `stop` explicitly stops all recognized mode
processes in the project, including pinned processes. The commands use the
mode's `on_deactivate` policy and leave a new launch blocked if the old process
fails to stop. If a batch fails after some scripts start, those scripts stay
visible in `status` and can be stopped or completed with a later command.

An external foreground process can be adopted if its command and explicit
working directory uniquely identify a configured script. Ambiguous matches
block lifecycle commands for the affected project. Adopted processes have
no captured output or observed exit code. The CLI works with the current
user's processes.

`logs` returns the last N lines per script from the latest captured run, including
after stop or exit. The default is 100 lines. A new run replaces its script's
previous capture. Output is bounded to approximately 5 MB per script.
GUI **Clear** clears the displayed log buffer.

## Readiness

Set `ready_url` on any script with an HTTP health endpoint:

```yaml
scripts:
  - id: api
    title: Mock API
    command: npm run mock
    cwd: ~/projects/event-search
    ready_url: http://127.0.0.1:3015/health
```

For a running script, an HTTP GET returning 2xx marks it `ready`. Redirects and
unsuccessful checks leave it `pending`. Scripts without a health endpoint report
`unchecked`. The endpoint should belong to the configured service.

`--wait` succeeds when all scripts in the requested mode are running and every
configured HTTP check passes. A foreground script exiting or being stopped while
waiting fails the command. The timeout starts after the launch or restart
operation and defaults to 30 seconds. Set `--timeout SECONDS` to a number greater
than zero and at most 86400. Timing out leaves the processes available for later
inspection. Use `status` to check readiness at any time.

## Output contract

With `--json`, a successful command emits one JSON object with `version: 1` and
the `configuration` path. Failed commands emit diagnostics on stderr and leave
stdout empty. Optional fields are omitted when unavailable.

| Command | Additional fields |
| --- | --- |
| `list` | `projects`, with `id`, `title`, and `modes`. Each mode has `id`, `title`, and `scriptIDs`. |
| `start`, `restart`, `status`, `stop` | `projectID`, `activeModeIDs`, and `processes`. Start and restart include the requested `modeID`. |
| `logs` | `projectID` and `logs`. Each entry has `modeID`, `scriptID`, `captured`, and `text`. |

Each process has `modeID`, `scriptID`, `title`, `processState`, `readiness`,
`pinned`, and `ambiguous`. Its optional fields are `pid`, `exitCode`,
`signal`, `message`, `readyURL`, and `origin` (`managed` or `adopted`).
Process states are `not_running`, `starting`, `running`, `stopping`, `exited`,
`signalled`, `failed`, and `unobserved_exit`. Start and restart without
`--wait` report configured checks as `pending`. The `status` command probes
running services, even when a previous check succeeded.

| Exit code | Meaning |
| --- | --- |
| 0 | Command succeeded, including status for a stopped project |
| 2 | Invalid arguments |
| 3 | Configuration could not be loaded or a project or mode ID was unknown |
| 4 | Lifecycle or local runtime failure |
| 5 | Readiness timeout |
| 6 | Another operation held the configuration lock past the acquisition deadline |
