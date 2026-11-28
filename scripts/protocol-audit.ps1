<#
.SYNOPSIS
    Static audit of what Aurora can send to the grid, compared with the
    Legacy Viewer's release sources (the official Second Life viewer). Reads
    both source trees only: nothing is built, run or sent.

.DESCRIPTION
    The grid checks that the agent is ALLOWED to do something (owner, L$,
    group powers), not that the user MEANT it: a viewer bug that sends a
    purge, a payment or a sale is applied like a click. This script lists
    every such request Aurora can make and sets it beside the Legacy
    Viewer's, so that a human can review the risky ones first.

    Five comparisons:
      1. message_template.msg: the wire layout of every UDP message
         (ids, zerocoding, blocks, fields). A difference on a message Aurora
         sends means the server reads its fields wrongly.
      2. UDP messages each viewer builds, with their send sites and
         enclosing functions, tiered by what a wrong send can destroy.
      3. Capabilities each viewer asks for, and where it uses the risky ones.
      4. Aurora's HTTP writes (AIS DELETE/PATCH, LLSD POST/PUT), beside the
         Legacy Viewer's AIS commands.
      5. GenericMessage / EstateOwnerMessage / GodlikeMessage methods.

    Limits: the scan is textual. A message built through a helper whose name
    is a variable is missed (both sides); a Rust struct literal of a message
    type that is only decoded would be counted as a send. The report lists
    every site so that a reviewer can check them.

    The Legacy Viewer sources are read at a git ref with git grep / git show,
    so the clone's checkout is never changed. By default the ref is its
    newest Second_Life_Release tag.

.PARAMETER LegacyRepo
    Clone of https://github.com/secondlife/viewer. Default: the folder
    `viewer` (or `secondlife-viewer`) next to the main repository.

.PARAMETER Ref
    Git ref of the Legacy Viewer to compare with. Default: its newest
    Second_Life_Release* tag.

.PARAMETER Out
    Markdown report. Default: .scratch/protocol-audit.md of this checkout.
    A JSON file with the same name (.json) is written beside it, to diff two
    runs (before and after a sync with upstream, for example).

.EXAMPLE
    ./scripts/protocol-audit.ps1
    ./scripts/protocol-audit.ps1 -Ref develop -Out .scratch/audit-develop.md
#>
[CmdletBinding()]
param(
    [string]$LegacyRepo = '',
    [string]$Ref = '',
    [string]$Out = ''
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$paths = Get-AuroraPaths
$repo = [IO.Path]::GetFullPath((git -C $PSScriptRoot rev-parse --show-toplevel).Trim()).TrimEnd([char]92, [char]47)
if (-not $LegacyRepo) {
    foreach ($name in 'viewer', 'secondlife-viewer') {
        $candidate = Join-Path $paths.Root $name
        if (Test-Path -LiteralPath (Join-Path $candidate 'indra\newview')) { $LegacyRepo = $candidate; break }
    }
}
if (-not $LegacyRepo -or -not (Test-Path -LiteralPath (Join-Path $LegacyRepo 'indra'))) {
    throw ("Legacy Viewer sources not found. Clone them next to the repository:`n" +
        "  git clone -c core.longpaths=true https://github.com/secondlife/viewer `"$(Join-Path $paths.Root 'viewer')`"`n" +
        "or pass -LegacyRepo <folder>.")
}
if (-not $Ref) {
    $Ref = (git -C $LegacyRepo tag -l 'Second_Life_Release*' --sort=-creatordate | Select-Object -First 1)
    if (-not $Ref) { throw "No Second_Life_Release tag in $LegacyRepo; pass -Ref (run git fetch --tags there first?)." }
    $Ref = $Ref.Trim()
}
git -C $LegacyRepo rev-parse --verify --quiet "$Ref^{commit}" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Ref '$Ref' not found in $LegacyRepo." }
if (-not $Out) { $Out = Join-Path $repo '.scratch\protocol-audit.md' }
$Out = [IO.Path]::GetFullPath([IO.Path]::Combine((Get-Location).Path, $Out))
$outDir = Split-Path $Out -Parent
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force $outDir | Out-Null }
if (-not (Get-Command rg -ErrorAction SilentlyContinue)) { throw 'ripgrep (rg) is required: aurora-tools.cmd, Repair / update, installs it.' }

$auroraCommit = (git -C $repo rev-parse --short HEAD).Trim()
$legacyCommit = (git -C $LegacyRepo rev-parse --short "$Ref^{commit}").Trim()
Write-Host "Aurora $auroraCommit vs Legacy Viewer $Ref ($legacyCommit)"

