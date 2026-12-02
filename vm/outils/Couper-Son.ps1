<#
.SYNOPSIS
    Couper-Son.ps1 : coupe (ou rétablit) le son de la sortie audio par défaut de la VM, puis affiche son état.

.DESCRIPTION
    Langue : fr-FR. Exécuté DANS la VM par l'agent d'essai, en mode « Session » (la commande du son passe par la
    session ouverte). Utilise l'interface Core Audio de Windows (IAudioEndpointVolume) par un petit code C#.
    -var_Action Couper (défaut) | Retablir | Lire.
    Codes de sortie : 0 réussite ; 3 aucune sortie audio ; 4 erreur.
#>
param([ValidateSet('Couper', 'Retablir', 'Lire')][string] $var_Action = 'Couper')

$ErrorActionPreference = 'Stop'
$con_CodeSansAudio = 3
$con_CodeErreur = 4

# Interfaces COM de Core Audio. L'ordre des méthodes doit suivre la table de l'interface Windows ; les méthodes
# inutilisées sont des emplacements réservés (fon_Reserve...).
$con_CodeAudio = @'
using System;
using System.Runtime.InteropServices;

[Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ICla_VolumeSortie {
    int fon_Reserve1(); int fon_Reserve2(); int fon_Reserve3(); int fon_Reserve4();
    int fon_ReglerNiveau(float var_Niveau, Guid var_Contexte);
    int fon_Reserve5();
    int fon_LireNiveau(out float var_Niveau);
    int fon_Reserve6(); int fon_Reserve7(); int fon_Reserve8(); int fon_Reserve9();
    int fon_ReglerMuet([MarshalAs(UnmanagedType.Bool)] bool var_Muet, Guid var_Contexte);
    int fon_LireMuet([MarshalAs(UnmanagedType.Bool)] out bool var_Muet);
}

[Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ICla_Peripherique {
    int fon_Activer(ref Guid var_Interface, int var_Contexte, IntPtr var_Options, [MarshalAs(UnmanagedType.IUnknown)] out object var_Objet);
}

[Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ICla_Enumerateur {
    int fon_Reserve1();
    int fon_SortieParDefaut(int var_Flux, int var_Role, out ICla_Peripherique var_Peripherique);
}

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
class cla_EnumerateurCom { }

public static class cla_SonVm {
    const int con_FluxSortie = 0;        // eRender
    const int con_RoleMultimedia = 1;    // eMultimedia
    const int con_ContexteTous = 23;     // CLSCTX_ALL

    static ICla_VolumeSortie fon_Volume() {
        ICla_Enumerateur var_Enumerateur = (ICla_Enumerateur)(new cla_EnumerateurCom());
        ICla_Peripherique var_Peripherique;
        Marshal.ThrowExceptionForHR(var_Enumerateur.fon_SortieParDefaut(con_FluxSortie, con_RoleMultimedia, out var_Peripherique));
        Guid var_Interface = typeof(ICla_VolumeSortie).GUID;
        object var_Objet;
        Marshal.ThrowExceptionForHR(var_Peripherique.fon_Activer(ref var_Interface, con_ContexteTous, IntPtr.Zero, out var_Objet));
        return (ICla_VolumeSortie)var_Objet;
    }
    public static bool fon_LireMuet() { bool var_Muet; Marshal.ThrowExceptionForHR(fon_Volume().fon_LireMuet(out var_Muet)); return var_Muet; }
    public static void fon_ReglerMuet(bool var_Muet) { Marshal.ThrowExceptionForHR(fon_Volume().fon_ReglerMuet(var_Muet, Guid.Empty)); }
    public static float fon_LireNiveau() { float var_Niveau; Marshal.ThrowExceptionForHR(fon_Volume().fon_LireNiveau(out var_Niveau)); return var_Niveau; }
}
'@

try {
    Add-Type -TypeDefinition $con_CodeAudio -Language CSharp
} catch {
    Write-Output ('Code audio non compilé : ' + $_.Exception.Message)
    exit $con_CodeErreur
}

try {
    if ($var_Action -eq 'Couper') { [cla_SonVm]::fon_ReglerMuet($true) }
    if ($var_Action -eq 'Retablir') { [cla_SonVm]::fon_ReglerMuet($false) }
    $var_Muet = [cla_SonVm]::fon_LireMuet()
    $var_Niveau = [math]::Round([cla_SonVm]::fon_LireNiveau() * 100)
    Write-Output (ConvertTo-Json -InputObject ([ordered]@{ var_Action = $var_Action; var_Muet = $var_Muet; var_NiveauPourcent = $var_Niveau }))
    exit 0
} catch {
    $var_Message = $_.Exception.Message
    Write-Output ('Sortie audio inaccessible : ' + $var_Message)
    if ($var_Message -match '0x80070490') { exit $con_CodeSansAudio }   # élément introuvable : aucune sortie audio
    exit $con_CodeErreur
}
