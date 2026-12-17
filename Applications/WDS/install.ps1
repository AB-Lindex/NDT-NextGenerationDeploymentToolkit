"Install WDS role"
Install-WindowsFeature -Name WDS -IncludeManagementTools -Verbose

"Initialize WDS"
wdsutil.exe /Verbose /Progress /Initialize-Server /RemInst:"C:\RemoteInstall" /Standalone

"Configure WDS"
# PXE: respond to all clients (known and unknown)
wdsutil.exe /Set-Server /AnswerClients:All

# Boot: auto-continue PXE boot without prompt for both known and unknown clients
wdsutil.exe /Set-Server /PxePromptPolicy /Known:NoPrompt /New:NoPrompt

# DHCP on the same server: WDS must not bind port 67 (DHCP owns it) and DHCP option 60
# (PXEClient) must be set so PXE clients find WDS (Microsoft: UseDHCPPorts:No + DHCPOption60:Yes).
if (Get-Service -Name DHCPServer -ErrorAction SilentlyContinue) {
    wdsutil.exe /Set-Server /UseDHCPPorts:No /DHCPOption60:Yes
} else {
    "DHCP Server service not found on this machine - skipping DHCP coexistence settings (expected when DHCP is on a separate server)"
}

# TFTP block size: 1024 bytes (requires service restart to take effect)
wdsutil.exe /Set-Server /Transport /TftpMaximumBlockSize:1024

# Disable TFTP variable window extension.
# The variable window causes intermittent 0xc0000001 boot failures on Hyper-V virtual networks
# (virtual switch drops/reorders the TFTP bursts). Disabling it forces simple stop-and-wait TFTP
# which is completely reliable. The throughput difference is negligible for a ~3 MB boot image.
wdsutil.exe /Set-Server /Transport /EnableTFTPVariableWindowExtension:No

"Restart WDS service to apply all settings"
Restart-Service -Name WDSServer -Force

<#
    NOTE: New-NDTPEImage adds the WinPE boot image and sets it as the default boot image for
    BOTH x64 (BIOS) and x64uefi (UEFI) clients. Without the default, UEFI clients get 0xc0000001
    "Windows failed to start" because WDS finds no default boot image for x64uefi.
    Manual equivalent (path relative to RemoteInstall):

    wdsutil /Add-Image /ImageFile:"C:\Deploy2026\Boot\boot2026.wim" /ImageType:Boot /Name:"NDT PE Boot 2026"
    wdsutil /Set-Server /BootImage:Boot\x64\Images\boot2026.wim /Architecture:x64
    wdsutil /Set-Server /BootImage:Boot\x64\Images\boot2026.wim /Architecture:x64uefi
#>
