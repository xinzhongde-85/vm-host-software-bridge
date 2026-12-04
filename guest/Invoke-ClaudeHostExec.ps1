param(
    [Parameter(Mandatory=$true)][ValidateSet('capabilities','register_runner','submit','status','tail','stop')][string]$Operation,
    [Parameter(Mandatory=$true)][string]$Json,
    [Parameter(Mandatory=$true)][string]$HostAddress
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$key=Join-Path $env:USERPROFILE '.ssh\claude-hostexec-ed25519'
$knownHosts='Z:\hostexec\hostexec_known_hosts'
$ssh=Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'
if(-not(Test-Path -LiteralPath $key -PathType Leaf)){throw "SSH private key not found at $key"}
if(-not(Test-Path -LiteralPath $knownHosts -PathType Leaf)){throw "Pinned host key file not found at $knownHosts"}
if(-not(Test-Path -LiteralPath $ssh -PathType Leaf)){throw 'Windows OpenSSH client is unavailable.'}
$request=$Json|ConvertFrom-Json -ErrorAction Stop
if([string]$request.op -ne $Operation){throw 'Operation does not match JSON request.'}
$wire=$request|ConvertTo-Json -Compress -Depth 8
$sshArgs=@('-T','-i',$key,'-p','2222','-o','BatchMode=yes','-o','IdentitiesOnly=yes','-o','StrictHostKeyChecking=yes','-o',"UserKnownHostsFile=$knownHosts",'-o','ConnectTimeout=5',"ClaudeHostExec@$HostAddress")
$response=$wire|& $ssh @sshArgs
if($LASTEXITCODE -ne 0){throw "Host execution transport failed with SSH exit code $LASTEXITCODE"}
$responseLines=@($response)
if($responseLines.Count -ne 1){throw "Host did not return exactly one JSON response (lines=$($responseLines.Count))."}
[string]$responseLines[0]|ConvertFrom-Json -ErrorAction Stop
