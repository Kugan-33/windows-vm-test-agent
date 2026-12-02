<#
    Reglages.exemple.psd1 : modèle de réglages de l'hôte (le PC). Langue : fr-FR.

    1. Copier ce fichier sous le nom « Reglages.psd1 », dans le même dossier. Reglages.psd1 est ignoré par Git : les
       chemins de votre PC ne partent jamais en ligne.
    2. Adapter les trois valeurs ci-dessous.
    3. Le partage déclaré dans VMware doit porter le nom « PartageVM » (ou passer -var_RacinePartage à
       Installer-Agent.ps1, dans la VM, si vous lui donnez un autre nom).

    Ce fichier ne contient que des données : aucune commande n'est exécutée à sa lecture.
#>
@{
    # Fichier de configuration (.vmx) de la VM
    con_Vmx            = 'C:\VM\VM-Essai\VM-Essai.vmx'

    # Dossier partagé, côté PC : le même dossier que celui déclaré dans VMware (VM > Settings > Options > Shared Folders)
    con_DossierPartage = 'C:\PartageVM'

    # Outil de VMware Workstation Pro (nécessaire seulement pour Piloter-VM.ps1)
    con_Vmrun          = 'C:\Program Files\VMware\VMware Workstation\vmrun.exe'
}
