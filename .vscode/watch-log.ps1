param(
    [Parameter(Mandatory)]
    [ValidateSet('activity', 'access', 'errors')]
    [string] $Stream
)

# Resolve the worker relative to this task so a different VS Code terminal
# working directory cannot accidentally point the watcher at another project.
$fileNames = @{ activity = 'activity.log'; access = 'worker.log'; errors = 'worker-error.log' }
$logPath = Join-Path (Split-Path -Parent $PSScriptRoot) ('worker/' + $fileNames[$Stream])
Write-Output "Watching $logPath. Press Ctrl+C to stop."

while ($true) {
    if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) {
        Write-Output 'Waiting for the worker to create this log...'
        do { Start-Sleep -Seconds 1 } until (Test-Path -LiteralPath $logPath -PathType Leaf)
    }

    try {
        # Show recent context immediately, then stream appended lines. Reopen
        # if the worker removes or replaces the file during a restart.
        Get-Content -LiteralPath $logPath -Tail 30 -Wait -Encoding UTF8 -ErrorAction Stop | ForEach-Object {
            $line = $_
            if ($Stream -eq 'activity') {
                try {
                    $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                    if (-not $event.time -or -not $event.level -or -not $event.message) {
                        Write-Output $line
                    } else {
                        $parts = @([string]$event.time, [string]$event.level)
                        if ($null -ne $event.task) { $parts += "Task #$($event.task)" }
                        if ($event.stage) { $parts += [string]$event.stage }
                        $parts += [string]$event.message
                        Write-Output ($parts -join '  ')
                    }
                } catch {
                    # An incomplete or older-format entry remains inspectable.
                    Write-Output $line
                }
            } else {
                Write-Output $line
            }
        }
    } catch [System.IO.IOException] {
        Write-Output 'Log file changed. Reconnecting...'
    } catch [System.Management.Automation.ItemNotFoundException] {
        Write-Output 'Log file unavailable. Reconnecting...'
    }
    Start-Sleep -Seconds 1
}
