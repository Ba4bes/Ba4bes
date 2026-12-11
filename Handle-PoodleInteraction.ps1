<#
.SYNOPSIS
    Processes pet/feed interactions for the Mood Poodle from GitHub issues or comments.

.DESCRIPTION
    This script handles poodle interactions triggered by GitHub issues or comments on a pinned poodle issue.
    Users can comment "!pet" or "!feed" on the poodle issue to interact.
    It implements rate limiting (5 interactions per user per 24-hour rolling window),
    processes pet/feed actions, updates the poodle state, and posts thank-you comments.

.PARAMETER GitHubToken
    The GitHub token for API authentication. Defaults to GITHUB_TOKEN environment variable.

.PARAMETER IssueNumber
    The issue number that triggered the interaction. Defaults to ISSUE_NUMBER environment variable.

.PARAMETER IssueTitle
    The title of the triggering issue. Defaults to ISSUE_TITLE environment variable.

.PARAMETER InteractionText
    The text containing the interaction command (from issue body or comment). Defaults to INTERACTION_TEXT environment variable.

.PARAMETER InteractionUser
    The username who triggered the interaction. Defaults to INTERACTION_USER environment variable.

.PARAMETER InteractionType
    The type of trigger: 'issues' for new issue, 'issue_comment' for comment. Defaults to INTERACTION_TYPE environment variable.

.PARAMETER Repository
    The repository in owner/repo format. Defaults to GITHUB_REPOSITORY environment variable.

.EXAMPLE
    ./Handle-PoodleInteraction.ps1

    Runs with all parameters from environment variables (typical GitHub Actions usage).

.EXAMPLE
    ./Handle-PoodleInteraction.ps1 -InteractionText "!pet" -InteractionUser "octocat" -Verbose

    Runs with explicit parameters for testing.

.NOTES
    This script is designed to be run by GitHub Actions when:
    - An issue with "Poodle" in the title is opened
    - A comment is added to an issue with "Poodle" in the title
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$GitHubToken = $env:GITHUB_TOKEN,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$IssueNumber = $env:ISSUE_NUMBER,

    [Parameter()]
    [string]$IssueTitle = $env:ISSUE_TITLE,

    [Parameter()]
    [string]$InteractionText = $env:INTERACTION_TEXT,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$InteractionUser = $env:INTERACTION_USER,

    [Parameter()]
    [ValidateSet('issues', 'issue_comment', '')]
    [string]$InteractionType = $env:INTERACTION_TYPE,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$Repository = $env:GITHUB_REPOSITORY
)

# GitHub Actions can truncate multiline values exposed through ${{ }} expressions.
# Read the triggering event directly so comments containing line breaks remain intact.
if ($env:GITHUB_EVENT_PATH -and (Test-Path -LiteralPath $env:GITHUB_EVENT_PATH)) {
    $eventPayload = Get-Content -LiteralPath $env:GITHUB_EVENT_PATH -Raw | ConvertFrom-Json

    if ($eventPayload.comment) {
        if (-not $PSBoundParameters.ContainsKey('InteractionText')) { $InteractionText = [string]$eventPayload.comment.body }
        if (-not $PSBoundParameters.ContainsKey('InteractionUser')) { $InteractionUser = [string]$eventPayload.comment.user.login }
        if (-not $PSBoundParameters.ContainsKey('InteractionType')) { $InteractionType = 'issue_comment' }
        if (-not $PSBoundParameters.ContainsKey('IssueNumber')) { $IssueNumber = [string]$eventPayload.issue.number }
    }
    elseif ($eventPayload.issue) {
        if (-not $PSBoundParameters.ContainsKey('InteractionText')) { $InteractionText = [string]$eventPayload.issue.body }
        if (-not $PSBoundParameters.ContainsKey('InteractionUser')) { $InteractionUser = [string]$eventPayload.issue.user.login }
        if (-not $PSBoundParameters.ContainsKey('InteractionType')) { $InteractionType = 'issues' }
        if (-not $PSBoundParameters.ContainsKey('IssueNumber')) { $IssueNumber = [string]$eventPayload.issue.number }
    }
}