# ------------------------------------------------------------------ risk catalogue
# What a wrong or unwanted send can do. Tiers, from worst:
#   Loss       irreversible loss: items deleted, L$ spent, land gone, content overwritten
#   Rights     gives rights away: permissions, sales, script debit, friends' rights
#   Others     acts on other residents, groups or land users
#   Region     estate / region management (needs powers)
#   Structure  inventory, outfit or link set structure: recoverable, often painfully
#   Profile    account data overwritten, no history kept
$TierOrder = @{ Loss = 0; Rights = 1; Others = 2; Region = 3; Structure = 4; Profile = 5 }
function New-Risk([string]$Tier, [string]$Why) { [pscustomobject]@{ Tier = $Tier; Why = $Why } }
$RiskMsgs = @{
    PurgeInventoryDescendents   = New-Risk Loss 'Permanently deletes everything in a folder; meant only for Trash and Lost and Found'
    RemoveInventoryFolder       = New-Risk Loss 'Deletes a folder and its contents without going through Trash'
    RemoveInventoryItem         = New-Risk Loss 'Deletes items without going through Trash'
    RemoveInventoryObjects      = New-Risk Loss 'Deletes items and folders without going through Trash'
    RemoveTaskInventory         = New-Risk Loss 'Deletes an item from an object''s contents'
    DeRezObject                 = New-Risk Loss 'Take / delete / return objects: a wrong destination deletes them or moves no-copy objects away'
    MoneyTransferRequest        = New-Risk Loss 'Pays L$'
    ObjectBuy                   = New-Risk Loss 'Buys objects, copies or contents (L$)'
    BuyObjectInventory          = New-Risk Loss 'Buys an item of an object''s contents (L$)'
    ParcelBuy                   = New-Risk Loss 'Buys land (L$)'
    ParcelClaim                 = New-Risk Loss 'Claims land (L$)'
    ParcelBuyPass               = New-Risk Loss 'Buys a parcel pass (L$)'
    ParcelRelease               = New-Risk Loss 'Abandons land'
    ParcelDeedToGroup           = New-Risk Loss 'Gives land to a group'
    ParcelPropertiesUpdate      = New-Risk Loss 'Parcel settings, including for sale, to whom, at what price'
    ParcelJoin                  = New-Risk Loss 'Joins parcels: the settings of the joined parcels are lost'
    ParcelDivide                = New-Risk Structure 'Divides a parcel'
    AssetUploadRequest          = New-Risk Loss 'Legacy asset upload: charges the upload fee'
    ClassifiedInfoUpdate        = New-Risk Loss 'Publishes a classified: charges L$'
    ClassifiedDelete            = New-Risk Loss 'Deletes a classified (fee not refunded)'
    CreateGroupRequest          = New-Risk Loss 'Creates a group: charges the creation fee'
    JoinGroupRequest            = New-Risk Loss 'Joins a group: may charge its enrolment fee'
    SetGroupContribution        = New-Risk Loss 'Changes the land contribution to a group (tier fees)'
    LeaveGroupRequest           = New-Risk Loss 'Leaves a group: as its last owner, the group is lost'
    ObjectSaleInfo              = New-Risk Rights 'Puts objects for sale: price and original / copy / contents'
    ObjectPermissions           = New-Risk Rights 'Changes next-owner, everyone and group permissions of objects'
    UpdateInventoryItem         = New-Risk Rights 'Changes an inventory item''s permissions, sale info, name or type'
    ObjectOwner                 = New-Risk Rights 'Changes the owner of objects (deed to group)'
    ObjectGroup                 = New-Risk Rights 'Sets the group of objects (enables a deed)'
    ScriptAnswerYes             = New-Risk Rights 'Grants script permissions, PERMISSION_DEBIT (take L$) included'
    GrantUserRights             = New-Risk Rights 'Grants a friend rights: modify my objects, see me on the map'
    ImprovedInstantMessage      = New-Risk Rights 'Carries inventory offers (gives items away), group notices and IMs: check the dialog values'
    TerminateFriendship         = New-Risk Others 'Removes a friend and the rights exchanged'
    EjectGroupMemberRequest     = New-Risk Others 'Ejects members from a group'
    GroupRoleChanges            = New-Risk Others 'Assigns or removes roles (owners included)'
    GroupRoleUpdate             = New-Risk Others 'Creates or deletes roles, changes their powers'
    GroupProfileUpdate          = New-Risk Others 'Overwrites a group''s charter and settings'
    InviteGroupRequest          = New-Risk Others 'Invites residents to a group (and a role)'
    EjectUser                   = New-Risk Others 'Ejects a resident from land'
    FreezeUser                  = New-Risk Others 'Freezes a resident'
    ParcelAccessListUpdate      = New-Risk Others 'Parcel access and ban lists'
    ParcelReturnObjects         = New-Risk Others 'Returns objects from a parcel (other residents'' included)'
    ParcelDisableObjects        = New-Risk Others 'Disables the scripts / physics of a parcel''s objects'
    UserReport                  = New-Risk Others 'Sends an abuse report'
    EstateOwnerMessage          = New-Risk Region 'Estate requests: kicks, bans, restarts, object returns, region settings'
    GodlikeMessage              = New-Risk Region 'God requests (refused without powers)'
    MoveInventoryFolder         = New-Risk Structure 'A folder moved under its own descendant, or a system folder moved, breaks inventory loading'
    MoveInventoryItem           = New-Risk Structure 'Moves items between folders'
    UpdateInventoryFolder       = New-Risk Structure 'Renames a folder or changes its type: a system folder''s type change duplicates or loses it'
    CreateInventoryFolder       = New-Risk Structure 'Duplicate system folders (two Current Outfit, two Trash) confuse every viewer'
    CreateInventoryItem         = New-Risk Structure 'Creates an inventory item'
    CopyInventoryItem           = New-Risk Structure 'Copies an item'
    LinkInventoryItem           = New-Risk Structure 'Creates links (Current Outfit Folder): broken links break the outfit'
    ChangeInventoryItemFlags    = New-Risk Structure 'Changes item flags'
    CopyInventoryFromNotecard   = New-Risk Structure 'Copies an item embedded in a notecard'
    MoveTaskInventory           = New-Risk Structure 'Moves an item out of an object''s contents (a no-copy item leaves the object)'
    UpdateTaskInventory         = New-Risk Structure 'Adds or changes an item of an object''s contents'
    RezScript                   = New-Risk Structure 'Puts a script into an object'
    RezObject                   = New-Risk Structure 'Rezzes from inventory: a no-copy item leaves inventory'
    RezObjectFromNotecard       = New-Risk Structure 'Rezzes from a notecard'
    RezSingleAttachmentFromInv  = New-Risk Structure 'Wears an attachment'
    RezMultipleAttachmentsFromInv = New-Risk Structure 'Wears attachments'
    ObjectAttach                = New-Risk Structure 'Attaches an object from the world'
    ObjectDetach                = New-Risk Structure 'Detaches attachments'
    DetachAttachmentIntoInv     = New-Risk Structure 'Detaches an attachment into inventory'
    ObjectDrop                  = New-Risk Structure 'Drops an attachment into the world: a no-copy one may end up returned or lost'
    AgentIsNowWearing           = New-Risk Structure 'Legacy wearables list'
    AgentSetAppearance          = New-Risk Structure 'Legacy appearance (server-side baking replaced it)'
    ObjectLink                  = New-Risk Structure 'Links objects'
    ObjectDelink                = New-Risk Structure 'Unlinks objects'
    ObjectDuplicate             = New-Risk Structure 'Duplicates objects'
    ObjectDuplicateOnRay        = New-Risk Structure 'Duplicates objects'
    AvatarPropertiesUpdate      = New-Risk Profile 'Overwrites profile text and images'
    AvatarInterestsUpdate       = New-Risk Profile 'Overwrites profile interests'
    AvatarNotesUpdate           = New-Risk Profile 'Overwrites private notes on someone'
    PickInfoUpdate              = New-Risk Profile 'Creates or overwrites a pick'
    PickDelete                  = New-Risk Profile 'Deletes a pick'
    UpdateUserInfo              = New-Risk Profile 'IM to e-mail and directory visibility'
    SetStartLocationRequest     = New-Risk Profile 'Sets home'
    UpdateMuteListEntry         = New-Risk Profile 'Adds to the block list'
    RemoveMuteListEntry         = New-Risk Profile 'Removes from the block list'
}
$RiskCaps = @{
    InventoryAPIv3                 = New-Risk Loss 'AIS: create, move, update, delete and purge inventory'
    LibraryAPIv3                   = New-Risk Structure 'AIS: copy Library folders into inventory'
    CreateInventoryCategory        = New-Risk Structure 'Creates inventory folders'
    NewFileAgentInventory          = New-Risk Loss 'Uploads: charges the upload fee'
    UploadBakedTexture             = New-Risk Structure 'Uploads local bakes'
    UpdateAvatarAppearance         = New-Risk Structure 'Server-side bake request from the Current Outfit Folder'
    UpdateNotecardAgentInventory   = New-Risk Loss 'Overwrites a notecard (the old text is lost)'
    UpdateScriptAgent              = New-Risk Loss 'Overwrites a script in inventory'
    UpdateGestureAgentInventory    = New-Risk Loss 'Overwrites a gesture'
    UpdateSettingsAgentInventory   = New-Risk Loss 'Overwrites an environment setting'
    UpdateMaterialAgentInventory   = New-Risk Loss 'Overwrites a material'
    UpdateNotecardTaskInventory    = New-Risk Loss 'Overwrites a notecard in an object'
    UpdateScriptTask               = New-Risk Loss 'Overwrites a script in an object'
    UpdateSettingsTaskInventory    = New-Risk Loss 'Overwrites a setting in an object'
    UpdateMaterialTaskInventory    = New-Risk Loss 'Overwrites a material in an object'
    ReadOfflineMsgs                = New-Risk Loss 'Fetching offline messages removes them from the server: they must be shown'
    ParcelPropertiesUpdate         = New-Risk Loss 'Parcel settings, including for sale, to whom, at what price'
    CopyInventoryFromNotecard      = New-Risk Structure 'Copies an item embedded in a notecard'
    ExperiencePreferences          = New-Risk Rights 'Allows or blocks experiences (automatic permissions)'
    AgentProfile                   = New-Risk Profile 'Reads and overwrites the profile'
    UploadAgentProfileImage        = New-Risk Profile 'Uploads a profile image'
    AgentPreferences               = New-Risk Profile 'Account preferences'
    UserInfo                       = New-Risk Profile 'IM to e-mail and directory visibility'
    HomeLocation                   = New-Risk Profile 'Sets home'
    SetDisplayName                 = New-Risk Profile 'Changes the display name (limited to once a week)'
    UpdateAgentInformation         = New-Risk Profile 'Maturity preference'
    UpdateAgentLanguage            = New-Risk Profile 'Language shown to others'
    AcceptFriendship               = New-Risk Others 'Answers a friendship offer'
    DeclineFriendship              = New-Risk Others 'Answers a friendship offer'
    AcceptGroupInvite              = New-Risk Others 'Answers a group invitation (may charge a fee)'
    DeclineGroupInvite             = New-Risk Others 'Answers a group invitation'
    GroupAPIv1                     = New-Risk Others 'Group bans'
    ChatSessionRequest             = New-Risk Others 'Group chat sessions and moderation'
    SendPostcard                   = New-Risk Others 'Sends a postcard e-mail'
    DispatchRegionInfo             = New-Risk Region 'Region settings'
    EstateChangeInfo               = New-Risk Region 'Estate settings'
    EstateAccess                   = New-Risk Region 'Estate access lists'
    ModifyRegion                   = New-Risk Region 'Region environment / terrain settings'
    SimConsoleAsync                = New-Risk Region 'Region console commands'
    UpdateExperience               = New-Risk Region 'Experience settings'
    ObjectNavMeshProperties        = New-Risk Region 'Pathfinding attributes of objects'
    CreateTaskInventoryItem        = New-Risk Structure 'Creates an item in an object''s contents'
    ModifyMaterialParams           = New-Risk Structure 'Changes the materials of objects'
    DispatchOpenRegionSettings     = New-Risk Region 'OpenSim region settings'
    SendUserReport                 = New-Risk Others 'Sends an abuse report'
    SendUserReportWithScreenshot   = New-Risk Others 'Sends an abuse report with a screenshot'
}
$WriteCapPattern = '^(Update|Upload|Create|Set|Delete|Remove|Modify|Dispatch|Estate|Accept|Decline|Send|Copy)'

