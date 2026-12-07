@{
  IncludeDefaultRules = $true
  ExcludeRules = @(
    # The installer and live jobs board write directly to the terminal.
    'PSAvoidUsingWriteHost'
    # Usage snapshots, terminal sizing and cleanup tolerate missing or expired inputs.
    'PSAvoidUsingEmptyCatchBlock'
    # Crew state updates are non-interactive; partial or skipped updates break job tracking.
    'PSUseShouldProcessForStateChangingFunctions'
    # The installer accepts the regex callback's match but replaces it with a fixed rules block.
    'PSReviewUnusedParameter'
    # These scripts require PowerShell 7.5+, which reads UTF-8 without a BOM.
    'PSUseBOMForUnicodeEncodedFile'
  )
  Rules = @{
    # Paths list components in order; suite checks read as name, condition, then failure detail.
    PSAvoidUsingPositionalParameters = @{ CommandAllowList = @('Join-Path', 'Check') }
    # The helpers named CrewJobs return the full job collection.
    PSUseSingularNouns = @{ NounAllowList = @('Data', 'Windows', 'Jobs') }
  }
}