# Load shared configuration relative to this script.
. (Join-Path $PSScriptRoot 'poodle-config.ps1')

# Script-specific configuration
$script:MaxInteractionsPerDay = 5
$script:RollingWindowHours = 24
$script:BonusPerInteraction = 3  # Points added per pet/feed
$script:CooldownStackBonus = 5   # Points added to base score after cooldown per interaction

function Update-ReadmePoodleEcstatic {
    <#
    .SYNOPSIS
        Updates the README.md with ecstatic mood immediately after interaction.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$State,

        [Parameter(Mandatory)]
        [string]$InteractingUser
    )

    $moodReason = "Just received love from [@$InteractingUser](https://github.com/$InteractingUser)! 🎉"
    
    $contributionStats = @{
        lastContributionDate = $State.contributions.lastContributionDate
        count7Days           = $State.contributions.count7Days
        count30Days          = $State.contributions.count30Days
        repoCount            = $State.contributions.repoCount
    }

    $poodleSection = Get-PoodleMarkdownSection -MoodState 'ecstatic' -MoodScore 100 -MoodReason $moodReason -ContributionStats $contributionStats -Interactions $State.interactions
    Update-ReadmeWithPoodleSection -PoodleSection $poodleSection
    Write-Verbose "README.md updated with ecstatic mood!"
}

function Add-GitHubIssueComment {
    <#
    .SYNOPSIS
        Posts a comment to a GitHub issue.

    .DESCRIPTION
        Uses the GitHub API to add a comment to the specified issue.

    .PARAMETER Token
        The GitHub authentication token.

    .PARAMETER RepositoryName
        The repository in owner/repo format.

    .PARAMETER IssueNumber
        The issue number to comment on.

    .PARAMETER Comment
        The comment text to post.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Token,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepositoryName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$IssueNumber,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Comment
    )

    Write-Verbose "Preparing to post comment to issue #$IssueNumber"

    $headers = @{
            'Authorization' = "Bearer $Token"
            'Accept'        = 'application/vnd.github.v3+json'
        }

        $body = @{ body = $Comment } | ConvertTo-Json
        $uri = "https://api.github.com/repos/$RepositoryName/issues/$IssueNumber/comments"

        try {
            $null = Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -Body $body -ErrorAction Stop
            Write-Verbose "Comment posted to issue #$IssueNumber"
        }
    catch {
        Write-Warning "Failed to post comment to issue #$IssueNumber`: $_"
    }
}

function Close-GitHubIssue {
    <#
    .SYNOPSIS
        Closes a GitHub issue.

    .DESCRIPTION
        Uses the GitHub API to close the specified issue.

    .PARAMETER Token
        The GitHub authentication token.

    .PARAMETER RepositoryName
        The repository in owner/repo format.

    .PARAMETER IssueNumber
        The issue number to close.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Token,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepositoryName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$IssueNumber
    )

    Write-Verbose "Preparing to close issue #$IssueNumber"

    $headers = @{
            'Authorization' = "Bearer $Token"
            'Accept'        = 'application/vnd.github.v3+json'
        }

        $body = @{ state = 'closed' } | ConvertTo-Json
        $uri = "https://api.github.com/repos/$RepositoryName/issues/$IssueNumber"

        try {
            $null = Invoke-RestMethod -Uri $uri -Method Patch -Headers $headers -Body $body -ErrorAction Stop
            Write-Verbose "Issue #$IssueNumber closed"
        }
    catch {
        Write-Warning "Failed to close issue #$IssueNumber`: $_"
    }
}

# Main execution
$isComment = $InteractionType -eq 'issue_comment'
Write-Verbose '🐩 Processing Poodle Interaction...'
Write-Verbose "Issue #$IssueNumber - $(if ($isComment) { 'Comment' } else { 'New Issue' }) by @$InteractionUser"
Write-Verbose "Text: $InteractionText"