# ------------------------------------------------------------------ helpers
function Get-Rel([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.StartsWith($repo, [StringComparison]::OrdinalIgnoreCase)) { $full = $full.Substring($repo.Length).TrimStart('\', '/') }
    $full -replace '\\', '/'
}
function Test-AuroraExcluded([string]$Rel) {
    # tests, demo mode (it plays the server) and the generated message code
    ($Rel -match '(^|/)(tests?|benches|fuzz)(/|$)') -or ($Rel -match '(^|/|_)tests?\.rs$') -or ($Rel -match '(^|/)test_[^/]*\.rs$') -or
    ($Rel -match '(^|/)demo[^/]*(/|\.rs$)') -or ($Rel -match '^crates/aurora-msg/')
}
$fileCache = @{}
function Get-AuroraLines([string]$Rel) {
    if (-not $fileCache.ContainsKey("A:$Rel")) { $fileCache["A:$Rel"] = [IO.File]::ReadAllLines((Join-Path $repo $Rel)) }
    $fileCache["A:$Rel"]
}
function Get-LegacyLines([string]$Rel) {
    if (-not $fileCache.ContainsKey("L:$Rel")) { $fileCache["L:$Rel"] = @(git -C $LegacyRepo show "${Ref}:$Rel") }
    $fileCache["L:$Rel"]
}
# Line ranges (1-based, inclusive) of the file's inline test modules:
# #[cfg(test)] then `mod name {`, to its closing brace. A `mod tests;`
# declaration is a file of its own, left out by its name.
function Get-TestRanges([string]$Rel) {
    if (-not $fileCache.ContainsKey("T:$Rel")) {
        $lines = Get-AuroraLines $Rel
        $ranges = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $lines.Count - 1; $i++) {
            if ($lines[$i].Trim() -ne '#[cfg(test)]' -or $lines[$i + 1] -notmatch '^(\s*)(pub(\([^)]*\))?\s+)?mod\s+\w+\s*\{\s*$') { continue }
            # rustfmt closes the module at the indentation of its `mod` line
            # (counting braces would trip on braces inside strings)
            $close = $Matches[1] + '}'
            $end = $lines.Count
            for ($j = $i + 2; $j -lt $lines.Count; $j++) {
                if ($lines[$j].TrimEnd() -eq $close) { $end = $j + 1; break }
            }
            $ranges.Add(@(($i + 1), $end))
            $i = $end - 1
        }
        $fileCache["T:$Rel"] = $ranges
    }
    , $fileCache["T:$Rel"]
}
function Test-InTests([string]$Rel, [int]$Line) {
    foreach ($r in (Get-TestRanges $Rel)) { if ($Line -ge $r[0] -and $Line -le $r[1]) { return $true } }
    $false
}
# Nearest enclosing item: fn name, or `enum` / `struct` (a declaration, not a literal).
function Get-RustOwner([string]$Rel, [int]$Line) {
    $lines = Get-AuroraLines $Rel
    for ($i = $Line - 2; $i -ge 0; $i--) {
        if ($lines[$i] -match '^\s*(pub(\([^)]*\))?\s+)?(const\s+)?(async\s+)?(unsafe\s+)?fn\s+([A-Za-z_]\w*)') { return $Matches[6] }
        if ($lines[$i] -match '^\s*(pub(\([^)]*\))?\s+)?(enum|struct)\s+\w+') { return "<$($Matches[3])>" }
    }
    ''
}
function Get-RustFn([string]$Rel, [int]$Line) {
    $owner = Get-RustOwner $Rel ($Line + 1)
    if ($owner -match '^<') { '' } else { $owner }
}
function Get-CppFn([string]$Rel, [int]$Line) {
    $lines = Get-LegacyLines $Rel
    for ($i = [Math]::Min($Line - 1, $lines.Count - 1); $i -ge 0; $i--) {
        $l = $lines[$i]
        if ($l -match '^[A-Za-z_][^;=]*?\b((?:[A-Za-z_]\w*::)*~?[A-Za-z_]\w*)\s*\(' -and $l -notmatch '^(if|for|while|switch|return|else|LL_|static_assert)\b' -and $l -notmatch ';\s*$') {
            return $Matches[1]
        }
    }
    ''
}
function Site([string]$Side, [string]$Rel, [int]$Line, [string]$Fn, [string]$Text) {
    [pscustomobject]@{ Side = $Side; File = $Rel; Line = $Line; Fn = $Fn; Text = $Text.Trim() }
}
function Format-Site($s) {
    $loc = if ($s.Side -eq 'legacy') { "viewer:$($s.File):$($s.Line)" } else { "$($s.File):$($s.Line)" }
    if ($s.Fn) { "``$loc`` ($($s.Fn))" } else { "``$loc``" }
}
function Format-Sites($sites, [int]$Max) {
    if (-not $sites -or $sites.Count -eq 0) { return '-' }
    $shown = @($sites | Select-Object -First $Max | ForEach-Object { Format-Site $_ })
    $more = $sites.Count - $shown.Count
    $text = $shown -join '<br>'
    if ($more -gt 0) { $text += "<br>... and $more more" }
    $text
}
function Add-Site([hashtable]$Map, [string]$Key, $Site) {
    if (-not $Map.ContainsKey($Key)) { $Map[$Key] = New-Object System.Collections.Generic.List[object] }
    $Map[$Key].Add($Site)
}
function Get-Count($Map, [string]$Key) { if ($Map.ContainsKey($Key)) { $Map[$Key].Count } else { 0 } }
# rg over Aurora sources: lines of (rel, line, text), tests and demo left out.
function Invoke-AuroraRg([string]$Pattern, [string[]]$Roots) {
    $patternFile = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($patternFile, $Pattern)
        $hits = @(& rg -n --no-heading --type rust -f $patternFile -- @($Roots | ForEach-Object { Join-Path $repo $_ }))
    } finally { Remove-Item -LiteralPath $patternFile -Force }
    foreach ($h in $hits) {
        if ($h -notmatch '^(?<file>.+?):(?<line>\d+):(?<text>.*)$') { continue }
        $rel = Get-Rel $Matches.file
        $line = [int]$Matches.line
        $text = $Matches.text
        if (Test-AuroraExcluded $rel) { continue }
        if (Test-InTests $rel $line) { continue }
        if ($text -match '^\s*//') { continue }
        [pscustomobject]@{ File = $rel; Line = $line; Text = $text }
    }
}
# git grep over the Legacy Viewer sources at $Ref, tests left out.
function Invoke-LegacyGrep([string[]]$Patterns, [string[]]$Paths) {
    # the patterns go through a file: Windows PowerShell 5.1 drops the double
    # quotes of an argument it passes to a native program
    $patternFile = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllLines($patternFile, $Patterns)
    $grepArgs = @('-C', $LegacyRepo, 'grep', '-n', '-E', '-I', '-f', $patternFile)
    $grepArgs += @($Ref, '--') + $Paths + @(':(exclude,glob)**/tests/**', ':(exclude,glob)**/*_test.cpp', ':(exclude)indra/test', ':(exclude)indra/integration_tests')
    $prefix = "${Ref}:"
    try { $hits = @(& git @grepArgs) } finally { Remove-Item -LiteralPath $patternFile -Force }
    foreach ($h in $hits) {
        if (-not $h.StartsWith($prefix)) { continue }
        $rest = $h.Substring($prefix.Length)
        if ($rest -notmatch '^(?<file>[^:]+):(?<line>\d+):(?<text>.*)$') { continue }
        if ($Matches.text -match '^\s*//') { continue }
        [pscustomobject]@{ File = $Matches.file; Line = [int]$Matches.line; Text = $Matches.text }
    }
}
function Esc([string]$s) { ($s -replace '\|', '\|') -replace '`', "'" }

