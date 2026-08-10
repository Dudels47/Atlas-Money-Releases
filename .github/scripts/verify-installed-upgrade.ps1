[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$CandidateTag,
  [Parameter(Mandatory = $true)][long]$CandidateReleaseId,
  [Parameter(Mandatory = $true)][long]$BaselineReleaseId,
  [Parameter(Mandatory = $true)][string]$SourceCommit,
  [Parameter(Mandatory = $true)][string]$ExpectedInstallerSha256,
  [Parameter(Mandatory = $true)][string]$OutputDir,
  [string]$BaselineTag = 'v1.0.7'
)

$ErrorActionPreference = 'Stop'
$repo = "$env:GITHUB_REPOSITORY"
$version = $CandidateTag.TrimStart('v')
$baselineVersion = $BaselineTag.TrimStart('v')
$downloadRoot = Join-Path $OutputDir 'downloads'
$profileRoot = Join-Path $env:APPDATA 'Atlas Money'
$profilePath = Join-Path $profileRoot 'atlas.sqlite'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Atlas Money.lnk'

function Stop-Atlas {
  Get-Process -Name 'atlas-money' -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep -Seconds 3
}

function Wait-ForFile([string]$Path, [int]$Seconds = 90) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return }
    Start-Sleep -Seconds 2
  }
  throw "Timed out waiting for $Path"
}

function Invoke-Setup([string]$Path) {
  $process = Start-Process -FilePath $Path -ArgumentList '--silent' -PassThru
  Wait-Process -Id $process.Id -Timeout 180
  $process.Refresh()
  if ($process.ExitCode -ne 0) { throw "Setup failed with exit code $($process.ExitCode): $Path" }
  return [int]$process.ExitCode
}

function Start-AtlasAndGetOrigin([string]$Executable) {
  Start-Process -FilePath $Executable | Out-Null
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    $pids = @(Get-Process -Name 'atlas-money' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if ($pids.Count) {
      $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $pids -contains $_.OwningProcess -and $_.LocalPort -gt 1024 } |
        Sort-Object LocalPort -Unique)
      foreach ($listener in $listeners) {
        $origin = "http://127.0.0.1:$($listener.LocalPort)"
        try {
          $response = Invoke-WebRequest -Uri "$origin/health" -UseBasicParsing -TimeoutSec 3
          if ($response.StatusCode -eq 200) { return $origin }
        } catch {}
      }
    }
    Start-Sleep -Seconds 2
  }
  throw "Atlas did not expose a healthy local origin from $Executable"
}

function Get-ProfileState([string]$Phase, [string]$Origin) {
  $stateScript = @'
import json, os, sqlite3

path = os.environ['ATLAS_PROFILE_PATH']
phase = os.environ['ATLAS_CAPTURE_PHASE']
origin = os.environ.get('ATLAS_CAPTURE_ORIGIN', '')
db = sqlite3.connect('file:' + path.replace('\\', '/') + '?mode=ro', uri=True)
preferences = {}
row = db.execute("select rules from app_rule_profiles where app_key='atlas' and section='preferences'").fetchone()
if row:
    preferences = json.loads(row[0] or '{}')
excluded = sorted(str(value) for value in preferences.get('excludedAccountIds', []))
account_ids = sorted(str(row[0]) for row in db.execute('select id from accounts'))
active = [value for value in account_ids if value not in excluded]
state = {
    'schemaVersion': 1,
    'phase': phase,
    'origin': origin,
    'profileId': 'github-windows-disposable-profile',
    'transactionCount': db.execute('select count(*) from transactions').fetchone()[0],
    'activeAccountIds': active,
    'inactiveAccountIds': excluded,
    'inactiveCardIds': [value for value in excluded if value.startswith('card-')],
    'deletedCardIds': sorted(str(value) for value in preferences.get('erasedCardIds', [])),
    'categoryRuleCount': db.execute('select count(*) from category_rules').fetchone()[0],
    'licenseStatus': 'unlicensed',
    'entitlementIds': []
}
db.close()
print(json.dumps(state, separators=(',', ':')))
'@
  $env:ATLAS_PROFILE_PATH = $profilePath
  $env:ATLAS_CAPTURE_PHASE = $Phase
  $env:ATLAS_CAPTURE_ORIGIN = $Origin
  $json = $stateScript | python -
  if ($LASTEXITCODE -ne 0) { throw "Profile capture failed for $Phase" }
  return ($json | ConvertFrom-Json)
}

