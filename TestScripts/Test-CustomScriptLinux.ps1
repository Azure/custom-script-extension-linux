#requires -Version 7.3
<#
.SYNOPSIS
Builds and tests local Linux Custom Script binaries on one disposable Azure VM.
.DESCRIPTION
Requires Go, Azure CLI, and an existing az login user session. Uses the selected
subscription and requires resource creation and storage-scoped role assignment
permissions. Creates billable resources; deletes only this run's resource group
unless KeepResources is specified. No existing VM or resource group is reused.
RunCommand installs and verifies the local binaries and collects guest diagnostics.
.EXAMPLE
& (Join-Path '.' 'TestScripts' 'Test-CustomScriptLinux.ps1')
.EXAMPLE
& (Join-Path '.' 'TestScripts' 'Test-CustomScriptLinux.ps1') -Region eastus2euap -KeepResources
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string] $Region = 'centraluseuap',
    [ValidateNotNullOrEmpty()][string] $VmSize = 'Standard_D2s_v5',
    [string] $SubscriptionId,
    [switch] $KeepResources
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Secrets = [Collections.Generic.List[string]]::new()
$script:Results = [Collections.Generic.List[object]]::new()
$script:LastConsoleUtc = [datetime]::UtcNow
$script:DeploymentNumber = 0
$script:VmCreated = $false
$script:ExpectedErrors = [Collections.Generic.List[object]]::new()

function Write-Step {
    param([string] $Message, [ConsoleColor] $Color = [ConsoleColor]::Cyan)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message" -ForegroundColor $Color
    $script:LastConsoleUtc = [datetime]::UtcNow
}

function Protect-Text {
    param([AllowEmptyString()][string] $Text)
    foreach ($secret in $script:Secrets) {
        if ($secret) { $Text = $Text.Replace($secret, '<redacted>') }
    }
    $Text -replace '(?i)([?&](?:sig|skoid|sktid|skt|ske|sks|skv|se|sp|sv|sr)=)[^&\s"''<>]+', '$1<redacted>'
}

function Write-JsonFile {
    param([string] $Path, [object] $Value)
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 50), [Text.UTF8Encoding]::new($false))
}

function Invoke-Native {
    param(
        [string] $Executable, [string[]] $Arguments, [string] $Activity,
        [int] $TimeoutSeconds = 1200, [switch] $AllowFailure
    )
    $path = Join-Path $script:PrivateDirectory "$([guid]::NewGuid()).native.json"
    $process = $null
    try {
        Write-JsonFile $path @{ executable = $Executable; arguments = $Arguments }
        $escapedPath = $path.Replace("'", "''")
        $command = @"
`$ErrorActionPreference = 'Stop'
`$PSNativeCommandUseErrorActionPreference = `$false
`$invocation = Get-Content -LiteralPath '$escapedPath' -Raw | ConvertFrom-Json
& `$invocation.executable @(`$invocation.arguments)
exit `$LASTEXITCODE
"@
        $pwsh = if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }
        $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME $pwsh))
        $start.WorkingDirectory = $PWD.ProviderPath
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        foreach ($argument in @('-NoProfile', '-NonInteractive', '-EncodedCommand',
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))) {
            $start.ArgumentList.Add($argument)
        }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $process = [Diagnostics.Process]::Start($start)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        while (-not $process.WaitForExit(1000)) {
            if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                throw [TimeoutException]::new("Timed out after $TimeoutSeconds seconds: $Activity")
            }
            if (([datetime]::UtcNow - $script:LastConsoleUtc).TotalSeconds -ge 60) {
                Write-Step "Still $Activity ($([int]$timer.Elapsed.TotalSeconds)s elapsed)." DarkGray
            }
        }
        if (-not [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdout, $stderr)).Wait(5000)) {
            throw [TimeoutException]::new("Timed out closing output streams: $Activity")
        }
        $result = @{
            ExitCode = $process.ExitCode
            StdOut = $stdout.GetAwaiter().GetResult()
            StdErr = $stderr.GetAwaiter().GetResult()
        }
        if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
            throw "$Activity failed (exit $($result.ExitCode)). $(Protect-Text ($result.StdErr + $result.StdOut))"
        }
        return $result
    }
    finally {
        if ($process) {
            if (-not $process.HasExited) { $process.Kill($true); $process.WaitForExit() }
            $process.Dispose()
        }
        Remove-Item -LiteralPath $path -Force
    }
}

function Invoke-Az {
    param(
        [string[]] $Arguments, [string] $Activity,
        [ValidateSet('json', 'tsv', 'none')][string] $Output = 'json',
        [int] $TimeoutSeconds = 1200, [switch] $AllowFailure,
        [switch] $WithoutSubscription, [switch] $StorageRetry
    )
    $cliArguments = $Arguments + @('--output', $Output, '--only-show-errors')
    if (-not $WithoutSubscription) { $cliArguments += @('--subscription', $script:SubscriptionId) }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $remaining = $TimeoutSeconds - [int]$timer.Elapsed.TotalSeconds
        if ($remaining -le 0) { throw [TimeoutException]::new("Timed out $Activity") }
        $result = Invoke-Native az $cliArguments $Activity -TimeoutSeconds $remaining -AllowFailure
        if (-not $StorageRetry -or $result.ExitCode -eq 0 -or
            $result.StdErr -notmatch 'AuthorizationPermissionMismatch|AuthorizationFailure|\b403\b|You do not have the required permissions') { break }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds - 5) { break }
        if (([datetime]::UtcNow - $script:LastConsoleUtc).TotalSeconds -ge 60) {
            Write-Step "Still waiting for storage RBAC propagation while $Activity." DarkGray
        }
        Start-Sleep -Seconds 5
    } while ($true)
    if ($AllowFailure) { return $result }
    if ($result.ExitCode -ne 0) {
        throw "$Activity failed (exit $($result.ExitCode)). $(Protect-Text ($result.StdErr + $result.StdOut))"
    }
    if ($Output -eq 'json' -and $result.StdOut.Trim()) { return ConvertFrom-Json $result.StdOut -AsHashtable }
    if ($Output -eq 'tsv') { return $result.StdOut.Trim() }
}

function Assert-Equal {
    param($Actual, $Expected, [string] $Description)
    if ($Actual -cne $Expected) { throw "$Description`: expected '$Expected', received '$Actual'." }
}

