# Remote MicroVM workspace

A workspace can bind its files and shell to a remote Linux MicroVM. The phone keeps the conversation, model access, and UI. The MicroVM provides the file backend and terminal, with its workspace directory backed by S3 Files so files survive session restarts.

## Architecture

```
Flutter app
  ├─ WorkspaceToolsService (remote file/shell routing)
  ├─ RemoteFileBrowser / terminal / link resolver
  ├─ RemoteWorkspaceProvider
  │    ├─ MicroVmControlClient ──HTTPS──> Control Lambda (Function URL)
  │    └─ MicroVmWorkspaceClient ───────> MicroVM data endpoint (proxy auth)
  └─ local files: sessions, /skills, external mounts
```

### Control Lambda

`remote/control/lambda_function.py` is a bearer-protected Lambda Function URL.

- One DynamoDB item per workspace (`workspace#<workspace_id>`).
- `POST /session` creates or reuses a MicroVM. A conditional DynamoDB write serializes concurrent creation for one workspace. The start lock records the MicroVM ID as soon as it exists, waits up to 110 seconds for `RUNNING`, and expires after 210 seconds; the Lambda timeout is 180 seconds. `RunMicrovm` uses the claim ID as its `clientToken` so retries are idempotent.
- A one-minute EventBridge schedule invokes the control Lambda with an internal sweep event. The sweep finishes expired `STOPPING` records, recovers stale `STARTING` claims through the same `clientToken`, terminates orphaned MicroVMs, and removes expired active records.
- `GET /session?workspace_id=...` reports session state and expiry. A transient status-read failure returns `503 session_status_unavailable` without deleting the session record.
- `POST /session/stop` marks an active session `STOPPING` and only calls `TerminateMicrovm` after the 75-second S3 Files export grace period. Stop requests during `STARTING` set a cancellation flag; the starter terminates its MicroVM instead of activating the session. `GET /session` also finishes an expired `STOPPING` cleanup, and stop is idempotent.
- Start failures, cancellation, timeouts, and token-mint failures terminate the freshly created MicroVM and clear the start claim. Ambiguous failures, including a lost `RunMicrovm` response or an exhausted timeout, keep the claim so the sweep can recover the MicroVM idempotently; a failed termination also keeps the claim for retry.
- Defaults: maximum lifetime 8 hours, idle timeout 15 minutes, suspended timeout 15 minutes, start wait 110 seconds, start lock 210 seconds, export grace 75 seconds. These are environment-configurable.
- The `run` lifecycle hook receives `workspace_id`, `purpose`, and a timestamp.
- Authentication is still a shared bearer token in the Function URL. Per-device enrollment is not implemented.

### Go agent

`remote/agent/` is a static Go binary (`CGO_ENABLED=0`, `linux/amd64`).

- Data plane listens on `:8080`. Lifecycle hooks listen on `:9000` under `/aws/lambda-microvms/runtime/v1`.
- Production mounts S3 Files at `/s3files`, links `/workspace` to `/s3files/workspaces/<workspace_id>`, and links `/chat` to `/workspace/.kelivo/chat`. Requests carrying `X-Kelivo-Chat-Scope` map model `/chat` to `/workspace/.kelivo/chat/<conversation-session-id>` so conversations cannot see each other's attachments or outputs.
- The resolver evaluates symlinks, resolves the deepest existing parent for new paths, rejects escapes outside allowed roots, and protects the roots from rename, delete, and overwrite. Traversal handlers (`list`, `glob`, `grep`, copy, and zip) skip symlinks whose targets leave the active allowed root; glob also avoids symlinked directories. The internal `/workspace/.kelivo` storage directory is rejected by path resolution and hidden from `/workspace` list, glob, grep, copy, and zip traversal. Scoped `/chat` traversal is limited to the active conversation root, so its files remain browsable while symlinks to other conversations are excluded.
- Model path zones are `/workspace`, `/chat`, and `/tmp`. `/skills` and external mounts stay on the device and are not exposed by the remote agent.
- Rename, move, and zip reject existing destinations with `409 already_exists`; copy and zip reject destinations inside the source folder with `400`. Model-visible paths stay `/chat/...` when chat scoping is used.
- Maximum request body: 128 MiB. Limits: grep file size 8 MiB, grep results 500, glob results 2000, grep line 1 MiB.
- Writes and zip output are staged in a temporary file and atomically renamed.

#### HTTP file API

| Method | Path | Purpose |
|---|---|---|
| GET | `/health` | Health and version |
| GET | `/files/stat` | Stat one path |
| GET | `/files/list` | List one directory |
| GET | `/files/read` | Ranged raw bytes (`offset`, `limit`) |
| POST | `/files/write` | Raw body write; optional append |
| POST | `/files/mkdir` | Create directory |
| POST | `/files/rename` | Rename or move |
| POST | `/files/delete` | Delete file or directory |
| POST | `/files/copy` | Recursive copy; preserves symlinks |
| POST | `/files/glob` | Glob files under a root |
| POST | `/files/grep` | Regex search with optional glob filter |
| POST | `/files/zip` | Zip a path |

