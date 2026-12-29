$ErrorActionPreference = 'Stop'

# Public and official keys for Server 2028 editions, keyed by registry EditionID
# (Server Core and Desktop Experience report the same EditionID).
$keys = @{
    'ServerStandard'   = 'MFY9F-XBN2F-TYFMP-CCV49-RMYVH'
    'ServerDatacenter' = '2KNJJ-33Y9H-2GXGX-KMQWH-G6H67'
}
$windowsAppId = '55c92734-d682-4d71-983e-d6ec3f16059f'

$cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$editionId = $cv.EditionID
Write-Host "Edition: $editionId ($($cv.ProductName), build $($cv.CurrentBuild))"

$key = $keys[$editionId]
if (-not $key) {
    Write-Warning "No product key defined for edition '$editionId' (only Standard/Datacenter) - skipping."
    exit 0
}

$partial = $key.Substring($key.Length - 5)
Write-Host "Installing product key *****-$partial"
try {
    $service = Get-CimInstance -ClassName SoftwareLicensingService
    Invoke-CimMethod -InputObject $service -MethodName InstallProductKey -Arguments @{ ProductKey = $key } | Out-Null
    Invoke-CimMethod -InputObject $service -MethodName RefreshLicenseStatus | Out-Null
} catch {
    Write-Error "Installing the product key failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

$product = Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ApplicationID='$windowsAppId' AND PartialProductKey='$partial'"
if (-not $product) {
    Write-Error "Product key installed but no matching license found." -ErrorAction Continue
    exit 1
}

Write-Host "Activating $($product.Name)"
try {
    Invoke-CimMethod -InputObject $product -MethodName Activate | Out-Null
} catch {
    Write-Error "Activation failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

$product = Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ID='$($product.ID)'"
if ($product.LicenseStatus -ne 1) {
    Write-Error "Activation did not complete (LicenseStatus $($product.LicenseStatus))." -ErrorAction Continue
    exit 1
}
Write-Host "Windows activated ($($product.Name))" -ForegroundColor Green