function Assert-Contains {
    param([string] $Actual, [string] $Expected, [string] $Description)
    if (-not $Actual.Contains($Expected)) {
        throw "$Description`: expected '$Expected'. Received: $(Protect-Text $Actual)"
    }
}

function Invoke-TestCase {
    param([string] $Name, [scriptblock] $Test)
    Write-Step "Testing $Name."
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $errorMessage = ''
    try { & $Test }
    catch {
        $errorMessage = Protect-Text $_.Exception.Message
        Write-Step "FAIL: $Name - $errorMessage" Red
    }
    $script:Results.Add(@{
        name = $Name; passed = -not $errorMessage; error = $errorMessage
        durationSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
        utc = [datetime]::UtcNow.ToString('O')
    })
    Write-JsonFile (Join-Path $script:OutputDirectory 'results.json') @($script:Results.ToArray())
    if (-not $errorMessage) { Write-Step "PASS: $Name" Green }
}

function Invoke-Deployment {
    param([string] $Name, [object[]] $Resources, [hashtable] $Parameters = @{}, [switch] $AllowFailure)
    $script:DeploymentNumber++
    $deploymentName = '{0:D2}-{1}' -f $script:DeploymentNumber, $Name
    $templatePath = Join-Path $script:PrivateDirectory 'deployment.json'
    $parametersPath = Join-Path $script:PrivateDirectory 'parameters.json'
    $definitions = @{}
    foreach ($key in $Parameters.Keys) { $definitions[$key] = @{ type = 'secureObject' } }
    Write-JsonFile $templatePath @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
        contentVersion = '1.0.0.0'; parameters = $definitions; resources = $Resources
    }
    Write-JsonFile $parametersPath $Parameters
    try {
        $result = Invoke-Az @('deployment', 'group', 'create', '-g', $script:ResourceGroup, '-n', $deploymentName,
            '--template-file', $templatePath, '--parameters', "@$parametersPath") "deploying $deploymentName" -AllowFailure
        $deployment = Invoke-Az @('deployment', 'group', 'show', '-g', $script:ResourceGroup, '-n', $deploymentName) `
            "reading deployment $deploymentName"
        Write-Step "ARM deployment $deploymentName correlationId: $($deployment.properties.correlationId); state: $($deployment.properties.provisioningState)." DarkGray
        Write-JsonFile (Join-Path $script:OutputDirectory "$deploymentName.json") `
            (ConvertFrom-Json (Protect-Text ($deployment | ConvertTo-Json -Depth 50)) -AsHashtable)
        $state = $deployment.properties.provisioningState
        if ($state -notin @('Succeeded', 'Failed') -or
            ($result.ExitCode -ne 0 -and $state -ne 'Failed') -or
            ($state -eq 'Failed' -and -not $AllowFailure)) {
            throw "Deployment $deploymentName ended in $state. $(Protect-Text ($result.StdErr + $result.StdOut))"
        }
        return $state
    }
    finally { Remove-Item -LiteralPath $templatePath, $parametersPath -Force }
}

