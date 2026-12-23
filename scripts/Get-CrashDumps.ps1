$dumpPaths = @(
    "$env:SystemRoot\Minidump",
    "$env:SystemRoot\MEMORY.DMP",
    "$env:LOCALAPPDATA\CrashDumps",
    "$env:ProgramData\Microsoft\Windows\WER\ReportQueue",
    "$env:ProgramData\Microsoft\Windows\WER\ReportArchive"
)

Write-Host "Searching for crash dumps..." -ForegroundColor Cyan

foreach ($path in $dumpPaths) {
    if (Test-Path $path) {
        if (Get-Item $path -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer }) {
            Get-ChildItem $path -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -match '\.dmp$' -or $_.Extension -match '\.mdmp$' } |
            Select-Object FullName, Length, LastWriteTime
        }
        else {
            Get-Item $path -ErrorAction SilentlyContinue |
            Select-Object FullName, Length, LastWriteTime
        }
    }
    else {
        Write-Host "Path not found: $path" -ForegroundColor DarkGray
    }
}
