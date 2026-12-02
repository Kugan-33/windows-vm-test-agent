#Requires -Version 7.4

<#
.SYNOPSIS
    Tester-Agent.ps1 : essais automatiques de l'agent d'essai (sans intervention humaine).

.DESCRIPTION
    Langue : fr-FR (UTF-8 avec BOM). Réglages : Reglages.psd1 (voir Reglages.exemple.psd1), ou -var_FichierReglages.
    1. Copie les scripts de vm\outils dans le dossier partagé (Agent-Essai\Outils), en UTF-8 avec BOM.
    2. Pour chaque mode demandé, quatre essais par Agent-Client.ps1 :
       - Diagnostic : code de sortie remonté (7), sortie standard JSON lisible, accents intacts, sortie d'erreur,
         fichier témoin déposé dans le partage, compte et droits attendus pour le mode.
       - Délai : un script de 60 s avec un délai maximal de 5 s doit être arrêté (code 93, var_DelaiDepasse).
       - Script absent : erreur claire de l'agent (code 92, « introuvable »).
       - Programme laissé : un script qui se termine en laissant un programme ouvert rend quand même son code (0) et
         sa sortie ; l'agent arrête ce programme peu après (contrôlé par une seconde demande).
    3. Écrit un rapport JSON dans Journaux\Essais-Agent-AAAAMMJJ-HHMMSS.json (dossier de ce script).
    -var_SansControleCompte : saute les contrôles « droits » et « session » (agent lancé hors de ses tâches
      planifiées : voir tests\Essai-Sans-VM.ps1).
    -var_SansControleReseau : saute le contrôle du réseau (VM sans réseau).
    Codes de sortie : 0 si tous les contrôles passent, 1 sinon, 2 réglages absents ou illisibles.

.EXAMPLE
    .\Tester-Agent.ps1 -var_Modes Systeme, Session
