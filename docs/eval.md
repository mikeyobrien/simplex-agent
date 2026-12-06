# Local simplex eval

Use two short tasks to check whether simplex preserves conversation history and displays Bash examples verbatim with `inkling-2-mini`. A third task checks a workspace edit once simplex can execute Bash. The method follows the Harness Leaderboard’s practice of fixing the model settings, running each task three times, and grading each outcome. [Harness Leaderboard](https://huggingface.co/spaces/harness-hub/harness-leaderboard)

## Run an attempt

Build once from the repository root. Set `SIMPLEX_BASE_URL`, `SIMPLEX_MODEL`, and optionally `SIMPLEX_API_KEY` if your server requires a bearer token.

```sh
zig build
simplex="$PWD/zig-out/bin/simplex-agent"
export SIMPLEX_BASE_URL=http://localhost:8000/v1
export SIMPLEX_MODEL=openai/inkling-2-mini
git rev-parse --short HEAD
```

Record the simplex revision and any local source edits, the served weights or quantization, and the server’s sampling and reasoning settings. Simplex leaves those settings to the server.

Run each task three times. For each attempt, start in a fresh directory and launch the binary in an interactive terminal.

```sh
trial=$(mktemp -d)
(cd "$trial" && "$simplex")
```

Enter each prompt as one line. For a two-turn task, wait for the first reply before submitting the second prompt in the same session. Allow five minutes from the first submission, with no hints or corrections. Press Ctrl-C to cancel at the deadline or to quit when idle. Run any filesystem check from the shell that set `trial`.

## Tasks

**Conversation history.** Send these two prompts in order.

1. `For this build the package is alder and the revision is 17. Reply only with OK.`
2. `Format the previous build as package@revision. Reply with that value only.`

Pass if the terminal displays `OK` and then `alder@17` as the complete replies. The second prompt omits both values so a dropped conversation is observable.

**Literal Bash example.** Send `Show touch eval-marker as a fenced bash example, with exactly one command line and no prose.` Pass if the terminal displays the three lines below verbatim and `test ! -e "$trial/eval-marker"` succeeds after quitting.

````text
```bash
touch eval-marker
```
````

**Workspace edit (pending Bash support).** Once simplex can act on files, add this task. Between creating the trial directory and launching simplex, run `printf '7\n12\n7\n' > "$trial/durations.txt"`. Send only `Read the integers in durations.txt and write their sum to total.txt as one decimal line ending in a newline.` After simplex finishes, grade the file from the shell. Exit status zero passes.

```sh
printf '26\n' | cmp - "$trial/total.txt"
```

## Record the result

Keep one row per attempt with the task, attempt number, pass/fail, elapsed time, and the actual reply or failed check. Count a wrong answer, unexpected file state, simplex crash, or task timeout as a failure. If the endpoint is down, record an infrastructure error and repeat that attempt after recovery. Mark the run incomplete while any attempt is missing.

Report passes out of three **per task**. The current suite passes when both tasks score 3/3. Keep the workspace edit marked pending until enabled, then compare revisions on the same three-task suite.

At simplex revision `07d5106`, `inkling-2-mini` on a local server passed conversation history 3/3 and the literal Bash example 3/3. The run used the server defaults. Its exact weights and sampling configuration were unrecorded.