# ------------------------------------------------------------------ 1. templates
function Read-Template([string[]]$Lines) {
    $msgs = [ordered]@{}
    $depth = 0; $msg = $null; $blk = $null
    $buf = New-Object System.Collections.Generic.List[string]
    foreach ($raw in $Lines) {
        $line = ($raw -replace '//.*$', '') -replace '([{}])', ' $1 '
        foreach ($tok in ($line -split '\s+')) {
            if (-not $tok) { continue }
            if ($tok -eq '{') {
                if ($depth -eq 1 -and $null -eq $msg) {
                    $msg = [pscustomobject]@{ Name = $buf[0]; Header = ($buf[1..($buf.Count - 1)] -join ' '); Flags = @($buf | Select-Object -Skip 1); Blocks = New-Object System.Collections.Generic.List[string] }
                } elseif ($depth -eq 2 -and $null -eq $blk) {
                    $blk = [pscustomobject]@{ Head = ($buf -join ' '); Fields = New-Object System.Collections.Generic.List[string] }
                }
                $buf.Clear(); $depth++
            } elseif ($tok -eq '}') {
                if ($depth -eq 3) { $blk.Fields.Add(($buf -join ' ')) }
                elseif ($depth -eq 2) { if ($blk) { $msg.Blocks.Add("$($blk.Head): $($blk.Fields -join ', ')") }; $blk = $null }
                elseif ($depth -eq 1) {
                    if ($null -eq $msg -and $buf.Count -gt 0) {
                        $msg = [pscustomobject]@{ Name = $buf[0]; Header = ($buf[1..($buf.Count - 1)] -join ' '); Flags = @($buf | Select-Object -Skip 1); Blocks = New-Object System.Collections.Generic.List[string] }
                    }
                    if ($msg) { $msgs[$msg.Name] = $msg }
                    $msg = $null
                }
                $buf.Clear(); $depth--
            } elseif ($depth -gt 0) { $buf.Add($tok) }
        }
    }
    $msgs
}
# Frequency, number and encoding are on the wire; trust and deprecation are not.
function Get-WireHeader($m) { ($m.Flags | Where-Object { $_ -notmatch '^(Trusted|NotTrusted|Deprecated|UDPDeprecated|UDPBlackListed)$' }) -join ' ' }

