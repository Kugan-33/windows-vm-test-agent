<#
.SYNOPSIS
    Essai-Agent.ps1 : script d'essai exécuté DANS la VM par l'agent d'essai (Windows PowerShell 5.1).

.DESCRIPTION
    Langue : fr-FR (copié en UTF-8 avec BOM dans le dossier partagé par Tester-Agent.ps1).
    - Écrit un diagnostic JSON sur la sortie standard (compte, session, droits, version de Windows, dossier partagé,
      réseau, texte accentué pour contrôler l'encodage).
    - Écrit une ligne témoin sur la sortie d'erreur.
    - Dépose un fichier témoin dans le dossier partagé (-var_Temoin, chemin relatif au dossier partagé).
    - Sort avec le code demandé (-var_CodeSortie), pour contrôler la remontée du code.
    Le dossier partagé est déduit de l'emplacement de ce script : <dossier partagé>\Agent-Essai\Outils.
#>
param([int] $var_CodeSortie = 7, [string] $var_Temoin = '')

$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_RacinePartage = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$con_TexteAccentue = 'Accents : é è à ç ù € « »'
$con_HoteReseau    = 'www.microsoft.com'   # nom cherché pour contrôler le réseau (aucune donnée n'est envoyée)
$con_Candidats     = @('é', 'à', 'ç', 'ü', 'ñ', 'ж', 'я')   # caractères essayés sur la sortie d'erreur

function fon_Essayer([scriptblock] $var_Bloc) {
    # Rend la valeur du bloc, ou le message d'erreur (le diagnostic ne doit jamais échouer en entier).
    try { return (& $var_Bloc) } catch { return ('ERREUR : ' + $_.Exception.Message) }
}

function fon_TexteErreur {
    # Texte de la sortie d'erreur : seulement des caractères que la page de code OEM de la console contient (les pages de
    # code des autres langues n'ont pas toutes é, à et ç), pour que le contrôle marche partout.
    $var_Page = 0
    try { $var_Page = [int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage' -Name 'OEMCP').OEMCP } catch { }
    if ($var_Page -le 1) { $var_Page = [Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage }
    $var_Encodage = [Text.Encoding]::ASCII
    if ($var_Page -gt 1) { try { $var_Encodage = [Text.Encoding]::GetEncoding($var_Page) } catch { } }
    $var_Possibles = @($con_Candidats | Where-Object { $var_Encodage.GetString($var_Encodage.GetBytes($_)) -ceq $_ })
    return ('Ligne temoin sur la sortie d''erreur : ' + ($var_Possibles -join ' '))
}

$var_Identite = [Security.Principal.WindowsIdentity]::GetCurrent()
$var_TexteErreur = fon_TexteErreur
$var_Os = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$var_Diagnostic = [ordered]@{
    var_Utilisateur    = $var_Identite.Name
    var_Session        = [Diagnostics.Process]::GetCurrentProcess().SessionId
    var_Eleve          = (New-Object Security.Principal.WindowsPrincipal($var_Identite)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    var_Ordinateur     = $env:COMPUTERNAME
    var_Windows        = ('{0} {1}.{2}' -f $var_Os.DisplayVersion, $var_Os.CurrentBuildNumber, $var_Os.UBR)
    var_Partage        = (Test-Path -LiteralPath $con_RacinePartage)
    var_RacinePartage  = $con_RacinePartage
    var_Reseau         = (fon_Essayer { (@([Net.Dns]::GetHostAddresses($con_HoteReseau)) | Select-Object -First 1).IPAddressToString })
    var_DossierCourant = (Get-Location).Path
    var_Texte          = $con_TexteAccentue
    var_TexteErreur    = $var_TexteErreur
    var_Horodatage     = (Get-Date).ToString('o')
}
# Sortie d'erreur écrite dans la page de code de la console (OEM) : contrôle du décodage OEM par l'agent.
[Console]::Error.WriteLine($var_TexteErreur)
# Sortie standard en UTF-8 : une page OEM n'a pas tous les caractères (« € » y devient « ? ») ; contrôle du décodage
# UTF-8 par l'agent.
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
Write-Output (ConvertTo-Json -InputObject $var_Diagnostic -Depth 4)

if ($var_Temoin) {
    $var_Chemin = Join-Path $con_RacinePartage $var_Temoin
    $var_Dossier = Split-Path -Parent $var_Chemin
    if (-not (Test-Path -LiteralPath $var_Dossier)) { New-Item -ItemType Directory -Path $var_Dossier -Force | Out-Null }
    [IO.File]::WriteAllText($var_Chemin, ('Fichier témoin écrit par {0} (session {1}) le {2:o}' -f $var_Identite.Name, $var_Diagnostic.var_Session, (Get-Date)), (New-Object Text.UTF8Encoding($true)))
}
exit $var_CodeSortie
