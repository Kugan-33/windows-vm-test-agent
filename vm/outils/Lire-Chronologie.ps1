<#
.SYNOPSIS
    Lire-Chronologie.ps1 : chronologie récente de la VM (démarrages, arrêts demandés, ouvertures de session, mises à
    jour) et réglages de Windows Update. Sert à comprendre un redémarrage ou une mise à jour inattendus.

.DESCRIPTION
    Langue : fr-FR. Exécuté DANS la VM par l'agent d'essai (mode Systeme conseillé). Lecture seule.
    -var_Heures : profondeur de la chronologie (24 h par défaut).
    Sources (journal Système) :
      Kernel-General 12 / 13        démarrage / arrêt du système ;
      User32 1074                   arrêt ou redémarrage demandé : par quel programme, pour quel utilisateur, pourquoi ;
      Winlogon 7001 / 7002          ouverture / fermeture de session ;
      WindowsUpdateClient 19/20/43/44  installation réussie / échouée / commencée / téléchargement commencé.
    Réglages lus : stratégies de Windows Update et option « Recevoir les dernières mises à jour dès qu'elles sont
    disponibles ».
    Codes de sortie : 0 réussite ; 5 erreur.
#>
param([ValidateRange(1, 720)][int] $var_Heures = 24)
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_CodeErreur        = 5
$con_LongueurMessage   = 300   # caractères gardés par message
$con_Filtres = @(
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-General'; Id = 12, 13 },
    @{ LogName = 'System'; ProviderName = 'User32'; Id = 1074 },
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Winlogon'; Id = 7001, 7002 },
    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 19, 20, 43, 44 }
)
$con_ClesReglages = [ordered]@{
    var_StrategieWU   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    var_StrategieAU   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    var_ReglagesUX    = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
}

function fon_NomCompte($var_Sid) {
    # Traduit un identifiant de sécurité (SID) en nom de compte ; rend le SID tel quel en cas d'échec.
    try { return ([Security.Principal.SecurityIdentifier][string]$var_Sid).Translate([Security.Principal.NTAccount]).Value } catch { return [string]$var_Sid }
}

function fon_LireCle([string] $var_Cle) {
    # Rend les valeurs d'une clé du Registre (nom = valeur), ou « absente ».
    if (-not (Test-Path -LiteralPath $var_Cle)) { return 'absente' }
    $var_Valeurs = [ordered]@{}
    $var_Objet = Get-ItemProperty -LiteralPath $var_Cle
    foreach ($bou_Prop in $var_Objet.PSObject.Properties) {
        if ($bou_Prop.Name -notlike 'PS*') { $var_Valeurs[$bou_Prop.Name] = [string]$bou_Prop.Value }
    }
    return $var_Valeurs
}

try {
    $var_Debut = (Get-Date).AddHours(-$var_Heures)
    $var_Evenements = New-Object System.Collections.Generic.List[object]
    foreach ($bou_Filtre in $con_Filtres) {
        $var_Filtre = $bou_Filtre.Clone()
        $var_Filtre.StartTime = $var_Debut
        try { foreach ($bou_E in Get-WinEvent -FilterHashtable $var_Filtre -ErrorAction Stop) { $var_Evenements.Add($bou_E) } }
        catch { if ([string]$_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }   # aucun événement : normal (test indépendant de la langue de Windows)
    }
    $var_Lignes = @($var_Evenements | Sort-Object TimeCreated | ForEach-Object {
        $var_Texte = ($_.Message -replace '\s+', ' ').Trim()
        if ($var_Texte.Length -gt $con_LongueurMessage) { $var_Texte = $var_Texte.Substring(0, $con_LongueurMessage) + '...' }
        if ($_.ProviderName -eq 'Microsoft-Windows-Winlogon') { $var_Texte = 'session de ' + (fon_NomCompte $_.Properties[1].Value) + ' (' + $(if ($_.Id -eq 7001) { 'ouverture' } else { 'fermeture' }) + ')' }
        '{0:yyyy-MM-dd HH:mm:ss} ; {1} {2} ; {3}' -f $_.TimeCreated, ($_.ProviderName -replace '^Microsoft-Windows-', ''), $_.Id, $var_Texte
    })
    $var_Reglages = [ordered]@{}
    foreach ($bou_Nom in $con_ClesReglages.Keys) { $var_Reglages[$bou_Nom] = fon_LireCle $con_ClesReglages[$bou_Nom] }

    $var_Etat = [ordered]@{ var_Depuis = $var_Debut.ToString('yyyy-MM-dd HH:mm:ss'); var_Chronologie = $var_Lignes; var_Reglages = $var_Reglages }
    [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
    Write-Output (ConvertTo-Json -InputObject $var_Etat -Depth 5)
    exit 0
} catch {
    [Console]::Error.WriteLine('Lire-Chronologie : ' + $_.Exception.Message)
    exit $con_CodeErreur
}
