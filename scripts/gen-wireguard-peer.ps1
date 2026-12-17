#Requires -Version 5.1
<#
.SYNOPSIS
    Generate a WireGuard peer config (admin-managed key generation).
.DESCRIPTION
    Requires the WireGuard client to be installed: https://www.wireguard.com/install/
    wg.exe must be available at C:\Program Files\WireGuard\wg.exe

    For the ci_deploy peer type, also requires ssh-keygen (OpenSSH, bundled with Windows 10+).

    QR code generation requires qrencode (scoop install qrencode / choco install qrencode).
    Falls back to WireGuard app import if qrencode is not available.
#>

$wgPath = "C:\Program Files\WireGuard\wg.exe"

if (-not (Test-Path $wgPath)) {
    Write-Error "WireGuard is not installed or wg.exe not found at '$wgPath'."
    Write-Host "Install from: https://www.wireguard.com/install/"
    exit 1
}

$sep = "-" * 65

Write-Host "Peer type:"
Write-Host "  1) admin      - SSH + private apps + monitoring  (10.0.1.x)"
Write-Host "  2) guest      - private apps only                (10.0.2.x)"
Write-Host "  3) ci_deploy  - CI/CD pipeline peer, with its own SSH keypair (10.0.3.x)"
$roleChoice = Read-Host "Type [1/2/3]"

switch ($roleChoice) {
    "1" { $role = "admin"; $subnetHint = "10.0.1" }
    "2" { $role = "guest"; $subnetHint = "10.0.2" }
    "3" { $role = "ci_deploy"; $subnetHint = "10.0.3" }
    default { Write-Error "Invalid choice."; exit 1 }
}

if ($role -eq "ci_deploy") {
    $siteName = Read-Host "Site name (e.g. myapp)"
    $envName  = Read-Host "Environment (e.g. staging, production)"
    $peerName = "ci-$siteName-$envName"
    $resultName = "$siteName-$envName"
    $varSite = $siteName -replace '-', '_'
    $varEnv  = $envName -replace '-', '_'
} else {
    $peerName = Read-Host "Peer name (e.g. alice, phone)"
    $resultName = $peerName
}

Write-Host ""
$peerIp         = Read-Host "Peer IP (e.g. ${subnetHint}.2)"
$serverPubkey   = Read-Host "Server public key"
$serverEndpoint = Read-Host "Server endpoint (e.g. vps.example.com:51820)"
if ($role -eq "ci_deploy") {
    $vpsVpnIp = Read-Host "VPS WireGuard IP [10.0.0.1]"
    if ([string]::IsNullOrWhiteSpace($vpsVpnIp)) { $vpsVpnIp = "10.0.0.1" }
}

$resultDir = "result\$resultName"
New-Item -ItemType Directory -Force -Path $resultDir | Out-Null

$privateKey = & $wgPath genkey
$publicKey  = $privateKey | & $wgPath pubkey

