<#
.SYNOPSIS
    Agent-Essai.ps1 : agent d'essai pour une machine virtuelle (VM) Windows.

.DESCRIPTION
    Langue : fr-FR. Fichier enregistré en UTF-8 avec BOM (obligatoire pour les accents sous Windows PowerShell 5.1).
    Exécute DANS la VM, UNE À LA FOIS, les demandes qu'un programme de l'hôte (le PC) dépose dans le dossier partagé,
    puis y dépose le résultat. Aucun mot de passe : l'agent est lancé par des tâches planifiées de Windows
    (voir Installer-Agent.ps1).
      -var_Mode Systeme : compte SYSTEM, session 0 (sans bureau) ; tâche \Agent-Essai\Systeme, au démarrage.
      -var_Mode Session : session ouverte d'un utilisateur (bureau interactif, droits normaux) ; tâche
                          \Agent-Essai\Session, à l'ouverture de session, dans une console invisible.

    Paramètres facultatifs (essais, autre logiciel de virtualisation) :
      -var_RacinePartage : dossier partagé vu depuis la VM ; remplace la valeur par défaut et celle de
                           Reglages-Agent.json (écrit par Installer-Agent.ps1 à côté de ce script).
      -var_DossierLocal  : dossier local de l'agent ; remplace C:\ProgramData\Agent-Essai\Local ou
                           %LOCALAPPDATA%\Agent-Essai.

    Échanges, vus depuis la VM : <dossier partagé>\Agent-Essai\
      Demandes\<Mode>\<Id>.json  demande, écrite par l'hôte en <Id>.json.tmp puis renommée (jamais lue à moitié)
      EnCours\<Mode>-<Id>.json   demande prise en charge
      Resultats\<Id>\            demande.json, sortie.txt, erreurs.txt, puis resultat.json écrit EN DERNIER
                                 (fichier .tmp renommé) : sa présence signifie « terminé »
      Etat\Agent-<Mode>.json     présence de l'agent, rafraîchie toutes les 15 secondes
      Journaux\Agent-<Mode>-AAAA-MM-JJ.log
      Reglages.json              facultatif : { "var_Journal": "aucun" | "normal" | "detaille" }

    Demande (JSON, UTF-8) : var_Script (obligatoire : .ps1 relatif au dossier partagé, ou chemin absolu dans la VM),
    var_Arguments (liste de textes), var_DelaiMaxSecondes (1 à 7200, 600 par défaut), var_DossierTravail (facultatif).
    Le script est lancé par : powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <script> <arguments>.
    Délai dépassé : le script et les programmes qu'il a lancés sont arrêtés (un programme dont le lanceur est déjà
    terminé peut survivre). Si le script se termine en laissant un programme qui garde sa sortie ouverte, ce
    programme est arrêté 15 s plus tard.
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet('Systeme', 'Session')][string] $var_Mode,
    [string] $var_RacinePartage = '',
    [string] $var_DossierLocal = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# =====================================================================================================================