function Build-CustomScript {
    param([string] $RepositoryRoot)
    Write-Step "Building Linux/amd64 CSE. Results directory: $($script:OutputDirectory)"
    $previous = @{ GOOS = $env:GOOS; GOARCH = $env:GOARCH; CGO_ENABLED = $env:CGO_ENABLED }
    try {
        $env:GOOS = 'linux'; $env:GOARCH = 'amd64'; $env:CGO_ENABLED = '0'
        [xml]$manifest = Get-Content -LiteralPath (Join-Path $RepositoryRoot 'misc' 'manifest.xml') -Raw
        $version = [string]$manifest.ExtensionImage.Version
        if (-not $version) { throw 'The extension manifest has no version.' }
        Push-Location $RepositoryRoot
        try {
            $null = Invoke-Native go @('build', '-tags', 'netgo,osusergo', '-ldflags', "-X main.Version=$version",
                '-o', (Join-Path $script:OutputDirectory 'custom-script-extension'), (Join-Path '.' 'main')) 'building local CSE'
        }
        finally { Pop-Location }
        $shim = [IO.File]::ReadAllText((Join-Path $RepositoryRoot 'misc' 'custom-script-shim')) -replace "`r", ''
        [IO.File]::WriteAllText((Join-Path $script:OutputDirectory 'custom-script-shim'), $shim)
        $script:Hashes = @{}
        foreach ($name in @('custom-script-extension', 'custom-script-shim')) {
            $script:Hashes[$name] = (Get-FileHash (Join-Path $script:OutputDirectory $name) -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        Write-JsonFile (Join-Path $script:OutputDirectory 'build.json') @{ version = $version; architecture = 'amd64'; hashes = $script:Hashes }
        Write-Step "Built CSE $version and staged its local shim." Green
    }
    finally {
        foreach ($key in $previous.Keys) {
            if ($null -eq $previous[$key]) {
                Remove-Item -LiteralPath "Env:\$key" -ErrorAction SilentlyContinue
            }
            else {
                [Environment]::SetEnvironmentVariable($key, $previous[$key], 'Process')
            }
        }
    }
}

function Send-Blob {
    param([string] $Path, [string] $Name)
    $null = Invoke-Az @('storage', 'blob', 'upload', '--account-name', $script:StorageName,
        '--container-name', 'validation', '--name', $Name, '--file', $Path, '--overwrite', 'true',
        '--auth-mode', 'login', '--no-progress') "uploading $Name" -Output none -StorageRetry -TimeoutSeconds 300
}

function Receive-Blob {
    param([string] $Name, [string] $Path)
    $null = Invoke-Az @('storage', 'blob', 'download', '--account-name', $script:StorageName,
        '--container-name', 'validation', '--name', $Name, '--file', $Path, '--overwrite', 'true',
        '--auth-mode', 'login', '--no-progress') "downloading $Name" -Output none -StorageRetry -TimeoutSeconds 180
}

function New-BlobSas {
    param([string] $Name, [string] $Permissions = 'r')
    $expiry = [datetime]::UtcNow.AddHours(4).ToString('yyyy-MM-ddTHH:mmZ', [Globalization.CultureInfo]::InvariantCulture)
    $sas = Invoke-Az @('storage', 'blob', 'generate-sas', '--account-name', $script:StorageName,
        '--container-name', 'validation', '--name', $Name, '--permissions', $Permissions,
        '--expiry', $expiry, '--https-only', '--auth-mode', 'login', '--as-user') "signing $Name" -Output tsv -StorageRetry -TimeoutSeconds 180
    if (-not $sas) { throw "No SAS returned for $Name." }
    $script:Secrets.Add($sas)
    "$($script:BlobEndpoint)validation/${Name}?$sas"
}

function Invoke-TestRunCommand {
    param([string] $Source, [string] $Name, [int] $TimeoutSeconds = 300)
    $state = Invoke-Deployment "rc-$Name" @(@{
        type = 'Microsoft.Compute/virtualMachines/runCommands'; apiVersion = '2024-07-01'
        name = "$($script:VmName)/cse-tip-guest"; location = $Region
        properties = "[parameters('command')]"
    }) @{ command = @{ value = @{
        source = @{ script = $Source }; timeoutInSeconds = $TimeoutSeconds; asyncExecution = $false
        treatFailureAsDeploymentFailure = $true
    } } }
    Assert-Equal $state Succeeded "RunCommand $Name deployment"
    $resource = Invoke-Az @('rest', '--method', 'get', '--url',
        "$($script:ArmEndpoint)$($script:VmId)/runCommands/cse-tip-guest",
        '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView') "reading RunCommand $Name"
    $view = $resource.properties.instanceView
    Write-JsonFile (Join-Path $script:OutputDirectory "runcommand-$Name.json") `
        (ConvertFrom-Json (Protect-Text ($resource | ConvertTo-Json -Depth 40)) -AsHashtable)
    Assert-Equal $resource.properties.provisioningState Succeeded "RunCommand $Name provisioning"
    Assert-Equal $view.executionState Succeeded "RunCommand $Name execution"
    Assert-Equal $view.exitCode 0 "RunCommand $Name exit code"
    Assert-Contains $view.output 'CSE-TIP-GUEST-OK' "RunCommand $Name completion marker"
}

function Wait-ManagedIdentityBlobRead {
    Write-Step 'Waiting for guest blob-read access with both managed identities (up to 10 minutes).'
    $config = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{
        blobUri = $script:PrivateUris[1]; clientId = $script:Identity.clientId
    } | ConvertTo-Json -Compress)))
    $python = @'
import base64, json, sys, time, urllib.error, urllib.parse, urllib.request

cfg = json.loads(base64.b64decode(sys.argv[1]))
deadline = time.monotonic() + 600

def remaining(identity):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError("Guest blob-read readiness timed out after 600 seconds: " + identity)
    return min(10, seconds)

for identity, selector in (("system-assigned", {}), ("user-assigned", {"client_id": cfg["clientId"]})):
    query = urllib.parse.urlencode({
        "api-version": "2018-02-01", "resource": "https://storage.azure.com/", **selector
    })
    token_request = urllib.request.Request(
        "http://169.254.169.254/metadata/identity/oauth2/token?" + query, headers={"Metadata": "true"})
    while True:
        with urllib.request.urlopen(token_request, timeout=remaining(identity)) as response:
            token = json.load(response)["access_token"]
        request = urllib.request.Request(cfg["blobUri"], headers={
            "Authorization": "Bearer " + token, "x-ms-version": "2023-11-03"
        })
        try:
            with urllib.request.urlopen(request, timeout=remaining(identity)) as response:
                assert response.status == 200, "Unexpected blob-read status for " + identity
                assert response.read() == b"private-storage-content", "Unexpected blob content for " + identity
            print("Guest blob-read ready: " + identity, flush=True)
            break
        except urllib.error.HTTPError as error:
            if error.code != 403:
                raise
            error.close()
            print("Waiting for Storage RBAC propagation: " + identity + " (HTTP 403)", flush=True)
        time.sleep(min(5, remaining(identity)))
print("CSE-TIP-GUEST-OK")
'@
    $source = "set -eu`npython3 - '$config' <<'CSE_TIP_PYTHON'`n$($python -replace "`r", '')`nCSE_TIP_PYTHON`n"
    Invoke-TestRunCommand $source 'identity-blob-readiness' -TimeoutSeconds 660
}

function Invoke-CseGuest {
    param([ValidateSet('install', 'verify', 'collect')][string] $Action, [hashtable] $Configuration = @{})
    $Configuration.action = $Action
    $Configuration.runId = $script:RunId
    $Configuration.hashes = $script:Hashes
    $blob = "$Action-$([guid]::NewGuid().ToString('N'))"
    if ($Action -in @('verify', 'collect')) {
        $Configuration.uploadUri = New-BlobSas $blob 'cw'
    }
    $config = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Configuration | ConvertTo-Json -Depth 20 -Compress)))
    $script:Secrets.Add($config)
    $python = @'
import base64, glob, hashlib, io, json, os, pathlib, re, shutil, sys, tarfile, urllib.request

