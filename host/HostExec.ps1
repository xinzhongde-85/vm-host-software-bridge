$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script:hostExecStage = 'request_dispatch'

# Forced SSH command: accepts exactly one bounded JSON request on stdin.
$base = Join-Path $env:ProgramData 'ClaudeHostExec'
$jobRoot = Join-Path $base 'jobs'
# Machine-specific values live in hostexec.config.json next to this script.
$config = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSCommandPath) 'hostexec.config.json') -Raw | ConvertFrom-Json -AsHashtable
$shares = [ordered]@{}
foreach ($key in ($config.shares.Keys | Sort-Object)) { $shares[$key] = [string]$config.shares[$key] }
$tools = $config.tools
$softwareProfilePath = Join-Path (Split-Path -Parent $PSCommandPath) 'host_software_profiles.json'
$softwareProfileConfig = Get-Content -LiteralPath $softwareProfilePath -Raw | ConvertFrom-Json
function Send-Result($value) { [Console]::Out.WriteLine(($value | ConvertTo-Json -Compress -Depth 8)) }
function Set-JsonProperty($object,[string]$name,$value) {
    $property=$object.PSObject.Properties[$name]
    if($null -ne $property){$property.Value=$value}
    else{Add-Member -InputObject $object -MemberType NoteProperty -Name $name -Value $value -Force}
}
function Resolve-SharePath([string]$share, [string]$relative) {
    if (-not $shares.Contains($share)) { throw 'Unknown share.' }
    if ([IO.Path]::IsPathRooted($relative)) { throw 'Path must be relative to a named share.' }
    $root = [IO.Path]::GetFullPath($shares[$share]).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($relative) -or $relative -eq '.') { $full=$root }
    else { $full = [IO.Path]::GetFullPath((Join-Path $root $relative)) }
    if ($full -ne $root -and -not $full.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Path escapes the selected share.' }
    $cursor = [IO.Path]::GetFullPath($shares[$share])
    $inside = if($full -eq $root){''}else{$full.Substring($root.Length+1)}
    foreach ($part in ($inside -split '[\\/]')) {
        if ([string]::IsNullOrEmpty($part)) { continue }
        $cursor = Join-Path $cursor $part
        if ((Get-Item -LiteralPath $cursor -Force -ErrorAction Stop).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'Reparse points are not allowed in submitted paths.' }
    }
    if (-not (Test-Path -LiteralPath $full)) { throw 'Path not found.' }
    return $full
}
function Resolve-ShareOutputPath([string]$share, [string]$relative) {
    if (-not $shares.Contains($share) -or $share -notin @('Q','L','M','Z')) { throw 'Output must use a writable named share.' }
    if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative)) { throw 'Output path must be relative to a writable share.' }
    $root = [IO.Path]::GetFullPath($shares[$share]).TrimEnd('\')
    $full = [IO.Path]::GetFullPath((Join-Path $root $relative))
    if ($full -eq $root -or -not $full.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Output path escapes the selected share.' }
    $cursor = $root
    $parts = $full.Substring($root.Length+1) -split '[\\/]'
    for ($i=0; $i -lt $parts.Count-1; $i++) {
        if ([string]::IsNullOrWhiteSpace($parts[$i])) { continue }
        $cursor = Join-Path $cursor $parts[$i]
        if (-not (Test-Path -LiteralPath $cursor -PathType Container)) { throw 'Output parent directory must already exist.' }
        if ((Get-Item -LiteralPath $cursor -Force -ErrorAction Stop).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'Reparse points are not allowed in output paths.' }
    }
    if (Test-Path -LiteralPath $full) {
        if ((Get-Item -LiteralPath $full -Force -ErrorAction Stop).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'Reparse points are not allowed in output paths.' }
    }
    return $full
}
function Get-AppContainerSid([string]$profile) {
    $source = Join-Path (Split-Path -Parent $PSCommandPath) 'HostExecNative.cs'
    if (-not ('ClaudeHostExecNative' -as [type])) { Add-Type -TypeDefinition (Get-Content -LiteralPath $source -Raw) -Language CSharp -ErrorAction Stop }
    return [ClaudeHostExecNative]::GetProfileSid($profile)
}
function Grant-JobFolder([string]$folder, [string]$sid) {
    $acl = Get-Acl -LiteralPath $folder
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $common = @(@('NT AUTHORITY\SYSTEM','FullControl'),@('BUILTIN\Administrators','FullControl'),@('ClaudeHostExec','Modify'),@($sid,'ReadAndExecute'))
    foreach ($entry in $common) {
        $identity=$entry[0]
        if ($identity -eq $sid) { $principal = [Security.Principal.SecurityIdentifier]::new($sid) }
        else { $principal = [Security.Principal.NTAccount]::new($identity) }
        $rights = [Security.AccessControl.FileSystemRights]::$($entry[1])
        $rule = [Security.AccessControl.FileSystemAccessRule]::new($principal, $rights, $inherit, [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow)
        [void]$acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $folder -AclObject $acl
}
function Set-JobSubdirAcl([string]$folder,[string]$appRights,[string]$sid) {
    $acl=Get-Acl -LiteralPath $folder; $acl.SetAccessRuleProtection($true,$false)
    $inherit=[Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    foreach($entry in @(@('NT AUTHORITY\SYSTEM','FullControl'),@('BUILTIN\Administrators','FullControl'),@('ClaudeHostExec','Modify'),@($sid,$appRights))){
        if($entry[0] -eq $sid){$principal=[Security.Principal.SecurityIdentifier]::new($sid)}else{$principal=[Security.Principal.NTAccount]::new($entry[0])}
        $rule=[Security.AccessControl.FileSystemAccessRule]::new($principal,[Security.AccessControl.FileSystemRights]::$($entry[1]),$inherit,[Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Allow);[void]$acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $folder -AclObject $acl
}
function Get-JobFolder([string]$id) {
    $parsed = [guid]::Empty
    if (-not [guid]::TryParseExact($id, 'N', [ref]$parsed)) { throw 'Invalid job id.' }
    $folder = Join-Path $jobRoot $parsed.ToString('N')
    $manifest = Join-Path $folder 'job.json'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw 'Unknown job id.' }
    return $folder
}
function Get-ProcessTree([int]$rootPid) {
    $all = @(Get-CimInstance Win32_Process -ErrorAction Stop | Select-Object ProcessId, ParentProcessId)
    $ids = [System.Collections.Generic.List[int]]::new(); $ids.Add($rootPid)
    for ($i = 0; $i -lt $ids.Count; $i++) {
        foreach ($proc in $all) { if ([int]$proc.ParentProcessId -eq $ids[$i] -and -not $ids.Contains([int]$proc.ProcessId)) { $ids.Add([int]$proc.ProcessId) } }
    }
    return @($ids | Select-Object -Unique)
}
function Test-ManagedRunner($job,[string]$folder) {
    try {
        if(-not $job.createdFileTime){return $false}
        $startFileTime=$job.createdFileTime
        if($job.PSObject.Properties['runnerCreatedFileTime'] -and $job.runnerCreatedFileTime){$startFileTime=$job.runnerCreatedFileTime}
        $created=[DateTime]::FromFileTimeUtc([long]$startFileTime)
        $proc=Get-Process -Id ([int]$job.pid) -ErrorAction Stop
        if(-not $proc -or $proc.ProcessName -ne 'python'){return $false}
        $started=$proc.StartTime.ToUniversalTime()
        return ($started -ge $created.AddSeconds(-3) -and $started -le $created.AddSeconds(30))
    } catch { return $false }
}
function Register-ScheduledRunner {
    return [ordered]@{ ok = $true; state = 'not_required'; launcher = 'OpenSSH breakaway AppContainer worker'; network_capabilities = @() }
}
function Get-FixedApplicationVersions {
    # Read only fixed executable version resources. Do not launch licensed products,
    # contact license servers, accept caller paths, or create retained job records.
    $fixed = @($config.application_versions)
    $rows = foreach($item in $fixed){
        $markerOk = (-not $item.marker) -or (Test-Path -LiteralPath $item.marker -PathType Leaf)
        if($markerOk -and (Test-Path -LiteralPath $item.path -PathType Leaf)){
            $info=[Diagnostics.FileVersionInfo]::GetVersionInfo($item.path)
            [ordered]@{name=$item.name;label=$item.label;installed=$true;path=$item.path;file_version=$info.FileVersion;product_version=$info.ProductVersion;product_name=$info.ProductName;source='fixed executable version resource';launched=$false;license_checked=$false}
        }else{
            [ordered]@{name=$item.name;label=$item.label;installed=$false;path=$item.path;file_version=$null;product_version=$null;product_name=$null;source='fixed installation path';launched=$false;license_checked=$false}
        }
    }
    return [ordered]@{ok=$true;query='fixed_local_file_metadata';retained_job_record=$false;applications=@($rows)}
}
function Invoke-FixedLocalQuery([string]$toolName,[string]$workingDirectory,[string[]]$nativeArgs,[string]$stdoutPath,[string]$stderrPath) {
    if($toolName -notin @('git_status','gpu_query')){throw 'Fixed local query type is not allowed.'}
    if($toolName -eq 'git_status'){
        $gitFile=Join-Path $workingDirectory '.git'
        $expectedGitLine='gitdir: '+[string]$config.git.git_dir.Replace('\','/')
        if(-not (Test-Path -LiteralPath $gitFile -PathType Leaf) -or (Get-Content -LiteralPath $gitFile -Raw).Trim() -ne $expectedGitLine){
            throw 'Q worktree Git identity changed; status query refused.'
        }
        $gitDir=[string]$config.git.git_dir
        $configFiles=@((Join-Path $gitDir 'config.worktree'),([string]$config.git.common_config))
        foreach($configFile in $configFiles){
            if(-not (Test-Path -LiteralPath $configFile -PathType Leaf)){continue}
            $configText=Get-Content -LiteralPath $configFile -Raw
            if($configText -match '(?im)^\s*\[\s*include(?:if\s+[^\]]+)?\s*\]' -or $configText -match '(?im)^\s*\[(?:filter\s+[^\]]+|core)\s*\][\s\S]*?^\s*(?:clean|process|fsmonitor)\s*='){
                throw 'Git config includes or external filters/watchers are present; status query refused.'
            }
        }
    }
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=$tools[$toolName]
    $psi.WorkingDirectory=$workingDirectory
    $psi.UseShellExecute=$false
    $psi.CreateNoWindow=$true
    $psi.RedirectStandardOutput=$true
    $psi.RedirectStandardError=$true
    $psi.StandardOutputEncoding=[Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding=[Text.UTF8Encoding]::new($false)
    $machineEnvironment=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -ErrorAction Stop
    if($toolName -eq 'git_status'){
        $psi.Environment.Clear()
        foreach($name in @('SystemRoot','windir','SystemDrive','ProgramFiles','ProgramFiles(x86)','ProgramW6432','ProgramData','ALLUSERSPROFILE','CommonProgramFiles','CommonProgramFiles(x86)','CommonProgramW6432','OS','COMPUTERNAME','NUMBER_OF_PROCESSORS','PROCESSOR_ARCHITECTURE','PROCESSOR_IDENTIFIER','PROCESSOR_LEVEL','PROCESSOR_REVISION')){
            if($name -ieq 'SystemRoot'){$value=$env:SystemRoot}
            elseif($name -ieq 'windir'){$value=$env:WINDIR}
            else{$value=[Environment]::GetEnvironmentVariable($name,'Machine')}
            if(-not $value){$machineProperty=$machineEnvironment.PSObject.Properties[$name];if($machineProperty){$value=[string]$machineProperty.Value}}
            if($value){$psi.Environment[$name]=[Environment]::ExpandEnvironmentVariables($value)}
        }
        $psi.Environment['PATH']=[Environment]::ExpandEnvironmentVariables([string]$machineEnvironment.Path)
        $psi.Environment['TEMP']='C:\Windows\Temp';$psi.Environment['TMP']='C:\Windows\Temp'
        $psi.Environment['GIT_CONFIG_NOSYSTEM']='1'
        $psi.Environment['GIT_CONFIG_GLOBAL']='NUL'
        $psi.Environment['GIT_TERMINAL_PROMPT']='0'
        $psi.Environment['GIT_OPTIONAL_LOCKS']='0'
        $psi.Environment['GIT_PAGER']='cat'
    }else{
        # Inherit the host service account environment required by NVML, but use
        # only the machine PATH. The executable, working directory, and query
        # arguments are all fixed below and cannot be supplied by the guest.
        $psi.Environment['PATH']=[Environment]::ExpandEnvironmentVariables([string]$machineEnvironment.Path)
    }
    foreach($arg in $nativeArgs){[void]$psi.ArgumentList.Add($arg)}
    $process=[Diagnostics.Process]::new()
    $process.StartInfo=$psi
    $stdout='';$stderr='';$exitCode=125;$timedOut=$false
    try {
        if(-not $process.Start()){throw 'Git status process did not start.'}
        $stdoutTask=$process.StandardOutput.ReadToEndAsync()
        $stderrTask=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit(10000)){
            $timedOut=$true
            try{$process.Kill($true)}catch{}
            [void]$process.WaitForExit(3000)
            $exitCode=124
            $stderr='Git status exceeded the 10 second limit.'
        }else{
            $stdout=$stdoutTask.GetAwaiter().GetResult()
            $stderr=$stderrTask.GetAwaiter().GetResult()
            $exitCode=[int]$process.ExitCode
        }
    } catch {
        $stderr=$_.Exception.Message
        $exitCode=125
    } finally { $process.Dispose() }
    $encoding=[Text.UTF8Encoding]::new($false)
    $stdoutBytes=$encoding.GetBytes($stdout);$stderrBytes=$encoding.GetBytes($stderr)
    $maxBytes=1048576;$stdoutDropped=[Math]::Max(0,$stdoutBytes.Length-$maxBytes);$stderrDropped=[Math]::Max(0,$stderrBytes.Length-$maxBytes)
    if($stdoutDropped){$stdoutBytes=$stdoutBytes[0..($maxBytes-1)]}
    if($stderrDropped){$stderrBytes=$stderrBytes[0..($maxBytes-1)]}
    [IO.File]::WriteAllBytes($stdoutPath,$stdoutBytes);[IO.File]::WriteAllBytes($stderrPath,$stderrBytes)
    return [ordered]@{exit_code=$exitCode;stdout_bytes=[long]$stdoutBytes.Length;stderr_bytes=[long]$stderrBytes.Length;stdout_dropped_bytes=[long]$stdoutDropped;stderr_dropped_bytes=[long]$stderrDropped;timed_out=$timedOut}
}
try {
    $folder=$null
    $line = [Console]::In.ReadLine()
    if ($null -eq $line -or [Text.Encoding]::UTF8.GetByteCount($line) -gt 65536) { throw 'Missing request or request exceeds 64 KiB.' }
    $request = $line | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    switch ([string]$request.op) {
        'register_runner' {
            Send-Result (Register-ScheduledRunner)
        }
        'capabilities' {
            $shareInfo = foreach ($key in $shares.Keys) { [ordered]@{ id = $key; access = if ($key -in @('Q','L','M','Z')) { 'read_write' } else { 'read_only' } } }
            $toolExecution=[ordered]@{python312='AppContainer without network capabilities';python313='AppContainer without network capabilities';host_software_submit='registered software profiles run as the non-administrator ClaudeHostExec standard user; fixed executable/profile and share-root validation, no caller-selected executable path or arbitrary shell';gpu_query='fixed local NVIDIA telemetry query under restricted account; no shell or caller-supplied arguments';git_status='fixed read-only Q worktree status under restricted account; no shell, pager, hooks, fsmonitor, or Git network protocol';app_versions='fixed local executable version-resource reads; no application launch or license check';matlab_smoke='fixed MATLAB R2025b batch arithmetic/version smoke task in AppContainer without network capabilities';abaqus_odb_smoke='fixed one-element Abaqus smoke simulation plus read-only ODB summary in AppContainer without network capabilities'}
            Send-Result ([ordered]@{ ok = $true; protocol = 'claude-hostexec-v1'; tools = @('python312','python313','git_status','gpu_query','app_versions','matlab_smoke','abaqus_odb_smoke','host_software_submit'); tool_execution=$toolExecution; software_profiles=$softwareProfileConfig.profiles; execution_isolation = 'Existing fixed Python and smoke tasks remain in AppContainer; registered software profiles run under the non-administrator ClaudeHostExec user token with share-root path validation'; max_active_jobs=2; max_retained_jobs=64; retained_job_policy='All asynchronous Python, fixed app smoke, and profile tasks share the existing two-active/64-retained queue; fixed GPU, Git, and application metadata queries remain synchronous'; log_limit_bytes_per_stream=16777216; writable_task_shares=@('Q','L','M','Z'); shares = @($shareInfo) })
        }
        'application_versions' {
            if($request.Count -ne 1){throw 'application_versions takes no arguments.'}
            Send-Result (Get-FixedApplicationVersions)
        }
        'submit' {
            $tool = [string]$request.tool
            $isHostSoftware = $tool -eq 'host_software'
            $softwareProfile = $null
            $profileName = $null
            if ($isHostSoftware) {
                $profileName = [string]$request.profile
                $profileProperty = $softwareProfileConfig.profiles.PSObject.Properties[$profileName]
                if ($null -eq $profileProperty) { throw 'Software profile is not registered.' }
                $softwareProfile = $profileProperty.Value
                $allowedRequest = @('op','tool','profile','share','cwd','wait_ms','args','script','input_file','output_file','odb_reader_script','cpus')
                if (@($request.Keys | Where-Object { $_ -notin $allowedRequest }).Count) { throw 'Unexpected software task field.' }
                if ([string]$request.share -notin @('Q','L','M','Z')) { throw 'Software tasks can write only to Q, L, M, or Z shares.' }
            } elseif (-not $tools.ContainsKey($tool)) { throw 'This task type is not enabled.' }
            if($tool -in @('python312','python313','matlab_smoke','abaqus_odb_smoke') -or $isHostSoftware){
                $existingJobs=@(Get-ChildItem -LiteralPath $jobRoot -Directory -Force -ErrorAction Stop)
                if($existingJobs.Count -ge 64){throw 'Retained job limit reached; ask the host owner to archive or remove completed job records.'}
                $activeJobs=0
                foreach($existing in $existingJobs){
                    $mPath=Join-Path $existing.FullName 'job.json'
                    if(-not(Test-Path -LiteralPath $mPath)){continue}
                    try {
                        $oldJob=Get-Content -LiteralPath $mPath -Raw|ConvertFrom-Json
                        $oldExitPath=Join-Path (Join-Path $existing.FullName 'output') 'exit.json'
                        $oldAlive=Test-ManagedRunner $oldJob $existing.FullName
                        $ageSeconds=([DateTime]::UtcNow-[DateTime]::Parse([string]$oldJob.createdUtc).ToUniversalTime()).TotalSeconds
                        if($oldJob.status -eq 'queued' -and $ageSeconds -gt 30){$oldJob.status='failed';Set-JsonProperty $oldJob 'error' 'Stale queued request had no worker launcher.';Set-JsonProperty $oldJob 'completedUtc' ([DateTime]::UtcNow.ToString('o'))}
                        elseif($oldJob.status -eq 'starting' -and -not $oldAlive -and $ageSeconds -gt 60){$oldJob.status='failed';Set-JsonProperty $oldJob 'error' 'Stale starting request had no managed worker.';Set-JsonProperty $oldJob 'completedUtc' ([DateTime]::UtcNow.ToString('o'))}
                        elseif($oldJob.status -eq 'stopping' -and -not $oldAlive){$oldJob.status='stopped';Set-JsonProperty $oldJob 'completedUtc' ([DateTime]::UtcNow.ToString('o'))}
                        elseif($oldJob.status -eq 'running' -and -not $oldAlive){
                            if(Test-Path -LiteralPath $oldExitPath){$oldExit=Get-Content -LiteralPath $oldExitPath -Raw|ConvertFrom-Json;$oldJob.status=if([long]$oldExit.exit_code -eq 0){'completed'}else{'failed'};Set-JsonProperty $oldJob 'exitCode' ([long]$oldExit.exit_code)}
                            else{$oldJob.status='failed';Set-JsonProperty $oldJob 'error' 'Worker exited without exit.json.'}
                            Set-JsonProperty $oldJob 'completedUtc' ([DateTime]::UtcNow.ToString('o'))
                        }
                        if($oldJob.status -in @('queued','starting','stopping') -or ($oldJob.status -eq 'running' -and $oldAlive)){$activeJobs++}
                        if($oldJob.status -in @('failed','stopped','completed')){$oldJob|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath $mPath -Encoding utf8}
                    } catch {}
                }
                if($activeJobs -ge 2){throw 'Concurrent job limit reached (2).'}
            }
            $isAppSmoke = $tool -in @('matlab_smoke','abaqus_odb_smoke')
            if($isAppSmoke){
                if([string]$request.share -ne 'Z' -or [string]$request.cwd -ne 'hostexec' -or @($request.args).Count -ne 0){throw 'Fixed app smoke calls accept no arguments and only the fixed Z hostexec context.'}
                $cwd=[IO.Path]::GetFullPath($shares.Z)
            }else{
                $cwd = Resolve-SharePath ([string]$request.share) ([string]$request.cwd)
                if (-not (Test-Path -LiteralPath $cwd -PathType Container)) { throw 'cwd must be a directory.' }
            }
            $waitMs=0
            if($request.Contains('wait_ms') -and (-not [int]::TryParse([string]$request.wait_ms,[ref]$waitMs) -or $waitMs -lt 0 -or $waitMs -gt 10000)){throw 'wait_ms must be an integer from 0 through 10000.'}
            $id = [guid]::NewGuid().ToString('N')
            $argsList = @()
            if ($request.Contains('args')) { $argsList = @($request.args | ForEach-Object { [string]$_ }) }
            if ($argsList.Count -gt 64 -or ($argsList | Where-Object { $_.Length -gt 4096 })) { throw 'Argument limit exceeded.' }
            if ($isHostSoftware) {
                $hostArgs = @()
                if ($request.Contains('args')) { $hostArgs = @($request.args | ForEach-Object { [string]$_ }) }
                if ($hostArgs.Count -gt 64 -or ($hostArgs | Where-Object { $_.Length -gt 4096 })) { throw 'Argument limit exceeded.' }
                $runEnv = [ordered]@{}
                foreach ($key in @($softwareProfile.inherit_env)) {
                    $item = Get-Item -LiteralPath ("Env:\" + [string]$key) -ErrorAction SilentlyContinue
                    if ($null -ne $item) { $runEnv[[string]$key] = [string]$item.Value }
                }
                $profileEnvProperty = $softwareProfile.PSObject.Properties['env']
                if ($null -ne $profileEnvProperty -and $null -ne $profileEnvProperty.Value) { foreach ($property in $profileEnvProperty.Value.PSObject.Properties) { $runEnv[$property.Name] = [string]$property.Value } }
                $exe = [string]$softwareProfile.exe
                $runSteps = @()
                switch ([string]$softwareProfile.mode) {
                    'script' {
                        if (-not $request.Contains('script')) { throw 'This profile requires a script path.' }
                        $script = Resolve-SharePath ([string]$request.share) ([string]$request.script)
                        if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { throw 'Script must be an existing file in the selected writable share.' }
                        $extension = [IO.Path]::GetExtension($script).ToLowerInvariant()
                        $expectedExtension = switch ($profileName) { 'host_python312' { '.py' } 'host_python313' { '.py' } 'powershell51' { '.ps1' } 'node24' { '.js' } 'abaqus_python' { '.py' } default { '' } }
                        if ($extension -ne $expectedExtension) { throw 'Script extension does not match the selected software profile.' }
                        $profileArgs = @($softwareProfile.fixed_args | ForEach-Object { [string]$_ }) + @($script) + $hostArgs
                        $runSteps = @([ordered]@{ exe=$exe; args=$profileArgs; cwd=$cwd })
                    }
                    'ffmpeg' {
                        if (-not $request.Contains('input_file') -or -not $request.Contains('output_file')) { throw 'FFmpeg requires input_file and output_file relative to the selected share.' }
                        $inputPath = Resolve-SharePath ([string]$request.share) ([string]$request.input_file)
                        $outputPath = Resolve-ShareOutputPath ([string]$request.share) ([string]$request.output_file)
                        if (Test-Path -LiteralPath $outputPath) { throw 'FFmpeg output_file already exists; choose a new output name.' }
                        $forbidden = @('-i','-y','-n','-f','-progress','-report','-filter_script','-filter_complex_script','-pass','-passlogfile','-attach','-dump_attachment','-protocol_whitelist','-protocol_blacklist')
                        if ($hostArgs | Where-Object { $_ -in $forbidden -or $_ -match '[\\/]' -or ($_ -match ':' -and $_ -notmatch '^-[A-Za-z0-9_-]+:[A-Za-z0-9_-]+$') -or $_ -match '^https?://' }) { throw 'FFmpeg options may not select paths, protocols, inputs, or alternate outputs.' }
                        $profileArgs = @($softwareProfile.fixed_args | ForEach-Object { [string]$_ }) + $hostArgs + @('-i',$inputPath,$outputPath)
                        $runSteps = @([ordered]@{ exe=$exe; args=$profileArgs; cwd=$cwd })
                    }
                    'comsol_batch' {
                        if (-not $request.Contains('input_file') -or -not $request.Contains('output_file')) { throw 'COMSOL requires input_file and output_file relative to the selected share.' }
                        if ($hostArgs.Count) { throw 'COMSOL batch accepts only the typed input_file and output_file fields.' }
                        $inputPath = Resolve-SharePath ([string]$request.share) ([string]$request.input_file)
                        if ([IO.Path]::GetExtension($inputPath) -ine '.mph') { throw 'COMSOL input_file must be an existing .mph model.' }
                        $outputPath = Resolve-ShareOutputPath ([string]$request.share) ([string]$request.output_file)
                        if ([IO.Path]::GetExtension($outputPath) -ine '.mph') { throw 'COMSOL output_file must use the .mph extension.' }
                        if (Test-Path -LiteralPath $outputPath) { throw 'COMSOL output_file already exists; choose a new output name.' }
                        $batchLog = Join-Path $cwd ($id.Substring(0,12) + '.comsol.log')
                        $profileArgs = @($softwareProfile.fixed_args | ForEach-Object { [string]$_ }) + @('-batchlogout','-batchlog',$batchLog,'-inputfile',$inputPath,'-outputfile',$outputPath)
                        $runSteps = @([ordered]@{ exe=$exe; args=$profileArgs; cwd=$cwd })
                    }                    'abaqus_solver' {
                        if (-not $request.Contains('input_file')) { throw 'Abaqus requires an existing input_file relative to the selected share.' }
                        $inputPath = Resolve-SharePath ([string]$request.share) ([string]$request.input_file)
                        if ([IO.Path]::GetExtension($inputPath) -ine '.inp') { throw 'Abaqus input_file must be an .inp file.' }
                        $cpus = 1
                        if ($request.Contains('cpus') -and (-not [int]::TryParse([string]$request.cpus,[ref]$cpus) -or $cpus -lt 1 -or $cpus -gt 32)) { throw 'cpus must be an integer from 1 through 32.' }
                        $jobName = 'claude_' + $id.Substring(0,12)
                        if ($jobName -notmatch '^[A-Za-z0-9_]{1,80}$') { throw 'Generated Abaqus job name is invalid.' }
                        # Abaqus uses `analysis` as a standalone phase option; it is not
                        # an analysis=standard/explicit key-value pair. The INP keywords
                        # determine whether Standard or Explicit is invoked.
                        # Keep each Abaqus option as its own argv element. In PowerShell,
                        # unparenthesized concatenations inside @(...,...) collapse here
                        # into one string, which Abaqus then reads as a job name with spaces.
                        $solverArgs = @("job=$jobName", "input=$inputPath", "cpus=$cpus", 'interactive', 'analysis')
                        $runSteps += [ordered]@{ exe=$exe; args=$solverArgs; cwd=$cwd }
                        if ($request.Contains('odb_reader_script')) {
                            $reader = Resolve-SharePath ([string]$request.share) ([string]$request.odb_reader_script)
                            if ([IO.Path]::GetExtension($reader) -ine '.py') { throw 'odb_reader_script must be an existing Python file in the selected share.' }
                            $readerExe = [string]$softwareProfile.reader_exe
                            if (-not (Test-Path -LiteralPath $readerExe -PathType Leaf)) { throw 'Configured Abaqus Python reader is unavailable.' }
                            $odbPath = Join-Path $cwd ($jobName+'.odb')
                            $runSteps += [ordered]@{ exe=$readerExe; args=@($reader,$odbPath); cwd=$cwd }
                        }
                    }
                    default { throw 'Configured software profile mode is unsupported.' }
                }
                if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Configured software executable is unavailable.' }
                foreach ($step in $runSteps) { if (-not (Test-Path -LiteralPath $step.exe -PathType Leaf)) { throw 'A configured task executable is unavailable.' } }
                $argsList = @()
                $runTimeoutSeconds = [int]$softwareProfile.timeout_seconds
                if ($runTimeoutSeconds -lt 1 -or $runTimeoutSeconds -gt 86400) { throw 'Configured profile timeout is invalid.' }
                $launchHostUserProfile = $true
            } elseif ($tool -in @('python312','python313')) {
                $script = Resolve-SharePath ([string]$request.share) ([string]$request.script)
                if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { throw 'Python script must be an existing file in the selected share.' }
                $argsList = @($script) + $argsList
            } elseif ($tool -eq 'git_status') {
                if([string]$request.share -ne 'Q' -or $cwd -ne [IO.Path]::GetFullPath($shares.Q)){throw 'Git status is limited to the Q Claude worktree root.'}
                $gitDir = Join-Path $cwd '.git'
                if (-not (Test-Path -LiteralPath $gitDir -PathType Any)) { throw 'Git status is limited to the repository root.' }
                $argsList = @('-c','core.fsmonitor=false','-c','core.untrackedCache=false','status','--short','--branch','--no-renames')
            } elseif ($tool -eq 'gpu_query') {
                $argsList = @('--query-gpu=name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu','--format=csv,noheader,nounits')
                if([string]$request.share -ne 'Z' -or $cwd -ne [IO.Path]::GetFullPath($shares.Z)){throw 'GPU query accepts only the fixed Z workspace request context.'}
            } elseif($tool -eq 'matlab_smoke') {
                $argsList=@('-batch',"fprintf('MATLAB_SMOKE_OK version=%s arithmetic=%d\n',version,2+2);")
            } elseif($tool -eq 'abaqus_odb_smoke') {
                $argsList=@()
            }
            if (-not $isHostSoftware -and -not (Test-Path -LiteralPath $tools[$tool] -PathType Leaf)) { throw 'Tool binary is unavailable.' }
            $folder = Join-Path $jobRoot $id
            New-Item -ItemType Directory -Path $folder | Out-Null
            $profile = switch ($tool) {
                'matlab_smoke' { 'ClaudeHostExecMatlabProbe' }
                'abaqus_odb_smoke' { 'ClaudeHostExecAbaqusProbe' }
                default { 'ClaudeHostExecWorker' }
            }
            if ($isHostSoftware) {
                $acl = Get-Acl -LiteralPath $folder
                $acl.SetAccessRuleProtection($true, $false)
                foreach ($entry in @(@('NT AUTHORITY\SYSTEM','FullControl'),@('BUILTIN\Administrators','FullControl'),@('ClaudeHostExec','Modify'))) {
                    $principal = [Security.Principal.NTAccount]::new([string]$entry[0])
                    $rights = [Security.AccessControl.FileSystemRights]::$($entry[1])
                    $inherit = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
                    $rule = [Security.AccessControl.FileSystemAccessRule]::new($principal,$rights,$inherit,[Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Allow)
                    [void]$acl.AddAccessRule($rule)
                }
                Set-Acl -LiteralPath $folder -AclObject $acl
            } else {
                $jobSid = Get-AppContainerSid $profile
                Grant-JobFolder $folder $jobSid
            }
            $inputFolder=Join-Path $folder 'input'; $outputFolder=Join-Path $folder 'output'
            New-Item -ItemType Directory -Path $inputFolder,$outputFolder | Out-Null
            if (-not $isHostSoftware) {
                Set-JobSubdirAcl $inputFolder 'ReadAndExecute' $jobSid
                Set-JobSubdirAcl $outputFolder 'Modify' $jobSid
            }
            $stdout = Join-Path $outputFolder 'stdout.log'; $stderr = Join-Path $outputFolder 'stderr.log'
            [IO.File]::WriteAllBytes($stdout,[byte[]]::new(0)); [IO.File]::WriteAllBytes($stderr,[byte[]]::new(0))
            if (-not $isHostSoftware) { $runSteps=$null;$runEnv=@{};$runTimeoutSeconds=0;$launchHostUserProfile=$false }
            if($tool -eq 'matlab_smoke'){
                $runSteps=@([ordered]@{exe=$tools[$tool];args=$argsList;cwd=$outputFolder})
                $runTimeoutSeconds=120;$cwd=$outputFolder
            }elseif($tool -eq 'abaqus_odb_smoke'){
                $modelPath=Join-Path $inputFolder 'hostexec_smoke.inp'
                $readerPath=Join-Path $inputFolder 'read_smoke_odb.py'
                $jobName='hostexec_'+$id.Substring(0,12)
                $model=@'
*HEADING
ClaudeHostExec isolated one-element verification model
*NODE
1,0.,0.,0.
2,1.,0.,0.
3,1.,1.,0.
4,0.,1.,0.
5,0.,0.,1.
6,1.,0.,1.
7,1.,1.,1.
8,0.,1.,1.
*ELEMENT, TYPE=C3D8R, ELSET=EALL
1,1,2,3,4,5,6,7,8
*NSET, NSET=FIX
1,4,5,8
*NSET, NSET=LOAD
2,3,6,7
*SOLID SECTION, ELSET=EALL, MATERIAL=MAT
,
*MATERIAL, NAME=MAT
*ELASTIC
210000.,0.3
*STEP
*STATIC
0.1,1.0,1e-05,1.0
*BOUNDARY
FIX,1,3,0.
LOAD,2,2,-0.001
*OUTPUT, FIELD
*NODE OUTPUT
U,RF
*ELEMENT OUTPUT
S,E
*END STEP
'@
                $reader=@'
import os, sys
from odbAccess import openOdb
odb_path = os.path.abspath(sys.argv[1])
odb = openOdb(path=odb_path, readOnly=True)
try:
    step_names = list(odb.steps.keys())
    frame_count = sum(len(step.frames) for step in odb.steps.values())
    field_keys = []
    if step_names and odb.steps[step_names[-1]].frames:
        field_keys = sorted(odb.steps[step_names[-1]].frames[-1].fieldOutputs.keys())
    print('ODB_READ_OK steps=%d frames=%d fields=%s' % (len(step_names), frame_count, ','.join(field_keys)))
finally:
    odb.close()
'@
                [IO.File]::WriteAllText($modelPath,$model,[Text.Encoding]::ASCII)
                [IO.File]::WriteAllText($readerPath,$reader,[Text.Encoding]::ASCII)
                $runEnv=@{ABA_DRIVERNAME='abq2024.bat'}
                $runSteps=@(
                    [ordered]@{exe=$tools[$tool];args=@("job=$jobName","input=$modelPath",'cpus=1','interactive');cwd=$outputFolder}
                    [ordered]@{exe=[string]$config.abaqus_python;args=@($readerPath,(Join-Path $outputFolder ($jobName+'.odb')));cwd=$outputFolder}
                )
                $runTimeoutSeconds=240;$cwd=$outputFolder
            }
            $createdAt=[DateTime]::UtcNow
            $manifest = [ordered]@{ id=$id; tool=$tool; profile=if($isHostSoftware){$profileName}else{$null}; share=[string]$request.share; cwd=$cwd; createdUtc=$createdAt.ToString('o'); createdFileTime=$createdAt.ToFileTimeUtc(); status='queued' }
            $manifest | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8
            if($tool -in @('git_status','gpu_query')){
                $fixedCwd=if($tool -eq 'gpu_query'){'C:\Windows\System32'}else{$cwd}
                $gitArgs=@('--no-pager','--no-optional-locks','-c',('safe.directory='+$shares.Q.Replace('\','/')),'-c','core.fsmonitor=false','-c','core.untrackedCache=false','-c','core.hooksPath=NUL','-c','core.attributesFile=NUL','-c','credential.helper=','-c','credential.interactive=never','-c','protocol.allow=never','status','--short','--branch','--no-renames','--untracked-files=normal')
                $gpuArgs=@('--query-gpu=name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu','--format=csv,noheader,nounits')
                $fixedArgs=if($tool -eq 'gpu_query'){$gpuArgs}else{$gitArgs}
                $fixedResult=Invoke-FixedLocalQuery $tool $fixedCwd $fixedArgs $stdout $stderr
                $job=Get-Content -LiteralPath (Join-Path $folder 'job.json') -Raw|ConvertFrom-Json
                $job.status=if($fixedResult.exit_code -eq 0){'completed'}else{'failed'}
                Set-JsonProperty $job 'exitCode' ([long]$fixedResult.exit_code)
                Set-JsonProperty $job 'stdoutDroppedBytes' ([long]$fixedResult.stdout_dropped_bytes)
                Set-JsonProperty $job 'stderrDroppedBytes' ([long]$fixedResult.stderr_dropped_bytes)
                Set-JsonProperty $job 'launcher' 'fixed local read-only query; no shell or caller-supplied arguments'
                Set-JsonProperty $job 'completedUtc' ([DateTime]::UtcNow.ToString('o'))
                $job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8
                $exitInfo=[ordered]@{exit_code=[long]$fixedResult.exit_code;stdout_dropped_bytes=[long]$fixedResult.stdout_dropped_bytes;stderr_dropped_bytes=[long]$fixedResult.stderr_dropped_bytes}
                $exitInfo|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $outputFolder 'exit.json') -Encoding utf8
                $stdoutText=[Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($stdout))
                $stderrText=[Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($stderr))
                $maxInlineBytes=32768
                $stdoutBytes=[Text.Encoding]::UTF8.GetBytes($stdoutText);$stderrBytes=[Text.Encoding]::UTF8.GetBytes($stderrText)
                $stdoutDropped=[Math]::Max(0,$stdoutBytes.Length-$maxInlineBytes);$stderrDropped=[Math]::Max(0,$stderrBytes.Length-$maxInlineBytes)
                if($stdoutDropped){$stdoutText=[Text.Encoding]::UTF8.GetString($stdoutBytes[0..($maxInlineBytes-1)])}
                if($stderrDropped){$stderrText=[Text.Encoding]::UTF8.GetString($stderrBytes[0..($maxInlineBytes-1)])}
                $resolvedJobRoot=[IO.Path]::GetFullPath($jobRoot).TrimEnd('\')+'\'
                $resolvedFolder=[IO.Path]::GetFullPath($folder)
                if(-not $resolvedFolder.StartsWith($resolvedJobRoot,[StringComparison]::OrdinalIgnoreCase)){throw 'Fixed-query cleanup path escaped the job root.'}
                Remove-Item -LiteralPath $resolvedFolder -Recurse -Force -ErrorAction Stop
                $folder=$null
                Send-Result ([ordered]@{ok=$true;tool=$tool;state=[string]$job.status;exit_code=[long]$fixedResult.exit_code;stdout=$stdoutText;stderr=$stderrText;stdout_dropped_bytes=[long]($fixedResult.stdout_dropped_bytes+$stdoutDropped);stderr_dropped_bytes=[long]($fixedResult.stderr_dropped_bytes+$stderrDropped);launcher='fixed local read-only query; no shell or caller-supplied arguments';retained_job_record=$false})
                break
            }
            $runner = @'
import json, os, subprocess, sys, threading, time, traceback
input_folder = os.path.dirname(os.path.abspath(__file__))
folder = os.path.dirname(input_folder)
output_folder = os.path.join(folder, 'output')
rc = 127
dropped = {'stdout': 0, 'stderr': 0}
written = {'stdout': 0, 'stderr': 0}
counter_lock = threading.Lock()
limit = 16 * 1024 * 1024
stage_path = os.path.join(output_folder,'worker-stage.log')
def mark_stage(value):
    try:
        with open(stage_path,'a',encoding='utf-8') as stage_file: stage_file.write(value+'\n')
    except BaseException:
        pass
def drain(pipe, path, name):
    with open(path, 'ab', buffering=0) as out:
        while True:
            chunk = pipe.read(65536)
            if not chunk: break
            with counter_lock:
                room = max(0, limit - written[name])
                if room:
                    part = chunk[:room]; out.write(part); written[name] += len(part)
                dropped[name] += len(chunk) - min(len(chunk), room)
try:
    cfg_path = os.path.join(input_folder, 'run.json')
    with open(cfg_path, 'r', encoding='utf-8-sig') as f: cfg = json.load(f)
    folder = cfg['output']
    output_folder = folder
    stage_path = os.path.join(output_folder,'worker-stage.log')
    mark_stage('config_loaded')
    env = {'SystemRoot': os.environ.get('SystemRoot', r'C:\Windows'), 'WINDIR': os.environ.get('WINDIR', r'C:\Windows'), 'PATH': cfg['path'], 'TEMP': folder, 'TMP': folder, 'PYTHONUNBUFFERED': '1', 'GIT_OPTIONAL_LOCKS': '0', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': 'NUL', 'GIT_TERMINAL_PROMPT': '0', 'GIT_PAGER': 'cat'}
    for key in cfg.get('inherit_env', []):
        if key in os.environ: env[key] = os.environ[key]
    env.update(cfg.get('env', {}))
    steps = cfg.get('steps') or [{'exe':cfg['exe'],'args':cfg['args'],'cwd':cfg['cwd']}]
    deadline = time.monotonic() + int(cfg.get('timeout_seconds',0)) if cfg.get('timeout_seconds') else None
    cancel_path = os.path.join(folder,'cancel.request')
    cancelled = False
    taskkill = os.path.join(env.get('SystemRoot',r'C:\Windows'),'System32','taskkill.exe')
    for step_index, step in enumerate(steps, start=1):
        p = subprocess.Popen([step['exe']] + step.get('args',[]), cwd=step.get('cwd',cfg['cwd']), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, shell=False, close_fds=True, bufsize=0)
        mark_stage('task_process_started phase='+str(step_index)+' pid='+str(p.pid))
        with open(os.path.join(folder, 'child.pid'), 'w', encoding='ascii') as pidf: pidf.write(str(p.pid))
        threads = [threading.Thread(target=drain,args=(p.stdout,os.path.join(folder,'stdout.log'),'stdout'),daemon=True),threading.Thread(target=drain,args=(p.stderr,os.path.join(folder,'stderr.log'),'stderr'),daemon=True)]
        for t in threads: t.start()
        mark_stage('task_running phase='+str(step_index))
        while p.poll() is None:
            if os.path.exists(cancel_path):
                cancelled = True; mark_stage('cancel_requested')
                try:
                    stop_result = subprocess.run([taskkill,'/PID',str(p.pid),'/T','/F'],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env,timeout=3,check=False)
                    mark_stage('taskkill_exit='+str(stop_result.returncode))
                except BaseException as stop_error: mark_stage('taskkill_error='+repr(stop_error))
                if p.poll() is None:
                    try: p.terminate()
                    except BaseException: pass
                break
            if deadline and time.monotonic() >= deadline:
                mark_stage('task_timeout phase='+str(step_index))
                try: subprocess.run([taskkill,'/PID',str(p.pid),'/T','/F'],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env,timeout=3,check=False)
                except BaseException: pass
                if p.poll() is None:
                    try: p.kill()
                    except BaseException: pass
                rc = 124; break
            time.sleep(0.1)
        if rc != 124:
            try: rc = p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill(); rc = p.wait()
        for t in threads: t.join()
        if cancelled:
            rc = 130; break
        mark_stage('task_phase_exited phase='+str(step_index)+' rc='+str(rc))
        if rc != 0: break
    if cancelled: rc = 130
    mark_stage('task_exited rc='+str(rc))
    for t in threads: t.join()
except BaseException:
    mark_stage('runner_exception')
    try:
        with open(os.path.join(output_folder, 'stderr.log'), 'ab', buffering=0) as err: err.write(traceback.format_exc().encode('utf-8', 'replace'))
    except BaseException:
        pass
finally:
    try:
        with open(os.path.join(output_folder, 'exit.json'), 'w', encoding='utf-8') as f: json.dump({'exit_code': rc, 'stdout_dropped_bytes': dropped['stdout'], 'stderr_dropped_bytes': dropped['stderr']}, f)
    except BaseException:
        pass
sys.exit(rc)
'@
            Set-Content -LiteralPath (Join-Path $inputFolder 'runner.py') -Value $runner -Encoding utf8
            $workerExe = if($isHostSoftware){[string]$config.worker_python}else{$tools[$tool]}
            $run = [ordered]@{ exe=$workerExe; args=$argsList; cwd=$cwd; output=$outputFolder; path=[string]$config.worker_path }
            if($isHostSoftware){$run.path=[string]$softwareProfile.path;$run.inherit_env=@($softwareProfile.inherit_env)}
            if($runSteps){$run.steps=$runSteps;$run.env=$runEnv;$run.timeout_seconds=$runTimeoutSeconds}
            $run | ConvertTo-Json -Compress -Depth 5 | Set-Content -LiteralPath (Join-Path $inputFolder 'run.json') -Encoding utf8
            $script:hostExecStage='worker_start'
            if (-not ('ClaudeHostExecNative' -as [type])) {
                $nativeSource=Join-Path (Split-Path -Parent $PSCommandPath) 'HostExecNative.cs'
                Add-Type -TypeDefinition (Get-Content -LiteralPath $nativeSource -Raw) -Language CSharp -ErrorAction Stop
            }
            $python=[string]$config.worker_python
            if (-not (Test-Path -LiteralPath $python -PathType Leaf)) { throw 'Python 3.12 worker runtime is unavailable.' }
            $runnerPath=Join-Path $inputFolder 'runner.py'
            # Fixed legacy tasks remain AppContainer workers; registered profiles use the
            # ordinary non-admin ClaudeHostExec logon token for installed-app compatibility.
            if ($launchHostUserProfile) { $workerPid=[ClaudeHostExecNative]::StartHostUser($python,@($runnerPath),$cwd) }
            else { $workerPid=[ClaudeHostExecNative]::Start($profile,$python,@($runnerPath),$cwd,$stdout,$stderr,$null) }
            $job=Get-Content -LiteralPath (Join-Path $folder 'job.json') -Raw|ConvertFrom-Json
            Set-JsonProperty $job 'pid' ([int]$workerPid)
            Set-JsonProperty $job 'runnerCreatedFileTime' ([DateTime]::UtcNow.ToFileTimeUtc())
            $job.status='running'
            Set-JsonProperty $job 'launcher' $(if($launchHostUserProfile){'non-administrator ClaudeHostExec standard-user token'}else{'OpenSSH breakaway AppContainer worker'})
            Set-JsonProperty $job 'startedUtc' ([DateTime]::UtcNow.ToString('o'))
            $job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8
            $submitResult=[ordered]@{ ok=$true; job_id=$id; pid=[int]$workerPid; state='running'; isolation=$(if($launchHostUserProfile){'non-administrator ClaudeHostExec standard-user token'}else{'AppContainer without network capabilities'}); launcher=$(if($launchHostUserProfile){'fixed software profile worker'}else{'OpenSSH breakaway worker'}); output_directory=$(if($isHostSoftware){$cwd}else{$null}); software_profile=$(if($isHostSoftware){$profileName}else{$null}) }
            if($request.Contains('wait_ms')){
                $waitStart=[Diagnostics.Stopwatch]::StartNew();$exitPath=Join-Path $outputFolder 'exit.json';$jobPath=Join-Path $folder 'job.json'
                while($waitStart.ElapsedMilliseconds -lt $waitMs){if(Test-Path -LiteralPath $exitPath){break};if(-not (Test-ManagedRunner $job $folder)){break};Start-Sleep -Milliseconds 100}
                $current=Get-Content -LiteralPath $jobPath -Raw|ConvertFrom-Json
                if(Test-Path -LiteralPath $exitPath){$exitInfo=Get-Content -LiteralPath $exitPath -Raw|ConvertFrom-Json;$current.status=if([long]$exitInfo.exit_code -eq 0){'completed'}else{'failed'};Set-JsonProperty $current 'exitCode' ([long]$exitInfo.exit_code);Set-JsonProperty $current 'stdoutDroppedBytes' ([long]$exitInfo.stdout_dropped_bytes);Set-JsonProperty $current 'stderrDroppedBytes' ([long]$exitInfo.stderr_dropped_bytes);Set-JsonProperty $current 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$current|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath $jobPath -Encoding utf8}
                elseif(-not (Test-ManagedRunner $job $folder)){$current.status='failed';Set-JsonProperty $current 'error' 'Worker exited without exit.json.';Set-JsonProperty $current 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$current|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath $jobPath -Encoding utf8}
                $submitResult.waited_ms=[int]$waitStart.ElapsedMilliseconds
                $submitResult.state=[string]$current.status
                if($current.pid){$submitResult.pid=[int]$current.pid}
                if(Test-Path -LiteralPath $exitPath){
                    $exitInfo=Get-Content -LiteralPath $exitPath -Raw|ConvertFrom-Json
                    $submitResult.exit_code=[long]$exitInfo.exit_code
                    $submitResult.stdout_dropped_bytes=[long]$exitInfo.stdout_dropped_bytes;$submitResult.stderr_dropped_bytes=[long]$exitInfo.stderr_dropped_bytes
                }
            }
            Send-Result $submitResult
        }
        'status' {
            $folder = Get-JobFolder ([string]$request.job_id)
            $job = Get-Content -LiteralPath (Join-Path $folder 'job.json') -Raw | ConvertFrom-Json
            $running = Test-ManagedRunner $job $folder
            $outputFolder=Join-Path $folder 'output'; $exitCode=$null;$dropOut=0;$dropErr=0; $exitPath=Join-Path $outputFolder 'exit.json'
            if (Test-Path -LiteralPath $exitPath) { $exitInfo=Get-Content -LiteralPath $exitPath -Raw | ConvertFrom-Json; $exitCode=$exitInfo.exit_code; $dropOut=$exitInfo.stdout_dropped_bytes; $dropErr=$exitInfo.stderr_dropped_bytes; if($job.status -eq 'stopping'){$job.status='stopped'}else{$job.status=if([long]$exitCode -eq 0){'completed'}else{'failed'}}; Set-JsonProperty $job 'exitCode' ([long]$exitCode); Set-JsonProperty $job 'stdoutDroppedBytes' ([long]$dropOut); Set-JsonProperty $job 'stderrDroppedBytes' ([long]$dropErr); Set-JsonProperty $job 'completedUtc' ([DateTime]::UtcNow.ToString('o')); $job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8 }
            elseif ($job.status -in @('running','stopping') -and -not $running) { if($job.status -eq 'stopping'){$job.status='stopped'}else{$job.status='failed';Set-JsonProperty $job 'error' 'Worker exited without exit.json.'};Set-JsonProperty $job 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8 }
            $outFile=Get-Item (Join-Path $outputFolder 'stdout.log') -ErrorAction SilentlyContinue; $errFile=Get-Item (Join-Path $outputFolder 'stderr.log') -ErrorAction SilentlyContinue
            $jobError=if($job.PSObject.Properties['error']){[string]$job.error}else{$null}
            $stageFile=Join-Path $outputFolder 'worker-stage.log';$workerStage=$null
            if(Test-Path -LiteralPath $stageFile -PathType Leaf){try{$workerStage=(Get-Content -LiteralPath $stageFile -Tail 1 -ErrorAction Stop)}catch{}}
            Send-Result ([ordered]@{ ok=$true; job_id=$job.id; pid=$job.pid; state=$job.status; running=$running; exit_code=$exitCode; error=$jobError; worker_stage=$workerStage; stdout_bytes=if($outFile){$outFile.Length}else{0}; stderr_bytes=if($errFile){$errFile.Length}else{0}; stdout_dropped_bytes=$dropOut; stderr_dropped_bytes=$dropErr; log_limit_bytes_per_stream=16777216 })
        }
        'tail' {
            $folder = Get-JobFolder ([string]$request.job_id)
            $stream=[string]$request.stream; if ($stream -notin @('stdout','stderr')) { throw 'stream must be stdout or stderr.' }
            $path=Join-Path (Join-Path $folder 'output') ($stream+'.log')
            $fs=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
            try { $length=$fs.Length; $count=[int][Math]::Min(8192,$length); [void]$fs.Seek(-$count,[IO.SeekOrigin]::End); $buffer=[byte[]]::new($count); $read=$fs.Read($buffer,0,$count); $tail=[Text.Encoding]::UTF8.GetString($buffer,0,$read) } finally { $fs.Dispose() }
            Send-Result ([ordered]@{ ok=$true; job_id=[string]$request.job_id; stream=$stream; tail=$tail; truncated=($length -gt $count) })
        }
        'stop' {
            $folder=Get-JobFolder ([string]$request.job_id); $job=Get-Content -LiteralPath (Join-Path $folder 'job.json') -Raw | ConvertFrom-Json
            $cancelRequested=$false
            if($job.status -eq 'queued'){
                $job.status='stopped';Set-JsonProperty $job 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8
                $stopped=@()
            } elseif($job.status -in @('starting','running')) {
                $job.status='stopping';$job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8
                $cancelPath=Join-Path (Join-Path $folder 'output') 'cancel.request'
                [IO.File]::WriteAllText($cancelPath,[DateTime]::UtcNow.ToString('o'),[Text.UTF8Encoding]::new($false))
                $stopped=@();$cancelRequested=$true
            } else { $stopped=@() }
            $stillRunning=Test-ManagedRunner $job $folder
            if(-not $stillRunning -and $job.status -eq 'stopping'){$job.status='stopped';Set-JsonProperty $job 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8}
            elseif($stillRunning){$job.status='stopping';$job|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8}
            Send-Result ([ordered]@{ ok=$true; job_id=$job.id; state=$job.status; running=$stillRunning; cancellation_requested=[bool]$cancelRequested; stopped_pids=$stopped })
        }
        default { throw 'Unknown operation.' }
    }
} catch {
    $hresult = [Runtime.InteropServices.Marshal]::GetHRForException($_.Exception)
    if ($folder -and (Test-Path -LiteralPath (Join-Path $folder 'job.json') -PathType Leaf)) {
        try {
            $failedJob=Get-Content -LiteralPath (Join-Path $folder 'job.json') -Raw|ConvertFrom-Json
            if ($failedJob.status -in @('queued','starting','running')) { $failedJob.status='failed';Set-JsonProperty $failedJob 'error' $_.Exception.Message;Set-JsonProperty $failedJob 'completedUtc' ([DateTime]::UtcNow.ToString('o'));$failedJob|ConvertTo-Json -Compress -Depth 8|Set-Content -LiteralPath (Join-Path $folder 'job.json') -Encoding utf8 }
        } catch { }
    }
    Send-Result ([ordered]@{ ok = $false; stage = [string]$script:hostExecStage; error = $_.Exception.Message; type = $_.Exception.GetType().FullName; hresult = ('0x{0:X8}' -f ($hresult -band 0xffffffffL)) })
}