Write-Host 'Reading the message templates...'
$auroraTemplate = Read-Template ([IO.File]::ReadAllLines((Join-Path $repo 'crates\aurora-msg\message_template.msg')))
$legacyTemplate = Read-Template @(git -C $LegacyRepo show "${Ref}:scripts/messages/message_template.msg")
$templateDiffs = New-Object System.Collections.Generic.List[object]
foreach ($name in (@($auroraTemplate.Keys) + @($legacyTemplate.Keys) | Sort-Object -Unique)) {
    $a = $auroraTemplate[$name]; $l = $legacyTemplate[$name]
    if (-not $a) { $templateDiffs.Add([pscustomobject]@{ Name = $name; Kind = 'missing in Aurora'; Wire = $false; Detail = $l.Header }); continue }
    if (-not $l) { $templateDiffs.Add([pscustomobject]@{ Name = $name; Kind = 'Aurora only'; Wire = $true; Detail = $a.Header }); continue }
    if ((Get-WireHeader $a) -ne (Get-WireHeader $l)) {
        $templateDiffs.Add([pscustomobject]@{ Name = $name; Kind = 'header'; Wire = $true; Detail = "Aurora ``$($a.Header)`` / Legacy ``$($l.Header)``" })
    } elseif ($a.Header -ne $l.Header) {
        $templateDiffs.Add([pscustomobject]@{ Name = $name; Kind = 'flags'; Wire = $false; Detail = "Aurora ``$($a.Header)`` / Legacy ``$($l.Header)``" })
    }
    $n = [Math]::Max($a.Blocks.Count, $l.Blocks.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $ab = if ($i -lt $a.Blocks.Count) { $a.Blocks[$i] } else { '(none)' }
        $lb = if ($i -lt $l.Blocks.Count) { $l.Blocks[$i] } else { '(none)' }
        if ($ab -ne $lb) { $templateDiffs.Add([pscustomobject]@{ Name = $name; Kind = "block $($i + 1)"; Wire = $true; Detail = "Aurora ``$ab``<br>Legacy ``$lb``" }) }
    }
}

# ------------------------------------------------------------------ 2. UDP sends
Write-Host 'Scanning UDP message sends...'
$allNames = @(@($auroraTemplate.Keys) + @($legacyTemplate.Keys) | Sort-Object -Unique)
$nameSet = @{}; foreach ($n in $allNames) { $nameSet[$n] = $true }
$auroraSends = @{}
$alt = ($allNames | Sort-Object Length -Descending) -join '|'
# The message types a file takes from aurora_msg::msgs: Aurora's own events
# and enums reuse message names (NetEvent::TeleportFailed { .. }), so a name
# only counts where the file imports the message type.
function Get-ImportedMsgs([string]$Rel) {
    if (-not $fileCache.ContainsKey("I:$Rel")) {
        $text = (Get-AuroraLines $Rel) -join "`n"
        $set = @{}
        if ($text -match 'msgs::\*') { $set['*'] = $true }
        foreach ($m in [regex]::Matches($text, 'msgs::\{([^}]*)\}')) {
            foreach ($n in ($m.Groups[1].Value -split '[\s,]+')) { if ($n) { $set[$n] = $true } }
        }
        foreach ($m in [regex]::Matches($text, 'msgs::([A-Z][A-Za-z0-9]*)')) { $set[$m.Groups[1].Value] = $true }
        # `use super::*` takes what the parent module (a.rs or a/mod.rs) imports
        if ($text -match '(?m)^\s*use super::\*;' -and $Rel -match '^(.+)/[^/]+\.rs$') {
            $dir = $Matches[1]
            foreach ($parent in "$dir.rs", "$dir/mod.rs") {
                if ($parent -ne $Rel -and (Test-Path -LiteralPath (Join-Path $repo $parent))) {
                    foreach ($k in (Get-ImportedMsgs $parent).Keys) { $set[$k] = $true }
                }
            }
        }
        $fileCache["I:$Rel"] = $set
    }
    $fileCache["I:$Rel"]
}
# Aurora types that share a message name (objects.rs has its own
# AttachedSound): a site of one counts only where the file imports the
# message by name.
$ownTypes = @{}
$typeRx = '^\s*(pub(\([^)]*\))?\s+)?(struct|enum)\s+[A-Z][A-Za-z0-9]*'
foreach ($t in @(& rg -o --no-filename -N --type rust $typeRx -g '!crates/aurora-msg/**' (Join-Path $repo 'crates'))) {
    if ($t -match '(struct|enum)\s+([A-Za-z0-9]+)$') { $ownTypes[$Matches[2]] = $true }
}
$rx = [regex]"\b($alt)(::default\(\)|\s*\{)"
foreach ($h in (Invoke-AuroraRg "\b($alt)(::default\(\)|\s*\{)" @('crates'))) {
    if ($h.Text -match '^\s*(pub(\([^)]*\))?\s+)?(struct|enum|impl|use|mod)\b') { continue }
    $imported = Get-ImportedMsgs $h.File
    foreach ($m in $rx.Matches($h.Text)) {
        $name = $m.Groups[1].Value
        # Name::default() builds a message wherever it is; a bare `Name {` only
        # where the file imports the message type
        $isDefault = $m.Groups[2].Value -eq "::default()"
        if (-not $isDefault -and -not ($imported.ContainsKey("*") -or $imported.ContainsKey($name))) { continue }
        if ($ownTypes.ContainsKey($name) -and -not $imported.ContainsKey($name)) { continue }
        # a path other than msgs:: names another type (SomeEnum::Name { .. })
        $before = $h.Text.Substring(0, $m.Index)
        if ($before -match '::$' -and $before -notmatch 'msgs::$') { continue }
        # a variant of an enum (or a field of a struct) of the same name
        if ((Get-RustOwner $h.File $h.Line) -match '^<') { continue }
        # a struct pattern with `..` destructures a received message
        $after = $h.Text.Substring($m.Index + $m.Length)
        if ($m.Groups[2].Value -ne '::default()' -and $after -match '^\s*\.\.') { continue }
        Add-Site $auroraSends $m.Groups[1].Value (Site aurora $h.File $h.Line (Get-RustFn $h.File $h.Line) $h.Text)
    }
}
$legacySends = @{}
# Every message name on the line of a send call (newMessage(cond ? "A" : "B")
# names two), and the name alone on the line after a multi-line
# sendListToRegions( of LLSelectMgr.
$callRx = [regex]'(?:newMessage(?:Fast)?|sendListToRegions|sendRequest)\('
$tokRx = [regex]'(?:_PREHASH_|")([A-Za-z0-9]+)'
$legacyPatterns = @('(newMessage(Fast)?|sendListToRegions|sendRequest)\(.*(_PREHASH_|")[A-Za-z0-9]+', '^\s*"[A-Z][A-Za-z0-9]+",\s*$')
foreach ($h in (Invoke-LegacyGrep $legacyPatterns @('indra'))) {
    $call = $callRx.Match($h.Text)
    if ($call.Success) {
        $names = @($tokRx.Matches($h.Text.Substring($call.Index)) | ForEach-Object { $_.Groups[1].Value })
    } else {
        $lines = Get-LegacyLines $h.File
        $from = [Math]::Max(0, $h.Line - 4)
        if (-not (($lines[$from..($h.Line - 2)] -join "`n") -match 'sendListToRegions\(\s*$|sendListToRegions\([^"]*$')) { continue }
        $names = @($tokRx.Matches($h.Text) | ForEach-Object { $_.Groups[1].Value })
    }
    foreach ($name in ($names | Sort-Object -Unique)) {
        if (-not $nameSet.ContainsKey($name)) { continue }
        Add-Site $legacySends $name (Site legacy $h.File $h.Line (Get-CppFn $h.File $h.Line) $h.Text)
    }
}

