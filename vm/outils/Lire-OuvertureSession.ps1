<#
.SYNOPSIS
    Lire-OuvertureSession.ps1 : explique pourquoi une session s'ouvre (ou non) toute seule au démarrage de la VM.

.DESCRIPTION
    Langue : fr-FR. Exécuté DANS la VM par l'agent d'essai, en mode Systeme. Lecture seule.
    RÈGLE : aucun mot de passe n'est jamais lu ni affiché. Pour la valeur « DefaultPassword », le script
    dit seulement si elle EXISTE, sans jamais lire son contenu.
    Rend (JSON, UTF-8) :
      - ouverture automatique classique (Winlogon : AutoAdminLogon, DefaultUserName, AutoLogonCount...) ;
      - ouverture automatique après redémarrage (« ARSO » : option « Utiliser mes informations de connexion pour
        terminer automatiquement la configuration ») : stratégies et consentement de chaque compte ;
      - démarrage rapide (HiberbootEnabled) ;
      - ouvertures et fermetures de session des dernières heures (journal Système, Winlogon 7001 et 7002).
    Codes de sortie : 0 réussite ; 5 erreur.
#>
param([ValidateRange(1, 720)][int] $var_Heures = 2)
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_CodeErreur        = 5
$con_CleWinlogon       = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$con_CleArso           = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\UserARSO'
$con_CleStrategie      = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$con_CleDemarrageRapide = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
$con_ValeursWinlogon   = 'AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'AutoLogonCount', 'ForceAutoLogon', 'AutoLogonSID'
$con_ValeursStrategie  = 'DisableAutomaticRestartSignOn', 'AutomaticRestartSignOnConfig'
$con_NomMotDePasse     = 'DefaultPassword'   # jamais lu : seule son existence est testée

function fon_LireValeurs([string] $var_Cle, [string[]] $var_Noms) {
    # Rend les valeurs demandées d'une clé (nom = valeur ; « absente » si la valeur n'existe pas). Seules les valeurs
    # nommées sont lues, une à une : jamais la clé entière (elle contient parfois un mot de passe, DefaultPassword).
    $var_Resultat = [ordered]@{}
    $var_Objet = $null
    if (Test-Path -LiteralPath $var_Cle) { $var_Objet = Get-Item -LiteralPath $var_Cle }
    foreach ($bou_Nom in $var_Noms) {
        $var_Resultat[$bou_Nom] = 'absente'
        if ($var_Objet -and @($var_Objet.GetValueNames()) -contains $bou_Nom) { $var_Resultat[$bou_Nom] = [string]$var_Objet.GetValue($bou_Nom) }
    }
    return $var_Resultat
}

function fon_NomCompte([string] $var_Sid) {
    try { return ([Security.Principal.SecurityIdentifier]$var_Sid).Translate([Security.Principal.NTAccount]).Value } catch { return $var_Sid }
}

try {
    # 1. Ouverture automatique classique ; le mot de passe n'est JAMAIS lu (existence seulement).
    $var_Winlogon = fon_LireValeurs $con_CleWinlogon $con_ValeursWinlogon
    $var_NomsValeurs = @((Get-Item -LiteralPath $con_CleWinlogon).GetValueNames())
    $var_Winlogon['DefaultPasswordPresente'] = ($var_NomsValeurs -contains $con_NomMotDePasse)

    # 2. Ouverture automatique après redémarrage (ARSO) : stratégie et consentement par compte
    $var_Arso = [ordered]@{ var_Strategie = (fon_LireValeurs $con_CleStrategie $con_ValeursStrategie) }
    if (Test-Path -LiteralPath $con_CleArso) {
        foreach ($bou_Cle in Get-ChildItem -LiteralPath $con_CleArso) {
            $var_Consentement = (Get-ItemProperty -LiteralPath $bou_Cle.PSPath -Name 'ARSOUserConsent' -ErrorAction SilentlyContinue).ARSOUserConsent
            $var_Arso[(fon_NomCompte $bou_Cle.PSChildName)] = 'ARSOUserConsent = ' + $(if ($null -eq $var_Consentement) { 'absente' } else { [string]$var_Consentement })
        }
    } else { $var_Arso['var_Comptes'] = 'clé UserARSO absente' }

    # 3. Démarrage rapide
    $var_Rapide = fon_LireValeurs $con_CleDemarrageRapide @('HiberbootEnabled')

    # 4. Ouvertures et fermetures de session récentes
    $var_Sessions = @()
    try {
        $var_Sessions = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Winlogon'; Id = 7001, 7002; StartTime = (Get-Date).AddHours(-$var_Heures) } -ErrorAction Stop |
            Sort-Object TimeCreated | ForEach-Object { '{0:yyyy-MM-dd HH:mm:ss} ; {1} ; {2}' -f $_.TimeCreated, $(if ($_.Id -eq 7001) { 'ouverture' } else { 'fermeture' }), (fon_NomCompte ([string]$_.Properties[1].Value)) })
    } catch { if ([string]$_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }

    $var_Etat = [ordered]@{
        var_DernierDemarrage = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss')
        var_Winlogon = $var_Winlogon; var_Arso = $var_Arso; var_DemarrageRapide = $var_Rapide; var_Sessions = $var_Sessions
    }
    [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
    Write-Output (ConvertTo-Json -InputObject $var_Etat -Depth 5)
    exit 0
} catch {
    [Console]::Error.WriteLine('Lire-OuvertureSession : ' + $_.Exception.Message)
    exit $con_CodeErreur
}