#>
param(
    [ValidateSet('Systeme', 'Session')][string[]] $var_Modes = @('Systeme'),
    [string] $var_FichierReglages = '',
    [switch] $var_SansControleCompte,
    [switch] $var_SansControleReseau
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_NomFichierReglages = 'Reglages.psd1'
$con_Client            = Join-Path $PSScriptRoot 'Agent-Client.ps1'
$con_SourceOutils      = Join-Path (Split-Path -Parent $PSScriptRoot) 'vm\outils'
$con_RelatifOutils     = 'Agent-Essai\Outils'
$con_RelatifTemoins    = 'Agent-Essai\Essais'
$con_DossierJournaux   = Join-Path $PSScriptRoot 'Journaux'
$con_CodeAttendu       = 7
$con_TexteAccentue     = 'Accents : é è à ç ù € « »'
$con_DelaiCourt        = 5
$con_DureeAttente      = 60
$con_DureeMaxArret     = 40      # le script de 60 s doit être arrêté bien avant
$con_DureeProgramme    = 120     # durée du programme laissé par l'essai « programme laissé »
$con_DelaiProgramme    = 60      # délai maximal de cet essai
$con_CodeReglages      = 2
$con_AttenduSession    = @{ Systeme = @{ var_Eleve = $true; var_SessionZero = $true }; Session = @{ var_Eleve = $false; var_SessionZero = $false } }

function fon_Stopper([string] $var_Message) {
    # Réglages ou usage incorrects : message d'erreur, puis code de sortie documenté.
    Write-Error $var_Message -ErrorAction Continue
    exit $con_CodeReglages
}

$var_FichierLu = $(if ($var_FichierReglages) { $var_FichierReglages } else { Join-Path $PSScriptRoot $con_NomFichierReglages })
if (-not (Test-Path -LiteralPath $var_FichierLu -PathType Leaf)) { fon_Stopper "Réglages introuvables : $var_FichierLu. Copier Reglages.exemple.psd1 sous le nom Reglages.psd1 et l'adapter." }
$var_Reglages = $null
try { $var_Reglages = Import-PowerShellDataFile -LiteralPath $var_FichierLu } catch { fon_Stopper "Réglages illisibles ($var_FichierLu) : $($_.Exception.Message)" }
if (-not $var_Reglages.ContainsKey('con_DossierPartage') -or -not $var_Reglages['con_DossierPartage']) { fon_Stopper "Réglage manquant dans $var_FichierLu : con_DossierPartage" }
$con_DossierPartage    = [string]$var_Reglages['con_DossierPartage']
if (-not (Test-Path -LiteralPath $con_DossierPartage -PathType Container)) { fon_Stopper "Dossier partagé introuvable : $con_DossierPartage (réglage con_DossierPartage)" }
$con_DossierOutils     = Join-Path $con_DossierPartage $con_RelatifOutils

$var_Controles = [Collections.Generic.List[object]]::new()
function fon_Controle([string] $var_Mode, [string] $var_Nom, [bool] $var_Reussi, [string] $var_Detail) {
    # Note un contrôle et l'affiche (OK / ECHEC).
    $var_Controles.Add([pscustomobject]@{ var_Mode = $var_Mode; var_Controle = $var_Nom; var_Reussi = $var_Reussi; var_Detail = $var_Detail })
    Write-Host ('[{0}] {1,-6} {2} : {3}' -f $var_Mode, $(if ($var_Reussi) { 'OK' } else { 'ECHEC' }), $var_Nom, $var_Detail)
}

function fon_Demander([string] $var_Mode, [string] $var_Script, [string[]] $var_Arguments, [int] $var_Delai) {
    # Lance Agent-Client.ps1 dans ce processus : son « exit » ne termine que lui et renseigne $LASTEXITCODE.
    # Paramètres passés par un tableau associatif (splatting) : des arguments commençant par « - » restent des valeurs.
    $var_Parametres = @{ var_Mode = $var_Mode; var_Script = $var_Script; var_DelaiMaxSecondes = $var_Delai; var_MargeAttenteSecondes = 90; var_FormatJson = $true; var_FichierReglages = $var_FichierLu }
    if ($var_Arguments.Count -gt 0) { $var_Parametres.var_Arguments = $var_Arguments }
    $global:LASTEXITCODE = $null
    try { $var_Lignes = @(& $con_Client @var_Parametres 2>&1 | ForEach-Object { [string]$_ }) }
    catch { $var_Lignes = @('ERREUR du client : ' + $_.Exception.Message) }
    $var_Code = $LASTEXITCODE
    # Le résultat est la dernière ligne JSON écrite par le client (-var_FormatJson).
    $var_Json = $var_Lignes | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1
    $var_Resultat = $null
    if ($var_Json) { try { $var_Resultat = $var_Json | ConvertFrom-Json } catch { } }
    [pscustomobject]@{ var_CodeClient = $var_Code; var_Resultat = $var_Resultat; var_Texte = ($var_Lignes -join "`n") }
}

# --- 1. Copie des scripts d'essai dans le partage ---------------------------------------------------------------------
New-Item -ItemType Directory -Path $con_DossierOutils -Force | Out-Null
foreach ($bou_Fichier in Get-ChildItem -LiteralPath $con_SourceOutils -Filter '*.ps1' -File) {
    $var_Texte = [IO.File]::ReadAllText($bou_Fichier.FullName, [Text.Encoding]::UTF8) -replace "`r?`n", "`r`n"
    [IO.File]::WriteAllText((Join-Path $con_DossierOutils $bou_Fichier.Name), $var_Texte, [Text.UTF8Encoding]::new($true))
}
Write-Host "Scripts d'essai copiés dans $con_DossierOutils"

# --- 2. Essais par mode -----------------------------------------------------------------------------------------------
foreach ($bou_Mode in $var_Modes) {
    # Essai 1 : diagnostic complet
    $var_Temoin = '{0}\temoin-{1}-{2:yyyyMMdd-HHmmss}.txt' -f $con_RelatifTemoins, $bou_Mode, (Get-Date)
    $var_D = fon_Demander $bou_Mode "$con_RelatifOutils\Essai-Agent.ps1" @('-var_CodeSortie', [string]$con_CodeAttendu, '-var_Temoin', $var_Temoin) 120
    fon_Controle $bou_Mode 'code remonte' ($var_D.var_CodeClient -eq $con_CodeAttendu) "code du client $($var_D.var_CodeClient), attendu $con_CodeAttendu"
    if ($null -eq $var_D.var_Resultat) {
        fon_Controle $bou_Mode 'resultat lisible' $false ('aucun resultat : ' + $var_D.var_Texte)
    } else {
        $var_Diag = $null
        try { $var_Diag = $var_D.var_Resultat.var_Sortie | ConvertFrom-Json } catch { }
        fon_Controle $bou_Mode 'sortie JSON' ($null -ne $var_Diag) 'diagnostic lisible'
        if ($var_Diag) {
            fon_Controle $bou_Mode 'accents' ($var_Diag.var_Texte -eq $con_TexteAccentue) $var_Diag.var_Texte
            if (-not $var_SansControleCompte) {
                fon_Controle $bou_Mode 'droits' ($var_Diag.var_Eleve -eq $con_AttenduSession[$bou_Mode].var_Eleve) "eleve $($var_Diag.var_Eleve), compte $($var_Diag.var_Utilisateur)"
                fon_Controle $bou_Mode 'session' (($var_Diag.var_Session -eq 0) -eq $con_AttenduSession[$bou_Mode].var_SessionZero) "session $($var_Diag.var_Session)"
            }
            fon_Controle $bou_Mode 'partage' ([bool]$var_Diag.var_Partage) "dossier partage $($var_Diag.var_RacinePartage)"
            if (-not $var_SansControleReseau) {
                fon_Controle $bou_Mode 'reseau' ($var_Diag.var_Reseau -notlike 'ERREUR*') "adresse trouvee : $($var_Diag.var_Reseau)"
            }
            Write-Host ("[{0}] infos  Windows {1} ; ordinateur {2} ; compte {3}" -f $bou_Mode, $var_Diag.var_Windows, $var_Diag.var_Ordinateur, $var_Diag.var_Utilisateur)
        }
        # Le script écrit sur la sortie d'erreur les caractères que sa page de code de console possède : on les relit tels quels.
        $var_Erreurs = [string]$var_D.var_Resultat.var_Erreurs
        fon_Controle $bou_Mode 'sortie d''erreur' ($null -ne $var_Diag -and $var_Erreurs.Contains([string]$var_Diag.var_TexteErreur)) $var_Erreurs.Trim()
        $var_CheminTemoin = Join-Path $con_DossierPartage $var_Temoin
        fon_Controle $bou_Mode 'fichier temoin' (Test-Path -LiteralPath $var_CheminTemoin) $var_CheminTemoin
    }

    # Essai 2 : délai dépassé, programme arrêté
    $var_Chrono = [Diagnostics.Stopwatch]::StartNew()
    $var_T = fon_Demander $bou_Mode "$con_RelatifOutils\Attendre.ps1" @('-var_Secondes', [string]$con_DureeAttente) $con_DelaiCourt
    $var_Duree = $var_Chrono.Elapsed.TotalSeconds
    $var_Depasse = $null -ne $var_T.var_Resultat -and [bool]$var_T.var_Resultat.var_DelaiDepasse
    fon_Controle $bou_Mode 'delai depasse' ($var_T.var_CodeClient -eq 93 -and $var_Depasse -and $var_Duree -lt $con_DureeMaxArret) ("code {0}, var_DelaiDepasse {1}, {2:N1} s" -f $var_T.var_CodeClient, $var_Depasse, $var_Duree)

    # Essai 3 : script absent
    $var_A = fon_Demander $bou_Mode "$con_RelatifOutils\Script-Inexistant.ps1" @() 30
    $var_Erreur = $(if ($var_A.var_Resultat) { [string]$var_A.var_Resultat.var_Erreur } else { '' })
    fon_Controle $bou_Mode 'script absent' ($var_A.var_CodeClient -eq 92 -and $var_Erreur -like '*introuvable*') "code $($var_A.var_CodeClient) ; $var_Erreur"

    # Essai 4 : un script qui se termine en laissant un programme ouvert rend quand même son code et sa sortie
    $var_L = fon_Demander $bou_Mode "$con_RelatifOutils\Laisser-Programme.ps1" @('-var_Secondes', [string]$con_DureeProgramme) $con_DelaiProgramme
    $var_TexteSortie = $(if ($var_L.var_Resultat) { [string]$var_L.var_Resultat.var_Sortie } else { '' })
    $var_Arrete = $false
    if ($var_TexteSortie -match 'numero (\d+)') {
        $var_V = fon_Demander $bou_Mode "$con_RelatifOutils\Laisser-Programme.ps1" @('-var_VerifierPid', $Matches[1]) 60
        $var_Arrete = ($var_V.var_CodeClient -eq 0)   # code 0 : le programme laissé n'existe plus
    }
    fon_Controle $bou_Mode 'programme laisse' ($var_L.var_CodeClient -eq 0 -and $var_TexteSortie -like '*Script termine*' -and $var_Arrete) ("code {0}, programme arrêté : {1} ; sortie : {2}" -f $var_L.var_CodeClient, $var_Arrete, $var_TexteSortie.Trim())
}

# --- 3. Rapport -------------------------------------------------------------------------------------------------------
New-Item -ItemType Directory -Path $con_DossierJournaux -Force | Out-Null
$var_Rapport = Join-Path $con_DossierJournaux ('Essais-Agent-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))
[IO.File]::WriteAllText($var_Rapport, ($var_Controles | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
$var_Echecs = @($var_Controles | Where-Object { -not $_.var_Reussi }).Count
Write-Host ("Bilan : {0} contrôle(s), {1} échec(s). Rapport : {2}" -f $var_Controles.Count, $var_Echecs, $var_Rapport)
exit $(if ($var_Echecs -eq 0) { 0 } else { 1 })