# Load state
if (-not (Test-Path -Path $script:StateFile)) {
    $errorRecord = [System.Management.Automation.ErrorRecord]::new(
        [System.IO.FileNotFoundException]::new("State file not found: $script:StateFile"),
        'StateFileNotFound',
        [System.Management.Automation.ErrorCategory]::ObjectNotFound,
        $script:StateFile
    )
    $PSCmdlet.ThrowTerminatingError($errorRecord)
}

$state = Get-Content -Path $script:StateFile -Raw | ConvertFrom-Json

# Ensure rateLimits exists as object
if (-not $state.rateLimits) {
    $state | Add-Member -NotePropertyName 'rateLimits' -NotePropertyValue ([PSCustomObject]@{}) -Force
}

# Determine interaction actions from the complete interaction text
$textToCheck = ($InteractionText ?? '').ToLowerInvariant()
$interactionActions = @()

if ($textToCheck -match '!pet\b|pet the poodle|poodle pet') {
    $interactionActions += 'pet'
}
if ($textToCheck -match '!feed\b|!treat\b|feed the poodle|poodle feed|treat the poodle') {
    $interactionActions += 'feed'
}

if ($interactionActions.Count -eq 0) {
    Write-Verbose 'Not a valid poodle interaction, posting help message'
    $helpMessage = @'
🐩 *confused poodle noises*

I don't understand what you want me to do! Try commenting:
- `!pet` - Give the poodle some pets
- `!feed` - Give the poodle a treat

🐾 The poodle is waiting for your love!
'@
    Add-GitHubIssueComment -Token $GitHubToken -RepositoryName $Repository -IssueNumber $IssueNumber -Comment $helpMessage
    # Only close if it's a new issue, not a comment
    if (-not $isComment) {
        Close-GitHubIssue -Token $GitHubToken -RepositoryName $Repository -IssueNumber $IssueNumber
    }
    exit 0
}

Write-Verbose "Interaction actions: $($interactionActions -join ', ')"

# Check rate limit for user
$now = Get-Date
$windowStart = $now.AddHours(-$script:RollingWindowHours)
$rateLimitAllowed = $true
$rateLimitRemaining = $script:MaxInteractionsPerDay

if ($state.rateLimits.$InteractionUser) {
    $recentInteractions = $state.rateLimits.$InteractionUser | Where-Object {
        [datetime]$_ -gt $windowStart
    }
    $interactionCount = @($recentInteractions).Count
    $rateLimitRemaining = $script:MaxInteractionsPerDay - $interactionCount
    $rateLimitAllowed = $rateLimitRemaining -ge $interactionActions.Count
    $rateLimitRemaining = [Math]::Max(0, $rateLimitRemaining)
}
else {
    $rateLimitAllowed = $rateLimitRemaining -ge $interactionActions.Count
}

if (-not $rateLimitAllowed) {
    Write-Verbose "Rate limit exceeded for @$InteractionUser"
    $rateLimitMessage = @"
🐩💤 *The poodle is tired from all the attention!*

Thanks for wanting to interact, @$InteractionUser, but you've already interacted **$($script:MaxInteractionsPerDay) times** in the last $($script:RollingWindowHours) hours.

Come back later when the poodle has had some rest! 🐾
"@
    Add-GitHubIssueComment -Token $GitHubToken -RepositoryName $Repository -IssueNumber $IssueNumber -Comment $rateLimitMessage
    exit 0
}

# Ensure log is an array
if (-not $state.interactions.log) {
    $state.interactions | Add-Member -NotePropertyName 'log' -NotePropertyValue @() -Force
}

# Handle ecstatic cooldown for instant gratification
# Ensure cooldown object exists
if (-not $state.cooldown) {
    $state | Add-Member -NotePropertyName 'cooldown' -NotePropertyValue ([PSCustomObject]@{
        active = $false
        preInteractionScore = $null
        stackedBonus = 0
        triggeredAt = $null
    }) -Force
}

# Process every action in the comment
$remainingAfterThis = $rateLimitRemaining - $interactionActions.Count
$processedActions = @()

