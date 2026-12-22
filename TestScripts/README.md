# Linux Custom Script TiP test

Run from the repository root in PowerShell 7.3 or later on Windows, Linux, or macOS:

```powershell
az login
az account set --subscription <subscription-id>
& (Join-Path '.' 'TestScripts' 'Test-CustomScriptLinux.ps1') -Region centraluseuap
```

Requires Go (the version required by `go.mod`), Azure CLI, and an Azure **user**
login with permission to deploy compute, networking, private storage, managed
identities, and storage-scoped role assignments. The default VM size is
`Standard_D2s_v5`; `-VmSize` must select an **amd64** size. `-SubscriptionId`
overrides the CLI's default subscription without changing CLI configuration.

The script builds the Linux binary with the Makefile's tags and version, stages
the local shim with LF endings, and creates a uniquely named, tagged resource
group and **one Ubuntu 22.04 VM**. The VM has explicit outbound connectivity
through a Standard public IP but no inbound NSG ports are opened. Storage
disables public blob access and shared-key authentication. Uploads use Entra
authentication; short-lived user-delegation SAS URLs transport the build and
diagnostics. Both VM identities receive blob reader access.
Before starting the suite, a guest RunCommand obtains Storage tokens from IMDS
and reads the private test blob using both the system-assigned identity and the
user-assigned identity (selected by client ID). Storage 403 responses are retried
within a shared ten-minute deadline; other failures stop setup immediately.
If access never becomes ready, the run fails during setup rather than reporting
an extension regression. This check does not change CSE's download retry behavior.

Marketplace CSE is installed first. Managed RunCommand then atomically replaces
the installed binary and shim with the local files, checking SHA-256 before and
after installation. CSE automatic upgrades are disabled for the test. The suite
uses actual ARM extension deployments, not direct calls to the handler executable.
Instance-view reads pass query parameters separately with `--url-parameters`
on `az rest` so Windows' `az.cmd` launcher cannot interpret a URL's `&`
as a command separator.
After each CSE deployment, the harness polls the extension for up to three
minutes until its provisioning state is terminal. This accommodates reads that
still report `Updating` after ARM reports completion, without hiding terminal
failures. The latest instance view is saved on each poll, including on timeout.

## Coverage

- SAS and system/user-assigned identity downloads (client ID and object ID).
- Multiple private files, duplicate URLs, flattened filenames from nested blob
  paths, quoted arguments, root execution, working directory, stdout and stderr,
  and default CRLF conversion, batched into each download test.
- Public base64 and protected gzip/base64 scripts; preservation of downloaded
  CRLF content with `skipDos2Unix`.
- Nonzero command exit, duplicate public/protected settings, conflicting command
  and script, missing command, malformed/null URI, storage/identity conflicts,
  conflicting identity selectors, public identity placement, and incomplete
  storage credentials. Schema failures use Linux's `-21` clarification code.
- Unchanged settings do not rerun; timestamp and force-update changes do.
- Final installed-file hashes and error clarification codes from guest status
  files, collected in one RunCommand rather than one per invalid deployment.

Linux always flattens downloaded filenames; Windows-only relative-path options
are intentionally not sent. Tests do not reboot, uninstall, create additional
VMs, wait for the handler's long execution timeout, or deliberately provoke
download/authentication retry exhaustion. Role propagation is bounded and may
still delay a run. Native operations have timeouts and minute-scale heartbeats.

## Results and cleanup

Timestamped, colored progress includes subscription/resource targets, deployment
correlation IDs, per-case PASS/FAIL, and elapsed times. Artifacts are saved under
`bin/functional-validation/<run>`: build hashes, target information, deployment
records, instance views, `results.json`, and a guest diagnostic archive.
RunCommand collects the archive on both success and failure; it includes agent
and CSE logs, statuses and command output, **not** protected settings or keys.
SAS fields are redacted from saved text and archived logs. Treat diagnostic
artifacts as potentially sensitive nonetheless.

Failed cases are recorded and the remaining cases run. Setup, diagnostics, test,
and cleanup failures cause a terminating error. The resource group is deleted
by default, after checking its unique ownership tag. `-KeepResources` retains
the VM, identities and storage for investigation; **charges continue**, and later
runs do not delete previously retained groups. Delete them explicitly:

```powershell
az group delete --name <resource-group-from-target.json> --yes
```

Temporary local credential/parameter files are removed even on failure. Only
builds, fixtures, and mock/local validation are needed to develop the harness;
executing the script itself provisions billable Azure resources.
