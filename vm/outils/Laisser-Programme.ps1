<#
.SYNOPSIS
    Laisser-Programme.ps1 : script d'essai exécuté DANS la VM par l'agent ; se termine (code 0) en laissant un programme
    qui garde sa sortie ouverte, ou dit si un programme laissé existe encore.

.DESCRIPTION
    Langue : fr-FR. Sert à contrôler que l'agent rend quand même le code et la sortie du script (au lieu d'attendre la fin
    de ce programme), puis qu'il arrête ce programme.
    -var_Secondes    : durée du programme laissé (il est arrêté avant par l'agent).
    -var_VerifierPid : numéro d'un programme laissé ; sort avec 0 s'il n'existe plus, 5 s'il tourne encore.
#>
param([int] $var_Secondes = 120, [int] $var_VerifierPid = 0)

if ($var_VerifierPid -gt 0) {
    if (Get-Process -Id $var_VerifierPid -ErrorAction SilentlyContinue) { Write-Output 'Programme encore en marche.'; exit 5 }
    Write-Output 'Programme arrete.'
    exit 0
}
Write-Output 'Script commence.'
# -NoNewWindow : le programme partage la sortie du script et la garde ouverte après sa fin.
$var_Programme = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -Command "Start-Sleep -Seconds {0}"' -f $var_Secondes) -NoNewWindow -PassThru
Write-Output ('Programme laisse, numero {0}.' -f $var_Programme.Id)
Write-Output 'Script termine.'
exit 0