cfg = json.loads(base64.b64decode(sys.argv[1]))
root = pathlib.Path("/var/lib/cse-tip") / cfg["runId"]
root.mkdir(parents=True, exist_ok=True, mode=0o700)
record = root / "installation.json"
assert os.geteuid() == 0, "RunCommand must execute as root"

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def upload(data):
    request = urllib.request.Request(cfg["uploadUri"], data=data, method="PUT",
                                     headers={"x-ms-blob-type": "BlockBlob", "x-ms-version": "2023-11-03"})
    with urllib.request.urlopen(request, timeout=60) as response:
        assert response.status == 201, "Result upload failed"

if cfg["action"] == "install":
    assert os.uname().machine == "x86_64", "The local build requires an amd64 VM"
    candidates = [pathlib.Path(p) for p in glob.glob("/var/lib/waagent/Microsoft.Azure.Extensions.CustomScript-*")
                  if (pathlib.Path(p) / "HandlerEnvironment.json").is_file()]
    assert len(candidates) == 1, "Expected exactly one installed CSE handler: " + repr(candidates)
    handler = candidates[0]
    for name, uri in cfg["uris"].items():
        target = handler / "bin" / name
        assert target.is_file(), "Missing installed binary: " + str(target)
        staged = root / name
        with urllib.request.urlopen(uri, timeout=60) as response:
            staged.write_bytes(response.read())
        assert digest(staged) == cfg["hashes"][name], "Local build download hash mismatch: " + name
        shutil.copy2(target, root / (name + ".original"))
        temporary = target.with_name(name + ".tip-new")
        shutil.copyfile(staged, temporary)
        temporary.chmod(0o755)
        os.replace(temporary, target)
    record.write_text(json.dumps({"handler": str(handler)}))
elif record.exists():
    handler = pathlib.Path(json.loads(record.read_text())["handler"])
elif cfg["action"] != "collect":
    raise RuntimeError("The local build installation record is missing")

if cfg["action"] != "collect":
    active = [pathlib.Path(p) for p in glob.glob("/var/lib/waagent/Microsoft.Azure.Extensions.CustomScript-*")
              if (pathlib.Path(p) / "HandlerEnvironment.json").is_file()]
    assert active == [handler], "The installed handler version changed during testing"
    for name, expected in cfg["hashes"].items():
        assert digest(handler / "bin" / name) == expected, "Buddy build was replaced: " + name
    if cfg["action"] == "verify":
        environment = json.loads((handler / "HandlerEnvironment.json").read_text())[0]["handlerEnvironment"]
        statuses = {}
        for path in pathlib.Path(environment["statusFolder"]).glob("*.status"):
            statuses[path.name] = json.loads(path.read_text())
        count_path = pathlib.Path("/var/lib/cse-tip") / cfg["runId"] / "execution-count"
        count = int(count_path.read_text()) if count_path.exists() else None
        upload(json.dumps({"hashes": cfg["hashes"], "statuses": statuses, "executionCount": count}).encode())
else:
    paths = [pathlib.Path("/var/log/waagent.log")]
    for pattern in ("/var/log/azure/custom-script/*", "/var/log/azure/Microsoft.Azure.Extensions.CustomScript*/*",
                    "/var/lib/waagent/Microsoft.Azure.Extensions.CustomScript-*/status/*.status",
                    "/var/lib/waagent/custom-script/download/*/stdout",
                    "/var/lib/waagent/custom-script/download/*/stderr"):
        paths.extend(pathlib.Path(p) for p in glob.glob(pattern))
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w:gz") as tar:
        for path in sorted(set(paths)):
            if not path.is_file():
                continue
            text = path.read_text(errors="replace")
            text = re.sub(r"(?i)([?&](?:sig|skoid|sktid|skt|ske|sks|skv|se|sp|sv|sr)=)[^&\s\"'<>]+",
                          r"\1<redacted>", text)
            data = text.encode()
            item = tarfile.TarInfo(str(path).lstrip("/"))
            item.size = len(data)
            item.mode = 0o600
            tar.addfile(item, io.BytesIO(data))
    upload(archive.getvalue())
print("CSE-TIP-GUEST-OK")
'@
    $source = "set -eu`npython3 - '$config' <<'CSE_TIP_PYTHON'`n$($python -replace "`r", '')`nCSE_TIP_PYTHON`n"
    Invoke-TestRunCommand $source "$Action-$($script:DeploymentNumber)"
    if ($Action -eq 'verify') {
        $path = Join-Path $script:OutputDirectory "$blob.json"
        Receive-Blob $blob $path
        $snapshot = ConvertFrom-Json (Protect-Text ([IO.File]::ReadAllText($path))) -AsHashtable
        Write-JsonFile $path $snapshot
        return $snapshot
    }
    if ($Action -eq 'collect') {
        $path = Join-Path $script:OutputDirectory "$blob.tar.gz"
        Receive-Blob $blob $path
        Write-Step "CSE diagnostic archive: $path" Yellow
    }
}

function Invoke-CustomScriptDeployment {
    param([hashtable] $Public, [hashtable] $Protected, [string] $Tag = ([guid]::NewGuid().ToString('N')))
    $state = Invoke-Deployment 'cse' @(@{
        type = 'Microsoft.Compute/virtualMachines/extensions'; apiVersion = '2024-07-01'
        name = "$($script:VmName)/CustomScriptTiP"; location = $Region
        properties = "[parameters('extension')]"
    }) @{ extension = @{ value = @{
        publisher = 'Microsoft.Azure.Extensions'; type = 'CustomScript'; typeHandlerVersion = '2.1'
        autoUpgradeMinorVersion = $false; enableAutomaticUpgrade = $false
        forceUpdateTag = $Tag; settings = $Public; protectedSettings = $Protected
    } } } -AllowFailure
    $timeoutSeconds = 180
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $provisioningState = '<not read>'
    while ($true) {
        $remaining = $timeoutSeconds - $timer.Elapsed.TotalSeconds
        if ($remaining -le 0) {
            throw [TimeoutException]::new("CSE did not reach a terminal provisioning state within $timeoutSeconds seconds after deployment $($script:DeploymentNumber). Last state: $provisioningState; deployment state: $state.")
        }
        $extension = Invoke-Az @('rest', '--method', 'get', '--url',
            "$($script:ArmEndpoint)$($script:VmId)/extensions/CustomScriptTiP",
            '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView') 'reading CSE instance view' `
            -TimeoutSeconds ([int][math]::Ceiling([math]::Min(60, $remaining)))
        $text = Protect-Text ($extension | ConvertTo-Json -Depth 40)
        Write-JsonFile (Join-Path $script:OutputDirectory "cse-$($script:DeploymentNumber).json") (ConvertFrom-Json $text -AsHashtable)
        $provisioningState = $extension.properties.provisioningState
        if ([string]::IsNullOrWhiteSpace($provisioningState)) { throw 'CSE instance view has no provisioning state.' }
        if ($provisioningState -in @('Succeeded', 'Failed', 'Canceled')) { break }
        if (([datetime]::UtcNow - $script:LastConsoleUtc).TotalSeconds -ge 60) {
            Write-Step "Still waiting for CSE provisioning to finish; state: $provisioningState; deployment state: $state ($([int]$timer.Elapsed.TotalSeconds)s elapsed)." DarkGray
        }
        $remaining = $timeoutSeconds - $timer.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][math]::Min(5000, $remaining * 1000)) }
    }
    @{ State = $state; Extension = $extension; Text = $text; Tag = $Tag }
}

