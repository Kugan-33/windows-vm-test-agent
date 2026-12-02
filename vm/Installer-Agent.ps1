<#
.SYNOPSIS
    Installer-Agent.ps1 : installe, met à jour, vérifie ou retire l'agent d'essai dans une VM Windows.

.DESCRIPTION
    Langue : fr-FR. Fichier enregistré en UTF-8 avec BOM (Windows PowerShell 5.1).
    À lancer DANS la VM, dans une fenêtre Windows PowerShell ouverte en tant qu'administrateur, depuis le dossier qui
    contient ce script et Agent-Essai.ps1 :
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Installer-Agent.ps1 -var_Action Installer

    Actions (-var_Action) :
      Etat          Lecture seule (par défaut) : tâches planifiées, programmes de l'agent, dossier partagé, présences.
      Installer     Copie Agent-Essai.ps1 dans C:\ProgramData\Agent-Essai, écrit Reglages-Agent.json, inscrit les deux
                    tâches planifiées et les lance. Peut être relancée : elle remplace l'installation précédente
                    (les agents sont arrêtés puis relancés ; ne pas le faire pendant un essai en cours).
                    -var_SansSession ou -var_SansSysteme : n'inscrit qu'une des deux tâches et retire l'autre si elle
                    existait.
      Desinstaller  Arrête les agents, retire les deux tâches (et leur dossier du Planificateur s'il est vide) et le
                    dossier C:\ProgramData\Agent-Essai. Le dossier d'échanges du partage (demandes, résultats, journaux)
                    et %LOCALAPPDATA%\Agent-Essai du compte Session ne sont pas touchés.

    Aucun mot de passe n'est demandé, lu ni écrit. Deux tâches planifiées :
      \Agent-Essai\Systeme  compte SYSTEM (session 0, sans bureau, droits les plus élevés), au démarrage de Windows.
      \Agent-Essai\Session  compte -var_Compte (par défaut, celui qui lance l'installation), droits normaux, à
                            l'ouverture de session, dans une console invisible (conhost --headless).

    SÉCURITÉ : tout script déposé dans le dossier partagé est exécuté dans cette VM, en SYSTEM pour le mode « Systeme ».
    Le dossier partagé étant inscriptible depuis la VM, un programme lancé en mode Session (droits normaux) peut y
    déposer une demande « Systeme » et obtenir SYSTEM : -var_SansSysteme l'évite (pas d'agent SYSTEM dans la VM).
    N'installer l'agent que dans une VM d'essai, ramenée à un instantané propre après chaque essai.

    Codes de sortie : 0 réussite ; 1 erreur ; 2 droits d'administrateur manquants ; 3 compte inconnu ou refusé.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Installer-Agent.ps1 -var_Action Installer -var_Compte essai
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Installer-Agent.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('Etat', 'Installer', 'Desinstaller')][string] $var_Action = 'Etat',
    [string] $var_Compte = '',                                                   # compte du mode Session (facultatif)
    [string] $var_RacinePartage = '\\vmware-host\Shared Folders\PartageVM',      # dossier partagé vu depuis la VM
    [switch] $var_SansSession,                                                   # n'inscrit que la tâche Systeme
    [switch] $var_SansSysteme                                                    # n'inscrit que la tâche Session
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# =====================================================================================================================
# 1. Réglages
# =====================================================================================================================
$con_DossierAgent      = Join-Path $env:ProgramData 'Agent-Essai'
$con_ScriptAgent       = Join-Path $con_DossierAgent 'Agent-Essai.ps1'
$con_FichierReglages   = Join-Path $con_DossierAgent 'Reglages-Agent.json'
$con_ScriptSource      = Join-Path $PSScriptRoot 'Agent-Essai.ps1'
$con_CheminTaches      = '\Agent-Essai\'
$con_TacheSysteme      = 'Systeme'
$con_TacheSession      = 'Session'
$con_NomEchanges       = 'Agent-Essai'
$con_PowerShell        = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$con_Conhost           = Join-Path $env:SystemRoot 'System32\conhost.exe'
$con_SidsRefuses       = @('S-1-5-18', 'S-1-5-19', 'S-1-5-20')   # SYSTEM, LOCAL SERVICE, NETWORK SERVICE
$con_RelancesMax       = 999
$con_IntervalleRelance = New-TimeSpan -Minutes 1
$con_PauseArretSec     = 2
$con_CodeErreur        = 1
$con_CodeSansDroits    = 2
$con_CodeCompte        = 3