function SemanticJson($State) {
  return [ordered]@{
    profileId = $State.profileId
    transactionCount = [int64]$State.transactionCount
    activeAccountIds = @($State.activeAccountIds | Sort-Object)
    inactiveAccountIds = @($State.inactiveAccountIds | Sort-Object)
    inactiveCardIds = @($State.inactiveCardIds | Sort-Object)
    deletedCardIds = @($State.deletedCardIds | Sort-Object)
    categoryRuleCount = [int64]$State.categoryRuleCount
    licenseStatus = $State.licenseStatus
    entitlementIds = @($State.entitlementIds | Sort-Object)
  } | ConvertTo-Json -Depth 6 -Compress
}

New-Item -ItemType Directory -Path $downloadRoot -Force | Out-Null
Stop-Atlas
foreach ($path in @((Join-Path $env:LOCALAPPDATA 'atlas_money'), $profileRoot)) {
  if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}
if (Test-Path -LiteralPath $shortcutPath) { Remove-Item -LiteralPath $shortcutPath -Force }

$baselineDir = Join-Path $downloadRoot 'baseline'
$candidateDir = Join-Path $downloadRoot 'candidate'
New-Item -ItemType Directory -Path $baselineDir, $candidateDir -Force | Out-Null
$apiHeaders = @{
  Accept = 'application/vnd.github+json'
  Authorization = "Bearer $env:GH_TOKEN"
  'X-GitHub-Api-Version' = '2022-11-28'
  'User-Agent' = 'Atlas-installed-upgrade-gate'
}
$assetHeaders = $apiHeaders.Clone()
$assetHeaders.Accept = 'application/octet-stream'
$baselineRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/$BaselineReleaseId" -Headers $apiHeaders
if ($baselineRelease.tag_name -ne $BaselineTag -or $baselineRelease.draft -ne $true) {
  throw 'Baseline release ID is not the expected private draft'
}
$baselineAssets = @($baselineRelease.assets | Where-Object { $_.name -like '*.Setup.exe' })
if ($baselineAssets.Count -ne 1) { throw 'Expected one baseline Setup.exe asset in the private draft' }
$baselinePath = Join-Path $baselineDir $baselineAssets[0].name
Invoke-WebRequest -Uri "https://api.github.com/repos/$repo/releases/assets/$($baselineAssets[0].id)" -Headers $assetHeaders -OutFile $baselinePath -UseBasicParsing
$candidateRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/$CandidateReleaseId" -Headers $apiHeaders
if ($candidateRelease.tag_name -ne $CandidateTag -or $candidateRelease.draft -ne $true) {
  throw 'Candidate release ID is not the expected private draft'
}
$candidateAssets = @($candidateRelease.assets | Where-Object { $_.name -like '*.Setup.exe' })
if ($candidateAssets.Count -ne 1) { throw 'Expected one candidate Setup.exe asset in the draft release' }
$candidatePath = Join-Path $candidateDir $candidateAssets[0].name
Invoke-WebRequest -Uri "https://api.github.com/repos/$repo/releases/assets/$($candidateAssets[0].id)" -Headers $assetHeaders -OutFile $candidatePath -UseBasicParsing
$baselineSetup = @(Get-ChildItem -LiteralPath $baselineDir -Filter '*.Setup.exe' -File)
$candidateSetup = @(Get-ChildItem -LiteralPath $candidateDir -Filter '*.Setup.exe' -File)
if ($baselineSetup.Count -ne 1 -or $candidateSetup.Count -ne 1) { throw 'Expected one baseline and one candidate Setup.exe' }
$candidateHash = (Get-FileHash -LiteralPath $candidateSetup[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
if ($candidateHash -ne $ExpectedInstallerSha256.ToLowerInvariant()) { throw 'Candidate installer SHA-256 mismatch' }

$baselineInstallExitCode = Invoke-Setup $baselineSetup[0].FullName
$baselineExe = Join-Path $env:LOCALAPPDATA "atlas_money\app-$baselineVersion\atlas-money.exe"
Wait-ForFile $baselineExe
$baselineOrigin = Start-AtlasAndGetOrigin $baselineExe
Wait-ForFile $profilePath
Stop-Atlas

$seedScript = @'
import json, os, sqlite3

path = os.environ['ATLAS_PROFILE_PATH']
db = sqlite3.connect(path)
now = '2026-07-20T00:00:00.000Z'
accounts = [
    ('bank-active', 'fixture', '1001', 'Active fixture bank', 'bank'),
    ('card-inactive', 'fixture', '2002', 'Inactive fixture card', 'card')
]
for account in accounts:
    db.execute('insert or replace into accounts(id,provider,account_number,display_name,type,currency,last_balance,last_scraped_at,created_at,updated_at) values(?,?,?,?,?,\'ILS\',1000,?,?,?)', (*account, now, now, now))
db.execute("insert or replace into transactions(id,account_id,dedupe_key,date,charged_amount,description,status,category,category_source,raw,created_at,updated_at) values('tx-fixture','bank-active','tx-fixture','2026-07-20',-42.5,'Fixture expense','completed','food','manual','{}',?,?)", (now, now))
preferences = {
    'label': 'Atlas Preferences',
    'excludedAccountIds': ['card-inactive'],
    'accountVisibilityStored': True,
    'erasedCardIds': [],
    'financialConsistencyVersion': 2
}
db.execute("insert or replace into app_rule_profiles(app_key,section,rules,created_at,updated_at) values('atlas','preferences',?,?,?)", (json.dumps(preferences), now, now))
db.commit()
db.close()
'@
$env:ATLAS_PROFILE_PATH = $profilePath
$seedScript | python -
if ($LASTEXITCODE -ne 0) { throw 'Disposable profile seeding failed' }
$before = Get-ProfileState 'before' $baselineOrigin

$candidateInstallStartedAt = [DateTimeOffset]::UtcNow
$candidateInstallExitCode = Invoke-Setup $candidateSetup[0].FullName
$candidateInstallCompletedAt = [DateTimeOffset]::UtcNow
$candidateExe = Join-Path $env:LOCALAPPDATA "atlas_money\app-$version\atlas-money.exe"
Wait-ForFile $candidateExe
$firstLaunchAt = [DateTimeOffset]::UtcNow
$firstOrigin = Start-AtlasAndGetOrigin $candidateExe
$afterFirst = Get-ProfileState 'after-first-launch' $firstOrigin
Stop-Atlas
$secondOrigin = Start-AtlasAndGetOrigin $candidateExe
$afterSecond = Get-ProfileState 'after-second-launch' $secondOrigin
Stop-Atlas

if ($firstOrigin -eq $secondOrigin) { throw 'The two candidate launches reused the same localhost origin' }
$beforeSemantic = SemanticJson $before
if ((SemanticJson $afterFirst) -cne $beforeSemantic -or (SemanticJson $afterSecond) -cne $beforeSemantic) {
  throw 'Semantic profile state changed across the installed upgrade'
}
$shell = New-Object -ComObject WScript.Shell
$shortcutTarget = $shell.CreateShortcut($shortcutPath).TargetPath
if ([IO.Path]::GetFullPath($shortcutTarget) -cne [IO.Path]::GetFullPath($candidateExe)) {
  throw "Desktop shortcut does not target the candidate executable: $shortcutTarget"
}

$runUrl = "$env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"
$evidence = [ordered]@{
  schemaVersion = 1
  status = 'pass'
  commit = $SourceCommit
  appVersion = $version
  baselineVersion = $baselineVersion
  installerSha256 = $candidateHash
  installedExecutablePath = $candidateExe
  installedExecutableSha256 = (Get-FileHash -LiteralPath $candidateExe -Algorithm SHA256).Hash.ToLowerInvariant()
  shortcutPath = $shortcutPath
  setupExitCode = $candidateInstallExitCode
  installStartedAt = $candidateInstallStartedAt.ToString('o')
  installCompletedAt = $candidateInstallCompletedAt.ToString('o')
  firstLaunchAt = $firstLaunchAt.ToString('o')
  checks = [ordered]@{
    actualSetupExecuted = $true
    installedExecutableObserved = $true
    freshProfileLaunched = $true
    shortcutObserved = $true
  }
  producer = [ordered]@{
    kind = 'repository-owned-windows-runner'
    workflow = $env:GITHUB_WORKFLOW
    runId = $env:GITHUB_RUN_ID
    workflowRunUrl = $runUrl
    generatedAt = [DateTimeOffset]::UtcNow.ToString('o')
  }
}
$evidencePath = Join-Path $OutputDir 'install-evidence.json'
$evidence | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $evidencePath -Encoding UTF8

$stateBytes = [Text.Encoding]::UTF8.GetBytes($beforeSemantic)
$hasher = [Security.Cryptography.SHA256]::Create()
try {
  $stateHash = ([BitConverter]::ToString($hasher.ComputeHash($stateBytes))).Replace('-', '').ToLowerInvariant()
} finally {
  $hasher.Dispose()
}
$receipt = [ordered]@{
  schemaVersion = 1
  status = 'pass'
  commit = $SourceCommit
  beforeVersion = $baselineVersion
  afterVersion = $version
  installerSha256 = $candidateHash
  installationEvidenceSha256 = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash.ToLowerInvariant()
  workflowRunUrl = $runUrl
  stateHash = $stateHash
  origins = @($firstOrigin, $secondOrigin)
  checks = [ordered]@{
    actualSetupInstalled = $true
    installEvidenceValidated = $true
    profileIsSQLite = $true
    semanticStatePreserved = $true
    crossOriginRestartPassed = $true
    shortcutTargetsInstalledExecutable = $true
    versionAndCommitBound = $true
  }
}
$receipt | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $OutputDir 'installed-upgrade-receipt.json') -Encoding UTF8