function ConvertTo-InlineScript {
    param([string] $Text, [switch] $Gzip)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    if ($Gzip) {
        $stream = [IO.MemoryStream]::new()
        try {
            $zip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Compress, $true)
            try { $zip.Write($bytes, 0, $bytes.Length) }
            finally { $zip.Dispose() }
            $bytes = $stream.ToArray()
        }
        finally { $stream.Dispose() }
    }
    [Convert]::ToBase64String($bytes)
}

function Get-CustomScriptTestCases {
    $command = "sh ./Payload.sh 'hello with spaces'"
    $proof = @('message:hello with spaces', 'identity:root', 'working-directory:verified',
        'multiple-downloads:verified', 'dos2unix:verified', 'stderr:verified')
    $inline = "#!/bin/sh`r`nset -eu`r`ntest `"`$(id -u)`" = 0`r`nprintf 'inline:verified\n'`r`n"
    $encoded = ConvertTo-InlineScript $inline
    @(
        @{ Name = 'sas-downloads'; Public = @{ commandToExecute = $command }
            Protected = @{ fileUris = @($script:SasUris) + @($script:SasUris[0]) }; Expected = $proof },
        @{ Name = 'identity-client-id'; Public = @{ fileUris = $script:PrivateUris }
            Protected = @{ commandToExecute = $command; managedIdentity = @{ clientId = $script:Identity.clientId } }; Expected = $proof },
        @{ Name = 'identity-object-id'; Public = @{}
            Protected = @{ fileUris = $script:PrivateUris; commandToExecute = $command
                managedIdentity = @{ objectId = $script:Identity.principalId } }; Expected = $proof },
        @{ Name = 'identity-system'; Public = @{ commandToExecute = $command; fileUris = $script:PrivateUris }
            Protected = @{ managedIdentity = @{} }; Expected = $proof },
        @{ Name = 'inline-public'; Public = @{ script = $encoded }; Protected = @{}; Expected = @('inline:verified') },
        @{ Name = 'inline-protected-gzip'; Public = @{}
            Protected = @{ script = (ConvertTo-InlineScript $inline -Gzip) }; Expected = @('inline:verified') },
        @{ Name = 'skip-dos2unix'; Public = @{ skipDos2Unix = $true }
            Protected = @{ fileUris = $script:SasUris
                commandToExecute = 'set -eu; test "$(tr -cd ''\015'' < Payload.sh | wc -c)" -gt 0; printf "crlf:preserved\n"' }
            Expected = @('crlf:preserved') },
        @{ Name = 'exit-code'; Public = @{}
            Protected = @{ commandToExecute = 'echo before-failure; echo expected-failure >&2; exit 7' }
            Expected = @('before-failure', 'expected-failure', 'exit status=7'); ErrorCode = 2 },
        @{ Name = 'duplicate-command'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ commandToExecute = 'echo unexpected' }; Expected = @("'commandToExecute' was specified both"); ErrorCode = 20 },
        @{ Name = 'duplicate-script'; Public = @{ script = $encoded }
            Protected = @{ script = $encoded }; Expected = @("'script' was specified both"); ErrorCode = 28 },
        @{ Name = 'command-and-script'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ script = $encoded }; Expected = @("'commandToExecute' and 'script' were both specified"); ErrorCode = 29 },
        @{ Name = 'duplicate-file-uris'; Public = @{ commandToExecute = 'echo unexpected'; fileUris = $script:PrivateUris }
            Protected = @{ fileUris = $script:PrivateUris }; Expected = @("'fileUris' were specified both"); ErrorCode = 22 },
        @{ Name = 'missing-command'; Public = @{}; Protected = @{}; Expected = @("'commandToExecute' is not specified"); ErrorCode = 23 },
        @{ Name = 'null-file-uri'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ fileUris = @($null) }; Expected = @('invalid protected settings JSON', 'fileUris'); ErrorCode = -21 },
        @{ Name = 'invalid-file-uri'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ fileUris = @('not-an-absolute-uri') }; Expected = @('invalid protected settings JSON', 'uri'); ErrorCode = -21 },
        @{ Name = 'storage-and-identity-conflict'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ storageAccountName = $script:StorageName; storageAccountKey = 'YWJjZA=='
                managedIdentity = @{ clientId = $script:Identity.clientId } }
            Expected = @("must not be specified with 'managedServiceIdentity'"); ErrorCode = 26 },
        @{ Name = 'identity-selector-conflict'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ managedIdentity = @{ clientId = $script:Identity.clientId; objectId = $script:Identity.principalId } }
            Expected = @("only one of 'clientId' or 'objectId'"); ErrorCode = 27 },
        @{ Name = 'identity-in-public-settings'; Public = @{ commandToExecute = 'echo unexpected'; managedIdentity = @{} }
            Protected = @{}; Expected = @('invalid public settings JSON', 'managedIdentity'); ErrorCode = -21 },
        @{ Name = 'incomplete-storage-credentials'; Public = @{ commandToExecute = 'echo unexpected' }
            Protected = @{ storageAccountName = $script:StorageName }
            Expected = @("both 'storageAccountName' and 'storageAccountKey'"); ErrorCode = 30 }
    )
}

