# gdrive_quota.ps1 — lit le quota du compte Drive du proprietaire (lecture seule)
#
# Pourquoi : depuis ce siege la lane Maintenance ne peut pas lire la place restante du compte
# (#587) et le montage G: ne la donne pas (sur ai-01 le "libre" de G: suit celui de C::
# 0,95 x C: - 614 o, ce n'est pas le quota Drive). L'API Drive l'expose dans
# `about?fields=storageQuota`, lisible avec le MEME jeton OAuth user que l'upload offsite
# (`myia_qdrant/.gdrive_oauth.json`, gitignore). Aucun scope supplementaire n'a ete requis
# (mesure 09/12 00:21Z, HTTP 200).
#
# Usage :
#   gdrive_quota.ps1 [-TokenFile <chemin>]
#
# Sortie (une valeur par ligne, horodatee UTC) :
#   QUOTA_AT <ISO8601Z>            instant de la mesure
#   limit_bytes / usage_bytes / usageInDrive_bytes / usageInDriveTrash_bytes
#   free_bytes / free_Go / used_pct
#
# Exit : 0 mesure OK · 3 jeton absent ou rafraichissement refuse · 4 appel about refuse.
# La cle n'est JAMAIS affichee (longueur seulement).

param(
    [string]$TokenFile = (Join-Path $PSScriptRoot '..\..\.gdrive_oauth.json')
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $TokenFile)) { Write-Output "QUOTA: NO_TOKEN_FILE"; exit 3 }
$tk = Get-Content $TokenFile -Raw | ConvertFrom-Json

try {
    $a = Invoke-RestMethod -Method Post -Uri 'https://oauth2.googleapis.com/token' `
        -ContentType 'application/x-www-form-urlencoded' `
        -Body ('client_id=' + [uri]::EscapeDataString($tk.client_id) +
               '&client_secret=' + [uri]::EscapeDataString($tk.client_secret) +
               '&refresh_token=' + [uri]::EscapeDataString($tk.refresh_token) +
               '&grant_type=refresh_token') -TimeoutSec 60
} catch {
    Write-Output "QUOTA: REFRESH_FAILED $($_.Exception.Message)"
    exit 3
}

$H = @{ Authorization = "Bearer $($a.access_token)" }
try {
    $q = Invoke-RestMethod -Uri 'https://www.googleapis.com/drive/v3/about?fields=storageQuota' -Headers $H -TimeoutSec 60
} catch {
    Write-Output "QUOTA: ABOUT_FAILED $($_.Exception.Message)"
    exit 4
}

$sq = $q.storageQuota
$ts = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$limit = if ($sq.limit) { [int64]$sq.limit } else { $null }
$usage = [int64]$sq.usage

Write-Output ("QUOTA_AT {0}" -f $ts)
Write-Output ("limit_bytes={0}" -f $limit)
Write-Output ("usage_bytes={0}" -f $usage)
if ($sq.usageInDrive) { Write-Output ("usageInDrive_bytes={0}" -f [int64]$sq.usageInDrive) }
if ($sq.usageInDriveTrash) { Write-Output ("usageInDriveTrash_bytes={0}" -f [int64]$sq.usageInDriveTrash) }
if ($limit) {
    $free = $limit - $usage
    Write-Output ("free_bytes={0}" -f $free)
    Write-Output ("free_Go={0:N1}" -f ($free / 1GB))
    Write-Output ("used_pct={0:N2}" -f (100.0 * $usage / $limit))
}
exit 0
