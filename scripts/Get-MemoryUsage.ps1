try {
    Get-Process |
        Sort-Object -Property WS -Descending |
        Select-Object -First 15 `
            @{Name='ProcessName'; Expression={$_.ProcessName}}, `
            @{Name='ID'; Expression={$_.Id}}, `
            @{Name='MemoryMB'; Expression={[math]::Round($_.WS / 1MB, 2)}} |
        Format-Table -AutoSize
}
catch {
    Write-Error "An error occurred while retrieving process information: $_"
}
