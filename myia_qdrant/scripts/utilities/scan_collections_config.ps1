# Script de scan des collections Qdrant pour détecter les configurations problématiques
# Date: 2025-10-13
# Usage: pwsh -File myia_qdrant/scripts/utilities/scan_collections_config.ps1
#   -EnvFile <chemin>   (défaut : myia_qdrant/.env.production du dépôt, résolu depuis ce script)
#   -QdrantUrl <url>    (défaut : http://localhost:6333)
# L'export JSON (fin de script) s'écrit sous `myia_qdrant/diagnostics/` du RÉPERTOIRE COURANT :
# lancer depuis la racine du dépôt pour le trouver.
# Sorties : 0 = scan terminé · 1 = fichier d'environnement illisible, ou liste des collections
# inaccessible (HTTP, délai, réseau — le message porte la cause). Depuis le 28/12/2026 une erreur
# HTTP comme un 401 arrête le script avec le code 1 ; avant (curl, statut non contrôlé), elle
# affichait « 0 collections trouvées » et rendait le code 0. Chaque requête est bornée à 30 s.
# Écarts assumés par rapport au curl précédent (comportement documenté des deux outils, non mesuré
# ici) : Invoke-RestMethod suit les redirections et passe par le proxy configuré sur le système,
# où curl sans -L ne suivait pas et ne lit que ses variables d'environnement ; son User-Agent
# n'est plus « curl/x.y ». La clé, elle, reste dans ce processus — jamais sur une ligne de commande.

param(
    [string]$EnvFile = "",
    [string]$QdrantUrl = "http://localhost:6333"
)

Write-Host "`n╔════════════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║  SCAN DES COLLECTIONS QDRANT - CONFIGURATION       ║" -ForegroundColor Cyan
Write-Host "╚════════════════════════════════════════════════════╝`n" -ForegroundColor Cyan

# Fichier d'environnement du dépôt par défaut, résolu depuis l'emplacement du script
# (avant : ".env.production" relatif au répertoire courant — introuvable depuis la racine du dépôt
# depuis le rangement du 13/10, le script vivant sous scripts/utilities/).
if (-not $EnvFile) { $EnvFile = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) ".env.production" }

# Récupération de l'API Key
try {
    $apiKey = (Get-Content $EnvFile | Select-String "QDRANT__SERVICE__API_KEY").ToString().Split("=")[1].Trim()
    Write-Host "✓ API Key chargée depuis $EnvFile" -ForegroundColor Green
} catch {
    Write-Host "✗ Erreur: Impossible de lire l'API Key depuis $EnvFile" -ForegroundColor Red
    exit 1
}

# Liste des collections
Write-Host "`n▶ Récupération de la liste des collections..." -ForegroundColor Yellow
try {
    # La clé reste dans ce processus (Invoke-RestMethod) : elle n'est sur la ligne de commande d'aucun
    # processus. Un `curl -H "api-key: …"` la rend lisible par tout ce qui tourne sur le siège
    # (Win32_Process.CommandLine, sans élévation).
    $response = Invoke-RestMethod -Uri "$QdrantUrl/collections" -Headers @{ 'api-key' = $apiKey } -TimeoutSec 30
    $collections = $response.result.collections
    Write-Host "✓ $($collections.name.Count) collections trouvées`n" -ForegroundColor Green
} catch {
    Write-Host "✗ Erreur lors de la récupération des collections : $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# Scan de chaque collection
$problematic = @()
$results = @()

Write-Host "▶ Analyse des configurations...`n" -ForegroundColor Yellow

foreach ($col in $collections.name) {
    try {
        $config = Invoke-RestMethod -Uri "$QdrantUrl/collections/$col" -Headers @{ 'api-key' = $apiKey } -TimeoutSec 30
        
        $indexingThreshold = $config.result.config.optimizer_config.indexing_threshold
        $maxSegmentSize = $config.result.config.optimizer_config.max_segment_size
        $vectorsCount = $config.result.vectors_count
        $pointsCount = $config.result.points_count
        
        $status = "✓"
        $statusColor = "Green"
        
        if ($indexingThreshold -eq 0) {
            $status = "⚠️"
            $statusColor = "Red"
            $problematic += $col
        }
        
        $results += [PSCustomObject]@{
            Collection = $col
            Status = $status
            IndexingThreshold = $indexingThreshold
            MaxSegmentSize = $maxSegmentSize
            PointsCount = $pointsCount
            VectorsCount = $vectorsCount
        }
        
        Write-Host "$status $col" -ForegroundColor $statusColor
        Write-Host "    Indexing Threshold: $indexingThreshold" -ForegroundColor Gray
        Write-Host "    Max Segment Size: $maxSegmentSize" -ForegroundColor Gray
        Write-Host "    Points: $pointsCount | Vectors: $vectorsCount`n" -ForegroundColor Gray
        
    } catch {
        Write-Host "✗ Erreur lors de l'analyse de ${col} : $($_.Exception.Message)" -ForegroundColor Red
    }
}

# Résumé
Write-Host "`n╔════════════════════════════════════════════════════╗" -ForegroundColor Yellow
Write-Host "║                    RÉSUMÉ                          ║" -ForegroundColor Yellow
Write-Host "╚════════════════════════════════════════════════════╝`n" -ForegroundColor Yellow

Write-Host "Total collections analysées: $($collections.name.Count)" -ForegroundColor Cyan
Write-Host "Collections avec indexing_threshold = 0: $($problematic.Count)" -ForegroundColor $(if ($problematic.Count -gt 0) { "Red" } else { "Green" })

if ($problematic.Count -gt 0) {
    Write-Host "`n⚠️ COLLECTIONS PROBLÉMATIQUES ⚠️" -ForegroundColor Red
    foreach ($col in $problematic) {
        Write-Host "  - $col" -ForegroundColor Red
    }
    
    Write-Host "`n⚠️ Ces collections peuvent causer des freezes!" -ForegroundColor Red
    Write-Host "💡 Solution: Utiliser fix_collection_indexing.ps1 pour corriger" -ForegroundColor Yellow
} else {
    Write-Host "`n✓ Aucune collection problématique détectée" -ForegroundColor Green
}

# Export JSON pour analyse ultérieure
$outputFile = "myia_qdrant/diagnostics/collections_scan_$(Get-Date -Format 'yyyyMMdd_HHmmss').json"
$results | ConvertTo-Json -Depth 10 | Out-File $outputFile
Write-Host "`n✓ Résultats exportés vers: $outputFile" -ForegroundColor Green

# Retourne le nombre de collections problématiques (pour utilisation dans d'autres scripts)
return $problematic.Count