function Invoke-CustomScriptSuite {
    foreach ($case in (Get-CustomScriptTestCases)) {
        Invoke-TestCase $case.Name {
            $result = Invoke-CustomScriptDeployment $case.Public $case.Protected
            $failure = $case.ContainsKey('ErrorCode')
            Assert-Equal $result.State $(if ($failure) { 'Failed' } else { 'Succeeded' }) 'Deployment outcome'
            Assert-Equal $result.Extension.properties.provisioningState $result.State 'Extension provisioning state'
            foreach ($expected in $case.Expected) { Assert-Contains $result.Text $expected "CSE $($case.Name) instance view" }
            if ($failure) {
                $script:ExpectedErrors.Add(@{ Name = $case.Name; Code = $case.ErrorCode; Expected = $case.Expected })
            }
        }
    }
    Invoke-TestCase 'repeat-and-update' {
        $countPath = "/var/lib/cse-tip/$($script:RunId)/execution-count"
        $command = "set -eu; p='$countPath'; n=0; if [ -f `"`$p`" ]; then n=`$(cat `"`$p`"); fi; n=`$((n+1)); printf '%s' `"`$n`" > `"`$p`"; echo execution-count:`$n"
        $public = @{ timestamp = 1 }
        $protected = @{ commandToExecute = $command }
        $first = Invoke-CustomScriptDeployment $public $protected
        Assert-Equal $first.State Succeeded 'First counted execution'
        Assert-Contains $first.Text 'execution-count:1' 'First execution'
        $repeat = Invoke-CustomScriptDeployment $public $protected $first.Tag
        Assert-Equal $repeat.State Succeeded 'Unchanged settings replay'
        $snapshot = Invoke-CseGuest verify
        Assert-Equal $snapshot.executionCount 1 'Unchanged settings must not execute again'
        $public.timestamp = 2
        $updated = Invoke-CustomScriptDeployment $public $protected $first.Tag
        Assert-Equal $updated.State Succeeded 'Timestamp update'
        Assert-Contains $updated.Text 'execution-count:2' 'Timestamp must trigger execution'
        $forced = Invoke-CustomScriptDeployment $public $protected
        Assert-Equal $forced.State Succeeded 'Force update'
        Assert-Contains $forced.Text 'execution-count:3' 'Force update must trigger execution'
        $snapshot = Invoke-CseGuest verify
        Assert-Equal $snapshot.executionCount 3 'Final execution count'
    }
    Invoke-TestCase 'guest-status-and-build-integrity' {
        $snapshot = Invoke-CseGuest verify
        foreach ($name in $script:Hashes.Keys) { Assert-Equal $snapshot.hashes[$name] $script:Hashes[$name] "Installed $name hash" }
        foreach ($expected in $script:ExpectedErrors) {
            $statusMatches = @($snapshot.statuses.Values | ForEach-Object { $_ } | Where-Object {
                $text = $_ | ConvertTo-Json -Depth 30
                $missing = @($expected.Expected | Where-Object { -not $text.Contains($_) })
                $missing.Count -eq 0
            })
            if (-not $statusMatches.Count) { throw "Missing guest status for $($expected.Name)." }
            $clarifications = @($statusMatches | ForEach-Object { $_.status.substatus } |
                Where-Object { $_.name -eq 'ErrorClarification' -and $_.code -eq $expected.Code })
            if (-not $clarifications.Count) { throw "Guest status for $($expected.Name) lacks clarification code $($expected.Code)." }
        }
    }
}

