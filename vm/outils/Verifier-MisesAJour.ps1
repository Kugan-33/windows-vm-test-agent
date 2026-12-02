<#
.SYNOPSIS
    Verifier-MisesAJour.ps1 : état des mises à jour de Windows dans la VM, à contrôler avant un instantané.

.DESCRIPTION
    Langue : fr-FR. Exécuté DANS la VM par l'agent d'essai (mode Systeme conseillé). Lecture seule : rien n'est
    installé, téléchargé ni modifié.
    Rend sur la sortie standard (JSON, UTF-8) :
      - la version de Windows (numéro de build et de révision) ;
      - les dernières entrées de l'historique de Windows Update (date UTC, titre, résultat) ;
      - les redémarrages en attente (Windows Update, composants de Windows, renommages de fichiers) ;
      - le réglage des mises à jour automatiques et l'état des services de mise à jour.
    Codes de sortie : 0 aucun redémarrage en attente ; 4 redémarrage en attente (instantané déconseillé) ; 5 erreur.
#>
$ErrorActionPreference = 'Stop'

# --- Réglages ---------------------------------------------------------------------------------------------------------
$con_NombreHistorique          = 15    # nombre d'entrées de l'historique de Windows Update rendues
$con_CodeRedemarrageEnAttente  = 4
$con_CodeErreur                = 5
$con_CleVersion                = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$con_CleRegleMisesAJour        = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$con_CleSessionManager         = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
$con_ClesRedemarrage           = [ordered]@{   # présence de la clé = redémarrage exigé
    var_WindowsUpdate = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    var_Composants    = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
}
$con_ServicesMisesAJour        = 'wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'edgeupdate', 'edgeupdatem'
$con_LibellesResultat          = @{ 0 = 'non commence'; 1 = 'en cours'; 2 = 'reussi'; 3 = 'reussi avec erreurs'; 4 = 'echec'; 5 = 'abandonne' }

function fon_Essayer([scriptblock] $var_Bloc) {
    # Rend la valeur du bloc, ou le message d'erreur : une lecture qui échoue ne doit pas faire échouer tout le contrôle.
    try { return (& $var_Bloc) } catch { return ('ERREUR : ' + $_.Exception.Message) }
}

try {
    $var_Os = Get-ItemProperty -LiteralPath $con_CleVersion

    # Historique de Windows Update (interface COM de l'agent de mise à jour ; lecture seule)
    $var_Historique = fon_Essayer {
        $var_Chercheur = (New-Object -ComObject 'Microsoft.Update.Session').CreateUpdateSearcher()
        $var_Total = $var_Chercheur.GetTotalHistoryCount()
        if ($var_Total -eq 0) { return @() }
        @($var_Chercheur.QueryHistory(0, [math]::Min($var_Total, $con_NombreHistorique)) | ForEach-Object {
            $var_Libelle = $con_LibellesResultat[[int]$_.ResultCode]
            if (-not $var_Libelle) { $var_Libelle = 'code ' + $_.ResultCode }
            '{0:yyyy-MM-dd HH:mm} UTC ; {1} ; {2}' -f $_.Date, $_.Title, $var_Libelle
        })
    }

    # Redémarrages en attente
    $var_Redemarrage = [ordered]@{}
    foreach ($bou_Nom in $con_ClesRedemarrage.Keys) { $var_Redemarrage[$bou_Nom] = Test-Path -LiteralPath $con_ClesRedemarrage[$bou_Nom] }
    $var_Renommages = @((Get-ItemProperty -LiteralPath $con_CleSessionManager -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue).PendingFileRenameOperations | Where-Object { $_ })
    $var_Redemarrage['var_RenommagesFichiers'] = $var_Renommages.Count   # information seulement (souvent sans gravité)

    $var_Etat = [ordered]@{
        var_Windows            = ('{0} {1}.{2}' -f $var_Os.DisplayVersion, $var_Os.CurrentBuildNumber, $var_Os.UBR)
        var_DernierDemarrage   = (fon_Essayer { (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss') })
        var_HistoriqueMaj      = $var_Historique
        var_RedemarrageAttente = $var_Redemarrage
        var_MajAutoCoupees     = (fon_Essayer { (Get-ItemProperty -LiteralPath $con_CleRegleMisesAJour -Name 'NoAutoUpdate').NoAutoUpdate -eq 1 })
        var_Services           = @($con_ServicesMisesAJour | ForEach-Object {
            $var_Nom = $_
            fon_Essayer { $var_S = Get-Service -Name $var_Nom; '{0} : {1}, {2}' -f $var_Nom, $var_S.Status, $var_S.StartType }
        })
    }
    [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
    Write-Output (ConvertTo-Json -InputObject $var_Etat -Depth 4)
    if ($var_Redemarrage.var_WindowsUpdate -or $var_Redemarrage.var_Composants) { exit $con_CodeRedemarrageEnAttente }
    exit 0
} catch {
    [Console]::Error.WriteLine('Verifier-MisesAJour : ' + $_.Exception.Message)
    exit $con_CodeErreur
}
