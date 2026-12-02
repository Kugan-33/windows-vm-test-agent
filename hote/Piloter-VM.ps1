#Requires -Version 7.4

<#
.SYNOPSIS
    Piloter-VM.ps1 : cycle d'essai d'une VM VMware Workstation, depuis l'hôte (le PC), sans fenêtre et sans mot de passe.

.DESCRIPTION
    Langue : fr-FR (UTF-8 avec BOM). Réglages : Reglages.psd1 (voir Reglages.exemple.psd1), ou -var_FichierReglages.
    Étapes (-var_Etape) :
      Etat       Résumé : VM en marche, VMware Tools, présence des agents, instantanés.
      Restaurer  Revient à l'instantané -var_NomInstantane. L'état actuel de la VM est abandonné : si elle tourne, elle
                 est d'abord éteinte de force. Après un instantané « à chaud » (pris VM en marche), la VM reste
                 suspendue : la reprendre par Lancer.
      Lancer     Démarre la VM sans fenêtre (ou la reprend), puis attend la présence récente de l'agent
                 -var_AttendreAgent (Aucun : n'attend rien).
      Arreter    Arrêt propre de Windows, puis arrêt forcé si le délai est dépassé.

    Les commandes de VMware utilisées (vmrun) n'exigent aucun identifiant : ni -gu, ni -gp.
    Signal « VM prête » : une présence NOUVELLE et RÉCENTE de l'agent (voir fon_EtapeLancer). On ne se fie pas à
    « vmrun checkToolsState », qui peut répondre « installed » après une reprise alors que les VMware Tools tournent.

    Restaurer écarte aussi les demandes jamais prises en charge (fichiers renommés, rien n'est supprimé).
    Lancer rend 1 si la VM tourne déjà. Avec Lancer, l'agent attendu par défaut est « Systeme » : sans lui
    (-var_SansSysteme à l'installation), indiquer -var_AttendreAgent Session. Le niveau de journal « aucun »
    n'affiche que les erreurs, les avertissements et l'étape Etat.

    Codes de sortie : 0 réussite ; 1 erreur ou réglages incorrects ; 3 délai dépassé (agent absent).

.EXAMPLE
    .\Piloter-VM.ps1 -var_Etape Etat
.EXAMPLE
    .\Piloter-VM.ps1 -var_Etape Restaurer -var_NomInstantane 'Propre'
    .\Piloter-VM.ps1 -var_Etape Lancer -var_AttendreAgent Session
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Etat', 'Restaurer', 'Lancer', 'Arreter')]
    [string] $var_Etape,
    [string] $var_NomInstantane = '',                                       # étape Restaurer
    [ValidateSet('Aucun', 'Systeme', 'Session')]
    [string] $var_AttendreAgent = 'Systeme',                                # étape Lancer : agent dont la présence est attendue
    [ValidateRange(5, 3600)][int] $var_DelaiPresenceSec = 300,              # étape Lancer : attente maximale de l'agent
    [string] $var_FichierReglages = ''
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# =====================================================================================================================
# 1. Réglages
# =====================================================================================================================
$con_NomFichierReglages  = 'Reglages.psd1'   # modèle : Reglages.exemple.psd1
$con_NomEchanges         = 'Agent-Essai'     # sous-dossier du partage utilisé par l'agent
$con_AgeMaxPresenceSec   = 60                # au-delà, l'agent est considéré comme absent
$con_DelaiArretSec       = 300               # arrêt propre de Windows
$con_DelaiArretForceSec  = 60
$con_IntervalleAttenteSec = 5
$con_VariableJournal     = 'AGENT_ESSAI_JOURNAL'   # variable d'environnement : aucun, normal ou detaille
$con_NiveauJournalDefaut = 'normal'
$con_DossierJournaux     = Join-Path $PSScriptRoot 'Journaux'
$con_CodeErreur          = 1

# Niveau de journal effectif (variable d'environnement prioritaire)
$script:var_NiveauJournal = $con_NiveauJournalDefaut
$var_NiveauDemande = [Environment]::GetEnvironmentVariable($con_VariableJournal)
if ($var_NiveauDemande -and @('aucun', 'normal', 'detaille') -contains $var_NiveauDemande) { $script:var_NiveauJournal = $var_NiveauDemande }

# Réglages propres au PC (chemins)
function fon_Stopper([string] $var_Message) {
    # Réglages ou usage incorrects : message d'erreur, puis code de sortie documenté.
    Write-Error $var_Message -ErrorAction Continue
    exit $con_CodeErreur
}
$var_FichierLu = $(if ($var_FichierReglages) { $var_FichierReglages } else { Join-Path $PSScriptRoot $con_NomFichierReglages })
if (-not (Test-Path -LiteralPath $var_FichierLu -PathType Leaf)) { fon_Stopper "Réglages introuvables : $var_FichierLu. Copier Reglages.exemple.psd1 sous le nom Reglages.psd1 et l'adapter." }
$var_Reglages = $null
try { $var_Reglages = Import-PowerShellDataFile -LiteralPath $var_FichierLu } catch { fon_Stopper "Réglages illisibles ($var_FichierLu) : $($_.Exception.Message)" }
foreach ($bou_Cle in 'con_Vmx', 'con_Vmrun', 'con_DossierPartage') {
    if (-not $var_Reglages.ContainsKey($bou_Cle) -or -not $var_Reglages[$bou_Cle]) { fon_Stopper "Réglage manquant dans $var_FichierLu : $bou_Cle" }
}
$con_Vmx              = [string]$var_Reglages['con_Vmx']
$con_Vmrun            = [string]$var_Reglages['con_Vmrun']
$con_DossierAgentHote = [IO.Path]::Combine([string]$var_Reglages['con_DossierPartage'], $con_NomEchanges)   # jamais Join-Path : il échoue si le lecteur n'existe pas
if (-not (Test-Path -LiteralPath $con_Vmrun -PathType Leaf)) { fon_Stopper "vmrun introuvable : $con_Vmrun (réglage con_Vmrun)" }
if (-not (Test-Path -LiteralPath $con_Vmx -PathType Leaf)) { fon_Stopper "Fichier .vmx introuvable : $con_Vmx (réglage con_Vmx)" }
$con_VmxNormalise     = [IO.Path]::GetFullPath($con_Vmx)

# =====================================================================================================================
# 2. Journal et outils
# =====================================================================================================================

function fon_Journal {
    <# Écrit une ligne datée dans Journaux\Journal-AAAA-MM-JJ.log et à l'écran, selon le niveau réglé.
       ERREUR et ATTENTION s'affichent toujours ; DETAIL seulement au niveau 'detaille'. #>
    param(
        [Parameter(Mandatory)][ValidateSet('ERREUR', 'ATTENTION', 'INFO', 'DETAIL')][string] $var_Niveau,
        [Parameter(Mandatory)][AllowEmptyString()][string] $var_Message,
        [switch] $var_Toujours   # affiche la ligne quel que soit le niveau (étape Etat)
    )
    $var_Ligne = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $var_Niveau, $var_Message
    $var_RangMessage = @{ ERREUR = 1; ATTENTION = 1; INFO = 1; DETAIL = 2 }[$var_Niveau]
    $var_RangReglage = @{ aucun = 0; normal = 1; detaille = 2 }[$script:var_NiveauJournal]
    if ($var_RangMessage -le $var_RangReglage) {
        if (-not (Test-Path -LiteralPath $con_DossierJournaux)) { New-Item -ItemType Directory -Path $con_DossierJournaux -Force | Out-Null }
        $var_Fichier = Join-Path $con_DossierJournaux ('Journal-{0:yyyy-MM-dd}.log' -f (Get-Date))
        [IO.File]::AppendAllText($var_Fichier, $var_Ligne + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    }
    if ($var_Toujours -or $var_Niveau -in 'ERREUR', 'ATTENTION' -or $var_RangMessage -le $var_RangReglage) { Write-Host $var_Ligne }
}

function fon_Vmrun {
    <# Lance vmrun pour VMware Workstation (-T ws), sans identifiant d'invite ; rend { var_Code ; var_Sortie }. #>
    param([Parameter(Mandatory)][string[]] $var_Arguments)
    $var_Tous = @('-T', 'ws') + $var_Arguments
    fon_Journal DETAIL ('Commande : vmrun ' + ($var_Tous -join ' '))
    $var_ReactionAvant = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $var_Lignes = & $con_Vmrun @var_Tous 2>&1 | ForEach-Object { [string]$_ } }
    finally { $ErrorActionPreference = $var_ReactionAvant }
    $var_Code = $LASTEXITCODE
    $var_Texte = (@($var_Lignes) -join "`n").Trim()
    fon_Journal DETAIL ('  -> code {0} ; sortie : {1}' -f $var_Code, $var_Texte)
    [pscustomobject]@{ var_Code = $var_Code; var_Sortie = $var_Texte }
}

function fon_VmEnMarche {
    <# Vrai si la VM figure dans la liste des VM en marche (vmrun list). #>
    $var_R = fon_Vmrun -var_Arguments @('list')
    if ($var_R.var_Code -ne 0) { throw "vmrun list a échoué : $($var_R.var_Sortie)" }
    foreach ($bou_Ligne in ($var_R.var_Sortie -split "`n")) {
        $var_Chemin = $bou_Ligne.Trim()
        if ($var_Chemin -notlike '*.vmx') { continue }
        try { $var_Chemin = [IO.Path]::GetFullPath($var_Chemin) } catch { continue }
        if ([string]::Equals($var_Chemin, $con_VmxNormalise, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function fon_LireVariableInvite {
    <# Lit une variable guestinfo écrite par la VM. Rend '' si elle est absente ou si la VM est éteinte. #>
    param([Parameter(Mandatory)][string] $var_Nom)
    $var_R = fon_Vmrun -var_Arguments @('readVariable', $con_Vmx, 'guestVar', $var_Nom)
    if ($var_R.var_Code -ne 0) { return '' }
    return $var_R.var_Sortie
}

function fon_EtatOutilsInvite {
    <# Rend l'état des VMware Tools dans la VM : 'running', 'installed', 'unknown'... (vmrun checkToolsState).
       Indication seulement : après une reprise, il peut répondre « installed » alors que les VMware Tools tournent. #>
    $var_R = fon_Vmrun -var_Arguments @('checkToolsState', $con_Vmx)
    if ($var_R.var_Code -ne 0) { return 'inconnu' }
    return $var_R.var_Sortie
}

function fon_Attendre {
    <# Répète un test jusqu'à ce qu'il rende vrai, ou jusqu'au délai. Rend $true si la condition est remplie. #>
    param(
        [Parameter(Mandatory)][string] $var_Description,
        [Parameter(Mandatory)][scriptblock] $var_Condition,
        [Parameter(Mandatory)][int] $var_DelaiSecondes
    )
    fon_Journal DETAIL "Attente : $var_Description (au plus $var_DelaiSecondes s)"
    $var_Chrono = [Diagnostics.Stopwatch]::StartNew()
    while ($var_Chrono.Elapsed.TotalSeconds -lt $var_DelaiSecondes) {
        if (& $var_Condition) { fon_Journal DETAIL ("  -> atteint en {0:N0} s" -f $var_Chrono.Elapsed.TotalSeconds); return $true }
        Start-Sleep -Seconds $con_IntervalleAttenteSec
    }
    fon_Journal ATTENTION "Délai dépassé : $var_Description"
    return $false
}

function fon_LirePresenceAgent([string] $var_Mode) {
    <# Rend la présence de l'agent ($var_Mode : Systeme ou Session), lue dans le dossier partagé, ou $null s'il n'a
       jamais écrit. Propriétés : var_Etat, var_Utilisateur, var_Session, var_HorodatageUtc ([datetime] en UTC),
       var_AgeSecondes (négatif si l'horloge de la VM avance sur celle du PC). #>
    $var_Fichier = Join-Path $con_DossierAgentHote "Etat\Agent-$var_Mode.json"
    for ($bou_Essai = 1; $bou_Essai -le 3; $bou_Essai++) {
        if (-not (Test-Path -LiteralPath $var_Fichier)) { return $null }
        try {
            $var_Presence = [IO.File]::ReadAllText($var_Fichier, [Text.Encoding]::UTF8) | ConvertFrom-Json
            # La date est déjà un [datetime] (ConvertFrom-Json) : ne jamais la repasser par du texte (jour et mois inversés
            # selon la langue du PC).
            $var_Horodatage = $var_Presence.var_HorodatageUtc
            if ($var_Horodatage -isnot [datetime]) { $var_Horodatage = ([datetimeoffset]::Parse([string]$var_Horodatage, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)).UtcDateTime }
            $var_Horodatage = $var_Horodatage.ToUniversalTime()
            return [pscustomobject]@{
                var_Etat = $var_Presence.var_Etat; var_Utilisateur = $var_Presence.var_Utilisateur; var_Session = $var_Presence.var_Session
                var_HorodatageUtc = $var_Horodatage; var_AgeSecondes = [math]::Round(([datetime]::UtcNow - $var_Horodatage).TotalSeconds, 1)
            }
        } catch { Start-Sleep -Milliseconds 300 }   # fichier en cours de remplacement par l'agent : nouvel essai
    }
    return $null
}

# =====================================================================================================================
# 3. Étapes
# =====================================================================================================================

function fon_EtapeEtat {
    $var_EnMarche = fon_VmEnMarche
    fon_Journal INFO "VM en marche : $var_EnMarche" -var_Toujours
    if ($var_EnMarche) {
        fon_Journal INFO ('VMware Tools (indication) : ' + (fon_EtatOutilsInvite)) -var_Toujours
        foreach ($bou_Mode in 'systeme', 'session') { fon_Journal INFO ("Agent {0} (guestinfo) : {1}" -f $bou_Mode, (fon_LireVariableInvite -var_Nom "agent.$bou_Mode")) -var_Toujours }
    }
    foreach ($bou_Mode in 'Systeme', 'Session') {
        $var_P = fon_LirePresenceAgent $bou_Mode
        if ($null -eq $var_P) { fon_Journal INFO "Agent $bou_Mode : aucun fichier de présence" -var_Toujours; continue }
        fon_Journal INFO ("Agent {0} : {1}, vu il y a {2:N0} s (utilisateur {3}, session {4})" -f $bou_Mode, $var_P.var_Etat, $var_P.var_AgeSecondes, $var_P.var_Utilisateur, $var_P.var_Session) -var_Toujours
    }
    $var_Instantanes = fon_Vmrun -var_Arguments @('listSnapshots', $con_Vmx)
    if ($var_Instantanes.var_Code -ne 0) { throw "Liste des instantanés illisible : $($var_Instantanes.var_Sortie)" }
    fon_Journal INFO ('Instantanés : ' + ($var_Instantanes.var_Sortie -replace "`n", ' | ')) -var_Toujours
    return 0
}

function fon_EtapeArreter {
    if (-not (fon_VmEnMarche)) { fon_Journal INFO 'La VM est déjà arrêtée.'; return 0 }
    $var_Res = fon_Vmrun -var_Arguments @('stop', $con_Vmx, 'soft')
    if ($var_Res.var_Code -ne 0) { fon_Journal ATTENTION "Arrêt propre refusé : $($var_Res.var_Sortie)" }
    if (-not (fon_Attendre -var_Description 'arrêt de la VM' -var_Condition { -not (fon_VmEnMarche) } -var_DelaiSecondes $con_DelaiArretSec)) {
        fon_Journal ATTENTION 'Arrêt propre trop long : arrêt forcé.'
        $null = fon_Vmrun -var_Arguments @('stop', $con_Vmx, 'hard')
        if (-not (fon_Attendre -var_Description 'arrêt forcé' -var_Condition { -not (fon_VmEnMarche) } -var_DelaiSecondes $con_DelaiArretForceSec)) { throw 'La VM ne s''arrête pas.' }
    }
    fon_Journal INFO 'VM arrêtée.'
    return 0
}

function fon_EcarterDemandes {
    # Demandes jamais prises en charge par l'agent de l'état abandonné : renommées (rien n'est supprimé), pour qu'elles ne
    # s'exécutent pas au prochain démarrage, dans la VM propre. Un échec ne bloque jamais le retour à l'instantané.
    $var_Dossier = Join-Path $con_DossierAgentHote 'Demandes'
    foreach ($bou_Fichier in @(Get-ChildItem -LiteralPath $var_Dossier -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.json' })) {
        try { Rename-Item -LiteralPath $bou_Fichier.FullName -NewName ($bou_Fichier.Name + '.abandonnee'); fon_Journal INFO "Demande en attente écartée : $($bou_Fichier.Name)" }
        catch { fon_Journal ATTENTION "Demande en attente non écartée : $($bou_Fichier.Name) ($($_.Exception.Message))" }
    }
}

function fon_EtapeRestaurer {
    # Revient à un instantané. L'état actuel de la VM est perdu (c'est le but) : si elle tourne, elle est d'abord éteinte
    # de force, puisque rien de cet état ne sera gardé.
    if (-not $var_NomInstantane) { throw 'Nom d''instantané manquant (-var_NomInstantane).' }
    $var_Liste = fon_Vmrun -var_Arguments @('listSnapshots', $con_Vmx)
    if ($var_Liste.var_Code -ne 0) { throw "Liste des instantanés illisible : $($var_Liste.var_Sortie)" }
    # Sortie de vmrun : « Total snapshots: N », puis un nom par ligne
    $var_Noms = @($var_Liste.var_Sortie -split "`n" | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    # Contrôle avant tout arrêt : le nom doit correspondre à UN SEUL instantané, majuscules comprises.
    if (@($var_Noms | Where-Object { $_ -ceq $var_NomInstantane }).Count -ne 1) { throw ("Instantané introuvable ou ambigu : « {0} ». Instantanés : {1}" -f $var_NomInstantane, ($var_Noms -join ' | ')) }
    if (fon_VmEnMarche) {
        fon_Journal ATTENTION 'VM en marche : arrêt forcé avant le retour à l''instantané (son état actuel est abandonné).'
        $null = fon_Vmrun -var_Arguments @('stop', $con_Vmx, 'hard')
        if (-not (fon_Attendre -var_Description 'arrêt forcé' -var_Condition { -not (fon_VmEnMarche) } -var_DelaiSecondes $con_DelaiArretForceSec)) { throw 'La VM ne s''arrête pas.' }
    }
    $var_Res = fon_Vmrun -var_Arguments @('revertToSnapshot', $con_Vmx, $var_NomInstantane)
    if ($var_Res.var_Code -ne 0) { throw "Retour à l'instantané refusé : $($var_Res.var_Sortie)" }
    fon_EcarterDemandes
    fon_Journal INFO "Retour à l'instantané « $var_NomInstantane » fait (VM en marche : $(fon_VmEnMarche)). Suite : étape Lancer."
    return 0
}

function fon_EtapeLancer {
    # Démarre la VM sans fenêtre (ou la reprend après un retour à l'instantané « à chaud »), puis attend la présence de
    # l'agent -var_AttendreAgent. Rend 0 si tout est prêt, 3 si le délai est dépassé.
    if (fon_VmEnMarche) { throw 'La VM est déjà en marche.' }
    # Horodatage de présence d'avant le démarrage : l'agent n'est « présent » qu'avec un horodatage NOUVEAU et récent.
    $var_HorodatageAvant = [datetime]::MinValue
    if ($var_AttendreAgent -ne 'Aucun') {
        $var_Avant = fon_LirePresenceAgent $var_AttendreAgent
        if ($null -ne $var_Avant) { $var_HorodatageAvant = $var_Avant.var_HorodatageUtc }
    }
    $var_Res = fon_Vmrun -var_Arguments @('start', $con_Vmx, 'nogui')
    if ($var_Res.var_Code -ne 0) { throw "Démarrage refusé : $($var_Res.var_Sortie)" }
    fon_Journal INFO 'VM démarrée sans fenêtre.'
    if ($var_AttendreAgent -eq 'Aucun') { fon_Journal INFO 'Aucune attente demandée (-var_AttendreAgent Aucun).'; return 0 }
    # Signal « prête » : une présence de l'agent NOUVELLE (horodatage différent de celui d'avant) et RÉCENTE. Elle prouve à
    # la fois que Windows tourne, que le dossier partagé fonctionne et que l'horloge de la VM a été remise à l'heure par
    # les VMware Tools (elle retarde juste après le retour à un instantané « à chaud »). On ne se fie pas à
    # « vmrun checkToolsState » : après une reprise, il peut répondre « installed » alors que les VMware Tools
    # fonctionnent (constaté avec VMware Workstation Pro 26.0.1 ; voir le README).
    $script:var_PresenceVue = $null   # gardée par la condition : la relire plus tard pourrait tomber pendant son remplacement
    $var_Condition = {
        $var_P = fon_LirePresenceAgent $var_AttendreAgent
        $var_Prete = ($null -ne $var_P) -and ($var_P.var_HorodatageUtc -ne $var_HorodatageAvant) -and ([math]::Abs($var_P.var_AgeSecondes) -le $con_AgeMaxPresenceSec)
        if ($var_Prete) { $script:var_PresenceVue = $var_P }
        $var_Prete
    }
    if (-not (fon_Attendre -var_Description "présence de l'agent $var_AttendreAgent" -var_Condition $var_Condition -var_DelaiSecondes $var_DelaiPresenceSec)) {
        fon_Journal ERREUR "Agent $var_AttendreAgent absent. Voir $con_NomEchanges\Journaux dans le dossier partagé, et l'écran de la VM."
        return 3
    }
    $var_P = $script:var_PresenceVue
    fon_Journal INFO ("Agent {0} présent : {1}, utilisateur {2}, session {3}, vu il y a {4:N0} s (VMware Tools selon vmrun : {5})." -f $var_AttendreAgent, $var_P.var_Etat, $var_P.var_Utilisateur, $var_P.var_Session, $var_P.var_AgeSecondes, (fon_EtatOutilsInvite))
    return 0
}

# =====================================================================================================================
# 4. Programme principal
# =====================================================================================================================
fon_Journal DETAIL "=== Piloter-VM : étape $var_Etape ==="
try {
    # Les fonctions écrivent leurs messages avec fon_Journal et ne rendent que leur code de sortie.
    $var_CodeSortie = switch ($var_Etape) {
        'Etat'      { fon_EtapeEtat }
        'Restaurer' { fon_EtapeRestaurer }
        'Lancer'    { fon_EtapeLancer }
        'Arreter'   { fon_EtapeArreter }
    }
    $var_CodeSortie = [int](@($var_CodeSortie)[-1])
    fon_Journal DETAIL "=== Fin de l'étape $var_Etape (code $var_CodeSortie) ==="
    exit $var_CodeSortie
} catch {
    fon_Journal ERREUR ("Étape {0} : {1} (ligne {2})" -f $var_Etape, $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
    exit $con_CodeErreur
}
