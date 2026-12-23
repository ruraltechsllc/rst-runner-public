Write-Host "=== Win32 Applications ===" -ForegroundColor Cyan
$registryPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
)

foreach ($path in $registryPaths) {
    try {
        Get-ItemProperty $path -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.DisplayName.Trim() -ne "" } |
        Select-Object DisplayName, DisplayVersion, Publisher, InstallDate |
        Sort-Object DisplayName |
        Format-Table -AutoSize
    }
    catch {
        Write-Warning "Could not read registry path: $path"
    }
}

Write-Host "`n=== Microsoft Store Apps ===" -ForegroundColor Cyan
try {
    Get-AppxPackage |
    Select-Object Name, PackageFullName, Version |
    Sort-Object Name |
    Format-Table -AutoSize
}
catch {
    Write-Warning "Could not retrieve Microsoft Store apps."
}