# =====================================================================================================================
# 2. Fonctions
# =====================================================================================================================

function fon_Administrateur {
    # Vrai si ce programme tourne avec les droits d'administrateur.
    $var_Identite = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($var_Identite)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function fon_ResoudreCompte([string] $var_Nom) {
    # Nom complet (« MACHINE\compte ») du compte du mode Session, ou $null si le compte est inconnu ou refusé.
    if (-not $var_Nom) {
        $var_Moi = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($con_SidsRefuses -contains $var_Moi.User.Value) { return $null }   # compte de service : pas de session à ouvrir
        return $var_Moi.Name
    }
    if ($var_Nom -notmatch '\\') { $var_Nom = '{0}\{1}' -f $env:COMPUTERNAME, $var_Nom }
    try { $var_Sid = (New-Object Security.Principal.NTAccount($var_Nom)).Translate([Security.Principal.SecurityIdentifier]) }
    catch { return $null }
    if ($con_SidsRefuses -contains $var_Sid.Value) { return $null }
    return $var_Nom
}

function fon_ProgrammesAgent {
    # Programmes powershell.exe qui exécutent la copie installée de l'agent (pour les arrêter ou les compter).
    return @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($con_ScriptAgent, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
}

function fon_ArreterAgents {
    # Arrête les deux tâches, puis les programmes de l'agent encore en vie (repli).
    foreach ($bou_Tache in $con_TacheSysteme, $con_TacheSession) {
        $var_Existe = Get-ScheduledTask -TaskPath $con_CheminTaches -TaskName $bou_Tache -ErrorAction SilentlyContinue
        if ($var_Existe) { Stop-ScheduledTask -TaskPath $con_CheminTaches -TaskName $bou_Tache -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Seconds $con_PauseArretSec
    foreach ($bou_Programme in fon_ProgrammesAgent) { Stop-Process -Id $bou_Programme.ProcessId -Force -ErrorAction SilentlyContinue }
}

function fon_RetirerTache([string] $var_Nom) {
    # Retire une tâche de l'agent si elle existe.
    $var_Existe = Get-ScheduledTask -TaskPath $con_CheminTaches -TaskName $var_Nom -ErrorAction SilentlyContinue
    if ($var_Existe) {
        Unregister-ScheduledTask -TaskPath $con_CheminTaches -TaskName $var_Nom -Confirm:$false
        Write-Host "Tâche $var_Nom retirée."
    }
}

function fon_RetirerDossierTaches {
    # Retire le dossier « \Agent-Essai » du Planificateur de tâches s'il est vide (sinon, sans effet).
    try {
        $var_Planificateur = New-Object -ComObject 'Schedule.Service'
        $var_Planificateur.Connect()
        $var_Dossier = $var_Planificateur.GetFolder('\' + ($con_CheminTaches.Trim('\')))
        if ($var_Dossier.GetTasks(1).Count -eq 0) { $var_Planificateur.GetFolder('\').DeleteFolder($con_CheminTaches.Trim('\'), 0) }
    } catch { }   # dossier absent ou non vide : rien à faire
}

function fon_VerifierSyntaxe([string] $var_Fichier) {
    # Refuse d'installer un script abîmé (modifié à la main, par exemple).
    $var_Erreurs = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($var_Fichier, [ref]$null, [ref]$var_Erreurs)
    if ($var_Erreurs) { throw ('Erreur de syntaxe dans {0} : {1}' -f $var_Fichier, (($var_Erreurs | ForEach-Object { '{0} (ligne {1})' -f $_.Message, $_.Extent.StartLineNumber }) -join ' ; ')) }
}

function fon_Installer {
    if (-not (Test-Path -LiteralPath $con_ScriptSource -PathType Leaf)) { throw "Agent-Essai.ps1 introuvable à côté de ce script : $con_ScriptSource" }
    fon_VerifierSyntaxe $con_ScriptSource

    if ($var_SansSession -and $var_SansSysteme) { Write-Host 'ERREUR : -var_SansSession et -var_SansSysteme ensemble ne laissent rien à installer.'; return $con_CodeErreur }
    $var_CompteComplet = ''
    if (-not $var_SansSession) {
        $var_CompteComplet = fon_ResoudreCompte $var_Compte
        if (-not $var_CompteComplet) {
            Write-Host "ERREUR : compte du mode Session inconnu ou refusé ('$var_Compte'). Donner un compte existant avec -var_Compte, ou installer seulement le mode Systeme avec -var_SansSession."
            return $con_CodeCompte
        }
    }

    Write-Host "Arrêt d'une éventuelle installation précédente..."
    fon_ArreterAgents

    # 1. Fichiers : script (réécrit en UTF-8 avec BOM, exigé par Windows PowerShell 5.1 pour les accents) et réglages
    if (-not (Test-Path -LiteralPath $con_DossierAgent)) { New-Item -ItemType Directory -Path $con_DossierAgent -Force | Out-Null }
    $var_Texte = [IO.File]::ReadAllText($con_ScriptSource, [Text.Encoding]::UTF8)
    [IO.File]::WriteAllText($con_ScriptAgent, $var_Texte, (New-Object Text.UTF8Encoding($true)))
    $var_Racine = $var_RacinePartage.TrimEnd('\')
    [IO.File]::WriteAllText($con_FichierReglages, (ConvertTo-Json -InputObject ([ordered]@{ var_RacinePartage = $var_Racine })), (New-Object Text.UTF8Encoding($false)))
    Write-Host "Agent copié dans $con_DossierAgent (dossier partagé : $var_Racine)"

    # 2. Tâches planifiées, sans mot de passe
    $var_Options = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount $con_RelancesMax -RestartInterval $con_IntervalleRelance
    $var_ArgumentsCommuns = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $con_ScriptAgent

    if (-not $var_SansSysteme) {
        $var_ActionSysteme = New-ScheduledTaskAction -Execute $con_PowerShell -Argument ($var_ArgumentsCommuns + ' -var_Mode Systeme')
        $var_PrincipalSysteme = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskPath $con_CheminTaches -TaskName $con_TacheSysteme -Action $var_ActionSysteme -Trigger (New-ScheduledTaskTrigger -AtStartup) -Principal $var_PrincipalSysteme -Settings $var_Options -Force | Out-Null
        Write-Host 'Tâche Systeme inscrite (au démarrage de Windows).'
    } else { fon_RetirerTache $con_TacheSysteme }

    if (-not $var_SansSession) {
        $var_ActionSession = New-ScheduledTaskAction -Execute $con_Conhost -Argument ('--headless "{0}" {1} -var_Mode Session' -f $con_PowerShell, $var_ArgumentsCommuns)
        $var_PrincipalSession = New-ScheduledTaskPrincipal -UserId $var_CompteComplet -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskPath $con_CheminTaches -TaskName $con_TacheSession -Action $var_ActionSession -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $var_CompteComplet) -Principal $var_PrincipalSession -Settings $var_Options -Force | Out-Null
        Write-Host "Tâche Session inscrite pour $var_CompteComplet (à l'ouverture de session)."
    } else { fon_RetirerTache $con_TacheSession }

    # 3. Lancement immédiat. La tâche Session ne part que si le compte a déjà une session ouverte.
    if (-not $var_SansSysteme) { Start-ScheduledTask -TaskPath $con_CheminTaches -TaskName $con_TacheSysteme }
    if (-not $var_SansSession) {
        try { Start-ScheduledTask -TaskPath $con_CheminTaches -TaskName $con_TacheSession }
        catch { Write-Host ('Tâche Session non lancée maintenant (session du compte fermée ?) : elle le sera à sa prochaine ouverture. ' + $_.Exception.Message) }
    }
    if (-not (Test-Path -LiteralPath $var_Racine)) {
        Write-Host "ATTENTION : dossier partagé inaccessible pour l'instant ($var_Racine). Vérifier les VMware Tools et les dossiers partagés ; l'agent attend qu'il apparaisse."
    }
    Write-Host 'Installation terminée. Vérifier avec : Installer-Agent.ps1 -var_Action Etat'
    return 0
}

function fon_Desinstaller {
    fon_ArreterAgents
    foreach ($bou_Tache in $con_TacheSysteme, $con_TacheSession) { fon_RetirerTache $bou_Tache }
    fon_RetirerDossierTaches
    if (Test-Path -LiteralPath $con_DossierAgent) { Remove-Item -LiteralPath $con_DossierAgent -Recurse -Force }
    Write-Host "Agent retiré (tâches et dossier $con_DossierAgent). Le dossier d'échanges du partage est conservé."
    return 0
}

function fon_Etat {
    # Lecture seule : tâches, programmes, dossier partagé, présences.
    if (-not (fon_Administrateur)) { Write-Host 'Remarque : sans droits d''administrateur, une tâche existante peut sembler absente.' }
    foreach ($bou_Tache in $con_TacheSysteme, $con_TacheSession) {
        $var_Tache = Get-ScheduledTask -TaskPath $con_CheminTaches -TaskName $bou_Tache -ErrorAction SilentlyContinue
        if ($var_Tache) { Write-Host ('Tâche {0} : {1}, compte {2}' -f $bou_Tache, $var_Tache.State, $var_Tache.Principal.UserId) } else { Write-Host "Tâche $bou_Tache : absente" }
    }
    $var_Programmes = @(fon_ProgrammesAgent)
    Write-Host ('Programmes de l''agent en cours : {0}' -f $var_Programmes.Count)
    $var_Racine = $var_RacinePartage.TrimEnd('\')
    if (Test-Path -LiteralPath $con_FichierReglages) {
        try { $var_Racine = [string]([IO.File]::ReadAllText($con_FichierReglages, [Text.Encoding]::UTF8) | ConvertFrom-Json).var_RacinePartage } catch { Write-Host 'Reglages-Agent.json illisible.' }
    }
    Write-Host ('Dossier partagé {0} : {1}' -f $var_Racine, $(if (Test-Path -LiteralPath $var_Racine) { 'accessible' } else { 'INACCESSIBLE' }))
    foreach ($bou_Mode in $con_TacheSysteme, $con_TacheSession) {
        $var_Presence = Join-Path $var_Racine ('{0}\Etat\Agent-{1}.json' -f $con_NomEchanges, $bou_Mode)
        if (Test-Path -LiteralPath $var_Presence) { Write-Host ('Présence {0} : fichier écrit le {1:yyyy-MM-dd HH:mm:ss}' -f $bou_Mode, (Get-Item -LiteralPath $var_Presence).LastWriteTime) } else { Write-Host "Présence $bou_Mode : jamais écrite" }
    }
    return 0
}

# =====================================================================================================================
# 3. Programme principal
# =====================================================================================================================
try {
    if ($var_Action -ne 'Etat' -and -not (fon_Administrateur)) {
        Write-Host 'ERREUR : ouvrir Windows PowerShell en tant qu''administrateur pour installer ou retirer l''agent.'
        exit $con_CodeSansDroits
    }
    # Les messages sont affichés au fur et à mesure (Write-Host) ; chaque fonction ne rend que son code de sortie.
    $var_Code = switch ($var_Action) {
        'Installer'    { fon_Installer }
        'Desinstaller' { fon_Desinstaller }
        'Etat'         { fon_Etat }
    }
    exit [int](@($var_Code)[-1])
} catch {
    Write-Host ('ERREUR : ' + $_.Exception.Message)
    exit $con_CodeErreur
}
