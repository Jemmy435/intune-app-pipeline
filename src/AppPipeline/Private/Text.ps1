function Format-Count {
    # 1 laptop, 2 laptops; 1 entry, 2 entries
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [int]$Number,

        [Parameter(Mandatory, Position = 1)]
        [string]$Noun,

        [Parameter(Position = 2)]
        [string]$Plural = "${Noun}s"
    )

    "$Number $(if ($Number -eq 1) { $Noun } else { $Plural })"
}