# ------------------------------------------------------------------ 3. capabilities
Write-Host 'Comparing capabilities...'
$capsLines = [IO.File]::ReadAllLines((Join-Path $repo 'crates\aurora-net\src\caps.rs'))
$auroraCaps = New-Object System.Collections.Generic.List[string]
$inList = $false
foreach ($l in $capsLines) {
    if ($l -match 'pub const REQUESTED_CAPS') { $inList = $true; continue }
    if ($inList -and $l -match '^\];') { break }
    if ($inList -and $l -notmatch '^\s*//' -and $l -match '"([A-Za-z0-9_]+)"') { $auroraCaps.Add($Matches[1]) }
}
$legacyCaps = New-Object System.Collections.Generic.List[string]
foreach ($h in (Invoke-LegacyGrep @('capabilityNames\.append\("[A-Za-z0-9_]+"\)', 'capNames\.append\("[A-Za-z0-9_]+"\)', '_CAP_NAME\("[A-Za-z0-9_]+"\)') @('indra/newview'))) {
    if ($h.Text -match '(?:append|_CAP_NAME)\("([A-Za-z0-9_]+)"\)') { $legacyCaps.Add($Matches[1]) }
}
$auroraCaps = @($auroraCaps | Sort-Object -Unique)
$legacyCaps = @($legacyCaps | Sort-Object -Unique)
$allCaps = @($auroraCaps + $legacyCaps | Sort-Object -Unique)
$auroraCapSites = @{}
$capAlt = ($allCaps | Sort-Object Length -Descending) -join '|'
$capRx = [regex]"""($capAlt)"""
foreach ($h in (Invoke-AuroraRg """($capAlt)""" @('crates'))) {
    if ($h.File -eq 'crates/aurora-net/src/caps.rs' -and $h.Line -le $capsLines.Count -and $h.Text -match '^\s*"[A-Za-z0-9_]+",?\s*(//.*)?$') { continue }
    foreach ($m in $capRx.Matches($h.Text)) { Add-Site $auroraCapSites $m.Groups[1].Value (Site aurora $h.File $h.Line (Get-RustFn $h.File $h.Line) $h.Text) }
}
$legacyCapSites = @{}
$lcRx = [regex]'[Cc]apability\w*\(\s*"([A-Za-z0-9_]+)"'
foreach ($h in (Invoke-LegacyGrep @('[Cc]apability[A-Za-z]*\(\s*"[A-Za-z0-9_]+"') @('indra/newview'))) {
    foreach ($m in $lcRx.Matches($h.Text)) { Add-Site $legacyCapSites $m.Groups[1].Value (Site legacy $h.File $h.Line (Get-CppFn $h.File $h.Line) $h.Text) }
}

# ------------------------------------------------------------------ 4. HTTP writes
Write-Host 'Listing HTTP writes...'
$httpWrites = New-Object System.Collections.Generic.List[object]
$httpPattern = '\.(delete|patch|put|post)\((&|format!|url|cap|&url)|Method::(DELETE|PATCH|PUT|POST|Delete|Patch|Put|Post)\b|\b(post_llsd|post_llsd_as|request_llsd)\('
foreach ($h in (Invoke-AuroraRg $httpPattern @('crates'))) {
    if ($h.Text -match '^\s*(pub(\([^)]*\))?\s+)?(async\s+)?fn\s') { continue }
    # the build tool's own delete (self.build.delete(&mut world)) is no request
    if ($h.Text -match '\.(delete|patch|put|post)\(&mut\b') { continue }
    $verb = if ($h.Text -match '(?i)\b(delete|patch|put)\b') { $Matches[1].ToUpperInvariant() } else { 'POST' }
    $httpWrites.Add([pscustomobject]@{ Verb = $verb; Site = (Site aurora $h.File $h.Line (Get-RustFn $h.File $h.Line) $h.Text) })
}
$legacyAis = @()
foreach ($h in (Invoke-LegacyGrep @('^void AISAPI::[A-Z][A-Za-z]*\(') @('indra/newview/llaisapi.cpp'))) {
    if ($h.Text -match 'AISAPI::([A-Za-z]+)\(' -and $Matches[1] -notmatch '^(getCapNames|EnqueueAISCommand|onIdle|onUpdateReceived|InvokeAISCommandCoro)$') { $legacyAis += "$($Matches[1]) (viewer:$($h.File):$($h.Line))" }
}
$legacyAis = @($legacyAis | Sort-Object -Unique)

# ------------------------------------------------------------------ 5. methods
Write-Host 'Comparing Generic / Estate / Godlike methods...'
$legacyMethods = @{}
$methodPatterns = @(
    '(send_generic_message|sendEstateOwnerMessage|sendGodlikeRequest)\([^;"]*"[a-z_]+"',
    'PREHASH_Method\s*,\s*"[a-z_]+"',
    'add[A-Za-z]*\(\s*"Method"\s*,\s*"[a-z_]+"'
)
foreach ($h in (Invoke-LegacyGrep $methodPatterns @('indra/newview'))) {
    foreach ($m in ([regex]'(?:send_generic_message|sendEstateOwnerMessage|sendGodlikeRequest)\([^;"]*"([a-z_]+)"|Method"?\s*,\s*"([a-z_]+)"').Matches($h.Text)) {
        $name = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        Add-Site $legacyMethods $name (Site legacy $h.File $h.Line (Get-CppFn $h.File $h.Line) $h.Text)
    }
}
$auroraMethods = @{}
$methodNames = @($legacyMethods.Keys)
if ($methodNames.Count) {
    foreach ($h in (Invoke-AuroraRg ('"(' + (($methodNames | Sort-Object Length -Descending) -join '|') + ')"') @('crates/aurora-net', 'crates/aurora-viewer'))) {
        foreach ($m in ([regex]('"(' + ($methodNames -join '|') + ')"')).Matches($h.Text)) { Add-Site $auroraMethods $m.Groups[1].Value (Site aurora $h.File $h.Line (Get-RustFn $h.File $h.Line) $h.Text) }
    }
}
# methods Aurora passes literally that the Legacy Viewer never uses
foreach ($h in (Invoke-AuroraRg '(send_generic|send_estate_owner_message|send_godlike[a-z_]*|estate_request|god_request)\([^;"]*"[a-z_]+"' @('crates/aurora-net', 'crates/aurora-viewer'))) {
    if ($h.Text -match '\([^;"]*"([a-z_]+)"' -and -not $legacyMethods.ContainsKey($Matches[1])) {
        Add-Site $auroraMethods $Matches[1] (Site aurora $h.File $h.Line (Get-RustFn $h.File $h.Line) $h.Text)
    }
}