foreach ($interactionAction in $interactionActions) {
    Write-Verbose "Processing $interactionAction from @$InteractionUser (remaining after comment: $remainingAfterThis)"

    if ($interactionAction -eq 'pet') {
        $state.interactions.totalPets++
    }
    else {
        $state.interactions.totalFeeds++
    }

    $logEntry = [PSCustomObject]@{
        username  = $InteractionUser
        type      = $interactionAction
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
        issueNum  = [int]$IssueNumber
    }
    $state.interactions.log = @($state.interactions.log) + $logEntry

    $state.decay.interactionBonus = [int]$state.decay.interactionBonus + $script:BonusPerInteraction
    $processedActions += $interactionAction

    $nowUtcCooldown = (Get-Date).ToUniversalTime().ToString('o')
    if (-not $state.cooldown.active) {
        $state.cooldown.preInteractionScore = [int]$state.mood.score
        $state.cooldown.stackedBonus = $script:CooldownStackBonus
        $state.cooldown.active = $true
        $state.cooldown.triggeredAt = $nowUtcCooldown
        Write-Verbose "Cooldown activated - stored pre-interaction score: $($state.cooldown.preInteractionScore)"
    }
    else {
        $state.cooldown.stackedBonus = [int]$state.cooldown.stackedBonus + $script:CooldownStackBonus
        $state.cooldown.triggeredAt = $nowUtcCooldown
        Write-Verbose "Cooldown bonus stacked - total bonus: $($state.cooldown.stackedBonus)"
    }
}

# Keep only last 100 log entries
if ($state.interactions.log.Count -gt 100) {
    $state.interactions.log = $state.interactions.log | Select-Object -Last 100
}

# Set poodle to ecstatic immediately
$state.mood.score = 100
$state.mood.state = 'ecstatic'
Write-Verbose 'Poodle mood set to ecstatic (100)!'

# Add one rate limit entry per processed action
$nowUtc = (Get-Date).ToUniversalTime().ToString('o')
$entries = @()
if ($state.rateLimits.$InteractionUser) {
    $entries = @($state.rateLimits.$InteractionUser | Where-Object { [datetime]$_ -gt $windowStart })
}

foreach ($processedAction in $processedActions) {
    $entries += $nowUtc
}

if ($state.rateLimits.$InteractionUser) {
    $state.rateLimits.$InteractionUser = $entries
}
else {
    $state.rateLimits | Add-Member -NotePropertyName $InteractionUser -NotePropertyValue $entries -Force
}

# Save state
$state | ConvertTo-Json -Depth 10 | Set-Content -Path $script:StateFile
Write-Verbose 'State updated'

# Update README immediately to show ecstatic mood
Update-ReadmePoodleEcstatic -State $state -InteractingUser $InteractionUser

# Post thank you comment
$thankYouLines = foreach ($interactionAction in $processedActions) {
    if ($interactionAction -eq 'pet') {
        '🐾 **Thank you for the pet, @' + $InteractionUser + '!** 🐾'
        '*The poodle loves the gentle pets!*'
    }
    else {
        '🍖 **Thank you for the treat, @' + $InteractionUser + '!** 🍖'
        '*The poodle happily munches on the treat!*'
    }
}

$thankYouComment = @"
$($thankYouLines -join "`n")

**Your interaction has been recorded:**
- Interaction bonus: +$($script:BonusPerInteraction * $processedActions.Count) points
- Remaining interactions today: $remainingAfterThis/$($script:MaxInteractionsPerDay)

The poodle's mood will update in the [profile](https://github.com/ba4bes)!

---
*Total pets received: $($state.interactions.totalPets) | Total treats received: $($state.interactions.totalFeeds)*
"@

Add-GitHubIssueComment -Token $GitHubToken -RepositoryName $Repository -IssueNumber $IssueNumber -Comment $thankYouComment

# Output for GitHub Actions to know cooldown workflow should be triggered
if ($env:GITHUB_OUTPUT) {
    Add-Content -Path $env:GITHUB_OUTPUT -Value "trigger_cooldown=true"
    Write-Verbose "Set GitHub Actions output: trigger_cooldown=true"
}
else {
    # Fallback for local testing
    Write-Output "TRIGGER_COOLDOWN=true"
}

Write-Verbose '✅ Interaction processed successfully!'