if ($role -eq "ci_deploy") {
    $psk = & $wgPath genpsk

    $clientConf = @"
[Interface]
PrivateKey = $privateKey
Address = $peerIp/32

[Peer]
PublicKey = $serverPubkey
PresharedKey = $psk
Endpoint = $serverEndpoint
AllowedIPs = $vpsVpnIp/32
PersistentKeepalive = 25
"@

    $sshKeyPath = Join-Path $resultDir "ssh_$resultName"
    & ssh-keygen -q -t ed25519 -N '""' -C "ci-$siteName-$envName" -f $sshKeyPath
    $sshPubkey = Get-Content "$sshKeyPath.pub" -Raw
    $sshPubkey = $sshPubkey.Trim()
    $sshPrivkeyLines = Get-Content $sshKeyPath | ForEach-Object { "  $_" }
    $sshPrivkeyIndented = $sshPrivkeyLines -join "`n"

    $yamlFile = Join-Path $resultDir "$resultName.yml"
    @"
# Paste into inventory/group_vars/all/vault.yml (ansible-vault edit):
vault_ci_deploy_ssh_pubkey_${varSite}_${varEnv}: "$sshPubkey"
vault_ci_deploy_ssh_privkey_${varSite}_${varEnv}: |
$sshPrivkeyIndented
vault_ci_deploy_wg_pubkey_${varSite}_${varEnv}: "$publicKey"
vault_ci_deploy_wg_privkey_${varSite}_${varEnv}: "$privateKey"
vault_ci_deploy_wg_psk_${varSite}_${varEnv}: "$psk"

# Paste into vars/wireguard.yml (wireguard_peers):
  - name: $peerName
    public_key: "{{ vault_ci_deploy_wg_pubkey_${varSite}_${varEnv} }}"
    psk: "{{ vault_ci_deploy_wg_psk_${varSite}_${varEnv} }}"
    allowed_ip: "$peerIp/32"
"@ | Set-Content -Path $yamlFile -Encoding UTF8

    Remove-Item $sshKeyPath, "$sshKeyPath.pub" -Force

    Write-Host ""
    Write-Host $sep
    Write-Host " vault + wireguard.yml snippet:"
    Write-Host $sep
    Get-Content $yamlFile | Write-Host
} else {
    $clientConf = @"
[Interface]
PrivateKey = $privateKey
Address = $peerIp/32
DNS = 10.0.0.1

[Peer]
PublicKey = $serverPubkey
Endpoint = $serverEndpoint
AllowedIPs = 10.0.0.0/16
PersistentKeepalive = 25
"@

    $yamlFile = Join-Path $resultDir "$resultName.yml"
    @"
# Paste into vars/wireguard.yml (wireguard_peers, role: $role):
  - name: $peerName
    public_key: "$publicKey"
    allowed_ip: "$peerIp/32"
"@ | Set-Content -Path $yamlFile -Encoding UTF8

    Write-Host ""
    Write-Host $sep
    Write-Host " Add to vars/wireguard.yml (role: $role):"
    Write-Host $sep
    Get-Content $yamlFile | Write-Host
}

Write-Host ""
Write-Host $sep
Write-Host " Client config:"
Write-Host $sep
Write-Host $clientConf

$confFile = Join-Path $resultDir "$resultName.conf"
$clientConf | Set-Content -Path $confFile -Encoding UTF8
Write-Host ""
Write-Host "Saved to: $confFile"

$qrencode = Get-Command qrencode -ErrorAction SilentlyContinue
if (-not $qrencode) {
    $candidates = @(
        "$env:USERPROFILE\scoop\shims\qrencode.exe",
        "C:\ProgramData\chocolatey\bin\qrencode.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $qrencode = $c; break }
    }
}

if ($qrencode) {
    $pngFile = Join-Path $resultDir "$resultName.png"
    Get-Content $confFile | & $qrencode -t png -o $pngFile
    Write-Host "QR code saved to: $pngFile"
    Write-Host ""
    Write-Host $sep
    Write-Host " QR code:"
    Write-Host $sep
    Get-Content $confFile | & $qrencode -t ansiutf8
} else {
    Write-Host ""
    Write-Host "Tip: install qrencode to also generate a QR code."
    Write-Host "  scoop install qrencode"
    Write-Host "  choco install qrencode"
    Write-Host ""
    Write-Host "Alternative: import $confFile in the WireGuard app -> right-click tunnel -> Export as QR code"
}

Write-Host ""
Write-Host "Everything saved under: $resultDir\"
if ($role -eq "ci_deploy") {
    Write-Host "This folder holds plaintext secrets (SSH + WG private keys, PSK)."
    Write-Host "Paste $resultName.yml into vault.yml / wireguard.yml, then delete the folder:"
    Write-Host "  Remove-Item -Recurse -Force $resultDir"
} else {
    Write-Host "Run ansible-playbook after adding the peer to vars/wireguard.yml."
}