There is no remote `edit_file` endpoint. The app reads the file, applies its exact/trimmed/anchored edit matcher locally, and writes the result back.

#### Streams

- `WS /exec`: first JSON frame is `start` with `command`, `cwd`, optional `env`, `timeout_seconds`, and `keep_stdin_open`. Later frames can send base64 `stdin`, `stdin_close` to close standard input, or `cancel`. Server frames carry separate stdout/stderr, then `exit` with code, timeout/cancel flags, and duration. Commands run through `/bin/bash -lc` in their own process group. Socket closure kills the process group. Timeout is capped at one hour; zero disables the timer.
- `WS /pty`: `/bin/bash -l` with query `cwd`, `cols`, `rows`, and base64url JSON environment. Binary output frames plus JSON resize frames are supported. Closing the socket kills the shell. Reattachment after disconnect is not implemented.

### Image

`remote/image/Dockerfile` extends `public.ecr.aws/lambda/microvms:al2023-minimal` with Go 1.26, Git, build tools, Java 17, Python/botocore, EFS Utils, and Android command-line tools (`platform-tools`, `platforms;android-35`, `build-tools;35.0.0`).

The Android SDK tools are x86_64-only. The image does not include an Android emulator or local ARM64 helper binaries.

### Flutter client

`lib/core/services/remote_workspace/` contains:

- `MicroVmControlClient`: session start/status/stop.
- `MicroVmWorkspaceClient`: lazily starts or reuses a session, caches endpoint and token, refreshes credentials after 45 minutes (pilot tokens lasted 60 minutes), retries retryable requests, and implements all data-plane calls including WebSocket exec and PTY.
- `MicroVmRuntime`: implements the app's shell and PTY runtime contract.
- Models and `RemoteWorkspaceException`.

`RemoteWorkspaceProvider` persists the device-wide control URL in `BusinessPreferences` and the bearer token in `FlutterSecureStorage`. It requires HTTPS except localhost, `127.0.0.1`, and `10.0.2.2`. It caches one client and runtime per remote workspace ID and optional conversation chat scope, and disposes them when the connection changes. `MicroVmControlClient.stopSession` polls until the control plane has finished the export grace period and terminated the session.

A `Workspace` stores an optional `remoteWorkspaceId`. `WorkspaceRuntimeProvider.runtimeFor(workspace)` selects the remote runtime; local workspaces keep the existing runtime.

#### Tool routing

`WorkspaceToolsService` routes these tools to the remote agent when the resolved path is under `/workspace`, `/chat`, or `/tmp`:

`read_file`, `view_image`, `write_file`, `edit_file`, `list_dir`, `glob`, `grep`, and shell commands.

- `/skills` and external mounts stay local, including when the current cwd or a relative path resolves to them.
- Relative paths normalize against the session cwd. A remote session uses `/workspace`.
- Each conversation uses its own chat scope; attachments, outputs, shell cwd under `/chat`, and remote chat file links do not bleed across conversations.
- Remote reads probe the first 8 KiB for binary data, read images fully for snapshots, and use ranged reads to collect enough text bytes for the requested line page. Page size stays 32 KiB of UTF-8-safe output.
- Remote `edit_file` applies the normal local matcher and unified diff calculation before writing back.
- Shell sync uploads local session files except `outputs/` before a remote command, capped at 200 files per run. Targeted reads of local `/chat/...` attachments upload a missing file.
- After a remote shell command, `/chat/outputs` files are mirrored back to the local session directory, capped at 200 files per run.
- Remote `/tmp` files have no persistent `kelivo://` link.

#### Links and Files UI

`FileLinkResolver` resolves remote workspace links on demand. Directories map to a local cache directory. Files download to `AppData/cache/remote_workspaces/<workspace_id>/workspace/...` and reuse a cache entry when it is at least as new as the remote file. Missing chat attachments or outputs download into the normal local session directory.

The workspace Files page routes remote workspaces to `RemoteFileBrowser`. It supports refresh, hidden entries, upload, new folder, new text file, preview (read-only local cache), rename, delete, duplicate, copy to another folder, move, zip, path copy, and glob search. Folder move/copy pickers exclude the source subtree. Rename, move, and zip refuse to overwrite an existing destination and surface the server conflict. Desktop and mobile use separate page wrappers.

Workspace settings expose a remote workspace ID and a remote server dialog for the control URL, token, session status, and start/stop actions. Deleting a remote workspace attempts to stop its session; it does not delete remote S3 files.

#### Terminal

`openTerminal` and the workspace terminal UI resolve the runtime for the selected workspace. Remote terminals use `MicroVmRuntime.openPty`. The local host directory passed to the terminal manager is only a cache path for remote workspaces; the agent receives model paths.

## Deployment

Prerequisites: AWS credentials with administrator access in the target account, Python 3 with boto3 and botocore support for Lambda MicroVMs, and Docker for the optional local build script.

Defaults:

- Account `806169617306`
- Region `ap-southeast-1`
- AWS profile `gxnu-sandbox-admin`