# ------------------------------------------------------------------ report
Write-Host 'Writing the report...'
# rg searches in parallel: sort the sites, so that two runs diff cleanly.
# Ordinal order: the culture order of Windows PowerShell 5.1 and of 7 differ.
function Sort-Ordinal($Items, [scriptblock]$Key) {
    # A sorted dictionary, not [Array]::Sort: Windows PowerShell 5.1 may hand
    # .NET a copy of the array, and sort the copy.
    $sorted = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([StringComparer]::Ordinal)
    $n = 0
    foreach ($i in $Items) {
        $k = @($i | ForEach-Object $Key)[0]
        $sorted.Add(('{0}|{1:D7}' -f $k, $n), $i)
        $n++
    }
    , @($sorted.Values)
}
foreach ($map in $auroraSends, $legacySends, $auroraCapSites, $legacyCapSites, $auroraMethods, $legacyMethods) {
    foreach ($k in @($map.Keys)) { $map[$k] = Sort-Ordinal $map[$k] { '{0}|{1:D7}' -f $_.File, $_.Line } }
}
$httpWrites = Sort-Ordinal $httpWrites { '{0}|{1:D7}' -f $_.Site.File, $_.Site.Line }
$sentByAurora = @($auroraSends.Keys | Sort-Object)
$sentByLegacy = @($legacySends.Keys | Sort-Object)
$auroraOnly = @($sentByAurora | Where-Object { -not $legacySends.ContainsKey($_) })
$legacyOnly = @($sentByLegacy | Where-Object { -not $auroraSends.ContainsKey($_) })
$wireOnSent = @($templateDiffs | Where-Object { $_.Wire -and $auroraSends.ContainsKey($_.Name) })
$flagged = @()
foreach ($n in $sentByAurora) {
    $t = $legacyTemplate[$n]
    if ($t -and ($t.Flags -contains 'Trusted')) { $flagged += [pscustomobject]@{ Name = $n; Why = 'Trusted (server to server): the simulator does not accept it from a viewer' } }
    if ($t -and ($t.Flags -contains 'UDPBlackListed')) { $flagged += [pscustomobject]@{ Name = $n; Why = 'UDPBlackListed: the server refuses it over UDP' } }
    elseif ($t -and ($t.Flags -contains 'UDPDeprecated')) { $flagged += [pscustomobject]@{ Name = $n; Why = 'UDPDeprecated: replaced by a capability' } }
    elseif ($t -and ($t.Flags -contains 'Deprecated')) { $flagged += [pscustomobject]@{ Name = $n; Why = 'Deprecated' } }
}
$riskRows = @($RiskMsgs.Keys | Where-Object { $auroraSends.ContainsKey($_) -or $legacySends.ContainsKey($_) } |
    Sort-Object @{ Expression = { $TierOrder[$RiskMsgs[$_].Tier] } }, @{ Expression = { $_ } })
$capAuroraOnly = @($auroraCaps | Where-Object { $legacyCaps -notcontains $_ })
$capLegacyOnly = @($legacyCaps | Where-Object { $auroraCaps -notcontains $_ })
$riskCapRows = @($allCaps | Where-Object { $RiskCaps.ContainsKey($_) -and ($auroraCaps -contains $_ -or $legacyCaps -contains $_) } |
    Sort-Object @{ Expression = { $TierOrder[$RiskCaps[$_].Tier] } }, @{ Expression = { $_ } })
$unclassifiedWriteCaps = @($auroraCaps | Where-Object { -not $RiskCaps.ContainsKey($_) -and $_ -match $WriteCapPattern })