function Initialize-TestResources {
    $tags = @{ CustomScriptLinuxTiPOwner = $script:RunId }
    $script:OwnsGroup = $true
    $null = Invoke-Az @('group', 'create', '--name', $script:ResourceGroup, '--location', $Region,
        '--tags', "CustomScriptLinuxTiPOwner=$($script:RunId)") 'creating the test resource group'
    $resources = @(
        @{ type = 'Microsoft.Storage/storageAccounts'; apiVersion = '2023-01-01'; name = $script:StorageName
            location = $Region; tags = $tags; kind = 'StorageV2'; sku = @{ name = 'Standard_LRS' }
            properties = @{ allowSharedKeyAccess = $false; allowBlobPublicAccess = $false
                defaultToOAuthAuthentication = $true; supportsHttpsTrafficOnly = $true; minimumTlsVersion = 'TLS1_2' } },
        @{ type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; apiVersion = '2024-11-30'
            name = 'cse-tip-identity'; location = $Region; tags = $tags
            properties = @{ isolationScope = 'Regional' } },
        @{ type = 'Microsoft.Network/networkSecurityGroups'; apiVersion = '2024-05-01'
            name = 'cse-tip-nsg'; location = $Region; properties = @{ securityRules = @() } },
        @{ type = 'Microsoft.Network/publicIPAddresses'; apiVersion = '2024-05-01'
            name = 'cse-tip-ip'; location = $Region; sku = @{ name = 'Standard' }
            properties = @{ publicIPAllocationMethod = 'Static' } },
        @{ type = 'Microsoft.Network/virtualNetworks'; apiVersion = '2024-05-01'
            name = 'cse-tip-vnet'; location = $Region
            properties = @{ addressSpace = @{ addressPrefixes = @('10.77.0.0/16') }
                subnets = @(@{ name = 'validation'; properties = @{ addressPrefix = '10.77.0.0/24'; defaultOutboundAccess = $false } }) } },
        @{ type = 'Microsoft.Network/networkInterfaces'; apiVersion = '2024-05-01'
            name = 'cse-tip-nic'; location = $Region
            dependsOn = @("[resourceId('Microsoft.Network/networkSecurityGroups', 'cse-tip-nsg')]",
                "[resourceId('Microsoft.Network/publicIPAddresses', 'cse-tip-ip')]",
                "[resourceId('Microsoft.Network/virtualNetworks', 'cse-tip-vnet')]")
            properties = @{
                networkSecurityGroup = @{ id = "[resourceId('Microsoft.Network/networkSecurityGroups', 'cse-tip-nsg')]" }
                ipConfigurations = @(@{ name = 'primary'; properties = @{
                    privateIPAllocationMethod = 'Dynamic'
                    subnet = @{ id = "[resourceId('Microsoft.Network/virtualNetworks/subnets', 'cse-tip-vnet', 'validation')]" }
                    publicIPAddress = @{ id = "[resourceId('Microsoft.Network/publicIPAddresses', 'cse-tip-ip')]" }
                } })
            } }
    )
    $null = Invoke-Deployment infrastructure $resources
    $script:StorageId = "$($script:GroupId)/providers/Microsoft.Storage/storageAccounts/$($script:StorageName)"
    $script:IdentityId = "$($script:GroupId)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cse-tip-identity"
    $storage = Invoke-Az @('storage', 'account', 'show', '--ids', $script:StorageId) 'reading private storage'
    $script:BlobEndpoint = $storage.primaryEndpoints.blob
    $identity = Invoke-Az @('identity', 'show', '--ids', $script:IdentityId) 'reading user-assigned identity'
    $script:Identity = $identity
    $null = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', $script:UserObjectId,
        '--assignee-principal-type', 'User', '--role', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe',
        '--scope', $script:StorageId) 'granting the signed-in user Storage Blob Data Contributor'
    $null = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', $identity.principalId,
        '--assignee-principal-type', 'ServicePrincipal', '--role', '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1',
        '--scope', $script:StorageId) 'granting the user-assigned identity Storage Blob Data Reader'
    $null = Invoke-Az @('storage', 'container', 'create', '--account-name', $script:StorageName,
        '--name', 'validation', '--public-access', 'off', '--auth-mode', 'login') 'creating the private container' `
        -Output none -StorageRetry -TimeoutSeconds 600

    $password = 'Cs!' + [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(20)) + 'a7'
    $script:Secrets.Add($password)
    Write-Step "Creating one Ubuntu 22.04/amd64 VM ($VmSize). No inbound NSG ports are opened."
    $null = Invoke-Deployment vm @(@{
        type = 'Microsoft.Compute/virtualMachines'; apiVersion = '2024-07-01'
        name = $script:VmName; location = $Region
        identity = @{ type = 'SystemAssigned, UserAssigned'; userAssignedIdentities = @{ $script:IdentityId = @{} } }
        properties = @{
            hardwareProfile = @{ vmSize = $VmSize }
            osProfile = "[parameters('osProfile')]"
            storageProfile = @{
                imageReference = @{ publisher = 'Canonical'; offer = '0001-com-ubuntu-server-jammy'; sku = '22_04-lts-gen2'; version = 'latest' }
                osDisk = @{ createOption = 'FromImage'; managedDisk = @{ storageAccountType = 'Premium_LRS' } }
            }
            networkProfile = @{ networkInterfaces = @(@{ id = "$($script:GroupId)/providers/Microsoft.Network/networkInterfaces/cse-tip-nic" }) }
            securityProfile = @{ securityType = 'Standard' }
        }
    }) @{ osProfile = @{ value = @{
        computerName = $script:VmName; adminUsername = 'csetipadmin'; adminPassword = $password
        linuxConfiguration = @{ disablePasswordAuthentication = $false; provisionVMAgent = $true }
    } } }
    $script:VmCreated = $true
    $vm = Invoke-Az @('vm', 'show', '--ids', $script:VmId) 'reading VM system identity'
    $null = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', $vm.identity.principalId,
        '--assignee-principal-type', 'ServicePrincipal', '--role', '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1',
        '--scope', $script:StorageId) 'granting the system identity Storage Blob Data Reader'
}

function Initialize-TestPayloads {
    $script:BinaryUris = @{}
    foreach ($name in $script:Hashes.Keys) {
        Send-Blob (Join-Path $script:OutputDirectory $name) $name
        $script:BinaryUris[$name] = New-BlobSas $name
    }
    $payload = @'
#!/bin/sh
set -eu
test "$(id -u)" = 0
test "$(cat Data.txt)" = 'private-storage-content'
case "$PWD" in /var/lib/waagent/custom-script/download/[0-9]*) ;; *) exit 11 ;; esac
test "$(tr -cd '\015' < Payload.sh | wc -c)" -eq 0
printf 'message:%s\nidentity:root\nworking-directory:verified\nmultiple-downloads:verified\ndos2unix:verified\n' "$1"
printf 'stderr:verified\n' >&2
'@
    $path = Join-Path $script:PrivateDirectory 'Payload.sh'
    [IO.File]::WriteAllText($path, (($payload -replace "`r", '') -replace "`n", "`r`n") + "`r`n")
    Send-Blob $path 'nested/Payload.sh'
    $path = Join-Path $script:PrivateDirectory 'Data.txt'
    [IO.File]::WriteAllText($path, 'private-storage-content')
    Send-Blob $path 'nested/Data.txt'
    $script:PrivateUris = @('Payload.sh', 'Data.txt' | ForEach-Object { "$($script:BlobEndpoint)validation/nested/$_" })
    $script:SasUris = @('Payload.sh', 'Data.txt' | ForEach-Object { New-BlobSas "nested/$_" })
}

function Start-CustomScriptValidation {
    $repo = Split-Path -Parent $PSScriptRoot
    $script:RunId = [guid]::NewGuid().ToString('N')
    $script:OutputDirectory = Join-Path $repo 'bin' 'functional-validation' "$([datetime]::UtcNow.ToString('yyyyMMddTHHmmss'))-$($script:RunId.Substring(0, 8))"
    $script:PrivateDirectory = Join-Path ([IO.Path]::GetTempPath()) "cse-linux-tip-$($script:RunId)"
    $null = New-Item -ItemType Directory -Path $script:OutputDirectory, $script:PrivateDirectory
    $script:OwnsGroup = $false
    $failure = $null
    try {
        foreach ($tool in @('go', 'az')) { $null = Get-Command $tool -ErrorAction Stop }
        Build-CustomScript $repo
        $account = Invoke-Az @('account', 'show') 'checking the existing Azure login' -WithoutSubscription
        if ($account.user.type -ne 'user') { throw 'Use an existing az login user session for user-delegation SAS generation.' }
        $script:SubscriptionId = if ($SubscriptionId) { $SubscriptionId } else { $account.id }
        $token = Invoke-Az @('account', 'get-access-token', '--resource-type', 'arm', '--query', 'accessToken') 'checking ARM credentials' -Output tsv
        $script:Secrets.Add($token)
        $claims = $token.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $claims = $claims.PadRight($claims.Length + ((4 - $claims.Length % 4) % 4), '=')
        $claims = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($claims))) -AsHashtable
        $script:UserObjectId = ([guid]$claims.oid).ToString()
        $cloud = Invoke-Az @('cloud', 'show') 'reading the Azure Resource Manager endpoint' -WithoutSubscription
        $script:ArmEndpoint = $cloud.endpoints.resourceManager.TrimEnd('/')
        $script:ResourceGroup = "rg-cse-linux-tip-$($script:RunId)"
        $script:StorageName = "csetip$($script:RunId.Substring(0, 18))"
        $script:VmName = 'cse-linux-tip'
        $script:GroupId = "/subscriptions/$($script:SubscriptionId)/resourceGroups/$($script:ResourceGroup)"
        $script:VmId = "$($script:GroupId)/providers/Microsoft.Compute/virtualMachines/$($script:VmName)"
        Write-Step "Target: subscriptionId=$($script:SubscriptionId); resourceGroup=$($script:ResourceGroup); vmName=$($script:VmName); region=$Region." Magenta
        Write-Step 'This run creates billable Azure resources. Only this unique, tagged resource group will be deleted.' Yellow
        Write-JsonFile (Join-Path $script:OutputDirectory 'target.json') @{
            subscriptionId = $script:SubscriptionId; resourceGroup = $script:ResourceGroup
            vmId = $script:VmId; region = $Region
        }
        Initialize-TestResources
        Initialize-TestPayloads
        Write-Step 'Installing marketplace CSE before replacing its binary and shim using RunCommand.'
        $bootstrap = Invoke-CustomScriptDeployment @{ commandToExecute = 'echo cse-bootstrap' } @{}
        Assert-Equal $bootstrap.State Succeeded 'Marketplace CSE bootstrap'
        Invoke-CseGuest install @{ uris = $script:BinaryUris }
        Wait-ManagedIdentityBlobRead
        Invoke-CustomScriptSuite
        $failed = @($script:Results | Where-Object { -not $_.passed })
        if ($failed.Count) { throw "$($failed.Count) of $($script:Results.Count) CSE TiP tests failed." }
        Write-Step "All $($script:Results.Count) CSE TiP tests passed." Green
    }
    catch {
        $failure = $_
        Write-Step (Protect-Text $_.Exception.Message) Red
        Write-JsonFile (Join-Path $script:OutputDirectory 'failure.json') @{ error = (Protect-Text $_.Exception.Message) }
    }
    finally {
        if ($script:VmCreated) {
            try { Invoke-CseGuest collect }
            catch {
                Write-Warning "RunCommand diagnostics failed: $(Protect-Text $_.Exception.Message)"
                if (-not $failure) { $failure = $_ }
            }
        }
        if ($script:OwnsGroup) {
            if ($KeepResources) {
                Write-Step "Keeping $($script:ResourceGroup). Charges continue; delete it manually when finished." Yellow
            }
            else {
                try {
                    $group = Invoke-Az @('group', 'show', '--name', $script:ResourceGroup) 'checking resource-group ownership'
                    Assert-Equal $group.tags.CustomScriptLinuxTiPOwner $script:RunId 'Resource-group ownership'
                    Write-Step "Deleting owned resource group $($script:ResourceGroup)."
                    $null = Invoke-Az @('group', 'delete', '--name', $script:ResourceGroup, '--yes') 'deleting all test resources' -Output none -TimeoutSeconds 2400
                }
                catch {
                    Write-Warning "Resource cleanup failed: $(Protect-Text $_.Exception.Message)"
                    if (-not $failure) { $failure = $_ }
                }
            }
        }
        try { Remove-Item -LiteralPath $script:PrivateDirectory -Recurse -Force -ErrorAction Stop }
        catch {
            Write-Warning "Private-directory cleanup failed: $(Protect-Text $_.Exception.Message)"
            if (-not $failure) { $failure = $_ }
        }
        Write-Step "Results and diagnostics: $($script:OutputDirectory)" Magenta
    }
    if ($failure) { throw $failure }
}

Start-CustomScriptValidation