Override them with `REMOTE_AWS_ACCOUNT`, `REMOTE_AWS_REGION`, and `AWS_PROFILE`.

### 1. Provision base resources

```
python3 remote/deploy/setup_base.py
```

This creates or reuses:

- S3 Files file system and mount target
- S3 bucket for build artifacts and workspace storage
- DynamoDB session table
- IAM role for the control Lambda and MicroVM image
- Control Lambda and its Function URL

It compiles the Go agent, packages the image context, uploads it to S3, and calls `CreateMicroVmImage`. It writes `remote/deploy/.state/state.json`. The state directory is ignored by Git.

Optional environment variables:

- `BUDGET_EMAIL` creates an AWS Budget guardrail. The current budget filter is not a reliable attribution of MicroVM compute spend.
- `REMOTE_PREFIX` changes resource name prefixes.
- `REMOTE_MIN_MEMORY_MB` changes the minimum memory (default 4096).
- `REMOTE_IMAGE_MIN_MEMORY_MB` and image build timeouts are read where supported by the script.

### 2. Build or rebuild the image

```
python3 remote/deploy/build_image.py --wait
```

The default run reuses an active image version. After changing the agent or Dockerfile, create a new image version and wait:

```
python3 remote/deploy/build_image.py --rebuild --wait
```

The script compiles the Go agent, packages the current agent binary plus Dockerfile, uploads the artifact to S3, updates the MicroVM image, and records `image_version` in state. Image builds take about five to eight minutes; CloudWatch logs are in `/aws/lambda-microvms/<prefix>`.

### 3. Deploy or update the control Lambda

```
python3 remote/deploy/deploy_control.py
```

This packages `remote/control/lambda_function.py`, updates the Function URL configuration, and creates or updates the EventBridge sweep rule.

### 4. Tear down

```
python3 remote/deploy/cleanup.py
```

Cleanup deletes all resources whose names match the configured prefix, including S3 Files data and the DynamoDB table. The workspace contents in S3 Files are deleted.

## App configuration

1. Open workspace settings.
2. Enter the remote workspace ID (the same workspace ID used in S3 Files). IDs must match `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`.
3. Open **Remote server settings**, enter the control endpoint URL and bearer token, and save.
4. Use **Start session** or simply open Files or the terminal; the first request starts or resumes the session.

The control endpoint URL must be HTTPS, except for local development on localhost, `127.0.0.1`, or `10.0.2.2`.

## Tests and verification

Agent tests:

```
cd remote/agent
gofmt -w .
go test ./...
```

Python syntax checks and control tests:

```
python3 -m py_compile remote/control/lambda_function.py remote/deploy/*.py
python3 -m pytest remote/control/test_lambda_function.py
```

Flutter checks:

```
dart format <changed files>
flutter analyze lib test integration_test tool
flutter test test/core/services/remote_workspace test/core/models/workspace_test.dart test/core/services/workspace/workspace_tools_service_test.dart
```

The repository's full analyzer and test suite must run with the Flutter version pinned by the project. Localization uses `tool/l10n/translate.py sync` and `check`; every new English key needs `@key.description`.

End-to-end verification requires a live stack. Run the backend and storage check:

```
python3 remote/deploy/e2e.py
```

It starts a session, checks reuse, file operations, glob/grep/zip, exec stdout/stderr/exit, stdin, timeout, PTY, termination, and S3 Files persistence across replacement, then stops the session.

The gated Dart client test runs the same control and data client classes used by the app:

```
LIVE_STATE_FILE=remote/deploy/.state/state.json \
  flutter test test/core/services/remote_workspace/microvm_live_test.dart
```

Without `LIVE_STATE_FILE` or `CONTROL_URL`/`CONTROL_TOKEN`, that test is skipped. UI and runtime paths still need a manual pass on a device against the deployed Function URL.

## Known limits and cautions

- No cross-client file locking is implemented. Concurrent writers to one workspace are not verified.
- S3 Files exports are asynchronous. Stop keeps an active session in `STOPPING` for a 75-second export grace period before terminating; the scheduled control sweep finishes cleanup even if no client polls again. The settings stop action waits for completion while workspace deletion starts the same stop in the background. Force-new starts during an active session are converted into this graceful stop.
- Suspending preserves running processes; a final termination or replacement does not.
- MicroVM sessions end at the configured maximum lifetime (default 8 hours). Work that must outlive the session belongs in `/workspace` or `/chat`, not in process memory or `/tmp`.
- PTY reconnection across app backgrounding is not implemented.
- `/chat/outputs` mirroring is best-effort after a shell command; it is capped at 200 files per command.
- Remote file preview is read-only and uses a local cache copy.
- The remote workspace ID is the storage identity. Reusing an ID with another deployment can expose old files if the S3 Files file system is reused.
- The production image includes Android build tools, but the image has not been validated on Android emulator builds. The SDK tools are x86_64-only.
- Control-plane authentication is a shared bearer token, not per-device enrollment.
- This repository does not include migration or compatibility layers for old local-only workspace records.
