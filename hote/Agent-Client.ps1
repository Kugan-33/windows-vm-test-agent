#Requires -Version 7.4

<#
.SYNOPSIS
    Agent-Client.ps1 : envoie une demande à l'agent d'essai d'une VM Windows, puis attend son résultat.

.DESCRIPTION
    Langue : fr-FR (UTF-8 avec BOM). N'a besoin que du dossier partagé : aucun module, aucun mot de passe.
    Demande : le script PowerShell (.ps1) indiqué par -var_Script est exécuté DANS la VM par
      powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <script> <arguments>
    - -var_Script : chemin RELATIF au dossier partagé (ex. 'Essais\Mon-Essai.ps1'), ou chemin absolu dans la VM.
    - -var_Mode Session : session ouverte dans la VM (bureau interactif, droits normaux).
      -var_Mode Systeme : compte SYSTEM, session 0 (sans bureau), droits les plus élevés.
    Le résultat (objet) est écrit sur la sortie ; il reprend resultat.json et ajoute var_Sortie et var_Erreurs (textes)
    et var_DossierResultat (chemin, vu depuis l'hôte).

    Réglages : Reglages.psd1 (à copier depuis Reglages.exemple.psd1, dans ce dossier), un autre fichier donné par
    -var_FichierReglages, ou seulement -var_DossierEchanges (dossier Agent-Essai du partage, côté hôte).

    Codes de sortie : le code du script exécuté dans la VM s'il existe ; sinon
      90 agent absent (présence plus vieille que -var_AgeMaxPresenceSec) ;
      91 aucun résultat dans le délai d'attente ;
      92 erreur signalée par l'agent (champ var_Erreur : script introuvable, demande invalide, interrompue...) ;
      93 délai maximal du script dépassé (programme arrêté par l'agent) ;
      94 réglages ou usage incorrects (Reglages.psd1 absent ou illisible, dossier d'échanges introuvable).
    -var_Etat affiche la présence des agents et rend 0 (94 si les réglages manquent).
    Demande sans résultat (91, Ctrl+C) : si l'agent ne l'a pas encore prise en charge, elle est retirée, pour qu'elle
    ne s'exécute pas plus tard, dans une VM redevenue propre.
    Un script de la VM peut aussi sortir avec 90 à 94 : en cas de doute, lire var_Erreur et var_DelaiDepasse.
    Avec -var_FormatJson, la sortie standard ne contient que le JSON, en ASCII seul (« é » y est écrit \u00e9) : une fois
    le JSON lu, les textes sont exacts quelle que soit la page de code de la console. L'identifiant de la demande est
    écrit sur la sortie d'erreur (pour retrouver un résultat tardif dans Resultats\<Id>).

.EXAMPLE
    .\Agent-Client.ps1 -var_Script 'Essais\Mon-Essai.ps1' -var_Mode Session -var_DelaiMaxSecondes 600
.EXAMPLE
    .\Agent-Client.ps1 -var_Etat
#>
[CmdletBinding(DefaultParameterSetName = 'Demande')]
param(
    [Parameter(ParameterSetName = 'Demande', Mandatory)][string] $var_Script,
    [Parameter(ParameterSetName = 'Demande')][ValidateSet('Systeme', 'Session')][string] $var_Mode = 'Session',
    [Parameter(ParameterSetName = 'Demande')][string[]] $var_Arguments = @(),
    [Parameter(ParameterSetName = 'Demande')][ValidateRange(1, 7200)][int] $var_DelaiMaxSecondes = 600,
    [Parameter(ParameterSetName = 'Demande')][string] $var_DossierTravail = '',
    [Parameter(ParameterSetName = 'Demande')][ValidateRange(10, 3600)][int] $var_MargeAttenteSecondes = 120,
    [Parameter(ParameterSetName = 'Demande')][switch] $var_SansControlePresence,
    [Parameter(ParameterSetName = 'Demande')][switch] $var_FormatJson,   # résultat sur UNE ligne JSON (pour les scripts)
    [Parameter(ParameterSetName = 'Etat', Mandatory)][switch] $var_Etat,
    [ValidateRange(15, 3600)][int] $var_AgeMaxPresenceSec = 60,
    [string] $var_FichierReglages = '',
    [string] $var_DossierEchanges = ''
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_NomFichierReglages    = 'Reglages.psd1'   # modèle : Reglages.exemple.psd1
$con_NomEchanges           = 'Agent-Essai'     # sous-dossier du partage utilisé par l'agent (même nom que dans Agent-Essai.ps1)
$con_ScrutationMs          = 1000
$con_VersionFormat         = 1
# JSON écrit en ASCII seul (« é » devient \u00e9) : pwsh écrit dans la page de code de la console (souvent 850), que bash,
# Python ou un autre PowerShell ne lisent pas tous de la même façon ; l'ASCII, lui, est lu pareil partout.
$con_EchappementJson       = 'EscapeNonAscii'
$con_CodeAgentAbsent       = 90
$con_CodeSansResultat      = 91
$con_CodeErreurAgent       = 92
$con_CodeDelaiDepasse      = 93
$con_CodeReglages          = 94

function fon_Stopper([string] $var_Message) {
    # Réglages ou usage incorrects : message d'erreur, puis code de sortie documenté.
    Write-Error $var_Message -ErrorAction Continue
    exit $con_CodeReglages
}

if ($var_DossierEchanges) { $var_Echanges = $var_DossierEchanges }
else {
    $var_FichierLu = $(if ($var_FichierReglages) { $var_FichierReglages } else { Join-Path $PSScriptRoot $con_NomFichierReglages })
    if (-not (Test-Path -LiteralPath $var_FichierLu -PathType Leaf)) { fon_Stopper "Réglages introuvables : $var_FichierLu. Copier Reglages.exemple.psd1 sous le nom Reglages.psd1 et l'adapter, ou passer -var_DossierEchanges." }
    $var_Reglages = $null
    try { $var_Reglages = Import-PowerShellDataFile -LiteralPath $var_FichierLu } catch { fon_Stopper "Réglages illisibles ($var_FichierLu) : $($_.Exception.Message)" }
    if (-not $var_Reglages.ContainsKey('con_DossierPartage') -or -not $var_Reglages['con_DossierPartage']) { fon_Stopper "Réglage manquant dans $var_FichierLu : con_DossierPartage" }
    $var_Echanges = [IO.Path]::Combine([string]$var_Reglages['con_DossierPartage'], $con_NomEchanges)   # jamais Join-Path : il échoue si le lecteur n'existe pas
}

function fon_InstantUtc($var_Valeur) {
    # ConvertFrom-Json de PowerShell 7 transforme déjà les dates ISO 8601 en [datetime] : les convertir en texte puis
    # les relire selon la culture du PC inverserait jour et mois dans certaines langues. On traite chaque cas.
    if ($var_Valeur -is [datetime]) { return $var_Valeur.ToUniversalTime() }
    if ($var_Valeur -is [datetimeoffset]) { return $var_Valeur.UtcDateTime }
    return ([datetimeoffset]::Parse([string]$var_Valeur, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)).UtcDateTime
}

function fon_LirePresence([string] $var_ModeAgent) {
    # Rend { var_Presence ; var_AgeSecondes } ou $null si l'agent n'a jamais signalé sa présence.
    $var_Fichier = Join-Path $var_Echanges "Etat\Agent-$var_ModeAgent.json"
    for ($bou_Essai = 1; $bou_Essai -le 3; $bou_Essai++) {
        try {
            if (-not (Test-Path -LiteralPath $var_Fichier)) { Start-Sleep -Milliseconds 300; continue }
            $var_Presence = [IO.File]::ReadAllText($var_Fichier, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $var_Age = ([datetime]::UtcNow - (fon_InstantUtc $var_Presence.var_HorodatageUtc)).TotalSeconds
            return [pscustomobject]@{ var_Presence = $var_Presence; var_AgeSecondes = [math]::Round($var_Age, 1) }
        } catch { Start-Sleep -Milliseconds 300 }   # fichier en cours de remplacement par l'agent
    }
    return $null
}

# --- Mode « état » ----------------------------------------------------------------------------------------------------
if ($PSCmdlet.ParameterSetName -eq 'Etat') {
    if (-not (Test-Path -LiteralPath $var_Echanges)) { Write-Output "Dossier d'échanges introuvable : $var_Echanges (dossier partagé mal réglé, ou l'agent ne l'a jamais créé)" }
    foreach ($bou_Mode in 'Systeme', 'Session') {
        $var_Lu = fon_LirePresence $bou_Mode
        if ($null -eq $var_Lu) { Write-Output "Agent ${bou_Mode} : jamais vu"; continue }
        $var_P = $var_Lu.var_Presence
        $var_Statut = $(if ([math]::Abs($var_Lu.var_AgeSecondes) -le $var_AgeMaxPresenceSec) { 'présent' } else { 'ABSENT' })
        Write-Output ("Agent {0} : {1} ({2}, vu il y a {3} s) ; {4}, session {5}, élevé {6}, version {7}" -f $bou_Mode, $var_Statut, $var_P.var_Etat, $var_Lu.var_AgeSecondes, $var_P.var_Utilisateur, $var_P.var_Session, $var_P.var_Eleve, $var_P.var_VersionAgent)
    }
    exit 0
}

# --- Mode « demande » -------------------------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $var_Echanges)) { fon_Stopper "Dossier d'échanges introuvable : $var_Echanges (dossier partagé mal réglé, ou l'agent ne l'a jamais créé)" }
if (-not $var_SansControlePresence) {
    $var_Lu = fon_LirePresence $var_Mode
    if ($null -eq $var_Lu -or [math]::Abs($var_Lu.var_AgeSecondes) -gt $var_AgeMaxPresenceSec) {
        $var_Age = $(if ($null -eq $var_Lu) { 'jamais vu' } else { "vu il y a $($var_Lu.var_AgeSecondes) s" })
        Write-Error "Agent $var_Mode absent ($var_Age). VM démarrée ? Mode Session : session Windows ouverte ?" -ErrorAction Continue
        exit $con_CodeAgentAbsent
    }
}

# Identifiant unique : date, heure, millisecondes et 6 caractères aléatoires
$var_Id = '{0:yyyyMMdd-HHmmss-fff}-{1}' -f (Get-Date), ([guid]::NewGuid().ToString('N').Substring(0, 6))
$var_DossierDemandes = Join-Path $var_Echanges "Demandes\$var_Mode"
$var_DossierResultat = Join-Path $var_Echanges "Resultats\$var_Id"
$var_FichierResultat = Join-Path $var_DossierResultat 'resultat.json'
New-Item -ItemType Directory -Path $var_DossierDemandes -Force | Out-Null

$var_Demande = [ordered]@{
    var_VersionFormat = $con_VersionFormat; var_Id = $var_Id; var_Script = $var_Script
    var_Arguments = [string[]]@($var_Arguments); var_DelaiMaxSecondes = $var_DelaiMaxSecondes
}
if ($var_DossierTravail) { $var_Demande.var_DossierTravail = $var_DossierTravail }

# Écriture « tout ou rien » : .json.tmp complet, puis renommage en .json (l'agent ne lit que les .json)
$var_Final = Join-Path $var_DossierDemandes "$var_Id.json"
$var_Temp = "$var_Final.tmp"
[IO.File]::WriteAllText($var_Temp, ($var_Demande | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
Move-Item -LiteralPath $var_Temp -Destination $var_Final
$var_Message = 'Demande {0} déposée (mode {1}, script {2}, délai {3} s)' -f $var_Id, $var_Mode, $var_Script, $var_DelaiMaxSecondes
if ($var_FormatJson) { [Console]::Error.WriteLine($var_Message) } else { Write-Host $var_Message }   # JSON seul sur la sortie standard

# Attente du fichier resultat.json (écrit en dernier par l'agent)
$var_AttenteMax = $var_DelaiMaxSecondes + $var_MargeAttenteSecondes
$var_Chrono = [Diagnostics.Stopwatch]::StartNew()
$var_Resultat = $null
try {
    while ($var_Chrono.Elapsed.TotalSeconds -lt $var_AttenteMax) {
        if (Test-Path -LiteralPath $var_FichierResultat) {
            try { $var_Resultat = [IO.File]::ReadAllText($var_FichierResultat, [Text.Encoding]::UTF8) | ConvertFrom-Json; break } catch { }
        }
        Start-Sleep -Milliseconds $con_ScrutationMs
    }
} finally {
    # Aucun résultat (délai dépassé, Ctrl+C) : une demande pas encore prise en charge est retirée, pour qu'elle ne
    # s'exécute pas plus tard, dans une VM redevenue propre.
    if ($null -eq $var_Resultat) { try { if (Test-Path -LiteralPath $var_Final) { Remove-Item -LiteralPath $var_Final -Force } } catch { } }
}
if ($null -eq $var_Resultat) {
    Write-Error ("Aucun résultat pour {0} après {1} s (si l'agent ne l'avait pas prise, la demande a été retirée de {2} ; sinon, voir Resultats\{0})" -f $var_Id, $var_AttenteMax, $var_DossierDemandes) -ErrorAction Continue
    exit $con_CodeSansResultat
}

# Sorties du script (UTF-8 avec BOM, écrites par l'agent avant resultat.json)
$var_Sortie = ''
$var_Erreurs = ''
$var_FichierSortie = Join-Path $var_DossierResultat 'sortie.txt'
$var_FichierErreurs = Join-Path $var_DossierResultat 'erreurs.txt'
if (Test-Path -LiteralPath $var_FichierSortie) { $var_Sortie = [IO.File]::ReadAllText($var_FichierSortie, [Text.Encoding]::UTF8) }
if (Test-Path -LiteralPath $var_FichierErreurs) { $var_Erreurs = [IO.File]::ReadAllText($var_FichierErreurs, [Text.Encoding]::UTF8) }
$var_Resultat | Add-Member -NotePropertyName 'var_Sortie' -NotePropertyValue $var_Sortie -Force
$var_Resultat | Add-Member -NotePropertyName 'var_Erreurs' -NotePropertyValue $var_Erreurs -Force
$var_Resultat | Add-Member -NotePropertyName 'var_DossierResultat' -NotePropertyValue $var_DossierResultat -Force
if ($var_FormatJson) { Write-Output ($var_Resultat | ConvertTo-Json -Depth 6 -Compress -EscapeHandling $con_EchappementJson) } else { Write-Output $var_Resultat }

if ($var_Resultat.var_Erreur) { exit $con_CodeErreurAgent }
if ($var_Resultat.var_DelaiDepasse) { exit $con_CodeDelaiDepasse }
if ($null -ne $var_Resultat.var_Code) { exit [int]$var_Resultat.var_Code }
exit $con_CodeErreurAgent