$md = New-Object System.Collections.Generic.List[string]
function W([string]$s = '') { $md.Add($s) }
W '# Protocol audit: Aurora vs the Legacy Viewer'
W ''
W "- Aurora: ``$auroraCommit`` ($((git -C $repo rev-parse --abbrev-ref HEAD).Trim()))"
W "- Legacy Viewer: ``$Ref`` (``$legacyCommit``)"
W "- Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm') by ``scripts/protocol-audit.ps1``"
W ''
W 'The grid checks that the agent is allowed to do something, not that the user meant it. This report lists what Aurora can send, beside what the Legacy Viewer sends, so that the risky requests can be reviewed first. Static scan: see the script''s header for its limits.'
W ''
W '## Summary'
W ''
W '| | Aurora | Legacy Viewer |'
W '|---|---|---|'
W "| UDP messages sent | $($sentByAurora.Count) | $($sentByLegacy.Count) |"
W "| ... sent by this viewer only | $($auroraOnly.Count) | $($legacyOnly.Count) |"
W "| Risky messages sent (catalogue) | $(@($riskRows | Where-Object { $auroraSends.ContainsKey($_) }).Count) | $(@($riskRows | Where-Object { $legacySends.ContainsKey($_) }).Count) |"
W "| Capabilities requested | $($auroraCaps.Count) | $($legacyCaps.Count) |"
W "| ... requested by this viewer only | $($capAuroraOnly.Count) | $($capLegacyOnly.Count) |"
W "| HTTP write sites | $($httpWrites.Count) | (AIS commands: $($legacyAis.Count)) |"
W ''
W "**Wire layout differences on messages Aurora sends: $($wireOnSent.Count).** Template differences in all: $($templateDiffs.Count)."
W ''
W '**What to review first**'
W ''
W '1. Section 1: any wire difference on a message Aurora sends (the server reads its fields wrongly).'
W '2. Section 2, tiers Loss and Rights: every Aurora send site, the user action that leads to it, and the check before it, compared with the Legacy Viewer function named beside it.'
W '3. Section 2b: messages only Aurora sends.'
W '4. Sections 3 and 4: capabilities only Aurora asks for, and every HTTP write (AIS delete and purge in particular).'
W ''
W '## 1. Message template (wire layout)'
W ''
if ($templateDiffs.Count -eq 0) { W 'Identical.' } else {
    W '| Message | Difference | On the wire | Aurora sends it | Detail |'
    W '|---|---|---|---|---|'
    foreach ($d in ($templateDiffs | Sort-Object @{ Expression = { -not ($_.Wire -and $auroraSends.ContainsKey($_.Name)) } }, Name)) {
        $sends = if ($auroraSends.ContainsKey($d.Name)) { '**yes**' } else { 'no' }
        $wire = if ($d.Wire) { 'yes' } else { 'no' }
        W "| $($d.Name) | $($d.Kind) | $wire | $sends | $(($d.Detail -replace '\|', '\|')) |"
    }
}
W ''
if ($flagged.Count) {
    W '**Messages Aurora sends that the Legacy template marks**'
    W ''
    foreach ($f in $flagged) { W "- $($f.Name): $($f.Why)" }
    W ''
}
W '## 2. Risky UDP messages'
W ''
W 'Tiers: **Loss** irreversible (items, L$, land, overwritten content), **Rights** gives rights away, **Others** acts on other residents or groups, **Region** estate powers, **Structure** inventory / outfit / link structure (recoverable, often painfully), **Profile** account data overwritten.'
W ''
W '| Message | Tier | What a wrong send does | Aurora | Legacy Viewer |'
W '|---|---|---|---|---|'
foreach ($n in $riskRows) {
    $r = $RiskMsgs[$n]
    $a = Get-Count $auroraSends $n; $l = Get-Count $legacySends $n
    $flag = if ($a -gt 0 -and $l -eq 0) { ' **(Aurora only)**' } elseif ($a -eq 0) { ' (not sent by Aurora)' } else { '' }
    W "| $n$flag | $($r.Tier) | $(Esc $r.Why) | $a | $l |"
}
W ''
W '### Send sites of the Loss and Rights tiers'
W ''
foreach ($n in ($riskRows | Where-Object { @('Loss', 'Rights') -contains $RiskMsgs[$_].Tier -and $auroraSends.ContainsKey($_) })) {
    W "#### $n ($($RiskMsgs[$n].Tier))"
    W ''
    W "$(Esc $RiskMsgs[$n].Why)."
    W ''
    W "- Aurora: $((Format-Sites $auroraSends[$n] 20) -replace '<br>', '; ')"
    $ls = if ($legacySends.ContainsKey($n)) { $legacySends[$n] } else { $null }
    W "- Legacy Viewer: $((Format-Sites $ls 20) -replace '<br>', '; ')"
    W '- Review: [ ] reached only from an explicit user action  [ ] same checks as the Legacy function  [ ] field values match (folder, amount, destination, permission bits)'
    W ''
}
W '### 2b. Messages only Aurora sends'
W ''
if ($auroraOnly.Count -eq 0) { W 'None.' } else {
    W '| Message | Tier | Aurora sites |'
    W '|---|---|---|'
    foreach ($n in $auroraOnly) {
        $tier = if ($RiskMsgs.ContainsKey($n)) { $RiskMsgs[$n].Tier } else { '-' }
        W "| $n | $tier | $(Format-Sites $auroraSends[$n] 5) |"
    }
}
W ''
W '### 2c. Messages only the Legacy Viewer sends'
W ''
W 'Usually a feature Aurora does not have (or does through a capability): not a risk in itself.'
W ''
W (($legacyOnly | ForEach-Object { $_ }) -join ', ')
W ''
W '### 2d. Every message Aurora sends'
W ''
W '<details><summary>All send sites</summary>'
W ''
W '| Message | Tier | Aurora sites | Legacy sites |'
W '|---|---|---|---|'
foreach ($n in $sentByAurora) {
    $tier = if ($RiskMsgs.ContainsKey($n)) { $RiskMsgs[$n].Tier } else { '-' }
    $ls = if ($legacySends.ContainsKey($n)) { $legacySends[$n] } else { $null }
    W "| $n | $tier | $(Format-Sites $auroraSends[$n] 6) | $(Format-Sites $ls 3) |"
}
W ''
W '</details>'
W ''
W '## 3. Capabilities'
W ''
W "**Requested by Aurora only:** $(if ($capAuroraOnly.Count) { ($capAuroraOnly -join ', ') } else { 'none' })"
W ''
W "**Requested by the Legacy Viewer only:** $(if ($capLegacyOnly.Count) { ($capLegacyOnly -join ', ') } else { 'none' })"
W ''
if ($unclassifiedWriteCaps.Count) {
    W "**Write-like capabilities Aurora asks for that the catalogue does not classify yet:** $($unclassifiedWriteCaps -join ', ')"
    W ''
}
W '| Capability | Tier | What a wrong request does | Aurora uses | Legacy uses |'
W '|---|---|---|---|---|'
foreach ($c in $riskCapRows) {
    $r = $RiskCaps[$c]
    $req = if ($auroraCaps -notcontains $c) { ' (not requested by Aurora)' } elseif ($legacyCaps -notcontains $c) { ' **(Aurora only)**' } else { '' }
    $as = if ($auroraCapSites.ContainsKey($c)) { $auroraCapSites[$c] } else { $null }
    $ls = if ($legacyCapSites.ContainsKey($c)) { $legacyCapSites[$c] } else { $null }
    W "| $c$req | $($r.Tier) | $(Esc $r.Why) | $(Format-Sites $as 4) | $(Format-Sites $ls 3) |"
}
W ''
W '## 4. HTTP writes in Aurora'
W ''
W 'Every DELETE, PATCH, PUT and POST Aurora makes (AIS inventory changes, LLSD posts to capabilities, web services). The capability each one targets is in the code around it.'
W ''
W '| Verb | Site | Code |'
W '|---|---|---|'
$verbRank = @{ DELETE = 0; PATCH = 1; PUT = 2 }
foreach ($w in (Sort-Ordinal $httpWrites { $r = $verbRank[$_.Verb]; if ($null -eq $r) { $r = 3 }; '{0}|{1}|{2:D7}' -f $r, $_.Site.File, $_.Site.Line })) {
    $code = $w.Site.Text; if ($code.Length -gt 110) { $code = $code.Substring(0, 110) + '...' }
    W "| $($w.Verb) | $(Format-Site $w.Site) | ``$(Esc $code)`` |"
}
W ''
W "**Legacy Viewer AIS commands** (indra/newview/llaisapi.cpp): $($legacyAis -join '; ')"
W ''
W '## 5. Generic, Estate and Godlike methods'
W ''
W '| Method | Aurora | Legacy Viewer |'
W '|---|---|---|'
foreach ($n in (@($legacyMethods.Keys) + @($auroraMethods.Keys) | Sort-Object -Unique)) {
    $as = if ($auroraMethods.ContainsKey($n)) { $auroraMethods[$n] } else { $null }
    $ls = if ($legacyMethods.ContainsKey($n)) { $legacyMethods[$n] } else { $null }
    $flag = if ($as -and -not $ls) { ' **(Aurora only)**' } else { '' }
    W "| $n$flag | $(Format-Sites $as 3) | $(Format-Sites $ls 2) |"
}
W ''
[IO.File]::WriteAllLines($Out, $md, (New-Object Text.UTF8Encoding $false))

$json = [ordered]@{
    aurora = [ordered]@{ commit = $auroraCommit }
    legacy = [ordered]@{ ref = $Ref; commit = $legacyCommit }
    templateDiffs = $templateDiffs
    udp = [ordered]@{
        aurora = [ordered]@{}; legacy = [ordered]@{}
    }
    caps = [ordered]@{ aurora = $auroraCaps; legacy = $legacyCaps }
    httpWrites = @($httpWrites | ForEach-Object { [ordered]@{ verb = $_.Verb; file = $_.Site.File; line = $_.Site.Line; fn = $_.Site.Fn } })
}
foreach ($n in $sentByAurora) { $json.udp.aurora[$n] = @($auroraSends[$n] | ForEach-Object { "$($_.File):$($_.Line) $($_.Fn)" }) }
foreach ($n in $sentByLegacy) { $json.udp.legacy[$n] = @($legacySends[$n] | ForEach-Object { "$($_.File):$($_.Line) $($_.Fn)" }) }
$jsonPath = [IO.Path]::ChangeExtension($Out, '.json')
[IO.File]::WriteAllText($jsonPath, ($json | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))

Write-Host ''
Write-Host "UDP messages sent: Aurora $($sentByAurora.Count), Legacy $($sentByLegacy.Count); Aurora only: $($auroraOnly.Count)"
Write-Host "Wire layout differences on messages Aurora sends: $($wireOnSent.Count)" -ForegroundColor $(if ($wireOnSent.Count) { 'Yellow' } else { 'Green' })
Write-Host "Report: $Out"
Write-Host "JSON:   $jsonPath"
