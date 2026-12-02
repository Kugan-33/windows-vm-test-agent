#Requires -Version 7.4

<#
.SYNOPSIS
    Essai-Sans-VM.ps1 : essaie l'agent et son client sur le PC, sans machine virtuelle et sans rien installer.

.DESCRIPTION
    Langue : fr-FR (UTF-8 avec BOM).
    1. Crée un dossier temporaire qui joue le rôle du dossier partagé (son nom contient une espace, comme
       « Shared Folders » de VMware, pour contrôler les guillemets).
    2. Lance un agent par mode demandé, dans une fenêtre cachée : Windows PowerShell 5.1, comme dans une VM.
    3. Lance hote\Tester-Agent.ps1 contre ces agents.
    4. Arrête les agents et supprime le dossier temporaire (celui-là seulement).
    Les agents s'exécutent avec VOS droits : c'est un essai de fonctionnement, pas un essai de sécurité. Les contrôles du
    compte et de la session sont donc sautés (-var_SansControleCompte), comme celui du réseau si -var_SansControleReseau.
    Rien n'est écrit hors du dossier temporaire, sauf le rapport de Tester-Agent.ps1 (hote\Journaux).
    Code de sortie : celui de Tester-Agent.ps1 (0 : tous les contrôles passent) ; 2 si un agent ne démarre pas.

.EXAMPLE
    .\tests\Essai-Sans-VM.ps1
.EXAMPLE
    .\tests\Essai-Sans-VM.ps1 -var_Modes Systeme, Session -var_Garder
#>
param(
    [ValidateSet('Systeme', 'Session')][string[]] $var_Modes = @('Session'),
    [switch] $var_SansControleReseau,
    [switch] $var_Garder   # garde le dossier temporaire (pour examiner les fichiers échangés)
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_PowerShell51       = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$con_Taskkill           = Join-Path $env:SystemRoot 'System32\taskkill.exe'
$con_RacineDepot        = Split-Path -Parent $PSScriptRoot
$con_ScriptAgent        = Join-Path $con_RacineDepot 'vm\Agent-Essai.ps1'
$con_Testeur            = Join-Path $con_RacineDepot 'hote\Tester-Agent.ps1'
$con_PrefixeTemporaire  = 'Agent-Essai-Local-'
$con_NomPartage         = 'Partage VM essai'   # avec espaces, à dessein
$con_NomEchanges        = 'Agent-Essai'
$con_DelaiDemarrageSec  = 40
$con_PauseMs            = 500
$con_EssaisNettoyage    = 20

$con_Racine    = Join-Path ([IO.Path]::GetTempPath()) ($con_PrefixeTemporaire + [guid]::NewGuid().ToString('N'))
$con_Partage   = Join-Path $con_Racine $con_NomPartage
$con_Reglages  = Join-Path $con_Racine 'Reglages-Essai.psd1'
$var_Agents    = [Collections.Generic.List[Diagnostics.Process]]::new()

function fon_ArreterAgents {
    # Arrête chaque agent lancé par ce script, avec les programmes qu'il a lancés (jamais d'autre programme).
    foreach ($bou_Agent in $var_Agents) {
        if (-not $bou_Agent.HasExited) { $null = & $con_Taskkill /PID $bou_Agent.Id /T /F 2>&1 }
    }
}

function fon_Nettoyer {
    # Supprime le dossier temporaire créé par ce script, après vérification de son emplacement et de son nom.
    $var_Dossier = [IO.Path]::GetFullPath($con_Racine)
    $var_Parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ((Split-Path -Parent $var_Dossier) -ne $var_Parent -or (Split-Path -Leaf $var_Dossier) -notlike ($con_PrefixeTemporaire + '*')) { throw "Dossier temporaire inattendu : $var_Dossier (non supprimé)" }
    for ($bou_Essai = 1; $bou_Essai -le $con_EssaisNettoyage; $bou_Essai++) {
        try { if (Test-Path -LiteralPath $var_Dossier) { Remove-Item -LiteralPath $var_Dossier -Recurse -Force }; return }
        catch { Start-Sleep -Milliseconds $con_PauseMs }   # fichier encore ouvert par un programme qui se termine
    }
    Write-Host "Dossier temporaire non supprimé (fichiers encore ouverts) : $var_Dossier"
}

if (-not (Test-Path -LiteralPath $con_ScriptAgent -PathType Leaf)) { throw "Agent introuvable : $con_ScriptAgent" }

$var_CodeSortie = 2
try {
    New-Item -ItemType Directory -Path $con_Partage -Force | Out-Null
    # Réglages provisoires : seul le dossier partagé est utile aux essais (apostrophes doublées, règle des textes '...').
    $var_PartageEchappe = $con_Partage -replace "'", "''"
    [IO.File]::WriteAllText($con_Reglages, "@{ con_DossierPartage = '$var_PartageEchappe' }`r`n", [Text.UTF8Encoding]::new($true))

    # Un agent par mode, dans un dossier local séparé, fenêtre cachée
    foreach ($bou_Mode in $var_Modes) {
        $var_Local = Join-Path $con_Racine ('Local-' + $bou_Mode)
        $var_Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -var_Mode {1} -var_RacinePartage "{2}" -var_DossierLocal "{3}"' -f $con_ScriptAgent, $bou_Mode, $con_Partage, $var_Local
        $var_Agents.Add((Start-Process -FilePath $con_PowerShell51 -ArgumentList $var_Arguments -WindowStyle Hidden -PassThru))
    }

    # Attente de la présence de chaque agent
    $var_Chrono = [Diagnostics.Stopwatch]::StartNew()
    foreach ($bou_Mode in $var_Modes) {
        $var_Presence = Join-Path $con_Partage "$con_NomEchanges\Etat\Agent-$bou_Mode.json"
        while (-not (Test-Path -LiteralPath $var_Presence)) {
            if ($var_Chrono.Elapsed.TotalSeconds -gt $con_DelaiDemarrageSec) { throw "Agent $bou_Mode non démarré en $con_DelaiDemarrageSec s (antivirus ? voir la console)." }
            foreach ($bou_Agent in $var_Agents) { if ($bou_Agent.HasExited) { throw "Agent arrêté dès le démarrage (code $($bou_Agent.ExitCode))." } }
            Start-Sleep -Milliseconds $con_PauseMs
        }
        Write-Host "Agent $bou_Mode démarré."
    }

    $var_Parametres = @{ var_Modes = $var_Modes; var_FichierReglages = $con_Reglages; var_SansControleCompte = $true; var_SansControleReseau = $var_SansControleReseau }
    & $con_Testeur @var_Parametres
    $var_CodeSortie = $LASTEXITCODE
} catch {
    Write-Host ('ERREUR : ' + $_.Exception.Message)
} finally {
    fon_ArreterAgents
    if ($var_Garder) { Write-Host "Dossier temporaire gardé : $con_Racine" } else { fon_Nettoyer }
}
exit $var_CodeSortie
