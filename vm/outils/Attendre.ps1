<#
.SYNOPSIS
    Attendre.ps1 : script d'essai exécuté DANS la VM par l'agent ; attend -var_Secondes secondes puis sort (code 0).
    Langue : fr-FR. Sert à contrôler l'arrêt par l'agent d'un script qui dépasse son délai maximal.
#>
param([int] $var_Secondes = 60)
Write-Output ('Attente de {0} s...' -f $var_Secondes)
Start-Sleep -Seconds $var_Secondes
Write-Output 'Attente terminee (ne doit pas apparaitre si le delai de l''agent est plus court).'
exit 0