# 1. Réglages
# =====================================================================================================================
$con_VersionAgent        = '1.1.0'
$con_VersionFormat       = 1
# Dossier partagé vu depuis la VM. Priorité : -var_RacinePartage, puis Reglages-Agent.json (écrit par
# Installer-Agent.ps1), puis cette valeur par défaut (partage VMware nommé « PartageVM »).
$con_RacinePartage       = '\\vmware-host\Shared Folders\PartageVM'
$con_FichierReglagesLocaux = Join-Path $PSScriptRoot 'Reglages-Agent.json'
$script:var_AvisReglages = ''
if ($var_RacinePartage) { $con_RacinePartage = $var_RacinePartage }
elseif (Test-Path -LiteralPath $con_FichierReglagesLocaux) {
    try {
        $var_ReglagesLocaux = [IO.File]::ReadAllText($con_FichierReglagesLocaux, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if (-not [string]$var_ReglagesLocaux.var_RacinePartage) { throw 'var_RacinePartage vide.' }
        $con_RacinePartage = [string]$var_ReglagesLocaux.var_RacinePartage
    } catch { $script:var_AvisReglages = "Reglages-Agent.json illisible, valeur par defaut utilisee ($con_RacinePartage) : " + $_.Exception.Message }
}
$con_DossierEchanges     = Join-Path $con_RacinePartage 'Agent-Essai'
$con_DossierDemandes     = Join-Path (Join-Path $con_DossierEchanges 'Demandes') $var_Mode
$con_DossierEnCours      = Join-Path $con_DossierEchanges 'EnCours'
$con_DossierResultats    = Join-Path $con_DossierEchanges 'Resultats'
$con_DossierEtat         = Join-Path $con_DossierEchanges 'Etat'
$con_DossierJournaux     = Join-Path $con_DossierEchanges 'Journaux'
$con_FichierReglages     = Join-Path $con_DossierEchanges 'Reglages.json'
$con_FichierPresence     = Join-Path $con_DossierEtat ('Agent-{0}.json' -f $var_Mode)
$con_PrefixeEnCours      = $var_Mode + '-'
if ($var_Mode -eq 'Systeme') { $con_DossierLocal = Join-Path $env:ProgramData 'Agent-Essai\Local' } else { $con_DossierLocal = Join-Path $env:LOCALAPPDATA 'Agent-Essai' }
if ($var_DossierLocal) { $con_DossierLocal = $var_DossierLocal }
$con_DossierTravailLocal = Join-Path $con_DossierLocal 'Travail'
$con_JournalLocal        = Join-Path $con_DossierLocal 'Agent-Local.log'
$con_PowerShell          = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$con_Taskkill            = Join-Path $env:SystemRoot 'System32\taskkill.exe'
$con_Vmtoolsd            = Join-Path $env:ProgramFiles 'VMware\VMware Tools\vmtoolsd.exe'
$con_VariablePresence    = 'guestinfo.agent.' + $var_Mode.ToLowerInvariant()
$con_ScrutationMs        = 2000
$con_PresenceSecondes    = 15
$con_ReglagesSecondes    = 30
$con_AttentePartageSec   = 5
$con_DelaiDefautSecondes = 600
$con_DelaiMaxSecondes    = 7200
$con_AttenteFluxMs       = 15000
$con_PasAttenteMs        = 1000    # attente du script par tranches (présence rafraîchie entre deux)
$con_EssaisEcriture      = 3       # écritures dans le dossier partagé, parfois verrouillé un instant
$con_PauseEssaiMs        = 500
$con_TailleMaxDemande    = 65536
$con_MotifIdentifiant    = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
$con_JournalDefaut       = 'normal'
$con_NiveauxJournal      = @{ aucun = 0; normal = 1; detaille = 2 }

# Variables d'état
$script:var_NiveauJournal = $con_JournalDefaut
$script:var_EncodageOem = $null
$script:var_DernierePresence = [datetime]::MinValue
$script:var_DerniersReglages = [datetime]::MinValue
$script:var_IdEnCours = ''
$script:var_Demarrage = (Get-Date).ToString('o')
$script:var_Identite = [Security.Principal.WindowsIdentity]::GetCurrent()
$script:var_Eleve = (New-Object Security.Principal.WindowsPrincipal($script:var_Identite)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$script:var_SessionWindows = [Diagnostics.Process]::GetCurrentProcess().SessionId

# =====================================================================================================================
# 2. Journal et fichiers
# =====================================================================================================================

function fon_Journal([string] $var_Niveau, [string] $var_Message) {
    # $var_Niveau : 'normal' ou 'detaille'. Journal dans le partage ; à défaut, journal local.
    if ($con_NiveauxJournal[$var_Niveau] -gt $con_NiveauxJournal[$script:var_NiveauJournal]) { return }
    $var_Ligne = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $var_Mode, $var_Message
    $var_Fichier = Join-Path $con_DossierJournaux ('Agent-{0}-{1:yyyy-MM-dd}.log' -f $var_Mode, (Get-Date))
    try { [IO.File]::AppendAllText($var_Fichier, $var_Ligne + "`r`n", (New-Object Text.UTF8Encoding($false))) }
    catch {
        try { [IO.File]::AppendAllText($con_JournalLocal, $var_Ligne + "`r`n", (New-Object Text.UTF8Encoding($false))) } catch { }
    }
}

function fon_EcrireJson([string] $var_Chemin, $var_Objet) {
    # Écriture « tout ou rien » : fichier .tmp complet, puis renommage (le lecteur ne voit jamais un fichier à moitié).
    $var_Temp = $var_Chemin + '.tmp'
    [IO.File]::WriteAllText($var_Temp, (ConvertTo-Json -InputObject $var_Objet -Depth 6), (New-Object Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $var_Chemin) { Remove-Item -LiteralPath $var_Chemin -Force }
    Move-Item -LiteralPath $var_Temp -Destination $var_Chemin
}

function fon_EcrireTexte([string] $var_Chemin, [string] $var_Texte) {
    # Sorties rendues à l'hôte : UTF-8 avec BOM (lisibles partout, accents compris).
    [IO.File]::WriteAllText($var_Chemin, $var_Texte, (New-Object Text.UTF8Encoding($true)))
}

function fon_Decoder([byte[]] $var_Octets) {
    # Les sorties d'un programme console sont en page de code OEM (850 en français), sauf si le script a choisi UTF-8 :
    # on essaie UTF-8 strict, puis la page OEM.
    if ($null -eq $var_Octets -or $var_Octets.Length -eq 0) { return '' }
    if ($var_Octets.Length -ge 3 -and $var_Octets[0] -eq 0xEF -and $var_Octets[1] -eq 0xBB -and $var_Octets[2] -eq 0xBF) {
        return [Text.Encoding]::UTF8.GetString($var_Octets, 3, $var_Octets.Length - 3)
    }
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($var_Octets) } catch { }
    return (fon_EncodageOem).GetString($var_Octets)
}

function fon_EncodageOem {
    # Page de code OEM de la machine (celle des consoles), lue dans le Registre. La langue du format régional ne la donne
    # pas toujours, et certaines langues n'en ont pas. Repli : la page de la langue, puis UTF-8.
    if ($null -eq $script:var_EncodageOem) {
        $var_Page = 0
        try { $var_Page = [int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage' -Name 'OEMCP').OEMCP } catch { }
        if ($var_Page -le 1) { $var_Page = [Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage }
        if ($var_Page -gt 1) { try { $script:var_EncodageOem = [Text.Encoding]::GetEncoding($var_Page) } catch { } }
        if ($null -eq $script:var_EncodageOem) { $script:var_EncodageOem = New-Object Text.UTF8Encoding($false) }
    }
    return $script:var_EncodageOem
}

function fon_Citer([string] $var_Texte) {
    # Met un argument entre guillemets selon les règles de Windows (CommandLineToArgvW) : antislashs doublés devant un
    # guillemet ou en fin d'argument, guillemets internes précédés d'un antislash.
    if ($var_Texte.Length -gt 0 -and $var_Texte -notmatch '[\s"]') { return $var_Texte }
    $var_Tampon = New-Object Text.StringBuilder
    $null = $var_Tampon.Append('"')
    $var_Antislashs = 0
    foreach ($bou_Car in $var_Texte.ToCharArray()) {
        if ($bou_Car -eq [char]'\') { $var_Antislashs++; continue }
        if ($bou_Car -eq [char]'"') {
            $null = $var_Tampon.Append(('\' * ($var_Antislashs * 2 + 1)) + '"')
            $var_Antislashs = 0
            continue
        }
        if ($var_Antislashs -gt 0) { $null = $var_Tampon.Append('\' * $var_Antislashs); $var_Antislashs = 0 }
        $null = $var_Tampon.Append($bou_Car)
    }
    $null = $var_Tampon.Append('\' * ($var_Antislashs * 2))
    $null = $var_Tampon.Append('"')
    return $var_Tampon.ToString()
}

function fon_Resoudre([string] $var_Chemin) {
    # Chemin absolu tel quel ; chemin relatif : rattaché à la racine du dossier partagé.
    if ([IO.Path]::IsPathRooted($var_Chemin)) { return $var_Chemin }
    return (Join-Path $con_RacinePartage $var_Chemin)
}

# =====================================================================================================================
# 3. Présence, réglages, dossiers
# =====================================================================================================================

function fon_PreparerDossiers {
    foreach ($bou_Dossier in @($con_DossierLocal, $con_DossierTravailLocal)) {
        if (-not (Test-Path -LiteralPath $bou_Dossier)) { New-Item -ItemType Directory -Path $bou_Dossier -Force | Out-Null }
    }
    # Attente du dossier partagé (il apparaît quelques secondes après le démarrage ou l'ouverture de session).
    $var_Tours = 0
    while (-not (Test-Path -LiteralPath $con_RacinePartage)) {
        if ($var_Tours % 12 -eq 0) {
            try { [IO.File]::AppendAllText($con_JournalLocal, ('{0:yyyy-MM-dd HH:mm:ss} attente du dossier partage {1}' -f (Get-Date), $con_RacinePartage) + "`r`n") } catch { }
        }
        $var_Tours++
        Start-Sleep -Seconds $con_AttentePartageSec
    }
    foreach ($bou_Dossier in @($con_DossierEchanges, (Join-Path $con_DossierEchanges 'Demandes'), (Join-Path (Join-Path $con_DossierEchanges 'Demandes') 'Systeme'),
            (Join-Path (Join-Path $con_DossierEchanges 'Demandes') 'Session'), $con_DossierEnCours, $con_DossierResultats, $con_DossierEtat, $con_DossierJournaux)) {
        if (-not (Test-Path -LiteralPath $bou_Dossier)) { New-Item -ItemType Directory -Path $bou_Dossier -Force | Out-Null }
    }
}

function fon_LireReglages {
    # Niveau de journal réglable depuis l'hôte, sans redémarrer l'agent.
    if (([datetime]::UtcNow - $script:var_DerniersReglages).TotalSeconds -lt $con_ReglagesSecondes) { return }   # UTC : insensible au changement d'heure
    $script:var_DerniersReglages = [datetime]::UtcNow
    try {
        if (Test-Path -LiteralPath $con_FichierReglages) {
            $var_Reglages = [IO.File]::ReadAllText($con_FichierReglages, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $var_Niveau = [string]$var_Reglages.var_Journal
            if ($con_NiveauxJournal.ContainsKey($var_Niveau)) { $script:var_NiveauJournal = $var_Niveau }
        } else { $script:var_NiveauJournal = $con_JournalDefaut }
    } catch { $script:var_NiveauJournal = $con_JournalDefaut }
}

function fon_SignalerPresence([switch] $var_Immediat) {
    # Fichier de présence (lu par l'hôte) et variable guestinfo, toutes les 15 secondes ou à chaque changement d'état.
    if (-not $var_Immediat -and ([datetime]::UtcNow - $script:var_DernierePresence).TotalSeconds -lt $con_PresenceSecondes) { return }
    $script:var_DernierePresence = [datetime]::UtcNow
    $var_Etat = 'pret'
    if ($script:var_IdEnCours) { $var_Etat = 'occupe' }
    $var_Presence = [ordered]@{
        var_VersionFormat = $con_VersionFormat; var_Mode = $var_Mode; var_VersionAgent = $con_VersionAgent
        var_Etat = $var_Etat; var_IdEnCours = $script:var_IdEnCours
        var_HorodatageUtc = (Get-Date).ToUniversalTime().ToString('o'); var_Demarrage = $script:var_Demarrage
        var_Utilisateur = $script:var_Identite.Name; var_Session = $script:var_SessionWindows; var_Eleve = $script:var_Eleve
        var_Ordinateur = $env:COMPUTERNAME; var_Pid = $PID; var_RacinePartage = $con_RacinePartage
    }
    try { fon_EcrireJson $con_FichierPresence $var_Presence } catch { fon_Journal 'normal' ('Presence non ecrite : ' + $_.Exception.Message) }
    if (Test-Path -LiteralPath $con_Vmtoolsd) {
        try { $null = & $con_Vmtoolsd --cmd ('info-set {0} {1}|{2}' -f $con_VariablePresence, $var_Etat, $var_Presence.var_HorodatageUtc) 2>&1 } catch { }
    }
}

# =====================================================================================================================
# 4. Exécution d'une demande
# =====================================================================================================================

function fon_ArreterArborescence([int] $var_IdProgramme) {
    # Arrête le programme et tous ses descendants (taskkill /T), puis les orphelins restés en vie (programme déjà fini).
    # taskkill écrit sur la sortie d'erreur quand le programme est déjà terminé : ce n'est pas un échec. Sans la ligne
    # suivante, « 2>&1 » lèverait une exception sous Windows PowerShell 5.1 (ErrorActionPreference = Stop).
    $ErrorActionPreference = 'Continue'
    $null = & $con_Taskkill /PID $var_IdProgramme /T /F 2>&1
    $var_Enfants = @(Get-CimInstance -ClassName Win32_Process -Filter ('ParentProcessId = {0}' -f $var_IdProgramme) -ErrorAction SilentlyContinue)
    foreach ($bou_Enfant in $var_Enfants) { $null = & $con_Taskkill /PID $bou_Enfant.ProcessId /T /F 2>&1 }
}

function fon_AttendreTache($var_Tache, [int] $var_DelaiMs) {
    # Attend une copie de sortie en tenant à jour la présence de l'agent. Rend $true si elle se termine à temps.
    $var_Attente = [Diagnostics.Stopwatch]::StartNew()
    while ($var_Attente.ElapsedMilliseconds -lt $var_DelaiMs) {
        if ($var_Tache.Wait($con_PasAttenteMs)) { return $true }
        fon_SignalerPresence
    }
    return $var_Tache.IsCompleted
}

function fon_Reessayer([string] $var_Quoi, [scriptblock] $var_Bloc) {
    # Exécute un bloc (accès au dossier partagé, parfois verrouillé un instant par l'hôte), en réessayant. Rend $true si
    # le bloc a réussi ; sinon, note l'échec dans le journal et rend $false.
    for ($bou_Essai = 1; $bou_Essai -le $con_EssaisEcriture; $bou_Essai++) {
        try { $null = & $var_Bloc; return $true }
        catch {
            if ($bou_Essai -eq $con_EssaisEcriture) { fon_Journal 'normal' ("{0} : echec ({1})" -f $var_Quoi, $_.Exception.Message); return $false }
            Start-Sleep -Milliseconds $con_PauseEssaiMs
        }
    }
    return $false
}

function fon_Executer($var_Demande, [string] $var_CheminScript, [string] $var_DossierTravail, [int] $var_DelaiSecondes) {
    # Lance PowerShell 5.1 sur le script demandé, sorties capturées en octets, délai maximal surveillé.
    $var_Ligne = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (fon_Citer $var_CheminScript)
    foreach ($bou_Argument in @($var_Demande.var_Arguments)) { if ($null -ne $bou_Argument) { $var_Ligne += ' ' + (fon_Citer ([string]$bou_Argument)) } }
    fon_Journal 'detaille' ('Commande : powershell.exe ' + $var_Ligne)

    $var_Info = New-Object Diagnostics.ProcessStartInfo
    $var_Info.FileName = $con_PowerShell
    $var_Info.Arguments = $var_Ligne
    $var_Info.WorkingDirectory = $var_DossierTravail
    $var_Info.UseShellExecute = $false
    $var_Info.CreateNoWindow = $true
    $var_Info.RedirectStandardOutput = $true
    $var_Info.RedirectStandardError = $true
    $var_Info.RedirectStandardInput = $true

    $var_FluxSortie = New-Object IO.MemoryStream
    $var_FluxErreurs = New-Object IO.MemoryStream
    $var_Programme = [Diagnostics.Process]::Start($var_Info)
    $var_Programme.StandardInput.Close()   # aucune saisie possible : un script qui attend une réponse échoue au lieu de bloquer
    $var_CopieSortie = $var_Programme.StandardOutput.BaseStream.CopyToAsync($var_FluxSortie)
    $var_CopieErreurs = $var_Programme.StandardError.BaseStream.CopyToAsync($var_FluxErreurs)

    $var_DelaiDepasse = $false
    $var_Attente = [Diagnostics.Stopwatch]::StartNew()
    # Attente par tranches : la présence (« occupe ») reste à jour pendant un script long.
    while (-not $var_Programme.WaitForExit($con_PasAttenteMs)) {
        fon_SignalerPresence
        if ($var_Attente.Elapsed.TotalSeconds -lt $var_DelaiSecondes) { continue }
        $var_DelaiDepasse = $true
        fon_Journal 'normal' ("Delai de $var_DelaiSecondes s depasse : arret de l'arborescence du programme $($var_Programme.Id)")
        fon_ArreterArborescence $var_Programme.Id
        $null = $var_Programme.WaitForExit($con_AttenteFluxMs)
        break
    }
    # Un programme fils resté en vie garde parfois les flux ouverts : attente bornée, puis arrêt des orphelins.
    if (-not (fon_AttendreTache $var_CopieSortie $con_AttenteFluxMs) -or -not (fon_AttendreTache $var_CopieErreurs $con_AttenteFluxMs)) {
        fon_Journal 'normal' 'Flux encore ouverts apres la fin du script : arret des programmes fils restants'
        fon_ArreterArborescence $var_Programme.Id
        $null = fon_AttendreTache $var_CopieSortie $con_AttenteFluxMs
        $null = fon_AttendreTache $var_CopieErreurs $con_AttenteFluxMs
    }
    $var_Code = $null
    if (-not $var_DelaiDepasse -and $var_Programme.HasExited) { $var_Code = $var_Programme.ExitCode }
    New-Object psobject -Property @{
        var_Code = $var_Code; var_DelaiDepasse = $var_DelaiDepasse
        var_Sortie = (fon_Decoder $var_FluxSortie.ToArray()); var_Erreurs = (fon_Decoder $var_FluxErreurs.ToArray())
    }
}

function fon_TraiterDemande([IO.FileInfo] $var_Fichier) {
    $var_Id = [IO.Path]::GetFileNameWithoutExtension($var_Fichier.Name)
    $var_EnCours = Join-Path $con_DossierEnCours ($con_PrefixeEnCours + $var_Id + '.json')
    # 1. Prise en charge : déplacement dans EnCours (un échec = fichier pas encore libre : nouvel essai au tour suivant).
    try { Move-Item -LiteralPath $var_Fichier.FullName -Destination $var_EnCours -ErrorAction Stop }
    catch { fon_Journal 'detaille' ("Demande $var_Id pas encore libre : " + $_.Exception.Message); Start-Sleep -Milliseconds $con_PauseEssaiMs; return }
    $script:var_IdEnCours = $var_Id
    fon_SignalerPresence -var_Immediat
    fon_Journal 'normal' "Demande $var_Id prise en charge"

    $var_Debut = Get-Date
    $var_Chrono = [Diagnostics.Stopwatch]::StartNew()
    $var_DossierResultat = Join-Path $con_DossierResultats $var_Id
    $var_Sortie = ''
    $var_Erreurs = ''
    $var_Resultat = [ordered]@{
        var_VersionFormat = $con_VersionFormat; var_Id = $var_Id; var_Mode = $var_Mode; var_Script = $null; var_Arguments = @()
        var_Code = $null; var_DelaiDepasse = $false; var_DelaiMaxSecondes = $con_DelaiDefautSecondes; var_DureeSecondes = 0
        var_Debut = $var_Debut.ToString('o'); var_Fin = $null; var_Utilisateur = $script:var_Identite.Name
        var_Session = $script:var_SessionWindows; var_Eleve = $script:var_Eleve; var_Ordinateur = $env:COMPUTERNAME
        var_VersionAgent = $con_VersionAgent; var_Erreur = $null; var_SortiesCompletes = $true
    }
    try {
        if ($var_Id -notmatch $con_MotifIdentifiant) { throw "Identifiant refuse (lettres, chiffres, point, tiret, souligne ; 64 caracteres au plus) : $var_Id" }
        if (Test-Path -LiteralPath $var_DossierResultat) {
            $var_DossierResultat = '{0}-doublon-{1:yyyyMMddHHmmss}' -f $var_DossierResultat, (Get-Date)
            throw "Identifiant deja utilise : $var_Id (resultat ecrit dans $var_DossierResultat)"
        }
        New-Item -ItemType Directory -Path $var_DossierResultat -Force | Out-Null
        if ((Get-Item -LiteralPath $var_EnCours).Length -gt $con_TailleMaxDemande) { throw "Demande trop grande (plus de $con_TailleMaxDemande octets)." }
        $var_Demande = [IO.File]::ReadAllText($var_EnCours, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $var_Proprietes = @($var_Demande.PSObject.Properties | ForEach-Object { $_.Name })
        if ($var_Proprietes -notcontains 'var_Script' -or -not [string]$var_Demande.var_Script) { throw 'Champ var_Script absent ou vide.' }
        if ($var_Proprietes -notcontains 'var_Arguments') { $var_Demande | Add-Member -NotePropertyName 'var_Arguments' -NotePropertyValue @() }
        $var_Delai = $con_DelaiDefautSecondes
        if ($var_Proprietes -contains 'var_DelaiMaxSecondes' -and $null -ne $var_Demande.var_DelaiMaxSecondes) { $var_Delai = [int]$var_Demande.var_DelaiMaxSecondes }
        if ($var_Delai -lt 1 -or $var_Delai -gt $con_DelaiMaxSecondes) { throw "var_DelaiMaxSecondes hors limites (1 a $con_DelaiMaxSecondes)." }
        $var_Resultat.var_DelaiMaxSecondes = $var_Delai
        $var_CheminScript = fon_Resoudre ([string]$var_Demande.var_Script)
        $var_Resultat.var_Script = $var_CheminScript
        $var_Resultat.var_Arguments = @($var_Demande.var_Arguments | ForEach-Object { [string]$_ })
        if (-not (Test-Path -LiteralPath $var_CheminScript -PathType Leaf)) { throw "Script introuvable : $var_CheminScript" }
        $var_DossierTravail = Split-Path -Parent $var_CheminScript
        if ($var_Proprietes -contains 'var_DossierTravail' -and [string]$var_Demande.var_DossierTravail) { $var_DossierTravail = fon_Resoudre ([string]$var_Demande.var_DossierTravail) }
        if (-not (Test-Path -LiteralPath $var_DossierTravail -PathType Container)) { throw "Dossier de travail introuvable : $var_DossierTravail" }

        $var_Execution = fon_Executer $var_Demande $var_CheminScript $var_DossierTravail $var_Delai
        $var_Resultat.var_Code = $var_Execution.var_Code
        $var_Resultat.var_DelaiDepasse = $var_Execution.var_DelaiDepasse
        $var_Sortie = $var_Execution.var_Sortie
        $var_Erreurs = $var_Execution.var_Erreurs
    } catch {
        $var_Resultat.var_Erreur = $_.Exception.Message
        fon_Journal 'normal' ("Demande $var_Id : " + $_.Exception.Message)
    } finally {
        $var_Resultat.var_Fin = (Get-Date).ToString('o')
        $var_Resultat.var_DureeSecondes = [math]::Round($var_Chrono.Elapsed.TotalSeconds, 3)
        # Chaque écriture est tentée à part, plusieurs fois : un fichier verrouillé un instant ne doit ni perdre le résultat,
        # ni faire passer un script terminé pour « interrompu ». resultat.json (signal « terminé ») vient EN DERNIER.
        $null = fon_Reessayer "Dossier de resultat de $var_Id" { if (-not (Test-Path -LiteralPath $var_DossierResultat)) { $null = New-Item -ItemType Directory -Path $var_DossierResultat -Force } }
        $null = fon_Reessayer "Deplacement de la demande $var_Id" { if (Test-Path -LiteralPath $var_EnCours) { Move-Item -LiteralPath $var_EnCours -Destination (Join-Path $var_DossierResultat 'demande.json') -Force } }
        $var_SortieEcrite = fon_Reessayer "Sortie de $var_Id" { fon_EcrireTexte (Join-Path $var_DossierResultat 'sortie.txt') $var_Sortie }
        $var_ErreursEcrites = fon_Reessayer "Erreurs de $var_Id" { fon_EcrireTexte (Join-Path $var_DossierResultat 'erreurs.txt') $var_Erreurs }
        $var_Resultat.var_SortiesCompletes = ($var_SortieEcrite -and $var_ErreursEcrites)   # faux : sortie ou erreurs perdues
        if (fon_Reessayer "Resultat de $var_Id" { fon_EcrireJson (Join-Path $var_DossierResultat 'resultat.json') $var_Resultat }) {
            fon_Journal 'normal' ("Demande {0} terminee : code {1}, delai depasse {2}, {3} s" -f $var_Id, $var_Resultat.var_Code, $var_Resultat.var_DelaiDepasse, $var_Resultat.var_DureeSecondes)
        }
        $script:var_IdEnCours = ''
        fon_SignalerPresence -var_Immediat
    }
}

function fon_ClorePerdues {
    # Demandes de ce mode restées dans EnCours alors que l'agent est libre (VM revenue à un instantané, agent arrêté) :
    # elles reçoivent un résultat « interrompue », pour que l'hôte n'attende pas indéfiniment.
    foreach ($bou_Fichier in @(Get-ChildItem -LiteralPath $con_DossierEnCours -Filter ($con_PrefixeEnCours + '*.json') -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.json' })) {
        $var_Id = $bou_Fichier.BaseName.Substring($con_PrefixeEnCours.Length)
        $var_DossierResultat = Join-Path $con_DossierResultats $var_Id
        try {
            if (-not (Test-Path -LiteralPath $var_DossierResultat)) { New-Item -ItemType Directory -Path $var_DossierResultat -Force | Out-Null }
            Move-Item -LiteralPath $bou_Fichier.FullName -Destination (Join-Path $var_DossierResultat 'demande.json') -Force
            if (-not (Test-Path -LiteralPath (Join-Path $var_DossierResultat 'resultat.json'))) {
                fon_EcrireJson (Join-Path $var_DossierResultat 'resultat.json') ([ordered]@{
                    var_VersionFormat = $con_VersionFormat; var_Id = $var_Id; var_Mode = $var_Mode; var_Code = $null; var_DelaiDepasse = $false
                    var_Fin = (Get-Date).ToString('o'); var_VersionAgent = $con_VersionAgent
                    var_Erreur = 'Demande interrompue (agent redemarre ou VM revenue a un instantane) : a relancer.' })
            }
            fon_Journal 'normal' "Demande $var_Id close comme interrompue"
        } catch { fon_Journal 'normal' ("Cloture de $var_Id impossible : " + $_.Exception.Message) }
    }
}

# =====================================================================================================================
# 5. Boucle principale : une demande à la fois, dans l'ordre des noms de fichiers
# =====================================================================================================================
while ($true) {
    # Au démarrage, le dossier partagé peut être en lecture seule ou indisponible : l'agent réessaie sans s'arrêter.
    try { fon_PreparerDossiers; break }
    catch { fon_Journal 'normal' ('Demarrage impossible pour l''instant : ' + $_.Exception.Message); Start-Sleep -Seconds $con_AttentePartageSec }
}
fon_LireReglages
if ($script:var_AvisReglages) { fon_Journal 'normal' $script:var_AvisReglages }
fon_Journal 'normal' ("Agent {0} demarre : utilisateur {1}, session {2}, eleve {3}, PID {4}" -f $con_VersionAgent, $script:var_Identite.Name, $script:var_SessionWindows, $script:var_Eleve, $PID)
while ($true) {
    try {
        fon_LireReglages
        fon_SignalerPresence
        fon_ClorePerdues
        # Seuls les fichiers « .json » complets comptent (les « .json.tmp » sont encore en cours d'écriture par l'hôte).
        $var_Suivante = Get-ChildItem -LiteralPath $con_DossierDemandes -Filter '*.json' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.json' } | Sort-Object Name | Select-Object -First 1
        if ($var_Suivante) { fon_TraiterDemande $var_Suivante } else { Start-Sleep -Milliseconds $con_ScrutationMs }
    } catch {
        fon_Journal 'normal' ('Erreur de la boucle : ' + $_.Exception.Message)
        Start-Sleep -Seconds $con_AttentePartageSec
        try { fon_PreparerDossiers } catch { }
    }
}
